import AVFoundation
import Foundation
import StabCore

// Command-line front end (plan.md §1).
let usage = """
usage: stab probe <file>
       stab analyze <file> [options]
       stab render <file> [options] [--codec h264|hevc|prores422] [--out <file>]
options: [--long-edge 960] [--smooth 1.0] [--mode smooth|lock] [--crop 5] [--resampling bilinear|bicubic|lanczos]
"""

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

func option(_ name: String, in args: [String]) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

/// Prints "<label> 10%" … to stderr once per decile. A @Sendable closure cannot mutate a captured var,
/// so the last decile lives in a box (progress is reported from one task at a time).
func progressPrinter(_ label: String) -> @Sendable (Double) -> Void {
    final class Box: @unchecked Sendable { var lastDecile = -1 }
    let box = Box()
    return { fraction in
        let decile = Int(fraction * 10)
        guard decile != box.lastDecile else { return }
        box.lastDecile = decile
        FileHandle.standardError.write(Data("\(label) \(decile * 10)%\n".utf8))
    }
}

func printProbe(_ p: ProbeResult) {
    print("size: \(Int(p.displaySize.width))x\(Int(p.displaySize.height)) (stored \(Int(p.naturalSize.width))x\(Int(p.naturalSize.height)))")
    print("video: \(p.videoCodec) \(p.bitsPerComponent)-bit, \(String(format: "%.3f", p.nominalFrameRate)) fps, \(String(format: "%.2f", p.durationSeconds)) s")
    print("hdr: \(p.isHDR ? "yes" : "no") primaries=\(p.colorPrimaries ?? "-") transfer=\(p.transferFunction ?? "-") matrix=\(p.yCbCrMatrix ?? "-")")
    if p.audioTracks.isEmpty { print("audio: none") }
    for a in p.audioTracks {
        print("audio track \(a.trackID): \(a.codec) \(a.channels) ch, passthrough \(a.canPassThrough ? "yes" : "no: \(a.note ?? "")")")
    }
}

func analyze(_ url: URL, args: [String]) async throws -> (ProbeResult, Sidecar, StabilizationSettings, CorrectionPlan) {
    let probe = try await Probe.probe(url)
    printProbe(probe)
    let fingerprint = try await Fingerprinter.fingerprint(url)

    let sidecar: Sidecar
    if let existing = SidecarStore.load(for: url, expecting: fingerprint) {
        print("sidecar: valid, reused without re-analysis (\(SidecarStore.sidecarURL(for: url).lastPathComponent))")
        sidecar = existing
    } else {
        let longEdge = option("--long-edge", in: args).flatMap(Int.init) ?? 960
        let analysis = try await Analyzer.analyze(url, probe: probe, longEdge: longEdge,
                                                  progress: progressPrinter("analyzing"))
        let manual = SidecarStore.manualCuts(for: url, expecting: fingerprint) // kept across a format-version change
        sidecar = Sidecar(fingerprint: fingerprint, analysis: analysis, nominalFrameRate: probe.nominalFrameRate,
                          cutsAdded: manual.added.filter { $0 >= 1 && $0 < analysis.frames.count },
                          cutsRemoved: manual.removed.filter { $0 >= 1 && $0 < analysis.frames.count })
        let written = try SidecarStore.save(sidecar, for: url)
        print("sidecar: written \(written.path)")
    }

    var settings = StabilizationSettings()
    if let s = option("--smooth", in: args).flatMap(Double.init) { settings.smoothingSeconds = s }
    if let m = option("--mode", in: args).flatMap(SmoothingMode.init(rawValue:)) { settings.mode = m }
    if let c = option("--crop", in: args).flatMap(Double.init) { settings.cropPercent = c }
    if let r = option("--resampling", in: args).flatMap(Resampling.init(rawValue:)) { settings.resampling = r }
    let plan = TrajectoryPlanner.plan(frames: sidecar.frames, cuts: sidecar.effectiveCuts,
                                      frameRate: sidecar.nominalFrameRate,
                                      aspectRatio: Double(probe.displaySize.width / probe.displaySize.height),
                                      settings: settings)
    print(AnalysisReport.text(sidecar: sidecar, plan: plan, settings: settings))
    return (probe, sidecar, settings, plan)
}

func render(_ url: URL, args: [String]) async throws {
    let (probe, sidecar, settings, plan) = try await analyze(url, args: args)
    let codec = option("--codec", in: args).flatMap(ExportCodec.init(rawValue:))
        ?? ExportCodec.h264.supported(for: probe)
    let destination = option("--out", in: args).map { URL(fileURLWithPath: $0) }
        ?? Exporter.defaultDestination(for: url, codec: codec)
    let composition = try await StabilizationComposition.make(
        asset: AVURLAsset(url: url), probe: probe, times: sidecar.frames.map(\.time),
        plan: plan, resampling: settings.resampling)
    try await Exporter.export(source: url, probe: probe, composition: composition, codec: codec,
                              to: destination, progress: progressPrinter("exporting"))
    print("exported: \(destination.path)")
}

let args = Array(CommandLine.arguments.dropFirst())
guard args.count >= 2 else { fail(usage, code: 64) }
let url = URL(fileURLWithPath: args[1])

let work = Task {
    switch args[0] {
    case "probe": printProbe(try await Probe.probe(url))
    case "analyze": _ = try await analyze(url, args: args)
    case "render": try await render(url, args: args)
    default: fail(usage, code: 64)
    }
}

// Ctrl-C cancels the task so the exporter removes its partial file; a second Ctrl-C kills the process.
signal(SIGINT, SIG_IGN)
let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
interrupt.setEventHandler {
    signal(SIGINT, SIG_DFL)
    work.cancel()
}
interrupt.resume()

do {
    try await work.value
} catch {
    fail("stab: \((error as? LocalizedError)?.errorDescription ?? String(describing: error))",
         code: work.isCancelled ? 130 : 1)
}
