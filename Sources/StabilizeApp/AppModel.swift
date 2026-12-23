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

    private struct CompositionSignature: Equatable {
        let sourceGeneration: UInt64
        let sidecar: Sidecar
        let settings: StabilizationSettings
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
                replan(debounce: true)
            }
        }
    }
    @Published private(set) var codec: ExportCodec
    @Published private(set) var plan: CorrectionPlan?
    @Published private(set) var reportText: String = ""
    @Published private(set) var phase: Phase = .idle
    @Published var errorMessage: String?
    @Published var exportedURL: URL?
    @Published private(set) var reusedSidecar: Bool = false
    @Published var showStabilized: Bool = false {
        didSet {
            guard showStabilized != oldValue else { return }
            if showStabilized && stabilizedComposition == nil && replanTask == nil && sidecar != nil && probe != nil {
                replan(debounce: false)
            } else {
                applyCompositionToPlayer()
            }
        }
    }

    let player = AVPlayer()

    private var playerItem: AVPlayerItem?
    private var stabilizedComposition: AVVideoComposition?
    private var appliedCompositionSignature: CompositionSignature?
    private var fingerprint: Fingerprint?
    private var securityScopedURL: URL?

    private var sourceGeneration: UInt64 = 0
    private var activeTask: Task<Void, Never>?
    private var operationGeneration: UInt64 = 0
    private var replanTask: Task<Void, Never>?
    private var replanGeneration: UInt64 = 0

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
        sourceGeneration &+= 1
        operationGeneration &+= 1
        activeTask?.cancel()
        activeTask = nil

        replanGeneration &+= 1
        replanTask?.cancel()
        replanTask = nil

        player.pause()
        player.replaceCurrentItem(with: nil)
        playerItem = nil
        stabilizedComposition = nil
        appliedCompositionSignature = nil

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

        let srcGen = sourceGeneration
        let opGen = operationGeneration
        activeTask = Task { [weak self] in
            do {
                let probeResult = try await Probe.probe(url)
                try Task.checkCancellation()
                guard let self, self.sourceGeneration == srcGen, self.operationGeneration == opGen else {
                    return
                }

                let fp = try await Fingerprinter.fingerprint(url)
                try Task.checkCancellation()
                guard self.sourceGeneration == srcGen, self.operationGeneration == opGen else {
                    return
                }

                let loadTask = Task.detached(priority: .userInitiated) {
                    SidecarStore.load(for: url, expecting: fp)
                }
                let existing = await withTaskCancellationHandler {
                    await loadTask.value
                } onCancel: {
                    loadTask.cancel()
                }
                try Task.checkCancellation()
                guard self.sourceGeneration == srcGen, self.operationGeneration == opGen else {
                    return
                }

                let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
                let item = AVPlayerItem(asset: asset)
                self.playerItem = item
                self.player.replaceCurrentItem(with: item)
                self.sourceURL = url
                self.probe = probeResult
                self.fingerprint = fp
                self.codec = self.settingsStore.loadCodec().supported(for: probeResult)

                if let existing {
                    self.sidecar = existing
                    self.reusedSidecar = true
                    self.phase = .ready
                    self.replan(debounce: false)
                    self.showStabilized = true
                } else {
                    self.showStabilized = false
                    self.phase = .idle
                }
            } catch {
                guard let self, self.sourceGeneration == srcGen, self.operationGeneration == opGen else {
                    return
                }
                if Self.isCancellation(error) { return }
                self.resetRejectedSelection()
                self.errorMessage = Self.errorText(for: error)
            }
        }
    }

    func analyze() {
        guard !isBusy, let url = sourceURL, let probe = probe else { return }

        replanGeneration &+= 1
        replanTask?.cancel()
        replanTask = nil

        errorMessage = nil
        exportedURL = nil
        reusedSidecar = false
        phase = .analyzing(0)

        operationGeneration &+= 1
        let srcGen = sourceGeneration
        let opGen = operationGeneration
        let cachedFingerprint = fingerprint

        let progressHandler = Self.throttledProgress { [weak self] fraction in
            guard let self,
                  self.sourceGeneration == srcGen,
                  self.operationGeneration == opGen,
                  self.sourceURL == url else {
                return
            }
            if case .analyzing(let current) = self.phase, fraction >= current {
                if fraction > current {
                    self.phase = .analyzing(fraction)
                }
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
                guard let self,
                      self.sourceGeneration == srcGen,
                      self.operationGeneration == opGen,
                      self.sourceURL == url else {
                    return
                }

                let analysis = try await Analyzer.analyze(
                    url,
                    probe: probe,
                    longEdge: 960,
                    progress: progressHandler
                )
                try Task.checkCancellation()
                guard self.sourceGeneration == srcGen,
                      self.operationGeneration == opGen,
                      self.sourceURL == url else {
                    return
                }

                let newFrameCount = analysis.frames.count
                // No sidecar loaded: one of an older format version may still hold manual cut edits.
                let manual = self.sidecar.map { ($0.cutsAdded, $0.cutsRemoved) }
                    ?? SidecarStore.manualCuts(for: url, expecting: fp)
                let preservedAdded = manual.0.filter { $0 >= 1 && $0 < newFrameCount }
                let preservedRemoved = manual.1.filter { $0 >= 1 && $0 < newFrameCount }
                let builtSidecar = Sidecar(
                    fingerprint: fp,
                    analysis: analysis,
                    nominalFrameRate: probe.nominalFrameRate,
                    cutsAdded: preservedAdded,
                    cutsRemoved: preservedRemoved
                )

                // Saved synchronously on the main actor (small JSON), like the cut edits, so sidecar
                // writes are serialized and a stale save can never land after a newer edit.
                _ = try SidecarStore.save(builtSidecar, for: url)

                self.fingerprint = fp
                self.sidecar = builtSidecar
                self.stabilizedComposition = nil
                self.appliedCompositionSignature = nil
                self.phase = .ready
                self.replan(debounce: false)
                self.showStabilized = true
            } catch {
                guard let self,
                      self.sourceGeneration == srcGen,
                      self.operationGeneration == opGen,
                      self.sourceURL == url else {
                    return
                }
                self.restorePreviewAfterAnalysisEnd(error: error)
            }
        }
    }

    func cancel() {
        operationGeneration &+= 1
        activeTask?.cancel()
        activeTask = nil

        switch phase {
        case .analyzing:
            restorePreviewAfterAnalysisEnd(error: nil)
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
        replan(debounce: false)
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
        replan(debounce: false)
    }

    func seek(toFrame frame: Int) {
        guard let sidecar, sidecar.frames.indices.contains(frame) else { return }
        let target = CMTime(seconds: sidecar.frames[frame].time, preferredTimescale: 1_000_000)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    // MARK: - Export

    /// Saves only what the user picks, so the HEVC fallback for a 10-bit file does not replace their preference.
    func selectCodec(_ newCodec: ExportCodec) {
        codec = newCodec
        settingsStore.saveCodec(newCodec)
    }

    func defaultExportDestination(for targetCodec: ExportCodec? = nil) -> URL? {
        guard let sourceURL else { return nil }
        return Exporter.defaultDestination(for: sourceURL, codec: targetCodec ?? codec)
    }

    func export(to destination: URL) {
        guard !isBusy,
              let url = sourceURL,
              let probe = probe,
              let sidecar = sidecar else {
            return
        }

        // Pause preview to avoid decoder/GPU contention during export (RFP §9).
        player.pause()
        errorMessage = nil
        exportedURL = nil
        phase = .exporting(0)

        operationGeneration &+= 1
        let srcGen = sourceGeneration
        let opGen = operationGeneration
        let selectedCodec = codec
        let settingsSnapshot = settings
        let framesSnapshot = sidecar.frames
        let cutsSnapshot = sidecar.effectiveCuts
        let frameRateSnapshot = sidecar.nominalFrameRate
        let aspectRatio = Double(probe.displaySize.width / max(1.0, probe.displaySize.height))
        let times = framesSnapshot.map(\.time)

        let progressHandler = Self.throttledProgress { [weak self] fraction in
            guard let self,
                  self.sourceGeneration == srcGen,
                  self.operationGeneration == opGen,
                  self.sourceURL == url else {
                return
            }
            if case .exporting(let current) = self.phase, fraction >= current {
                if fraction > current {
                    self.phase = .exporting(fraction)
                }
            }
        }

        activeTask = Task { [weak self] in
            do {
                let planTask = Task.detached(priority: .userInitiated) {
                    TrajectoryPlanner.plan(
                        frames: framesSnapshot,
                        cuts: cutsSnapshot,
                        frameRate: frameRateSnapshot,
                        aspectRatio: aspectRatio,
                        settings: settingsSnapshot
                    )
                }
                let exportPlan = await withTaskCancellationHandler {
                    await planTask.value
                } onCancel: {
                    planTask.cancel()
                }
                try Task.checkCancellation()
                guard let self,
                      self.sourceGeneration == srcGen,
                      self.operationGeneration == opGen,
                      self.sourceURL == url else {
                    return
                }

                let exportAsset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
                let composition = try await StabilizationComposition.make(
                    asset: exportAsset,
                    probe: probe,
                    times: times,
                    plan: exportPlan,
                    resampling: settingsSnapshot.resampling
                )
                try Task.checkCancellation()
                guard self.sourceGeneration == srcGen,
                      self.operationGeneration == opGen,
                      self.sourceURL == url else {
                    return
                }

                try await Exporter.export(
                    source: url,
                    probe: probe,
                    composition: composition,
                    codec: selectedCodec,
                    to: destination,
                    progress: progressHandler
                )
                try Task.checkCancellation()

                guard self.sourceGeneration == srcGen,
                      self.operationGeneration == opGen,
                      self.sourceURL == url else {
                    return
                }
                self.phase = .ready
                self.exportedURL = destination
            } catch {
                guard let self,
                      self.sourceGeneration == srcGen,
                      self.operationGeneration == opGen,
                      self.sourceURL == url else {
                    return
                }
                self.phase = self.sidecar != nil ? .ready : .idle
                if !Self.isCancellation(error) {
                    self.errorMessage = Self.errorText(for: error)
                }
            }
        }
    }

    // MARK: - Planning & Preview Composition

    private func replan(debounce: Bool) {
        replanGeneration &+= 1
        replanTask?.cancel()
        replanTask = nil

        guard let sidecar, let probe, let currentURL = sourceURL else { return }

        let reqGen = replanGeneration
        let srcGen = sourceGeneration
        let sidecarSnapshot = sidecar
        let probeSnapshot = probe
        let settingsSnapshot = settings
        let framesSnapshot = sidecar.frames
        let cutsSnapshot = sidecar.effectiveCuts
        let frameRateSnapshot = sidecar.nominalFrameRate
        let aspectRatio = Double(probe.displaySize.width / max(1.0, probe.displaySize.height))
        let fallbackAsset = playerItem?.asset

        replanTask = Task { [weak self] in
            do {
                if debounce {
                    try await Task.sleep(nanoseconds: 200_000_000)
                }
                try Task.checkCancellation()

                let computeTask = Task.detached(priority: .userInitiated) { () -> (CorrectionPlan, String) in
                    let computedPlan = TrajectoryPlanner.plan(
                        frames: framesSnapshot,
                        cuts: cutsSnapshot,
                        frameRate: frameRateSnapshot,
                        aspectRatio: aspectRatio,
                        settings: settingsSnapshot
                    )
                    let computedReport = AnalysisReport.text(
                        sidecar: sidecarSnapshot,
                        plan: computedPlan,
                        settings: settingsSnapshot
                    )
                    return (computedPlan, computedReport)
                }
                let (newPlan, newReport) = await withTaskCancellationHandler {
                    await computeTask.value
                } onCancel: {
                    computeTask.cancel()
                }
                try Task.checkCancellation()

                guard let self,
                      self.replanGeneration == reqGen,
                      self.sourceGeneration == srcGen,
                      self.sourceURL == currentURL else {
                    return
                }

                self.plan = newPlan
                self.reportText = newReport

                guard let asset = self.playerItem?.asset ?? fallbackAsset else {
                    self.replanTask = nil
                    return
                }

                let times = framesSnapshot.map(\.time)
                let builtComposition = try await StabilizationComposition.make(
                    asset: asset,
                    probe: probeSnapshot,
                    times: times,
                    plan: newPlan,
                    resampling: settingsSnapshot.resampling
                )
                try Task.checkCancellation()

                guard self.replanGeneration == reqGen,
                      self.sourceGeneration == srcGen,
                      self.sourceURL == currentURL else {
                    return
                }

                self.replanTask = nil
                self.stabilizedComposition = builtComposition
                self.appliedCompositionSignature = CompositionSignature(
                    sourceGeneration: srcGen,
                    sidecar: sidecarSnapshot,
                    settings: settingsSnapshot
                )
                self.applyCompositionToPlayer()
            } catch {
                guard let self,
                      self.replanGeneration == reqGen,
                      self.sourceGeneration == srcGen,
                      self.sourceURL == currentURL else {
                    return
                }
                self.replanTask = nil
                if Self.isCancellation(error) { return }
                self.clearCompositionAndFallbackToBefore(error: error)
            }
        }
    }

    private func restorePreviewAfterAnalysisEnd(error: Error?) {
        if let error, !Self.isCancellation(error) {
            errorMessage = Self.errorText(for: error)
        }
        if let sidecar, probe != nil {
            phase = .ready
            let expectedSignature = CompositionSignature(
                sourceGeneration: sourceGeneration,
                sidecar: sidecar,
                settings: settings
            )
            if appliedCompositionSignature != expectedSignature {
                stabilizedComposition = nil
                playerItem?.videoComposition = nil
            }
            replan(debounce: false)
        } else {
            phase = .idle
            clearCompositionAndFallbackToBefore(error: nil)
        }
    }

    private func clearCompositionAndFallbackToBefore(error: Error?) {
        stabilizedComposition = nil
        appliedCompositionSignature = nil
        if showStabilized {
            showStabilized = false
        } else {
            applyCompositionToPlayer()
        }
        playerItem?.videoComposition = nil
        if let error {
            errorMessage = Self.errorText(for: error)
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
        sourceGeneration &+= 1
        replanGeneration &+= 1
        replanTask?.cancel()
        replanTask = nil

        player.pause()
        player.replaceCurrentItem(with: nil)
        playerItem = nil
        stabilizedComposition = nil
        appliedCompositionSignature = nil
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

    nonisolated static func errorText(for error: Error) -> String {
        if let stabError = error as? StabilizeError {
            return stabError.errorDescription ?? error.localizedDescription
        }
        return error.localizedDescription
    }

    nonisolated private static func throttledProgress(
        onUpdate: @escaping @MainActor @Sendable (Double) -> Void
    ) -> @Sendable (Double) -> Void {
        final class ProgressState: @unchecked Sendable {
            let lock = NSLock()
            var lastDispatched: Double = -1
            var lastShownOnMain: Double = -1
        }
        let state = ProgressState()
        return { fraction in
            let clamped = min(1.0, max(0.0, fraction))
            var shouldDispatch = false
            state.lock.lock()
            if clamped >= state.lastDispatched &&
               (state.lastDispatched < 0 || clamped >= 1.0 || (clamped - state.lastDispatched) >= 0.005) {
                state.lastDispatched = clamped
                shouldDispatch = true
            }
            state.lock.unlock()
            guard shouldDispatch else { return }
            Task { @MainActor in
                guard clamped > state.lastShownOnMain else { return }
                state.lastShownOnMain = clamped
                onUpdate(clamped)
            }
        }
    }
}
