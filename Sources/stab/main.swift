import Foundation
import StabCore

// Command-line front end (plan.md §1). `render` arrives in M2.
let usage = """
usage: stab probe <file>
       stab analyze <file> [--long-edge 960] [--smooth 1.0] [--mode smooth|lock] [--crop 5]
"""

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

func option(_ name: String, in args: [String]) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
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

func analyze(_ url: URL, args: [String]) async throws {
    let probe = try await Probe.probe(url)
    printProbe(probe)
    let fingerprint = try await Fingerprinter.fingerprint(url)

    let sidecar: Sidecar
    if let existing = SidecarStore.load(for: url, expecting: fingerprint) {
        print("sidecar: valid, reused without re-analysis (\(SidecarStore.sidecarURL(for: url).lastPathComponent))")
        sidecar = existing
    } else {
        let longEdge = option("--long-edge", in: args).flatMap(Int.init) ?? 960
        // A @Sendable closure cannot mutate a captured var; keep the throttle state in a box.
        final class Throttle: @unchecked Sendable { var lastDecile = -1 }
        let throttle = Throttle()
        let analysis = try await Analyzer.analyze(url, probe: probe, longEdge: longEdge) { fraction in
            let decile = Int(fraction * 10)
            if decile != throttle.lastDecile {
                throttle.lastDecile = decile
                FileHandle.standardError.write(Data("analyzing \(decile * 10)%\n".utf8))
            }
        }
        sidecar = Sidecar(fingerprint: fingerprint, analysis: analysis, nominalFrameRate: probe.nominalFrameRate)
        let written = try SidecarStore.save(sidecar, for: url)
        print("sidecar: written \(written.path)")
    }

    let failed = sidecar.frames.enumerated().filter { $0.element.failed }
    print("frames: \(sidecar.frames.count), analysis \(sidecar.analysisWidth)x\(sidecar.analysisHeight), failed \(failed.count)")
    for (index, frame) in failed.prefix(20) {
        print("  frame \(index): \(frame.failureReason ?? "failed")")
    }
    if failed.count > 20 { print("  ... \(failed.count - 20) more") }
    print("cuts: \(sidecar.effectiveCuts.map(String.init).joined(separator: ", "))")

    var settings = StabilizationSettings()
    if let s = option("--smooth", in: args).flatMap(Double.init) { settings.smoothingSeconds = s }
    if let m = option("--mode", in: args).flatMap(SmoothingMode.init(rawValue:)) { settings.mode = m }
    if let c = option("--crop", in: args).flatMap(Double.init) { settings.cropPercent = c }
    let plan = TrajectoryPlanner.plan(frames: sidecar.frames, cuts: sidecar.effectiveCuts,
                                      frameRate: sidecar.nominalFrameRate, settings: settings)
    let zoom = 1 / (1 - min(max(settings.cropPercent, 0), 20) / 100)
    let maxShift = plan.transforms.map { hypot($0.tx, $0.ty) }.max() ?? 0
    let maxRotation = plan.transforms.map { abs($0.rotation) }.max() ?? 0
    print(String(format: "plan: mode %@, smoothing %.2f s, crop %.1f%% (zoom %.3f), max correction shift %.4f (frame heights), rotation %.3f°",
                 settings.mode.rawValue, settings.smoothingSeconds, settings.cropPercent, zoom,
                 maxShift, maxRotation * 180 / .pi))
}

let args = Array(CommandLine.arguments.dropFirst())
guard args.count >= 2 else { fail(usage, code: 64) }
let url = URL(fileURLWithPath: args[1])

do {
    switch args[0] {
    case "probe": printProbe(try await Probe.probe(url))
    case "analyze": try await analyze(url, args: args)
    default: fail(usage, code: 64)
    }
} catch {
    fail("stab: \((error as? LocalizedError)?.errorDescription ?? String(describing: error))")
}
