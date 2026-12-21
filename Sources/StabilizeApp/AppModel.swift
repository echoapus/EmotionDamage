import AVFoundation
import Combine
import CoreMedia
import Foundation
import StabCore

@MainActor
final class AppModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case analyzing(Double)
        case ready
        case exporting(Double)
    }

    private let settingsStore: SettingsStore

    @Published private(set) var sourceURL: URL?
    @Published private(set) var probe: ProbeResult?
    @Published private(set) var sidecar: Sidecar?
    @Published var settings: StabilizationSettings {
        didSet {
            guard settings != oldValue else { return }
            settingsStore.save(settings)
            if sidecar != nil && probe != nil {
                replan(debounceComposition: true)
            }
        }
    }
    @Published var codec: ExportCodec {
        didSet {
            guard codec != oldValue else { return }
            settingsStore.saveCodec(codec)
        }
    }
    @Published private(set) var plan: CorrectionPlan?
    @Published private(set) var reportText: String = ""
    @Published private(set) var phase: Phase = .idle
    @Published var errorMessage: String?
    @Published var exportedURL: URL?
    @Published private(set) var reusedSidecar: Bool = false
    @Published var showStabilized: Bool = false {
        didSet {
            guard showStabilized != oldValue else { return }
            applyCompositionToPlayer()
        }
    }

    let player = AVPlayer()

    private var playerItem: AVPlayerItem?
    private var stabilizedComposition: AVVideoComposition?
    private var fingerprint: Fingerprint?
    private var securityScopedURL: URL?

    private var activeTask: Task<Void, Never>?
    private var activeTaskToken: UInt64 = 0
    private var compositionTask: Task<Void, Never>?
    private var compositionToken: UInt64 = 0

    init(settingsStore: SettingsStore = SettingsStore()) {
        self.settingsStore = settingsStore
        self.settings = settingsStore.load()
        self.codec = settingsStore.loadCodec()
    }

    var isBusy: Bool {
        switch phase {
        case .analyzing, .exporting:
            return true
        case .idle, .ready:
            return false
        }
    }

    /// Explicit audio status message when the source has no audio or has unpassable audio (#25).
    var audioNotice: String? {
        guard let probe else { return nil }
        if probe.audioTracks.isEmpty {
            return "Source file has no audio track (export will be video-only)."
        }
        let unpassable = probe.audioTracks.filter { !$0.canPassThrough }
        guard !unpassable.isEmpty else { return nil }
        return unpassable
            .map { $0.note ?? "Audio track \($0.trackID) (\($0.codec)) cannot be passed through." }
            .joined(separator: " ")
    }

    // MARK: - Open & Analyze

    func open(_ url: URL) {
        activeTaskToken &+= 1
        activeTask?.cancel()
        activeTask = nil

        compositionToken &+= 1
        compositionTask?.cancel()
        compositionTask = nil

        player.pause()
        player.replaceCurrentItem(with: nil)
        playerItem = nil
        stabilizedComposition = nil

        if let previousScoped = securityScopedURL {
            previousScoped.stopAccessingSecurityScopedResource()
            securityScopedURL = nil
        }
        if url.startAccessingSecurityScopedResource() {
            securityScopedURL = url
        }

        sourceURL = nil
        probe = nil
        fingerprint = nil
        sidecar = nil
        plan = nil
        reportText = ""
        reusedSidecar = false
        exportedURL = nil
        errorMessage = nil
        showStabilized = false
        phase = .idle

        let token = activeTaskToken
        activeTask = Task { [weak self] in
            do {
                let probeResult = try await Probe.probe(url)
                try Task.checkCancellation()
                let fp = try await Fingerprinter.fingerprint(url)
                try Task.checkCancellation()
                guard let self, self.activeTaskToken == token else { return }

                let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
                let item = AVPlayerItem(asset: asset)
                self.playerItem = item
                self.player.replaceCurrentItem(with: item)
                self.sourceURL = url
                self.probe = probeResult
                self.fingerprint = fp

                if let existing = SidecarStore.load(for: url, expecting: fp) {
                    self.sidecar = existing
                    self.reusedSidecar = true
                    self.showStabilized = true
                    self.phase = .ready
                    self.replan(debounceComposition: false)
                } else {
                    self.showStabilized = false
                    self.phase = .idle
                }
            } catch {
                guard let self, self.activeTaskToken == token else { return }
                if Self.isCancellation(error) { return }
                self.resetRejectedSelection()
                self.errorMessage = Self.errorText(for: error)
            }
        }
    }

    func analyze() {
        guard !isBusy, let url = sourceURL, let probe = probe else { return }

        compositionToken &+= 1
        compositionTask?.cancel()
        compositionTask = nil

        errorMessage = nil
        exportedURL = nil
        reusedSidecar = false
        phase = .analyzing(0)

        activeTaskToken &+= 1
        let token = activeTaskToken
        let cachedFingerprint = fingerprint

        let progressHandler = Self.throttledProgress { [weak self] fraction in
            guard let self, self.activeTaskToken == token else { return }
            if case .analyzing = self.phase {
                self.phase = .analyzing(fraction)
            }
        }

        activeTask = Task { [weak self] in
            do {
                let fp: Fingerprint
                if let cachedFingerprint {
                    fp = cachedFingerprint
                } else {
                    fp = try await Fingerprinter.fingerprint(url)
                }
                try Task.checkCancellation()

                let analysis = try await Analyzer.analyze(
                    url,
                    probe: probe,
                    longEdge: 960,
                    progress: progressHandler
                )
                try Task.checkCancellation()

                let builtSidecar = Sidecar(
                    fingerprint: fp,
                    analysis: analysis,
                    nominalFrameRate: probe.nominalFrameRate
                )
                _ = try SidecarStore.save(builtSidecar, for: url)

                guard let self, self.activeTaskToken == token else { return }
                self.fingerprint = fp
                self.sidecar = builtSidecar
                self.showStabilized = true
                self.phase = .ready
                self.replan(debounceComposition: false)
            } catch {
                guard let self, self.activeTaskToken == token else { return }
                self.phase = self.sidecar != nil ? .ready : .idle
                if !Self.isCancellation(error) {
                    self.errorMessage = Self.errorText(for: error)
                }
            }
        }
    }

    func cancel() {
        activeTaskToken &+= 1
        activeTask?.cancel()
        activeTask = nil

        switch phase {
        case .analyzing:
            if sidecar != nil {
                phase = .ready
                replan(debounceComposition: false)
            } else {
                phase = .idle
            }
        case .exporting:
            phase = sidecar != nil ? .ready : .idle
        case .idle, .ready:
            break
        }
    }

    // MARK: - Cut Edits (#23)

    func markCutAtCurrentTime() {
        guard !isBusy, var updated = sidecar, let url = sourceURL else { return }
        let current = player.currentTime()
        guard current.isNumeric else { return }
        let seconds = CMTimeGetSeconds(current)
        guard seconds.isFinite, let frame = CutEditor.frameIndex(nearest: seconds, in: updated) else {
            return
        }
        CutEditor.markCut(at: frame, in: &updated)
        guard updated != sidecar else { return }
        do {
            _ = try SidecarStore.save(updated, for: url)
        } catch {
            errorMessage = Self.errorText(for: error)
            return
        }
        errorMessage = nil
        sidecar = updated
        replan(debounceComposition: false)
    }

    func removeCut(_ frame: Int) {
        guard !isBusy, var updated = sidecar, let url = sourceURL else { return }
        CutEditor.removeCut(at: frame, in: &updated)
        guard updated != sidecar else { return }
        do {
            _ = try SidecarStore.save(updated, for: url)
        } catch {
            errorMessage = Self.errorText(for: error)
            return
        }
        errorMessage = nil
        sidecar = updated
        replan(debounceComposition: false)
    }

    func seek(toFrame frame: Int) {
        guard let sidecar, sidecar.frames.indices.contains(frame) else { return }
        let target = CMTime(seconds: sidecar.frames[frame].time, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    // MARK: - Export

    func defaultExportDestination(for targetCodec: ExportCodec? = nil) -> URL? {
        guard let sourceURL else { return nil }
        return Exporter.defaultDestination(for: sourceURL, codec: targetCodec ?? codec)
    }

    func export(to destination: URL) {
        guard !isBusy,
              let url = sourceURL,
              let probe = probe,
              let sidecar = sidecar,
              let plan = plan else {
            return
        }

        // Pause preview to avoid decoder/GPU contention during export (RFP §9).
        player.pause()
        errorMessage = nil
        exportedURL = nil
        phase = .exporting(0)

        activeTaskToken &+= 1
        let token = activeTaskToken
        let selectedCodec = codec
        let selectedResampling = settings.resampling
        let times = sidecar.frames.map(\.time)

        let progressHandler = Self.throttledProgress { [weak self] fraction in
            guard let self, self.activeTaskToken == token else { return }
            if case .exporting = self.phase {
                self.phase = .exporting(fraction)
            }
        }

        activeTask = Task { [weak self] in
            do {
                let exportAsset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
                let composition = try await StabilizationComposition.make(
                    asset: exportAsset,
                    probe: probe,
                    times: times,
                    plan: plan,
                    resampling: selectedResampling
                )
                try Task.checkCancellation()

                try await Exporter.export(
                    source: url,
                    probe: probe,
                    composition: composition,
                    codec: selectedCodec,
                    to: destination,
                    progress: progressHandler
                )

                guard let self, self.activeTaskToken == token else { return }
                self.phase = .ready
                self.exportedURL = destination
            } catch {
                guard let self, self.activeTaskToken == token else { return }
                self.phase = .ready
                if !Self.isCancellation(error) {
                    self.errorMessage = Self.errorText(for: error)
                }
            }
        }
    }

    // MARK: - Planning & Preview Composition

    private func replan(debounceComposition: Bool) {
        guard let sidecar, let probe else { return }
        let aspectRatio = Double(probe.displaySize.width / max(1.0, probe.displaySize.height))
        let newPlan = TrajectoryPlanner.plan(
            frames: sidecar.frames,
            cuts: sidecar.effectiveCuts,
            frameRate: sidecar.nominalFrameRate,
            aspectRatio: aspectRatio,
            settings: settings
        )
        plan = newPlan
        reportText = AnalysisReport.text(sidecar: sidecar, plan: newPlan, settings: settings)

        compositionToken &+= 1
        compositionTask?.cancel()
        guard let item = playerItem else { return }

        let token = compositionToken
        let asset = item.asset
        let times = sidecar.frames.map(\.time)
        let selectedResampling = settings.resampling

        compositionTask = Task { [weak self] in
            do {
                if debounceComposition {
                    try await Task.sleep(nanoseconds: 200_000_000)
                }
                try Task.checkCancellation()

                let builtComposition = try await StabilizationComposition.make(
                    asset: asset,
                    probe: probe,
                    times: times,
                    plan: newPlan,
                    resampling: selectedResampling
                )
                try Task.checkCancellation()

                guard let self, self.compositionToken == token else { return }
                self.stabilizedComposition = builtComposition
                self.applyCompositionToPlayer()
            } catch {
                guard let self, self.compositionToken == token else { return }
                if !Self.isCancellation(error) {
                    self.errorMessage = Self.errorText(for: error)
                }
            }
        }
    }

    private func applyCompositionToPlayer() {
        guard let item = playerItem else { return }
        let currentTime = item.currentTime()
        let wasPaused = player.rate == 0
        let targetComposition: AVVideoComposition? = showStabilized ? stabilizedComposition : nil
        guard item.videoComposition !== targetComposition else { return }

        // VERIFY: confirm assigning AVPlayerItem.videoComposition while paused redraws the current frame on macOS 15; seek to currentTime below guarantees immediate redraw and preserves playback time.
        item.videoComposition = targetComposition

        guard currentTime.isNumeric else { return }
        let seconds = CMTimeGetSeconds(currentTime)
        guard seconds.isFinite else { return }

        if wasPaused {
            player.seek(to: currentTime, toleranceBefore: .zero, toleranceAfter: .zero)
        } else {
            let postTime = item.currentTime()
            if !postTime.isNumeric || abs(CMTimeGetSeconds(postTime) - seconds) > 0.05 {
                player.seek(to: currentTime, toleranceBefore: .zero, toleranceAfter: .zero)
            }
        }
    }

    private func resetRejectedSelection() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        playerItem = nil
        stabilizedComposition = nil
        if let scoped = securityScopedURL {
            scoped.stopAccessingSecurityScopedResource()
            securityScopedURL = nil
        }
        sourceURL = nil
        probe = nil
        fingerprint = nil
        sidecar = nil
        plan = nil
        reportText = ""
        reusedSidecar = false
        showStabilized = false
        phase = .idle
    }

    // MARK: - Helpers

    nonisolated private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let stabError = error as? StabilizeError, stabError == .cancelled { return true }
        return false
    }

    nonisolated private static func errorText(for error: Error) -> String {
        if let localized = error as? LocalizedError, let desc = localized.errorDescription, !desc.isEmpty {
            return desc
        }
        return String(describing: error)
    }

    nonisolated private static func throttledProgress(
        onUpdate: @escaping @MainActor @Sendable (Double) -> Void
    ) -> @Sendable (Double) -> Void {
        final class ThrottleBox: @unchecked Sendable {
            let lock = NSLock()
            var lastReported: Double = -1
        }
        let box = ThrottleBox()
        return { fraction in
            let clamped = min(1.0, max(0.0, fraction))
            var shouldDispatch = false
            box.lock.lock()
            if box.lastReported < 0 || clamped >= 1.0 || abs(clamped - box.lastReported) >= 0.005 {
                box.lastReported = clamped
                shouldDispatch = true
            }
            box.lock.unlock()
            guard shouldDispatch else { return }
            Task { @MainActor in
                onUpdate(clamped)
            }
        }
    }
}
