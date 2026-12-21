import AppKit
import AVKit
import StabCore
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @ObservedObject var model: AppModel

    @State private var isFileImporterPresented = false
    @State private var isDropTargeted = false
    @State private var isDetailsExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            fileAndAnalyzeSection
            statusMessagesSection
            playerSection
            cutsSection
            controlsSection
            exportSection
            detailsSection
        }
        .padding(16)
        .fileImporter(
            isPresented: $isFileImporterPresented,
            allowedContentTypes: [.movie],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard !model.isBusy, let url = urls.first else { return }
                model.open(url)
            case .failure(let error):
                guard !model.isBusy else { return }
                model.errorMessage = AppModel.errorText(for: error)
            }
        }
    }

    // MARK: - Sections

    private var fileAndAnalyzeSection: some View {
        HStack(spacing: 12) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    if let url = model.sourceURL {
                        Text(url.lastPathComponent)
                            .font(.headline)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let probe = model.probe {
                            Text(Self.probeSummary(probe, reusedSidecar: model.reusedSidecar))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if let audioNotice = model.audioNotice {
                            Text(audioNotice)
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    } else {
                        Text("Drop a video file here or click Open…")
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                Button("Open…") {
                    isFileImporterPresented = true
                }
                .disabled(model.isBusy)
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(
                        (isDropTargeted && !model.isBusy) ? Color.accentColor : Color.secondary.opacity(0.35),
                        lineWidth: (isDropTargeted && !model.isBusy) ? 2 : 1
                    )
            )
            // VERIFY: confirm .dropDestination(for: URL.self, action:isTargeted:) delivers Finder file URLs in an SPM macOS 15 executable.
            .dropDestination(
                for: URL.self,
                action: { urls, _ in
                    guard !model.isBusy, let first = urls.first else { return false }
                    model.open(first)
                    return true
                },
                isTargeted: { targeted in
                    isDropTargeted = targeted && !model.isBusy
                }
            )
            .onChange(of: model.isBusy) { _, busy in
                if busy {
                    isDropTargeted = false
                }
            }

            analyzeControl
        }
    }

    @ViewBuilder
    private var analyzeControl: some View {
        if case .analyzing(let progress) = model.phase {
            HStack(spacing: 8) {
                ProgressView(value: progress)
                    .frame(width: 110)
                Text(String(format: "%d%%", Int((progress * 100).rounded())))
                    .font(.caption)
                    .monospacedDigit()
                    .frame(width: 36, alignment: .trailing)
                Button("Cancel") {
                    model.cancel()
                }
            }
        } else {
            Button(model.sidecar == nil ? "Analyze" : "Re-analyze") {
                model.analyze()
            }
            .disabled(model.sourceURL == nil || model.isBusy)
        }
    }

    @ViewBuilder
    private var statusMessagesSection: some View {
        if let errorMessage = model.errorMessage {
            HStack(alignment: .top, spacing: 8) {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                Spacer(minLength: 8)
                Button("Dismiss") {
                    model.errorMessage = nil
                }
                .controlSize(.small)
            }
            .padding(8)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.red.opacity(0.1))
            )
        }

        if let exportedURL = model.exportedURL {
            HStack(spacing: 8) {
                Text("Exported: \(exportedURL.path)")
                    .font(.callout)
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Button("Dismiss") {
                    model.exportedURL = nil
                }
                .controlSize(.small)
            }
            .padding(8)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.green.opacity(0.12))
            )
        }
    }

    private var playerSection: some View {
        VStack(spacing: 8) {
            VideoPlayer(player: model.player)
                .frame(minHeight: 260, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 8))

            HStack {
                Picker("Preview", selection: $model.showStabilized) {
                    Text("Before").tag(false)
                    Text("After").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 180)
                .disabled(model.sidecar == nil)

                Spacer()
            }
        }
    }

    private var cutsSection: some View {
        HStack(spacing: 8) {
            Text("Shot cuts:")
                .font(.caption)
                .foregroundStyle(.secondary)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if let sidecar = model.sidecar {
                        let validCuts = sidecar.effectiveCuts.filter { sidecar.frames.indices.contains($0) }
                        if validCuts.isEmpty {
                            Text("None")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(validCuts, id: \.self) { cutFrame in
                                Button(Self.formatCutTime(sidecar.frames[cutFrame].time)) {
                                    model.seek(toFrame: cutFrame)
                                }
                                .controlSize(.small)
                                .disabled(model.isBusy)
                                .contextMenu {
                                    Button("Remove cut") {
                                        model.removeCut(cutFrame)
                                    }
                                    .disabled(model.isBusy)
                                }
                            }
                        }
                    } else {
                        Text("—")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Button("Mark cut here") {
                model.markCutAtCurrentTime()
            }
            .controlSize(.small)
            .disabled(model.sidecar == nil || model.isBusy)
        }
    }

    private var controlsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Text("Smoothing")
                    .frame(width: 78, alignment: .leading)

                Slider(
                    value: $model.settings.smoothingSeconds,
                    in: StabilizationSettings.smoothingRange
                )
                .disabled(model.isBusy || model.settings.mode == .lock)

                Text(String(format: "%.1f s", model.settings.smoothingSeconds))
                    .monospacedDigit()
                    .frame(width: 48, alignment: .trailing)

                Picker("Mode", selection: $model.settings.mode) {
                    Text("Smooth").tag(SmoothingMode.smooth)
                    Text("Lock").tag(SmoothingMode.lock)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 150)
                .disabled(model.isBusy)
            }

            HStack(spacing: 12) {
                Text("Crop")
                    .frame(width: 78, alignment: .leading)

                Slider(
                    value: $model.settings.cropPercent,
                    in: StabilizationSettings.cropRange
                )
                .disabled(model.isBusy)

                Text(String(format: "%.1f %%", model.settings.cropPercent))
                    .monospacedDigit()
                    .frame(width: 54, alignment: .trailing)

                if let plan = model.plan {
                    Text(Self.cropHint(for: plan))
                        .font(.caption)
                        .foregroundStyle(plan.clampedFrames.isEmpty ? Color.secondary : Color.orange)
                        .monospacedDigit()
                }
            }
        }
    }

    private var exportSection: some View {
        HStack(spacing: 12) {
            if case .exporting(let progress) = model.phase {
                ProgressView(value: progress)
                    .frame(maxWidth: 220)
                Text(String(format: "Exporting %d%%", Int((progress * 100).rounded())))
                    .font(.caption)
                    .monospacedDigit()
                Button("Cancel") {
                    model.cancel()
                }
            } else {
                Button("Export…") {
                    presentExportSavePanel()
                }
                .disabled(model.phase != .ready)
            }
            Spacer()
        }
    }

    private var detailsSection: some View {
        DisclosureGroup("Details", isExpanded: $isDetailsExpanded) {
            ScrollView {
                Text(model.reportText.isEmpty ? "No analysis report yet." : model.reportText)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
            }
            .frame(minHeight: 80, maxHeight: 150)
        }
    }

    // MARK: - Export Save Panel

    private func presentExportSavePanel() {
        guard let sourceURL = model.sourceURL,
              let initialDefault = model.defaultExportDestination() else {
            return
        }

        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.directoryURL = initialDefault.deletingLastPathComponent()
        panel.nameFieldStringValue = initialDefault.lastPathComponent
        panel.allowedContentTypes = Self.allowedExportTypes(for: model.codec)

        final class NameTracker {
            var lastDefaultName: String
            init(_ name: String) { self.lastDefaultName = name }
        }
        let tracker = NameTracker(initialDefault.lastPathComponent)

        let accessory = ExportAccessoryView(model: model) { [weak panel] newCodec in
            guard let panel else { return }
            panel.allowedContentTypes = Self.allowedExportTypes(for: newCodec)
            let updatedDefault = Exporter.defaultDestination(for: sourceURL, codec: newCodec).lastPathComponent
            let currentName = panel.nameFieldStringValue
            if currentName.isEmpty || currentName == tracker.lastDefaultName {
                panel.nameFieldStringValue = updatedDefault
            } else if newCodec == .prores422 {
                let stem = (currentName as NSString).deletingPathExtension
                panel.nameFieldStringValue = "\(stem).mov"
            }
            tracker.lastDefaultName = updatedDefault
        }

        let hostingView = NSHostingView(rootView: accessory)
        // VERIFY: confirm NSHostingView.fittingSize sizes NSSavePanel.accessoryView and SwiftUI Pickers remain interactive during NSSavePanel.runModal() on macOS 15.
        hostingView.frame = NSRect(origin: .zero, size: hostingView.fittingSize)
        panel.accessoryView = hostingView

        if panel.runModal() == .OK, let destination = panel.url {
            model.export(to: destination)
        }
    }

    // MARK: - Formatting Helpers

    private static func allowedExportTypes(for codec: ExportCodec) -> [UTType] {
        if codec == .prores422 {
            return [.quickTimeMovie]
        }
        var types: [UTType] = [.quickTimeMovie, .mpeg4Movie]
        if let m4v = UTType(filenameExtension: "m4v") {
            types.append(m4v)
        }
        return types
    }

    private static func probeSummary(_ probe: ProbeResult, reusedSidecar: Bool) -> String {
        let w = Int(probe.displaySize.width.rounded())
        let h = Int(probe.displaySize.height.rounded())
        let hdrTag = probe.isHDR ? ", HDR" : ""
        let sidecarTag = reusedSidecar ? " — sidecar loaded" : ""
        return String(
            format: "%dx%d, %.2f fps, %@ %d-bit%@%@",
            w, h, probe.nominalFrameRate, probe.videoCodec, probe.bitsPerComponent, hdrTag, sidecarTag
        )
    }

    private static func formatCutTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0.00 s" }
        if seconds >= 60 {
            let mins = Int(seconds) / 60
            let rem = seconds - Double(mins * 60)
            return String(format: "%d:%05.2f", mins, rem)
        }
        return String(format: "%.2f s", seconds)
    }

    private static func cropHint(for plan: CorrectionPlan) -> String {
        let base = String(format: "needs %.1f %%", plan.requiredCropPercent)
        let clampedCount = plan.clampedFrames.count
        guard clampedCount > 0 else { return base }
        let noun = clampedCount == 1 ? "frame" : "frames"
        return "\(base) (\(clampedCount) clamped \(noun))"
    }
}

private struct ExportAccessoryView: View {
    @ObservedObject var model: AppModel
    var onCodecChange: (ExportCodec) -> Void

    private var codecBinding: Binding<ExportCodec> {
        Binding(
            get: { model.codec },
            set: { newValue in
                model.codec = newValue
                onCodecChange(newValue)
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 16) {
                Picker("Codec", selection: codecBinding) {
                    Text("H.264").tag(ExportCodec.h264)
                    Text("HEVC").tag(ExportCodec.hevc)
                    Text("ProRes 422").tag(ExportCodec.prores422)
                }
                .frame(width: 190)

                Picker("Resampling", selection: $model.settings.resampling) {
                    Text("Bilinear").tag(Resampling.bilinear)
                    Text("Bicubic").tag(Resampling.bicubic)
                    Text("Lanczos").tag(Resampling.lanczos)
                }
                .frame(width: 210)
            }

            if let probe = model.probe,
               (probe.isHDR || probe.bitsPerComponent > 8) && model.codec == .h264 {
                Text("10-bit / HDR source requires HEVC or ProRes 422.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding(10)
    }
}
