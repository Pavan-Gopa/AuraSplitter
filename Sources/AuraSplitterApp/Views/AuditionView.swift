import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct AuditionSelection: Identifiable {
    let id = UUID()
    let source: URL?
    let stems: [StemFile]
}

struct AuditionView: View {
    let selection: AuditionSelection
    let settings: SeparationSettings
    @ObservedObject var backend: BackendClient
    @Environment(\.dismiss) private var dismiss
    @StateObject private var mixer = AuditionMixer()
    @State private var start = 0.0
    @State private var excerptLength = 30.0
    @State private var loopEnd = 0.0
    @State private var duration = 0.0
    @State private var first = "hyperace_v2_vocal"
    @State private var second = "aura_vocal_ensemble"
    @State private var message = ""
    @State private var statusBanner = ""
    @State private var task: Task<Void, Never>?
    @State private var folder: URL?
    @State private var isExporting = false

    private var isStemMixMode: Bool { selection.source == nil }

    private var activeWindowSpan: Double {
        if isStemMixMode {
            return max(0.5, min(AuditionAudio.maxLiveWindowSeconds, max(loopEnd, duration) - start))
        }
        return min(excerptLength, max(0.5, duration - start))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            headerBar

            if let source = selection.source {
                abModelPickerSection(source: source)
            }

            rangeSelectorBar

            if selection.source != nil { renderControls }
            if !message.isEmpty {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            if !statusBanner.isEmpty {
                Text(statusBanner)
                    .font(.caption)
                    .foregroundStyle(.green)
            }
            if !mixer.tracks.isEmpty {
                Divider()
                mixerControls
            }
        }
        .padding(22)
        .frame(width: 780)
        .interactiveDismissDisabled(task != nil || isExporting)
        .onAppear(perform: prepare)
        .onDisappear {
            mixer.stop()
            task?.cancel()
            clearFolder()
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: isStemMixMode ? "slider.horizontal.3" : "repeat")
                .font(.title2)
                .foregroundStyle(KSTheme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(isStemMixMode ? "Stem Mixer & Loop" : "A / B Model Audition")
                    .font(.title2.weight(.semibold))
                Text(
                    isStemMixMode
                        ? "Unity-gain stem summing · phase invert (∅) for null checks · export custom balance"
                        : "Render two models on an excerpt and A/B against the original in real time"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            if isStemMixMode && !mixer.tracks.isEmpty {
                Button {
                    exportCurrentMix()
                } label: {
                    Label(isExporting ? "Exporting…" : "Export Mix…", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(ProminentActionButtonStyle(verticalPadding: 6, horizontalPadding: 12))
                .disabled(isExporting)
                .help("Render the current solo/mute/gain/phase mix over the selected range to a WAV file.")
            }
            Button("Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .disabled(task != nil || isExporting)
        }
    }

    private func abModelPickerSection(source: URL) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(source.lastPathComponent)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Picker("Excerpt", selection: $excerptLength) {
                    Text("15 s").tag(15.0)
                    Text("30 s").tag(30.0)
                    Text("60 s").tag(60.0)
                }
                .pickerStyle(.segmented)
                .frame(width: 175)
                .disabled(task != nil)
                .onChange(of: excerptLength) { newLen in
                    start = min(start, max(0, duration - newLen))
                    invalidatePreview()
                }
            }
            HStack(spacing: 8) {
                groupedModelPicker("Model A", selection: $first)
                Button {
                    let oldA = first
                    first = second
                    second = oldA
                } label: {
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Swap Model A and Model B")
                groupedModelPicker("Model B", selection: $second)
            }
            .disabled(task != nil)
            .onChange(of: first) { _ in invalidatePreview() }
            .onChange(of: second) { _ in invalidatePreview() }
        }
    }

    private var rangeSelectorBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(isStemMixMode ? "Loop A" : "Start")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, alignment: .leading)
                Text(FileHelpers.formattedTimestamp(start))
                    .font(.caption.monospacedDigit())
                    .frame(width: 52, alignment: .trailing)
                Slider(
                    value: $start,
                    in: 0...max(0.01, isStemMixMode ? max(0.01, loopEnd - 1.0) : max(0.01, duration - excerptLength))
                )
                .disabled((!isStemMixMode && duration <= excerptLength) || duration <= 1.0 || task != nil)
                .accessibilityLabel("Loop start")
                .onChange(of: start) { _ in invalidatePreview() }
                Text(FileHelpers.formattedTimestamp(
                    isStemMixMode ? loopEnd : min(duration, start + excerptLength)
                ))
                .font(.caption.monospacedDigit())
                .frame(width: 52, alignment: .leading)
            }

            if isStemMixMode && duration > 1.0 {
                HStack(spacing: 10) {
                    Text("Loop B")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .leading)
                    Text(FileHelpers.formattedTimestamp(max(0, loopEnd - start)))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 52, alignment: .trailing)
                    Slider(
                        value: $loopEnd,
                        in: min(duration, start + 1.0)...max(min(duration, start + 1.0) + 0.01, duration)
                    )
                    .disabled(task != nil)
                    .accessibilityLabel("Loop end")
                    .onChange(of: loopEnd) { _ in
                        if mixer.playing { mixer.stop() }
                    }
                    Button("Full") {
                        let wasPlaying = mixer.playing
                        start = 0
                        loopEnd = duration
                        if wasPlaying {
                            mixer.stop()
                            togglePlayback()
                        }
                    }
                    .controlSize(.small)
                    .disabled(start == 0 && abs(loopEnd - duration) < 0.05)
                }
            }
        }
    }

    private func groupedModelPicker(_ title: String, selection: Binding<String>) -> some View {
        let categories = ["Vocals", "Multi-Stem", "Instruments", "Cleanup", "Restore", "Spatial", "Other"]
        let grouped = Dictionary(grouping: backend.presets, by: \.effectiveCategory)
        return Picker(title, selection: selection) {
            ForEach(categories, id: \.self) { category in
                if let items = grouped[category], !items.isEmpty {
                    Section(category) {
                        ForEach(items) { preset in
                            Text(preset.title).tag(preset.id)
                        }
                    }
                }
            }
        }
    }

    private var renderControls: some View {
        HStack {
            if let task {
                ProgressView(value: backend.progress)
                    .tint(KSTheme.accent)
                Text(backend.currentStage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Button("Cancel") { task.cancel() }
            } else {
                Text("Temporary copies · missing models download on first use")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Render A / B", action: render)
                    .buttonStyle(ProminentActionButtonStyle(verticalPadding: 6, horizontalPadding: 14))
                    .disabled(first == second || backend.isBusy || duration <= 0)
            }
        }
    }

    private var mixerControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Transport + Playhead + Master Gain + Peak Meter
            HStack(spacing: 12) {
                Button(action: togglePlayback) {
                    Label(
                        mixer.playing ? "Stop" : "Play Loop",
                        systemImage: mixer.playing ? "stop.fill" : "play.fill"
                    )
                    .frame(width: 96)
                }
                .buttonStyle(ProminentActionButtonStyle(
                    tint: mixer.playing ? .red : KSTheme.accent,
                    verticalPadding: 6,
                    horizontalPadding: 10
                ))
                .keyboardShortcut(.space, modifiers: [])

                Button("All") { mixer.clearSoloAndMute() }
                    .controlSize(.small)
                    .keyboardShortcut("0", modifiers: [])
                    .help("Clear all solo and mute switches to sum every track at unity gain (Key: 0).")

                Button("Reset") { mixer.resetMix() }
                    .controlSize(.small)
                    .help("Reset all track gains to 100%, turn off phase inversions, and restore master to unity.")

                if mixer.windowDurationSeconds > 0 {
                    HStack(spacing: 6) {
                        Text(FileHelpers.formattedTimestamp(mixer.playheadSeconds))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 44, alignment: .trailing)
                        Slider(
                            value: Binding(
                                get: { mixer.playheadSeconds },
                                set: { mixer.seek(relativeSeconds: $0) }
                            ),
                            in: 0...max(0.01, mixer.windowDurationSeconds)
                        )
                        .disabled(!mixer.playing)
                        Text(FileHelpers.formattedTimestamp(mixer.windowDurationSeconds))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 44, alignment: .leading)
                    }
                } else {
                    Spacer()
                }

                // Master gain + real-time peak meter
                HStack(spacing: 6) {
                    Image(systemName: "speaker.wave.2.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Slider(value: $mixer.masterGain, in: 0...1.5)
                        .frame(width: 82)
                        .help("Master output level (100% = unity gain)")
                    peakMeterPill
                }
            }

            Text("Space play/stop · keys 1–9 exclusive solo · 0 all · S combines stems at unity gain · ∅ inverts phase for null tests.")
                .font(.caption)
                .foregroundStyle(.secondary)

            ScrollView {
                VStack(spacing: 6) {
                    ForEach(Array(mixer.tracks.indices), id: \.self) { index in
                        let trackID = mixer.tracks[index].id
                        let anySolo = mixer.tracks.contains(where: \.solo)
                        let isAudible = mixer.tracks[index].level(anySolo: anySolo) > 0
                        let isSolo = mixer.tracks[index].solo
                        HStack(spacing: 8) {
                            Circle()
                                .fill(isAudible ? KSTheme.accent : Color.secondary.opacity(0.3))
                                .frame(width: 7, height: 7)

                            if index < 9 {
                                Text("\(index + 1)")
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(isSolo ? KSTheme.accent : .secondary)
                                    .frame(width: 16, height: 16)
                                    .background(
                                        (isSolo ? KSTheme.accent.opacity(0.18) : Color.secondary.opacity(0.10)),
                                        in: RoundedRectangle(cornerRadius: 4)
                                    )
                            }

                            trackTitleButton(index: index, trackID: trackID, isSolo: isSolo, isAudible: isAudible)

                            Toggle("M", isOn: $mixer.tracks[index].muted)
                                .accessibilityLabel("Mute \(mixer.tracks[index].title)")
                                .tint(.red)
                                .help("Mute track")
                            Toggle("S", isOn: $mixer.tracks[index].solo)
                                .accessibilityLabel("Solo \(mixer.tracks[index].title)")
                                .tint(.orange)
                                .help("Solo track (combine multiple with S)")
                            Toggle("∅", isOn: $mixer.tracks[index].inverted)
                                .accessibilityLabel("Invert phase \(mixer.tracks[index].title)")
                                .tint(.purple)
                                .help("Invert polarity (180°) to null-test bleed against Original")

                            Slider(value: $mixer.tracks[index].gain, in: 0...1.5)
                                .accessibilityLabel("Volume \(mixer.tracks[index].title)")
                                .frame(width: 120)

                            Button {
                                mixer.tracks[index].gain = 1.0
                            } label: {
                                Text("\(Int((mixer.tracks[index].gain * 100).rounded()))%")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(abs(mixer.tracks[index].gain - 1.0) > 0.01 ? .primary : .secondary)
                                    .frame(width: 38, alignment: .trailing)
                            }
                            .buttonStyle(.plain)
                            .help("Click to reset to 100% (unity gain)")
                        }
                        .toggleStyle(.button)
                        .controlSize(.small)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            isSolo ? Color.orange.opacity(0.11) : Color.secondary.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: KSTheme.radiusSM)
                        )
                    }
                }
            }
            .frame(height: min(300, max(90, CGFloat(mixer.tracks.count) * 40)))
        }
    }

    @ViewBuilder
    private func trackTitleButton(index: Int, trackID: UUID, isSolo: Bool, isAudible: Bool) -> some View {
        let base = Button {
            mixer.solo(trackID)
        } label: {
            Text(mixer.tracks[index].title)
                .font(.callout.weight(isSolo ? .semibold : .regular))
                .foregroundStyle(isAudible ? .primary : .secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)

        if index < 9, let ch = "\(index + 1)".first {
            base.keyboardShortcut(KeyEquivalent(ch), modifiers: [])
        } else {
            base
        }
    }

    private var peakMeterPill: some View {
        let peak = mixer.peakLevel
        let db: String = peak > 1e-5 ? String(format: "%+.1f dB", 20 * log10(peak)) : "-∞ dB"
        let tint: Color = peak > 1.0 ? KSTheme.clippingRed : (peak > 0.85 ? .orange : .green)
        return Text(db)
            .font(.caption2.monospacedDigit().weight(.semibold))
            .foregroundStyle(peak > 1.0 ? .white : tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                (peak > 1.0 ? KSTheme.clippingRed : tint.opacity(0.16)),
                in: Capsule()
            )
            .frame(width: 58)
            .help("Real-time peak output level (red indicates > 0 dBFS clipping)")
    }

    private func togglePlayback() {
        if mixer.playing {
            mixer.stop()
            return
        }
        do {
            message = ""
            try mixer.play(
                start: isStemMixMode ? start : 0,
                duration: isStemMixMode ? activeWindowSpan : excerptLength
            )
        } catch { message = error.localizedDescription }
    }

    private func prepare() {
        AudioPreviewPlayer.stopAll()
        do {
            if let source = selection.source {
                duration = try AuditionAudio.duration(source)
                loopEnd = duration
                first = settings.presetID
                if first == second { second = "hyperace_v2_vocal" }
            } else {
                mixer.tracks = selection.stems.map {
                    AuditionTrack(title: $0.displayName, url: URL(fileURLWithPath: $0.path))
                }
                duration = try mixer.tracks.map { try AuditionAudio.duration($0.url) }.min() ?? 0
                loopEnd = duration
                // In Stem Mixer mode, start with all selected stems un-soloed (unity mix)
                // so pressing Play immediately plays the combined balance!
                mixer.clearSoloAndMute()
            }
        } catch { message = error.localizedDescription }
    }

    private func invalidatePreview() {
        mixer.stop()
        statusBanner = ""
        guard selection.source != nil else { return }
        mixer.tracks = []
        clearFolder()
    }

    private func clearFolder() {
        if let folder { try? FileManager.default.removeItem(at: folder) }
        folder = nil
    }

    private func exportCurrentMix() {
        guard !isExporting, !mixer.tracks.isEmpty else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.wav]
        panel.canCreateDirectories = true
        let defaultName = (selection.stems.first.map {
            URL(fileURLWithPath: $0.path).deletingPathExtension().lastPathComponent
        } ?? "AuraMix") + "_Mix.wav"
        panel.nameFieldStringValue = defaultName
        if let firstStem = selection.stems.first {
            panel.directoryURL = URL(fileURLWithPath: firstStem.path).deletingLastPathComponent()
        }
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        isExporting = true
        message = ""
        statusBanner = ""
        let tracksSnapshot = mixer.tracks
        let masterSnapshot = mixer.masterGain
        let exportStart = isStemMixMode ? start : 0
        let exportEnd = isStemMixMode ? loopEnd : duration

        Task.detached(priority: .userInitiated) {
            do {
                try AuditionAudio.exportMix(
                    tracks: tracksSnapshot,
                    masterGain: masterSnapshot,
                    start: exportStart,
                    end: exportEnd,
                    to: destination
                )
                await MainActor.run {
                    isExporting = false
                    statusBanner = "Saved mix to \(destination.lastPathComponent)"
                    FileHelpers.reveal(path: destination.path)
                }
            } catch {
                await MainActor.run {
                    isExporting = false
                    message = error.localizedDescription
                }
            }
        }
    }

    private func render() {
        guard let source = selection.source, task == nil else { return }
        invalidatePreview()
        message = ""
        task = Task { @MainActor in
            defer { task = nil }
            do {
                let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
                folder = temp
                let input = temp.appendingPathComponent("Original.wav")
                try AuditionAudio.excerpt(source, start: start, duration: excerptLength, to: input)
                var tracks = [AuditionTrack(title: "Original", url: input)]
                for (label, model) in [("A", first), ("B", second)] {
                    try Task.checkCancellation()
                    var config = settings
                    config.presetID = model
                    config.modelOverride = nil
                    config.outputFormat = "WAV"
                    let result = try await backend.separate(
                        inputURL: input, outputDirectory: temp.appendingPathComponent(label),
                        settings: config, processPreset: nil, audition: true)
                    let title = backend.presets.first { $0.id == model }?.title ?? model
                    tracks += result.files.map {
                        AuditionTrack(
                            title: "\(label) · \(title) · \($0.stem)",
                            url: URL(fileURLWithPath: $0.path))
                    }
                }
                try Task.checkCancellation()
                mixer.tracks = tracks
                if let firstStem = tracks.dropFirst().first { mixer.solo(firstStem.id) }
            } catch {
                clearFolder()
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }
}
