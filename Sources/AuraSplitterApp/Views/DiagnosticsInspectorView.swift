import SwiftUI

struct DiagnosticsInspectorView: View {
    @ObservedObject var backend: BackendClient
    let section: SettingsDrawerSection
    @State private var deletionCandidate: ModelCacheItem?
    @State private var sourceDeletionCandidate: ModelCacheGroup?
    @State private var groupDeletionCandidate: ModelCacheGroup?
    @State private var modelSearch = ""
    @State private var onlyInstalledModels = false

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                sectionContent
            }
            .padding(16)
        }
        .background(.thinMaterial)
        .confirmationDialog(
            "Delete cached model file?",
            isPresented: deleteConfirmationBinding,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                guard let item = deletionCandidate else { return }
                deletionCandidate = nil
                Task {
                    await backend.deleteModelCacheItem(item)
                }
            }
            Button("Cancel", role: .cancel) {
                deletionCandidate = nil
            }
        } message: {
            Text(deletionCandidate?.filename ?? "")
        }
        .confirmationDialog(
            "Delete source checkpoint?",
            isPresented: sourceDeleteConfirmationBinding,
            titleVisibility: .visible
        ) {
            Button("Delete Source", role: .destructive) {
                guard let group = sourceDeletionCandidate else { return }
                sourceDeletionCandidate = nil
                Task {
                    await backend.deleteModelGroupSource(group)
                }
            }
            Button("Cancel", role: .cancel) {
                sourceDeletionCandidate = nil
            }
        } message: {
            Text("Keeps the converted MLX model and config. The large source checkpoint is replaced with a tiny placeholder so the backend will not download it again.")
        }
        .confirmationDialog(
            "Delete cached model?",
            isPresented: groupDeleteConfirmationBinding,
            titleVisibility: .visible
        ) {
            Button("Delete Model", role: .destructive) {
                guard let group = groupDeletionCandidate else { return }
                groupDeletionCandidate = nil
                Task {
                    await backend.deleteModelGroup(group)
                }
            }
            Button("Cancel", role: .cancel) {
                groupDeletionCandidate = nil
            }
        } message: {
            if let group = groupDeletionCandidate {
                Text("Removes all cached files for \(group.displayName) (\(FileHelpers.formattedBytes(group.totalBytes))). You can re-download it anytime.")
            } else {
                Text("Removes all cached files for this model.")
            }
        }
    }

    @ViewBuilder
    private var sectionContent: some View {
        switch section {
        case .process:
            EmptyView()
        case .models:
            modelStorageWidget
            modelCacheWidget
        case .run:
            lastRunWidget
        case .logs:
            logFileWidget
            logConsoleWidget
        }
    }

    private var jobWidget: some View {
        InspectorCard(title: "Process", systemImage: "waveform.path.ecg") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(backend.isProcessing ? "Running" : "Idle")
                        .font(.callout.weight(.semibold))
                    Spacer()
                    Text("\(Int(backend.progress * 100))%")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                ProgressView(value: backend.progress)
                    .tint(.orange)
                Text(backend.currentStage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
        }
    }

    private var resourceWidget: some View {
        InspectorCard(title: "System", systemImage: "cpu") {
            VStack(spacing: 12) {
                GaugeLine(
                    title: "CPU",
                    value: backend.runtimeStats?.cpu.systemPercent ?? 0,
                    detail: cpuDetail,
                    tint: .blue
                )
                GaugeLine(
                    title: "Memory",
                    value: backend.runtimeStats?.memory.usedPercent ?? 0,
                    detail: memoryDetail,
                    tint: .purple
                )
                GaugeLine(
                    title: "Backend RSS",
                    value: backendRSSPercent,
                    detail: backendRSSDetail,
                    tint: .green
                )
            }
        }
    }

    private var gpuWidget: some View {
        InspectorCard(title: "GPU", systemImage: "display") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(backend.runtimeStats?.gpu.device ?? "MLX device unknown")
                        .font(.caption)
                        .lineLimit(1)
                    Spacer()
                }
                if let gpuDetail {
                    Text(gpuDetail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                if let utilization = backend.runtimeStats?.gpu.utilizationPercent {
                    GaugeLine(title: "Utilization", value: utilization, detail: String(format: "%.1f%%", utilization), tint: .orange)
                } else {
                    Text(backend.runtimeStats?.gpu.status ?? "GPU telemetry unavailable")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let power = backend.runtimeStats?.gpu.powerWatts {
                    Text("Power \(power, specifier: "%.2f") W")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var modelStorageWidget: some View {
        InspectorCard(title: "Storage", systemImage: "folder") {
            VStack(alignment: .leading, spacing: 10) {
                Text(modelStoragePath)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
                    .textSelection(.enabled)

                HStack(spacing: 8) {
                    Button {
                        ModelStoragePaths.prepareModelDirectory(modelStoragePath)
                        FileHelpers.reveal(path: modelStoragePath)
                    } label: {
                        Label("Reveal", systemImage: "folder")
                    }
                    .controlSize(.small)

                    Button {
                        FileHelpers.copyPath(modelStoragePath)
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    private var modelCacheWidget: some View {
        InspectorCard(title: "Models", systemImage: "externaldrive") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(modelCacheCountText)
                    Spacer()
                    Text(FileHelpers.formattedBytes(backend.modelCache?.totalBytes ?? backend.runtimeStats?.modelCache?.totalBytes ?? 0))
                        .foregroundStyle(.secondary)
                }
                .font(.caption)

                if !modelCacheGroups.isEmpty {
                    HStack(spacing: 6) {
                        TextField("Filter models…", text: $modelSearch)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                        Toggle("Cached", isOn: $onlyInstalledModels)
                            .toggleStyle(.button)
                            .controlSize(.small)
                            .tint(.orange)
                    }

                    let filteredGroups = filteredModelCacheGroups
                    if filteredGroups.isEmpty {
                        Text("No models match your filter")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(filteredGroups) { group in
                            HStack(spacing: 8) {
                                Image(systemName: group.converted ? "checkmark.seal.fill" : "shippingbox")
                                    .foregroundStyle(group.converted ? .green : .secondary)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(group.displayName)
                                        .font(.caption2.weight(.semibold))
                                        .lineLimit(1)
                                    if let technicalLine = modelGroupTechnicalLine(group) {
                                        Text(technicalLine)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    if let summary = group.summary, !summary.isEmpty {
                                        Text(summary)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                    Text(modelGroupDetail(group))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                                Spacer(minLength: 4)
                                if group.canDeleteSource {
                                    Button {
                                        sourceDeletionCandidate = group
                                    } label: {
                                        Image(systemName: "scissors")
                                    }
                                    .buttonStyle(.borderless)
                                    .controlSize(.small)
                                    .foregroundStyle(.orange)
                                    .disabled(backend.isProcessing)
                                    .help("Trim source checkpoint and keep converted MLX model")
                                }
                                if group.effectiveCanDeleteGroup {
                                    Button(role: .destructive) {
                                        groupDeletionCandidate = group
                                    } label: {
                                        Image(systemName: "trash")
                                    }
                                    .buttonStyle(.borderless)
                                    .controlSize(.small)
                                    .foregroundStyle(.red)
                                    .disabled(backend.isProcessing)
                                    .help("Delete all cached files for \(group.displayName)")
                                }
                            }
                        }
                    }
                } else if legacyModelCacheItems.isEmpty {
                    Text("No cached models yet")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(legacyModelCacheItems.prefix(7))) { item in
                        HStack(spacing: 8) {
                            Image(systemName: item.kind == "converted" ? "checkmark.seal.fill" : "shippingbox")
                                .foregroundStyle(item.kind == "converted" ? .green : .secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.filename)
                                    .font(.caption2)
                                    .lineLimit(1)
                                Text("\(item.kind) · \(FileHelpers.formattedBytes(item.sizeBytes))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                            Button(role: .destructive) {
                                deletionCandidate = item
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                            .foregroundStyle(.red)
                            .disabled(backend.isProcessing)
                            .help("Delete this cached model file from disk")
                        }
                    }
                }
            }
        }
    }

    private var logFileWidget: some View {
        InspectorCard(title: "Log File", systemImage: "doc.text") {
            VStack(alignment: .leading, spacing: 10) {
                Text(backend.backendLogPath ?? "Waiting for backend log path")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
                    .textSelection(.enabled)

                HStack(spacing: 8) {
                    Button {
                        guard let path = backend.backendLogPath else { return }
                        FileHelpers.open(path: path)
                    } label: {
                        Label("Open", systemImage: "arrow.up.right.square")
                    }
                    .controlSize(.small)
                    .disabled(backend.backendLogPath == nil)

                    Button {
                        guard let path = backend.backendLogPath else { return }
                        FileHelpers.reveal(path: path)
                    } label: {
                        Label("Reveal", systemImage: "folder")
                    }
                    .controlSize(.small)
                    .disabled(backend.backendLogPath == nil)

                    Button {
                        FileHelpers.exportText(
                            logExportText,
                            suggestedFilename: "AuraSplitter-backend.log"
                        )
                    } label: {
                        Label("Export", systemImage: "square.and.arrow.down")
                    }
                    .controlSize(.small)
                    .disabled(logExportText.isEmpty)

                    Button(role: .destructive) {
                        backend.clearBackendLog()
                    } label: {
                        Label("Clear", systemImage: "trash")
                    }
                    .controlSize(.small)
                    .disabled(backend.backendLogPath == nil && logExportText.isEmpty)
                }
            }
        }
    }

    private var logConsoleWidget: some View {
        InspectorCard(title: "Backend Log", systemImage: "terminal") {
            ScrollView(.vertical, showsIndicators: true) {
                Text(logDisplayText)
                    .font(.caption2.monospaced())
                    .foregroundStyle(logExportText.isEmpty ? Color.secondary : Color.green)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(10)
            }
            .frame(minHeight: 300)
            .background(Color.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.green.opacity(0.16), lineWidth: 1)
            }
        }
    }

    private var lastRunWidget: some View {
        InspectorCard(title: "Last Run · Post Run Stats", systemImage: "timer") {
            VStack(alignment: .leading, spacing: 8) {
                if let summary = backend.lastSummary {
                    let report = LastRunReport(summary: summary)

                    Text(report.statusLineSummary)
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)

                    if !report.postRunStatRows.isEmpty {
                        Divider()
                        Text("Post Run Stats")
                            .font(.caption.weight(.semibold))
                        ForEach(report.postRunStatRows, id: \.0) { key, value in
                            detailRow(key, value)
                        }
                    }

                    Divider()
                    Text("Overview")
                        .font(.caption.weight(.semibold))
                    ForEach(report.overviewRows, id: \.0) { key, value in
                        detailRow(key, value)
                    }

                    if !report.settingRows.isEmpty {
                        Divider()
                        Text("Settings")
                            .font(.caption.weight(.semibold))
                        ForEach(report.settingRows, id: \.0) { key, value in
                            detailRow(key, value)
                        }
                    }

                    if !report.metricRows.isEmpty {
                        Divider()
                        Text("Library Timings")
                            .font(.caption.weight(.semibold))
                        ForEach(report.metricRows, id: \.0) { key, value in
                            detailRow(key, value)
                        }
                    }

                    if !report.fileRows.isEmpty {
                        Divider()
                        Text("Output Files")
                            .font(.caption.weight(.semibold))
                        ForEach(report.fileRows, id: \.1) { stem, detail in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(stem)
                                    .font(.caption2.weight(.semibold))
                                Text(detail)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                } else {
                    Text("No completed run yet")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("After Separate finishes, wall time, chunk, batch, model hot/cold, and realtime factor appear here.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private var cpuDetail: String {
        guard let cpu = backend.runtimeStats?.cpu else { return "waiting" }
        return "\(cpu.coreCount) cores · load \(String(format: "%.2f", cpu.loadAverage?.first ?? 0))"
    }

    private var memoryDetail: String {
        guard let memory = backend.runtimeStats?.memory else { return "waiting" }
        return "\(FileHelpers.formattedMemoryBytes(memory.usedBytes)) / \(FileHelpers.formattedMemoryBytes(memory.totalBytes))"
    }

    private func detailRow(_ key: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(key)
            Spacer(minLength: 12)
            Text(value)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .font(.caption2.monospacedDigit())
    }

    private var modelStoragePath: String {
        backend.modelCache?.modelDir
            ?? backend.runtimeStats?.modelCache?.modelDir
            ?? ModelStoragePaths.defaultModelDirectory()
    }

    private var logDisplayText: String {
        logExportText.isEmpty ? "Waiting for backend log entries." : logExportText
    }

    private var logExportText: String {
        let memoryLog = backend.backendLog.trimmingCharacters(in: .whitespacesAndNewlines)
        if !memoryLog.isEmpty {
            return memoryLog
        }
        guard let path = backend.backendLogPath else { return "" }
        return FileHelpers.readTrailingText(path: path, maxBytes: 120_000)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private var backendRSSDetail: String {
        guard let process = backend.runtimeStats?.process else { return "waiting" }
        return "PID \(process.pid) · \(FileHelpers.formattedMemoryBytes(process.rssBytes)) · CPU \(String(format: "%.1f", process.cpuPercent))%"
    }

    private var backendRSSPercent: Double {
        guard
            let process = backend.runtimeStats?.process,
            let total = backend.runtimeStats?.memory.totalBytes,
            total > 0
        else { return 0 }
        return min(100, Double(process.rssBytes) / Double(total) * 100)
    }

    private var deleteConfirmationBinding: Binding<Bool> {
        Binding(
            get: { deletionCandidate != nil },
            set: { isPresented in
                if !isPresented {
                    deletionCandidate = nil
                }
            }
        )
    }

    private var sourceDeleteConfirmationBinding: Binding<Bool> {
        Binding(
            get: { sourceDeletionCandidate != nil },
            set: { isPresented in
                if !isPresented {
                    sourceDeletionCandidate = nil
                }
            }
        )
    }

    private var groupDeleteConfirmationBinding: Binding<Bool> {
        Binding(
            get: { groupDeletionCandidate != nil },
            set: { isPresented in
                if !isPresented {
                    groupDeletionCandidate = nil
                }
            }
        )
    }

    private var modelCacheGroups: [ModelCacheGroup] {
        backend.modelCache?.groups ?? []
    }

    private var filteredModelCacheGroups: [ModelCacheGroup] {
        let query = modelSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return modelCacheGroups.filter { group in
            let installedOk = !onlyInstalledModels || group.converted || group.hasSource
            let queryOk = query.isEmpty
                || group.displayName.lowercased().contains(query)
                || (group.technicalName?.lowercased().contains(query) ?? false)
                || (group.architecture?.lowercased().contains(query) ?? false)
            return installedOk && queryOk
        }
    }

    private var legacyModelCacheItems: [ModelCacheItem] {
        (backend.modelCache?.items ?? []).filter { $0.kind != "config" }
    }

    private var modelCacheCountText: String {
        if !modelCacheGroups.isEmpty {
            return "\(modelCacheGroups.count) models"
        }
        let count = backend.runtimeStats?.modelCache?.groupCount ?? legacyModelCacheItems.count
        return "\(count) models"
    }

    private func modelGroupDetail(_ group: ModelCacheGroup) -> String {
        var parts: [String] = []
        if group.convertedBytes > 0 {
            parts.append("MLX \(FileHelpers.formattedBytes(group.convertedBytes))")
        } else if group.converted && group.totalBytes > 0 {
            parts.append("installed \(FileHelpers.formattedBytes(group.totalBytes))")
        } else if group.converted {
            parts.append("ready (uses cached members)")
        } else if group.localState == "not_downloaded" {
            parts.append("not downloaded")
        } else if group.localState == "downloaded" {
            parts.append("downloaded")
        }
        if group.hasSource && group.convertedBytes > 0 {
            parts.append("source \(FileHelpers.formattedBytes(group.sourceBytes))")
        } else if group.sourceRemoved {
            parts.append("source trimmed")
        }
        if group.configBytes > 0 && group.convertedBytes > 0 {
            parts.append("config")
        }
        return parts.joined(separator: " · ")
    }

    private func modelGroupTechnicalLine(_ group: ModelCacheGroup) -> String? {
        let parts = [group.technicalName, group.architecture, group.backend]
            .compactMap { value -> String? in
                guard let value, !value.isEmpty else { return nil }
                return value
            }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var gpuDetail: String? {
        guard let gpu = backend.runtimeStats?.gpu else { return nil }
        var parts: [String] = []
        if let count = gpu.gpuCoreCount {
            parts.append("\(count) GPU cores")
        }
        if let source = gpu.source {
            parts.append("telemetry \(source)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

}

private struct InspectorCard<Content: View>: View {
    let title: String
    let systemImage: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: systemImage)
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.callout.weight(.semibold))
                Spacer()
            }
            content
        }
        .padding(12)
        .background(.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct GaugeLine: View {
    let title: String
    let value: Double
    let detail: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title)
                Spacer()
                Text("\(value, specifier: "%.1f")%")
                    .foregroundStyle(.secondary)
            }
            .font(.caption.monospacedDigit())

            ProgressView(value: min(100, max(0, value)), total: 100)
                .tint(tint)

            Text(detail)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
    }
}
