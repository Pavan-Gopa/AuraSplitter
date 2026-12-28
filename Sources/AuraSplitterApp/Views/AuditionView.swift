import SwiftUI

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
    @State private var duration = 0.0
    @State private var first = "hyperace_v2_vocal"
    @State private var second = "aura_vocal_ensemble"
    @State private var message = ""
    @State private var task: Task<Void, Never>?
    @State private var folder: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("30 s loop", systemImage: "repeat").font(.title2.weight(.semibold))
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                    .disabled(task != nil)
            }
            if let source = selection.source {
                Text(source.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle)
                HStack {
                    modelPicker("A", selection: $first)
                    modelPicker("B", selection: $second)
                }
                .disabled(task != nil)
                .onChange(of: first) { _ in invalidatePreview() }
                .onChange(of: second) { _ in invalidatePreview() }
            }
            HStack {
                Text(FileHelpers.formattedTimestamp(start)).monospacedDigit()
                Slider(value: $start, in: 0...max(0.01, duration - AuditionAudio.seconds))
                    .disabled(duration <= AuditionAudio.seconds || task != nil)
                    .accessibilityLabel("Loop start")
                    .onChange(of: start) { _ in invalidatePreview() }
                Text(FileHelpers.formattedTimestamp(min(duration, start + AuditionAudio.seconds)))
                    .monospacedDigit()
            }
            if selection.source != nil { renderControls }
            if !message.isEmpty { Text(message).foregroundStyle(.red).textSelection(.enabled) }
            if !mixer.tracks.isEmpty {
                Divider()
                mixerControls
            }
        }
        .padding(22)
        .frame(width: 720)
        .interactiveDismissDisabled(task != nil)
        .onAppear(perform: prepare)
        .onDisappear {
            mixer.stop()
            task?.cancel()
            clearFolder()
        }
    }

    private func modelPicker(_ title: String, selection: Binding<String>) -> some View {
        Picker(title, selection: selection) {
            ForEach(backend.presets) { preset in
                Text(preset.title).tag(preset.id)
            }
        }
    }

    private var renderControls: some View {
        HStack {
            if let task {
                ProgressView(value: backend.progress)
                Text(backend.currentStage).lineLimit(1)
                Button("Cancel") { task.cancel() }
            } else {
                Text("Temporary copies · missing models download on first use")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Render A / B", action: render)
                    .disabled(first == second || backend.isBusy || duration <= 0)
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private var mixerControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button(action: togglePlayback) {
                    Label(
                        mixer.playing ? "Stop" : "Play loop",
                        systemImage: mixer.playing ? "stop.fill" : "play.fill")
                }.keyboardShortcut(.space, modifiers: [])
                Text("Click a track to listen solo. Use S to combine tracks.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(spacing: 6) {
                    ForEach($mixer.tracks) { $track in
                        HStack {
                            Button(track.title) { mixer.solo(track.id) }
                                .lineLimit(1).truncationMode(.middle)
                                .buttonStyle(.plain)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Toggle("M", isOn: $track.muted).accessibilityLabel("Mute \(track.title)")
                                .tint(.red)
                            Toggle("S", isOn: $track.solo).accessibilityLabel("Solo \(track.title)")
                                .tint(.orange)
                            Slider(value: $track.gain, in: 0...1)
                                .accessibilityLabel("Volume \(track.title)").frame(width: 135)
                        }
                        .toggleStyle(.button)
                    }
                }
            }
            .frame(height: min(275, CGFloat(mixer.tracks.count) * 35))
        }
    }

    private func togglePlayback() {
        if mixer.playing {
            mixer.stop()
            return
        }
        do {
            message = ""
            try mixer.play(start: selection.source == nil ? start : 0)
        } catch { message = error.localizedDescription }
    }

    private func prepare() {
        AudioPreviewPlayer.stopAll()
        do {
            if let source = selection.source {
                duration = try AuditionAudio.duration(source)
                first = settings.presetID
                if first == second { second = "hyperace_v2_vocal" }
            } else {
                mixer.tracks = selection.stems.map {
                    AuditionTrack(title: $0.displayName, url: URL(fileURLWithPath: $0.path))
                }
                duration = try mixer.tracks.map { try AuditionAudio.duration($0.url) }.min() ?? 0
                if let first = mixer.tracks.first { mixer.solo(first.id) }
            }
        } catch { message = error.localizedDescription }
    }

    private func invalidatePreview() {
        mixer.stop()
        guard selection.source != nil else { return }
        mixer.tracks = []
        clearFolder()
    }

    private func clearFolder() {
        if let folder { try? FileManager.default.removeItem(at: folder) }
        folder = nil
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
                try AuditionAudio.excerpt(source, start: start, to: input)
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
