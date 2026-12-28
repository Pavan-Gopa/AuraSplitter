import SwiftUI
import UniformTypeIdentifiers

struct SourceResultOverviewView: View {
    @ObservedObject var backend: BackendClient
    @Binding var sources: [BatchSourceItem]
    let presets: [SeparationPreset]
    let usesPerSourcePresets: Bool
    let resultGroups: [BatchResultGroup]
    let previewSelection: AudioPreviewSelection
    let previewSourceAction: (BatchSourceItem) -> Void
    let previewStemAction: (StemFile) -> Void
    let deleteStemAction: (StemFile) -> Void
    let restoreStemAction: (StemFile, String) -> Void
    @Binding var selectedStemPaths: Set<String>
    let closeSourceAction: (BatchSourceItem) -> Void
    let compareAction: () -> Void
    let auditionAction: (URL?) -> Void
    let ensembleAction: () -> Void
    @Binding var isDropTargeted: Bool
    var droppedURLsAction: (([URL]) -> Void)? = nil

    var body: some View {
        HStack(spacing: 0) {
            sourceColumn
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            resultColumn
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .background(Color(nsColor: .textBackgroundColor).opacity(0.35))
    }

    private var sourceColumn: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                columnHeader(title: "Source", systemImage: "waveform", detail: "\(selectedSourceCount)/\(sources.count) selected")
                if sources.count > 1 {
                    let allSelected = selectedSourceCount == sources.count
                    Button(allSelected ? "None" : "All") {
                        let next = !allSelected
                        for idx in sources.indices {
                            sources[idx].isSelectedForProcessing = next
                        }
                    }
                    .controlSize(.small)
                    .disabled(backend.isBusy)
                    .help(allSelected ? "Deselect all sources" : "Select all sources for batch processing")
                }
                Button("A / B") {
                    auditionAction((sources.first { previewSelection == .source($0.id) }
                        ?? sources.first { $0.isSelectedForProcessing } ?? sources.first)?.url)
                }
                .controlSize(.small)
                .disabled(sources.isEmpty || backend.isBusy)
                .help("Compare two models side-by-side on a short excerpt from the active source.")
            }

            if sources.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "waveform.badge.plus")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(isDropTargeted ? KSTheme.accent : .secondary)
                    Text("Drop audio files or a folder here")
                        .font(.callout.weight(.semibold))
                    Text("WAV · FLAC · MP3 · AIFF · M4A · OGG — or use Files / Folder on the left")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            isDropTargeted ? KSTheme.accent : Color.secondary.opacity(0.18),
                            style: StrokeStyle(lineWidth: 1.2, dash: [6])
                        )
                )
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 0) {
                        ForEach($sources) { $source in
                            BatchSourceRow(
                                source: $source,
                                presets: presets,
                                usesPerSourcePresets: usesPerSourcePresets,
                                isActive: previewSelection == .source(source.id),
                                isDisabled: backend.isProcessing,
                                previewAction: { previewSourceAction(source) },
                                closeAction: { closeSourceAction(source) }
                            )
                            .contextMenu {
                                Button("A / B Model Audition…") { auditionAction(source.url) }
                                    .disabled(backend.isBusy)
                                Button("Reveal in Finder") { FileHelpers.reveal(path: source.url.path) }
                            }
                            Divider()
                        }
                    }
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isDropTargeted ? Color.orange.opacity(0.08) : Color.clear)
        )
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.orange.opacity(0.7), style: StrokeStyle(lineWidth: 2, dash: [6]))
            }
        }
        .contentShape(Rectangle())
        .dropDestination(for: URL.self, action: { urls, _ in
            guard !backend.isBusy, !urls.isEmpty else { return false }
            droppedURLsAction?(urls)
            return true
        }, isTargeted: { targeted in
            isDropTargeted = targeted
        })
        .onDrop(of: [.fileURL, .audio], isTargeted: $isDropTargeted) { providers in
            handleLegacyDrop(providers)
        }
    }

    private func handleLegacyDrop(_ providers: [NSItemProvider]) -> Bool {
        guard !backend.isBusy, droppedURLsAction != nil else { return false }
        let fileProviders = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }
        guard !fileProviders.isEmpty else { return false }
        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []
        for provider in fileProviders {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                if let url = item as? URL {
                    lock.lock(); urls.append(url); lock.unlock()
                } else if let data = item as? Data,
                          let url = URL(dataRepresentation: data, relativeTo: nil) {
                    lock.lock(); urls.append(url); lock.unlock()
                }
            }
        }
        group.notify(queue: .main) {
            guard !urls.isEmpty else { return }
            droppedURLsAction?(urls)
        }
        return true
    }

    private var resultColumn: some View {
        let count = selectedStemPaths.count
        let suffix = count >= 2 ? " (\(count))" : ""
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                columnHeader(title: "Result", systemImage: "square.stack.3d.up", detail: resultDetail)
                Button("Compare\(suffix)") { compareAction() }
                    .controlSize(.small)
                    .disabled(count < 2 || backend.isBusy)
                    .help(count < 2 ? "Check 2 or more stems to compare waveforms and spectrograms side-by-side." : "Compare \(count) selected stems visually and by ear.")
                Button("Ensemble\(suffix)") { ensembleAction() }
                    .controlSize(.small)
                    .disabled(count < 2 || backend.isBusy)
                    .help(count < 2 ? "Check 2 or more stems to blend with UVR6 spectral or waveform ensemble algorithms." : "Blend \(count) selected stems using UVR6 ensemble algorithms.")
                Button("Mix\(suffix)") { auditionAction(nil) }
                    .controlSize(.small)
                    .disabled(count < 2 || backend.isBusy)
                    .help(count < 2 ? "Check 2 or more stems to open the unity-gain Stem Mixer." : "Open \(count) selected stems in unity-gain Stem Mixer with A–B loop, phase invert, and Export.")
            }

            if resultGroups.isEmpty {
                emptyColumnText(backend.isProcessing ? backend.currentStage : "Separated stems will appear here.")
                Spacer(minLength: 0)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 0) {
                        ForEach(resultGroups) { group in
                            ResultGroupView(
                                group: group,
                                previewSelection: previewSelection,
                                previewStemAction: previewStemAction,
                                deleteStemAction: deleteStemAction,
                                restoreStemAction: restoreStemAction,
                                selectedStemPaths: $selectedStemPaths,
                                compareAction: compareAction,
                                mixAction: { auditionAction(nil) },
                                ensembleAction: ensembleAction
                            )
                            Divider()
                        }
                    }
                }
            }
        }
        .padding(18)
    }

    private var selectedSourceCount: Int {
        sources.filter(\.isSelectedForProcessing).count
    }

    private var resultDetail: String {
        let fileCount = resultGroups.reduce(0) { $0 + $1.files.count }
        if resultGroups.isEmpty {
            return backend.models.isEmpty ? "Loading model catalog" : "\(backend.models.count) models"
        }
        return "\(resultGroups.count) sources · \(fileCount) stems"
    }

    private func columnHeader(title: String, systemImage: String, detail: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
            Spacer()
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    private func emptyColumnText(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct BatchSourceRow: View {
    @Binding var source: BatchSourceItem
    let presets: [SeparationPreset]
    let usesPerSourcePresets: Bool
    let isActive: Bool
    let isDisabled: Bool
    let previewAction: () -> Void
    let closeAction: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: $source.isSelectedForProcessing)
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(isDisabled)

            Button(action: previewAction) {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 8) {
                        Text(source.fileName)
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        if source.isAnalyzing {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }

                    if let analysis = source.analysis {
                        SourceMetricRow(analysis: analysis)
                    } else if let analysisError = source.analysisError {
                        Label(analysisError, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .lineLimit(2)
                    } else {
                        Text(source.url.deletingLastPathComponent().path)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if usesPerSourcePresets {
                let categories = ["Vocals", "Multi-Stem", "Instruments", "Cleanup", "Restore", "Spatial", "Other"]
                let grouped = Dictionary(grouping: presets, by: \.effectiveCategory)
                Picker("Preset", selection: $source.presetID) {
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
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 170)
                .disabled(presets.isEmpty || isDisabled)
            } else {
                Label("Global", systemImage: "slider.horizontal.3")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: KSTheme.radiusSM))
            }

            Button(action: closeAction) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 14))
            }
            .buttonStyle(.plain)
            .help("Close source")
            .disabled(isDisabled)
            .padding(.top, usesPerSourcePresets ? 4 : 2)
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 8)
        .background(isActive ? Color.orange.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: KSTheme.radiusSM))
    }
}

private struct SourceMetricRow: View {
    let analysis: AudioAnalysis

    var body: some View {
        HStack(spacing: 6) {
            metric(analysis.channelLabel, systemImage: analysis.channels == 1 ? "circle.lefthalf.filled" : "circle.grid.cross")
            metric(FileHelpers.formattedDuration(analysis.durationSeconds), systemImage: "timer")
            metric("\(analysis.sampleRate) Hz", systemImage: "dot.radiowaves.left.and.right")
            if let bitDepthLabel = analysis.bitDepthLabel {
                metric(bitDepthLabel, systemImage: "waveform")
            }
            if let modelLabel = analysis.separationModelLabel {
                metric(modelLabel, systemImage: "cpu", monospaced: false)
            }
            metric(analysis.peakLabel, systemImage: "meter.waveform", warning: analysis.clipped || analysis.peakDb >= -0.25)
        }
    }

    private func metric(_ text: String, systemImage: String, warning: Bool = false, monospaced: Bool = true) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
            Text(text)
                .font(monospaced ? .caption2.monospacedDigit() : .caption2)
                .lineLimit(1)
        }
        .font(.caption2)
        .foregroundStyle(warning ? .red : .secondary)
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background((warning ? Color.red : Color.secondary).opacity(0.10), in: RoundedRectangle(cornerRadius: 5))
    }
}

private struct ResultGroupView: View {
    let group: BatchResultGroup
    let previewSelection: AudioPreviewSelection
    let previewStemAction: (StemFile) -> Void
    let deleteStemAction: (StemFile) -> Void
    let restoreStemAction: (StemFile, String) -> Void
    @Binding var selectedStemPaths: Set<String>
    let compareAction: () -> Void
    let mixAction: () -> Void
    let ensembleAction: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(group.sourceName)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let summary = group.summary {
                        Text("\(summary.model) · \(FileHelpers.formattedDurationWithRawSeconds(summary.elapsedSeconds))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                if !group.files.isEmpty {
                    let groupPaths = Set(group.files.map(\.path))
                    let allChecked = groupPaths.isSubset(of: selectedStemPaths)
                    Button(allChecked ? "None" : "All") {
                        if allChecked {
                            selectedStemPaths.subtract(groupPaths)
                        } else {
                            selectedStemPaths.formUnion(groupPaths)
                        }
                    }
                    .controlSize(.mini)
                    .help(allChecked ? "Uncheck all stems in this group" : "Check all \(group.files.count) stems for Mix, Compare, or Ensemble")

                    if let firstPath = group.files.first?.path {
                        Button {
                            let folder = URL(fileURLWithPath: firstPath).deletingLastPathComponent().path
                            FileHelpers.reveal(path: folder)
                        } label: {
                            Image(systemName: "folder")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .help("Reveal stems folder in Finder")
                    }
                }
                Text("\(group.files.count) stems")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            LazyVStack(spacing: 0) {
                ForEach(group.files) { stem in
                    ResultStemRow(
                        stem: stem,
                        sourceName: group.sourceName,
                        isActive: previewSelection == .result(stem.path),
                        selectedStemPaths: $selectedStemPaths,
                        compareAction: compareAction,
                        mixAction: mixAction,
                        ensembleAction: ensembleAction,
                        previewAction: { previewStemAction(stem) },
                        deleteAction: { deleteStemAction(stem) },
                        restoreAction: { restoreStemAction(stem, $0) }
                    )
                }
            }
        }
        .padding(.vertical, 12)
    }
}

private struct ResultStemRow: View {
    let stem: StemFile
    let sourceName: String
    let isActive: Bool
    @Binding var selectedStemPaths: Set<String>
    let compareAction: () -> Void
    let mixAction: () -> Void
    let ensembleAction: () -> Void
    let previewAction: () -> Void
    let deleteAction: () -> Void
    let restoreAction: (String) -> Void
    @State private var showingInfo = false
    @State private var infoStem: StemFile

    init(
        stem: StemFile,
        sourceName: String,
        isActive: Bool,
        selectedStemPaths: Binding<Set<String>>,
        compareAction: @escaping () -> Void,
        mixAction: @escaping () -> Void,
        ensembleAction: @escaping () -> Void,
        previewAction: @escaping () -> Void,
        deleteAction: @escaping () -> Void,
        restoreAction: @escaping (String) -> Void
    ) {
        self.stem = stem
        self.sourceName = sourceName
        self.isActive = isActive
        self._selectedStemPaths = selectedStemPaths
        self.compareAction = compareAction
        self.mixAction = mixAction
        self.ensembleAction = ensembleAction
        self.previewAction = previewAction
        self.deleteAction = deleteAction
        self.restoreAction = restoreAction
        _infoStem = State(initialValue: stem)
    }

    var body: some View {
        HStack(spacing: 10) {
            Toggle("", isOn: isSelectedBinding)
                .toggleStyle(.checkbox)
                .labelsHidden()

            Button(action: previewAction) {
                HStack(spacing: 10) {
                    Image(systemName: stemIconName)
                        .foregroundStyle(stemColor)
                        .frame(width: 22)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(stem.displayName)
                            .font(.callout.weight(.medium))
                        Text(subtitleText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                openInfo()
            } label: {
                Image(systemName: "info.circle")
            }
            .buttonStyle(.borderless)
            .help("Stem info")

            Button {
                FileHelpers.reveal(path: stem.path)
            } label: {
                Image(systemName: "folder")
            }
            .buttonStyle(.borderless)
            .help("Reveal in Finder")

            Button(role: .destructive, action: deleteAction) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.red)
            .help("Delete stem file")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .background(isActive ? Color.orange.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: KSTheme.radiusSM))
        .contextMenu {
            Menu("Restore / Enhance Copy") {
                Section("Apollo Restoration") {
                    Button("Apollo · Vocal Enhancer v2") { restoreAction("apollo_v2") }
                    Button("Apollo · Universal") { restoreAction("apollo_universal") }
                    Button("Apollo · MP3 Restoration") { restoreAction("apollo_mp3") }
                    Button("Apollo · Vocal Enhancer v1") { restoreAction("apollo_v1") }
                }
                Section("UniverSR 48 kHz Upscaler") {
                    Button("UniverSR · Audio 48 kHz") { restoreAction("universr_audio") }
                    Button("UniverSR · Speech 48 kHz") { restoreAction("universr_speech") }
                }
                Section("Archival Cleanup") {
                    Button("Historical Denoiser 22 kHz") { restoreAction("historical_denoiser") }
                }
            }
            Divider()
            if selectedStemPaths.count >= 2 {
                Button(action: ensembleAction) {
                    Label("Ensemble Selected (\(selectedStemPaths.count))…", systemImage: "square.stack.3d.up.fill")
                }
                Button(action: mixAction) {
                    Label("Mix & Export Selected (\(selectedStemPaths.count))…", systemImage: "slider.horizontal.3")
                }
                Button(action: compareAction) {
                    Label("Compare Selected (\(selectedStemPaths.count))", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                }
            } else {
                Button(action: compareAction) {
                    Label("Select 2+ stems to Ensemble / Mix / Compare", systemImage: "square.stack.3d.up")
                }
                .disabled(true)
            }
        }
        .sheet(isPresented: $showingInfo) {
            StemInfoSheet(stem: infoStem) {
                showingInfo = false
            }
        }
    }

    private func openInfo() {
        var next = stem
        next.loadRunInfoFromSidecar()
        infoStem = next
        showingInfo = true
    }

    private var isSelectedBinding: Binding<Bool> {
        Binding(
            get: { selectedStemPaths.contains(stem.path) },
            set: { isSelected in
                if isSelected {
                    selectedStemPaths.insert(stem.path)
                } else {
                    selectedStemPaths.remove(stem.path)
                }
            }
        )
    }

    private var stemIconName: String {
        StemRoleStyle.systemImage(for: stem.stem)
    }

    private var stemColor: Color {
        StemRoleStyle.color(for: stem.stem)
    }

    private var subtitleText: String {
        var parts: [String] = []
        let src = URL(fileURLWithPath: sourceName).deletingPathExtension().lastPathComponent
        parts.append(src)
        parts.append(stem.stem.capitalized)
        let rawModel = stem.rawModelName
        if !rawModel.isEmpty {
            parts.append(rawModel)
        }
        parts.append(FileHelpers.formattedBytes(stem.sizeBytes))
        return parts.joined(separator: " • ")
    }
}

private struct StemInfoSheet: View {
    let stem: StemFile
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label("Stem Info", systemImage: "info.circle")
                    .font(.headline)
                Spacer()
                Button("Done", action: onClose)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(16)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    headerBlock

                    if let rows = infoRows, !rows.isEmpty {
                        sectionTitle("Process / experiment")
                        ForEach(rows, id: \.0) { key, value in
                            row(key, value)
                        }
                    } else {
                        Text("No process metadata found for this file. Re-run separation with the current app version to attach experiment settings.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(16)
            }
        }
        .frame(minWidth: 380, idealWidth: 420, minHeight: 360, idealHeight: 480)
    }

    private var headerBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(stem.displayName)
                .font(.title3.weight(.semibold))
            Text(stem.fileName)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Text(stem.path)
                .font(.caption2.monospaced())
                .foregroundStyle(.tertiary)
                .textSelection(.enabled)
                .lineLimit(3)
            Text(FileHelpers.formattedBytes(stem.sizeBytes))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var infoRows: [(String, String)]? {
        stem.runInfo?.infoRows
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.top, 4)
    }

    private func row(_ key: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(key)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 120, alignment: .leading)
            Text(value)
                .font(.caption.monospacedDigit())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
