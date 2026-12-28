import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ManualEnsembleInput: Identifiable {
    let id = UUID()
    let stem: StemFile
    var weight: Double = 5.0
}

struct ManualEnsembleView: View {
    let stems: [StemFile]
    let outputFormat: String
    let flacCompressionLevel: Int
    @ObservedObject var backend: BackendClient
    let onCompleted: (SeparationSummary) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var inputs: [ManualEnsembleInput] = []
    @State private var method = "minimum"
    @State private var outputName = ""
    @State private var errorMessage = ""
    @State private var task: Task<Void, Never>?

    private var usesWeights: Bool {
        method == "average" || method == "average_spec"
    }

    private var needsThreeStems: Bool {
        method == "median" || method == "median_wave"
    }

    private var canRun: Bool {
        task == nil && !backend.isBusy && inputs.count >= (needsThreeStems ? 3 : 2)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.title2)
                    .foregroundStyle(KSTheme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Manual Ensemble")
                        .font(.title2.weight(.semibold))
                    Text("Blend \(inputs.count) stems locally with UVR6 spectral or waveform algorithms")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(task != nil)
            }

            Divider()

            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Algorithm")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Picker("Algorithm", selection: $method) {
                        Text("Minimum Spectrum (Cleanest / Least Bleed)").tag("minimum")
                        Text("Maximum Spectrum (Most Detail)").tag("maximum")
                        Text("Weighted Average (Waveform)").tag("average")
                        Text("Average Spectrum (Complex STFT)").tag("average_spec")
                        Text("Median Spectrum (3+ stems)").tag("median")
                        Text("Median Waveform (3+ stems)").tag("median_wave")
                    }
                    .labelsHidden()
                    .disabled(task != nil)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Output Name")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    TextField("Ensemble name", text: $outputName)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 240)
                        .disabled(task != nil)
                    Text("→ \(previewOutputFilename)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(width: 240, alignment: .leading)
                }
            }

            HStack {
                Text(algorithmHint)
                    .font(.caption)
                    .foregroundStyle(needsThreeStems && inputs.count < 3 ? .orange : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if usesWeights {
                    Button("Equal Weights") {
                        for idx in inputs.indices { inputs[idx].weight = 5.0 }
                    }
                    .controlSize(.small)
                    .disabled(task != nil)
                }
                Button {
                    addExternalFiles()
                } label: {
                    Label("Add File…", systemImage: "plus")
                }
                .controlSize(.small)
                .disabled(task != nil)
                .help("Add another audio stem from disk to include in this ensemble.")
            }

            ScrollView {
                VStack(spacing: 8) {
                    ForEach($inputs) { $item in
                        HStack(spacing: 10) {
                            Image(systemName: StemRoleStyle.systemImage(for: item.stem.stem))
                                .foregroundStyle(StemRoleStyle.color(for: item.stem.stem))
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.stem.displayName)
                                    .font(.callout.weight(.medium))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(item.stem.fileName)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer(minLength: 8)
                            if usesWeights {
                                Slider(value: $item.weight, in: 1...10, step: 1)
                                    .frame(width: 120)
                                    .disabled(task != nil)
                                Text("\(Int(item.weight))")
                                    .font(.callout.monospacedDigit().weight(.semibold))
                                    .frame(width: 22, alignment: .trailing)
                            } else {
                                Text("Equal")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                    .padding(.horizontal, 8)
                            }
                            if inputs.count > 2 {
                                Button {
                                    inputs.removeAll { $0.id == item.id }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .disabled(task != nil)
                                .help("Remove stem from ensemble")
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: KSTheme.radiusSM))
                    }
                }
            }
            .frame(maxHeight: 240)

            if !errorMessage.isEmpty {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            Divider()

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
                    Text("Exports as \(outputFormat) next to the selected stems · never overwrites")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Create Ensemble", action: runEnsemble)
                        .buttonStyle(ProminentActionButtonStyle())
                        .disabled(!canRun)
                }
            }
        }
        .padding(22)
        .frame(width: 640)
        .interactiveDismissDisabled(task != nil)
        .onAppear(perform: prepare)
        .onDisappear { task?.cancel() }
    }

    private var algorithmHint: String {
        if needsThreeStems && inputs.count < 3 {
            return "Select at least 3 stems to use Median algorithms (currently \(inputs.count) selected)."
        }
        switch method {
        case "minimum":
            return "Keeps the quietest complex bin across models — ideal for removing residual bleed on vocals or instruments."
        case "maximum":
            return "Keeps the strongest complex bin — ideal for recovering faint details or full instrumentals."
        case "average":
            return "Linear weighted blend in waveform domain using the 1–10 weights below."
        case "average_spec":
            return "Weighted mean in complex STFT domain — balances phase and magnitude smoothly."
        case "median":
            return "Picks the middle magnitude bin and its true phase across 3+ models — cancels isolated artifacts."
        default:
            return "Per-sample waveform median across 3+ models."
        }
    }

    private var previewOutputFilename: String {
        let base = outputName.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeBase = base.isEmpty ? "Ensemble" : base
        let label: String = {
            switch method {
            case "average": return "Avg"
            case "average_spec": return "Avg Spec"
            case "median": return "Median Spec"
            case "minimum": return "Min Spec"
            case "maximum": return "Max Spec"
            default: return "Median Wave"
            }
        }()
        let ext = outputFormat.lowercased() == "flac" ? "flac" : "wav"
        return "\(safeBase)_(Ensemble)_\(label).\(ext)"
    }

    private func addExternalFiles() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = true
        if let first = inputs.first {
            panel.directoryURL = URL(fileURLWithPath: first.stem.path).deletingLastPathComponent()
        }
        guard panel.runModal() == .OK else { return }
        let existingPaths = Set(inputs.map { $0.stem.path })
        for url in panel.urls where !existingPaths.contains(url.path) {
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            let stem = StemFile(stem: "ensemble", path: url.path, sizeBytes: size, runInfo: nil)
            inputs.append(ManualEnsembleInput(stem: stem, weight: 5.0))
        }
    }

    private func prepare() {
        inputs = stems.map { ManualEnsembleInput(stem: $0, weight: 5.0) }
        method = stems.count >= 3 ? "median" : "minimum"
        if let first = stems.first {
            let base = URL(fileURLWithPath: first.path).deletingPathExtension().lastPathComponent
            if let range = base.range(of: "_(") {
                outputName = String(base[..<range.lowerBound])
            } else {
                outputName = base
            }
        }
    }

    private func runEnsemble() {
        guard canRun, let first = inputs.first else { return }
        errorMessage = ""
        let outDir = URL(fileURLWithPath: first.stem.path).deletingLastPathComponent()
        let paths = inputs.map { $0.stem.path }
        let weights = inputs.map(\.weight)
        let name = outputName.trimmingCharacters(in: .whitespacesAndNewlines)

        task = Task { @MainActor in
            defer { task = nil }
            do {
                let summary = try await backend.manualEnsemble(
                    inputPaths: paths,
                    weights: weights,
                    method: method,
                    outputDirectory: outDir,
                    outputName: name,
                    outputFormat: outputFormat,
                    flacCompressionLevel: flacCompressionLevel
                )
                onCompleted(summary)
                dismiss()
            } catch BackendClientError.cancelled {
                return
            } catch {
                if !Task.isCancelled {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}
