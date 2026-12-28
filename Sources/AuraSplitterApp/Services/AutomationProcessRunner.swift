import Foundation

/// Executes a configured automation job:
///   1. (Optional) Audio cutter pre-processes source tracks (cut-in / cut-out exclusion zones).
///   2. Step 1: separate each track with its selected models. Stems with no Step 2 further
///      split are exported directly to Ready MIX with a final checkmark.
///   3. Step 2: for stems configured for further splitting, runs second-stage models
///      and exports final outputs to Ready MIX.
///
/// Progress updates are streamed back into `AutomationWizardStore.runProgress`.
@MainActor
final class AutomationProcessRunner {
    private let backend: BackendClient
    private let processPresetStore: ProcessSettingsPresetStore

    init(backend: BackendClient, processPresetStore: ProcessSettingsPresetStore) {
        self.backend = backend
        self.processPresetStore = processPresetStore
    }

    func run(store: AutomationWizardStore) async throws {
        if let msg = store.validationMessage(for: .matrix) {
            store.stepError = msg
            store.runProgress.phase = .failed
            store.runProgress.currentMessage = msg
            throw AutomationRunnerError.validation(msg)
        }

        guard let outputDir = store.job.outputFolderURL else {
            throw AutomationRunnerError.validation("No Ready MIX folder.")
        }

        let fm = FileManager.default
        try fm.createDirectory(at: outputDir, withIntermediateDirectories: true)

        let runID = UUID().uuidString
        let runStagingRoot = outputDir.appendingPathComponent("_staging_\(runID)", isDirectory: true)
        try fm.createDirectory(at: runStagingRoot, withIntermediateDirectories: true)

        var tempsToDelete: [URL] = [runStagingRoot]
        defer {
            for url in tempsToDelete {
                try? fm.removeItem(at: url)
            }
        }

        let hasStep2 = store.job.hasStep2
        let saveStep1 = hasStep2 && store.job.saveStep1Outputs

        // Where Step 1 stems live (input to Step 2).
        let intermediateDir: URL = saveStep1
            ? AutomationJob.step1ArchiveFolder(for: outputDir)
            : runStagingRoot.appendingPathComponent("intermediates", isDirectory: true)

        // Where Step 2 / passthrough finals land.
        let finalsDir: URL = saveStep1
            ? AutomationJob.step2ArchiveFolder(for: outputDir)
            : outputDir

        try fm.createDirectory(at: intermediateDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: finalsDir, withIntermediateDirectories: true)

        // Re-load process preset from store so Matrix choice (e.g. Max_off) is exact,
        // not a stale snapshot if the user changed presets mid-wizard.
        if let preset = processPresetStore.preset(id: store.job.processPresetID) {
            store.job.processPresetID = preset.id
            store.job.processSettings = preset.snapshot
        }
        var settings = store.processSettingsAsSeparation
        let processPreset = processPresetStore.preset(id: store.job.processPresetID)

        let step1Tracks = store.job.selectedTracks
        let step2All = store.job.step2Tracks
        let step2Further = step2All.filter { $0.isSelected && $0.hasAnyStemSelection() }
        let step2Passthrough = step2All.filter { !($0.isSelected && $0.hasAnyStemSelection()) }

        // Work units: cut + one separate per model used in step 1, then step-2 further models only.
        // Passthrough stems are exported *during* step 1 (no extra long jobs).
        var total = 0
        for track in step1Tracks {
            total += 1 // prepare/cut
            total += track.stemSelections.values.filter { !$0.isEmpty }.count
        }
        if hasStep2 {
            for track in step2Further {
                total += track.stemSelections.values.filter { !$0.isEmpty }.count
            }
        }
        total = max(total, 1)

        let plannedItems = Self.planOutputItems(
            hasStep2: hasStep2,
            saveStep1: saveStep1,
            step1Tracks: step1Tracks,
            step2Further: step2Further,
            step2Passthrough: step2Passthrough
        )

        let presetLabel = processPreset?.title ?? store.job.processPresetID
        let settingsHint =
            "\(presetLabel) · seg \(settings.mdxcSegmentSize) · ov \(settings.effectiveQuality.overlapLabel(settings.mdxcOverlap)) · batch \(settings.mdxcBatchSize) · \(settings.speedMode)"
        store.runProgress = AutomationRunProgress(
            phase: .running,
            completedUnits: 0,
            attemptedUnits: 0,
            totalUnits: total,
            currentMessage: settingsHint,
            headline: "Running automation…",
            errors: [],
            producedFiles: [],
            items: plannedItems,
            sessionStartedAt: Date(),
            sessionFinishedAt: nil
        )
        store.stepError = nil

        /// key: parentTrackID|modelID|stem → intermediate file URL (only stems needed for Step 2 further)
        var intermediateFiles: [String: URL] = [:]
        var step1StemOutputs: [Step1StemOutput] = []
        /// Keys already exported to Ready MIX during Step 1 (passthrough).
        var exportedPassthroughKeys = Set<String>()
        var failedTrackIDs = Set<UUID>()

        // ─── STEP 1 ───────────────────────────────────────────────
        for track in step1Tracks {
            try Task.checkCancellation()

            store.runProgress.currentMessage = "Step 1 · cut · \(track.displayName)"
            store.runProgress.headline = "Preparing \(track.displayName)…"
            let prepared: (url: URL, isTemporary: Bool)
            do {
                prepared = try AutomationAudioCutter.prepareInput(
                    source: track.sourceURL,
                    exclusionZones: track.exclusionZones,
                    durationSeconds: track.durationSeconds
                )
            } catch {
                failedTrackIDs.insert(track.id)
                store.runProgress.errors.append("\(track.displayName): \(error.localizedDescription)")
                for pair in track.selectedStemPairs {
                    let key = hasStep2
                        ? (saveStep1 ? Self.step1ArchiveKey(parentID: track.id, modelID: pair.modelID, stem: pair.stem)
                                     : Self.passthroughKey(trackID: track.id, modelID: pair.modelID, stem: pair.stem))
                        : Self.step1Key(trackID: track.id, modelID: pair.modelID, stem: pair.stem)
                    markItemFailed(store, key: key)
                    markStep2ItemsFailed(store: store, parentTrackID: track.id, modelID: pair.modelID, stem: pair.stem)
                }
                bump(store, success: false)
                continue
            }
            if prepared.isTemporary { tempsToDelete.append(prepared.url) }
            bump(store, success: true)

            let selectedPairs = track.selectedStemPairs
            let stemCountForNaming = Set(selectedPairs.map { $0.stem }).count
            let byModel = Dictionary(grouping: selectedPairs, by: { $0.modelID })

            for (modelID, pairs) in byModel.sorted(by: { $0.key < $1.key }) {
                try Task.checkCancellation()
                let modelTitle = displayTitle(forModelID: modelID)
                store.runProgress.currentMessage = "Step 1 · \(track.displayName) · \(modelTitle)"
                store.runProgress.headline = "Separating with \(modelTitle)…"
                settings.presetID = modelID
                // Keep modelOverride clear so the chosen matrix model is the one that runs.
                settings.modelOverride = nil

                let workDir = runStagingRoot
                    .appendingPathComponent("step1", isDirectory: true)
                    .appendingPathComponent(track.id.uuidString, isDirectory: true)
                    .appendingPathComponent(modelID, isDirectory: true)
                try fm.createDirectory(at: workDir, withIntermediateDirectories: true)

                for pair in pairs {
                    if hasStep2 {
                        let fr = step2Further.first {
                            $0.parentTrackID == track.id
                                && $0.fromModelID == pair.modelID
                                && Self.normalizeStem($0.fromStem) == Self.normalizeStem(pair.stem)
                        }
                        if fr != nil {
                            if saveStep1 {
                                let archKey = Self.step1ArchiveKey(parentID: track.id, modelID: pair.modelID, stem: pair.stem)
                                markItemRunning(store, key: archKey)
                            }
                        } else {
                            let passKey = Self.passthroughKey(trackID: track.id, modelID: pair.modelID, stem: pair.stem)
                            markItemRunning(store, key: passKey)
                        }
                    } else {
                        let key = Self.step1Key(trackID: track.id, modelID: pair.modelID, stem: pair.stem)
                        markItemRunning(store, key: key)
                    }
                }

                let unitStartedAt = Date()
                do {
                    let summary = try await backend.separate(
                        inputURL: prepared.url,
                        outputDirectory: workDir,
                        settings: settings,
                        processPreset: processPreset
                    )

                    if summary.files.isEmpty {
                        throw AutomationRunnerError.validation("\(track.displayName) / \(modelTitle): separation returned 0 files")
                    }

                    // Two-pass stem→file assignment: name match first, positional fallback second.
                    var claimedIndices = Set<Int>()
                    var assignments: [(pair: (modelID: String, stem: String), file: StemFile?)] = []

                    for pair in pairs {
                        if let (idx, file) = matchStemIndexed(pair.stem, in: summary.files, modelID: modelID, excluding: claimedIndices) {
                            claimedIndices.insert(idx)
                            assignments.append((pair, file))
                        } else {
                            assignments.append((pair, nil))
                        }
                    }
                    let unclaimed = summary.files.enumerated()
                        .filter { !claimedIndices.contains($0.offset) }
                        .map(\.element)
                    var fallbackIter = unclaimed.makeIterator()
                    for i in assignments.indices where assignments[i].file == nil {
                        assignments[i].file = fallbackIter.next()
                    }

                    for entry in assignments {
                        let pair = entry.pair
                        guard let stemFile = entry.file else {
                            let available = summary.files.map(\.stem).joined(separator: ", ")
                            store.runProgress.errors.append(
                                "\(track.displayName): stem “\(pair.stem)” not in [\(available)] from \(modelTitle)"
                            )
                            let failKey = hasStep2
                                ? (saveStep1 ? Self.step1ArchiveKey(parentID: track.id, modelID: pair.modelID, stem: pair.stem)
                                             : Self.passthroughKey(trackID: track.id, modelID: pair.modelID, stem: pair.stem))
                                : Self.step1Key(trackID: track.id, modelID: pair.modelID, stem: pair.stem)
                            markItemFailed(store, key: failKey)
                            continue
                        }
                        let src = URL(fileURLWithPath: stemFile.path)
                        let display = AutomationNaming.intermediateDisplayName(
                            shortOutputName: track.shortOutputName,
                            stem: pair.stem
                        )
                        if !hasStep2 {
                            let fileName = AutomationNaming.finalFileName(
                                shortOutputName: track.shortOutputName,
                                stem: pair.stem,
                                stemCount: stemCountForNaming
                            )
                            let dest = outputDir.appendingPathComponent(fileName)
                            try Self.publishSafely(from: src, to: dest)
                            let key = Self.step1Key(trackID: track.id, modelID: pair.modelID, stem: pair.stem)
                            markProduced(store, key: key, path: dest.path, title: fileName, unitStartedAt: unitStartedAt,
                                output: AutomationProducedOutput(
                                    sourceTrackID: track.id,
                                    sourceURL: track.sourceURL,
                                    stemKind: pair.stem,
                                    stemName: "\(track.shortOutputName) · \(AutomationNaming.stemRoleShortLabel(pair.stem))",
                                    outputURL: dest,
                                    stage: "final",
                                    isFinal: true
                                )
                            )
                            continue
                        }

                        let idKey = intermediateKey(
                            parentID: track.id,
                            modelID: pair.modelID,
                            stem: pair.stem
                        )
                        let furtherRow = step2Further.first {
                            $0.parentTrackID == track.id
                                && $0.fromModelID == pair.modelID
                                && Self.normalizeStem($0.fromStem) == Self.normalizeStem(pair.stem)
                        }
                        let passRow = step2Passthrough.first {
                            $0.parentTrackID == track.id
                                && $0.fromModelID == pair.modelID
                                && Self.normalizeStem($0.fromStem) == Self.normalizeStem(pair.stem)
                        }

                        if furtherRow != nil {
                            let destName = saveStep1
                                ? uniqueName(
                                    preferred: AutomationNaming.sanitize(display) + ".wav",
                                    in: intermediateDir,
                                    fallbackTag: pair.modelID
                                )
                                : AutomationNaming.sanitize(display) + "_\(pair.modelID).wav"
                            let dest = intermediateDir.appendingPathComponent(destName)
                            try Self.publishSafely(from: src, to: dest)
                            intermediateFiles[idKey] = dest
                            step1StemOutputs.append(
                                Step1StemOutput(
                                    parentID: track.id,
                                    modelID: pair.modelID,
                                    stem: pair.stem,
                                    displayName: display,
                                    url: dest
                                )
                            )
                            if saveStep1 {
                                let archKey = Self.step1ArchiveKey(parentID: track.id, modelID: pair.modelID, stem: pair.stem)
                                markProduced(store, key: archKey, path: dest.path, title: "Step 1/\(destName)", unitStartedAt: unitStartedAt,
                                    output: AutomationProducedOutput(
                                        sourceTrackID: track.id,
                                        sourceURL: track.sourceURL,
                                        stemKind: pair.stem,
                                        stemName: display,
                                        outputURL: dest,
                                        stage: "step1",
                                        isFinal: false
                                    )
                                )
                            }
                            markStep1Done(store, parentTrackID: track.id, modelID: pair.modelID, stem: pair.stem, unitStartedAt: unitStartedAt)
                        } else {
                            let s2 = passRow
                            let destName = s2.map { Self.finalPassthroughName($0) }
                                ?? (AutomationNaming.sanitize(display) + ".wav")
                            let keepStep1Subfolder = saveStep1 && !store.isExchangeMode
                            let passthroughDir = keepStep1Subfolder ? intermediateDir : finalsDir
                            let dest = passthroughDir.appendingPathComponent(destName)
                            try Self.publishSafely(from: src, to: dest)
                            let passKey = Self.passthroughKey(trackID: track.id, modelID: pair.modelID, stem: pair.stem)
                            let listTitle = keepStep1Subfolder ? "Step 1/\(destName)" : destName
                            markProduced(store, key: passKey, path: dest.path, title: listTitle, unitStartedAt: unitStartedAt,
                                output: AutomationProducedOutput(
                                    sourceTrackID: track.id,
                                    sourceURL: track.sourceURL,
                                    stemKind: pair.stem,
                                    stemName: s2?.shortOutputName ?? display,
                                    outputURL: dest,
                                    stage: "final",
                                    isFinal: true
                                )
                            )
                            exportedPassthroughKeys.insert(passKey)
                            store.runProgress.currentMessage = "Ready · \(listTitle)"
                        }
                    }
                } catch is CancellationError {
                    store.runProgress.phase = .cancelled
                    store.runProgress.headline = "Cancelled"
                    store.runProgress.currentMessage = "Cancelled by user"
                    finishSessionClock(store)
                    throw CancellationError()
                } catch BackendClientError.cancelled {
                    store.runProgress.phase = .cancelled
                    store.runProgress.headline = "Cancelled"
                    store.runProgress.currentMessage = "Cancelled by user"
                    finishSessionClock(store)
                    throw CancellationError()
                } catch {
                    failedTrackIDs.insert(track.id)
                    store.runProgress.errors.append(
                        "\(track.displayName) / \(displayTitle(forModelID: modelID)): \(error.localizedDescription)"
                    )
                    for pair in pairs {
                        if !hasStep2 {
                            let key = Self.step1Key(trackID: track.id, modelID: pair.modelID, stem: pair.stem)
                            markItemFailed(store, key: key)
                        } else {
                            if saveStep1 {
                                let archKey = Self.step1ArchiveKey(parentID: track.id, modelID: pair.modelID, stem: pair.stem)
                                markItemFailed(store, key: archKey)
                            }
                            let passKey = Self.passthroughKey(trackID: track.id, modelID: pair.modelID, stem: pair.stem)
                            markItemFailed(store, key: passKey)
                            markStep2ItemsFailed(store: store, parentTrackID: track.id, modelID: pair.modelID, stem: pair.stem)
                        }
                    }
                    bump(store, success: false)
                    continue
                }
                bump(store, success: true)
            }
        }

        // ─── STEP 2 (only rows that need a second separation) ─────
        if hasStep2 {
            let readyCount = store.runProgress.doneCount
            store.runProgress.currentMessage =
                readyCount > 0
                ? "\(readyCount) file(s) ready · starting Step 2…"
                : "Starting Step 2…"
            store.runProgress.headline = step2Further.isEmpty
                ? "Automation Complete"
                : "Step 2…"

            for s2 in step2Further {
                try Task.checkCancellation()
                if failedTrackIDs.contains(s2.parentTrackID) {
                    store.runProgress.errors.append(
                        "Step 2: skipping \(s2.displayName) because Step 1 failed"
                    )
                    markStep2ItemsFailed(store: store, s2ID: s2.id)
                    continue
                }

                store.runProgress.currentMessage = "Step 2 · \(s2.displayName)"
                store.runProgress.headline = "Step 2 · \(s2.displayName)"

                guard let inputURL = resolveIntermediate(
                    s2: s2,
                    map: intermediateFiles,
                    outputs: step1StemOutputs,
                    dir: intermediateDir
                ) else {
                    store.runProgress.errors.append(
                        "Step 2: missing Step 1 file for \(s2.displayName) (stem \(s2.fromStem))"
                    )
                    markStep2ItemsFailed(store: store, s2ID: s2.id)
                    continue
                }

                let pairs = s2.stemSelections
                    .sorted(by: { $0.key < $1.key })
                    .flatMap { modelID, stems in stems.sorted().map { (modelID, $0) } }
                let stemCountForNaming = max(1, Set(pairs.map(\.1)).count)
                let byModel = Dictionary(grouping: pairs, by: \.0)
                var producedForThisRow = 0

                for (modelID, modelPairs) in byModel.sorted(by: { $0.key < $1.key }) {
                    try Task.checkCancellation()
                    let modelTitle = displayTitle(forModelID: modelID)
                    store.runProgress.currentMessage = "Step 2 · \(s2.displayName) · \(modelTitle)"
                    store.runProgress.headline = "Separating with \(modelTitle)…"
                    settings.presetID = modelID
                    settings.modelOverride = nil

                    for (_, stem) in modelPairs {
                        let key = Self.step2Key(s2ID: s2.id, modelID: modelID, stem: stem)
                        markItemRunning(store, key: key)
                    }

                    let workDir = runStagingRoot
                        .appendingPathComponent("step2", isDirectory: true)
                        .appendingPathComponent("s2_\(s2.id.uuidString)", isDirectory: true)
                        .appendingPathComponent(modelID, isDirectory: true)
                    try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
                    let unitStartedAt = Date()

                    do {
                        let summary = try await backend.separate(
                            inputURL: inputURL,
                            outputDirectory: workDir,
                            settings: settings,
                            processPreset: processPreset
                        )
                        if summary.files.isEmpty {
                            throw AutomationRunnerError.validation("\(s2.displayName) / \(modelTitle): separation returned 0 files")
                        }

                        var claimedIndices = Set<Int>()
                        var assignments: [(stem: String, file: StemFile?)] = []
                        for (_, stem) in modelPairs {
                            if let (idx, file) = matchStemIndexed(
                                stem,
                                in: summary.files,
                                modelID: modelID,
                                excluding: claimedIndices
                            ) {
                                claimedIndices.insert(idx)
                                assignments.append((stem, file))
                            } else {
                                assignments.append((stem, nil))
                            }
                        }
                        let unclaimed = summary.files.enumerated()
                            .filter { !claimedIndices.contains($0.offset) }
                            .map(\.element)
                        var fallbackIter = unclaimed.makeIterator()
                        for i in assignments.indices where assignments[i].file == nil {
                            assignments[i].file = fallbackIter.next()
                        }

                        for entry in assignments {
                            let stem = entry.stem
                            guard let stemFile = entry.file else {
                                let available = summary.files.map(\.stem).joined(separator: ", ")
                                store.runProgress.errors.append(
                                    "\(s2.displayName): stem “\(stem)” not in [\(available)] from \(modelTitle)"
                                )
                                let key = Self.step2Key(s2ID: s2.id, modelID: modelID, stem: stem)
                                markItemFailed(store, key: key)
                                continue
                            }

                            let src = URL(fileURLWithPath: stemFile.path)
                            let fileName = AutomationNaming.finalFileName(
                                shortOutputName: s2.shortOutputName,
                                stem: stem,
                                stemCount: stemCountForNaming
                            )
                            let dest = finalsDir.appendingPathComponent(fileName)
                            try Self.publishSafely(from: src, to: dest)
                            let listTitle = saveStep1 ? "Step 2/\(fileName)" : fileName
                            let parentURL = step1Tracks.first(where: { $0.id == s2.parentTrackID })?.sourceURL ?? inputURL
                            let key = Self.step2Key(s2ID: s2.id, modelID: modelID, stem: stem)
                            markProduced(store, key: key, path: dest.path, title: listTitle, unitStartedAt: unitStartedAt,
                                output: AutomationProducedOutput(
                                    sourceTrackID: s2.parentTrackID,
                                    sourceURL: parentURL,
                                    stemKind: stem,
                                    stemName: "\(s2.shortOutputName) · \(AutomationNaming.stemRoleShortLabel(stem))",
                                    outputURL: dest,
                                    stage: "final",
                                    isFinal: true
                                )
                            )
                            producedForThisRow += 1
                        }
                        bump(store, success: true)
                    } catch is CancellationError {
                        store.runProgress.phase = .cancelled
                        store.runProgress.headline = "Cancelled"
                        finishSessionClock(store)
                        throw CancellationError()
                    } catch BackendClientError.cancelled {
                        store.runProgress.phase = .cancelled
                        store.runProgress.headline = "Cancelled"
                        finishSessionClock(store)
                        throw CancellationError()
                    } catch {
                        store.runProgress.errors.append(
                            "Step 2 \(s2.displayName) / \(displayTitle(forModelID: modelID)): \(error.localizedDescription)"
                        )
                        for (_, stem) in modelPairs {
                            let key = Self.step2Key(s2ID: s2.id, modelID: modelID, stem: stem)
                            markItemFailed(store, key: key)
                        }
                        bump(store, success: false)
                    }
                }

                if producedForThisRow == 0 {
                    markStep2ItemsFailed(store: store, s2ID: s2.id)
                    store.runProgress.errors.append(
                        "\(s2.displayName): Step 2 produced 0 files"
                    )
                }
            }

            // Safety: any remaining planned passthrough still pending (Step 1 miss).
            for s2 in step2Passthrough {
                let key = Self.passthroughKey(trackID: s2.parentTrackID, modelID: s2.fromModelID, stem: s2.fromStem)
                if exportedPassthroughKeys.contains(key) { continue }
                if store.runProgress.items.contains(where: {
                    $0.status == .done && $0.semanticKey == key
                }) {
                    continue
                }

                store.runProgress.errors.append(
                    "Missing Step 1 output for \(s2.displayName)"
                )
                markItemFailed(store, key: key)
            }
        }

        if store.runProgress.phase == .cancelled {
            store.runProgress.headline = "Cancelled"
            store.runProgress.currentMessage = "Cancelled by user"
            finishSessionClock(store)
            return
        }

        let n = store.runProgress.producedFiles.count
        let hasFailures = !store.runProgress.errors.isEmpty || store.runProgress.items.contains(where: { $0.status == .failed })
        if n == 0 {
            store.runProgress.phase = .failed
            store.runProgress.headline = "Automation failed"
            store.runProgress.currentMessage = store.runProgress.errors.first ?? "No files produced"
            store.stepError = nil
        } else {
            store.runProgress.phase = hasFailures ? .failed : .completed
            store.runProgress.headline = hasFailures ? "Automation partially completed with errors" : "Automation Complete"
            if saveStep1 {
                store.runProgress.currentMessage =
                    "\(n) file(s) · Step 1 + Step 2 kept under Ready MIX"
            } else {
                store.runProgress.currentMessage = "\(n) file(s) in Ready MIX"
            }
            store.stepError = nil
        }
        finishSessionClock(store)
    }

    private struct Step1StemOutput {
        var parentID: UUID
        var modelID: String
        var stem: String
        var displayName: String
        var url: URL
    }

    // MARK: - Helpers

    private func bump(_ store: AutomationWizardStore, success: Bool = true) {
        store.runProgress.attemptedUnits += 1
        if success {
            store.runProgress.completedUnits = min(
                store.runProgress.completedUnits + 1,
                store.runProgress.totalUnits
            )
        }
    }

    nonisolated static func step1Key(trackID: UUID, modelID: String, stem: String) -> String {
        "step1|\(trackID.uuidString)|\(modelID)|\(Self.normalizeStem(stem))"
    }

    nonisolated static func step1ArchiveKey(parentID: UUID, modelID: String, stem: String) -> String {
        "step1_archive|\(parentID.uuidString)|\(modelID)|\(Self.normalizeStem(stem))"
    }

    nonisolated static func passthroughKey(trackID: UUID, modelID: String, stem: String) -> String {
        "step1_pass|\(trackID.uuidString)|\(modelID)|\(Self.normalizeStem(stem))"
    }

    nonisolated static func step2Key(s2ID: UUID, modelID: String, stem: String) -> String {
        "step2|\(s2ID.uuidString)|\(modelID)|\(Self.normalizeStem(stem))"
    }

    private func displayTitle(forModelID id: String) -> String {
        if let title = backend.presets.first(where: { $0.id == id })?.title, !title.isEmpty {
            return title
        }
        let cleaned = id
            .replacingOccurrences(of: "kirtan_", with: "aura_", options: .caseInsensitive)
            .replacingOccurrences(of: "_", with: " ")
        return cleaned.capitalized
    }

    nonisolated static func planOutputItems(
        hasStep2: Bool,
        saveStep1: Bool,
        step1Tracks: [AutomationTrackPlan],
        step2Further: [AutomationStep2TrackPlan],
        step2Passthrough: [AutomationStep2TrackPlan]
    ) -> [AutomationProgressItem] {
        var items: [AutomationProgressItem] = []

        func add(key: String, stage: Int, trackID: UUID?, modelID: String?, stem: String?, title: String) {
            let t = title.hasSuffix(".wav") ? title : title + ".wav"
            items.append(
                AutomationProgressItem(
                    semanticKey: key,
                    stage: stage,
                    trackID: trackID,
                    modelID: modelID,
                    stem: stem,
                    title: t,
                    status: .pending
                )
            )
        }

        if hasStep2 {
            for s2 in step2Passthrough {
                let name = Self.finalPassthroughName(s2)
                let title = saveStep1 ? "Step 1/\(name)" : name
                let key = Self.passthroughKey(trackID: s2.parentTrackID, modelID: s2.fromModelID, stem: s2.fromStem)
                add(key: key, stage: 1, trackID: s2.parentTrackID, modelID: s2.fromModelID, stem: s2.fromStem, title: title)
            }
            for s2 in step2Further {
                if saveStep1 {
                    let title = "Step 1/\(AutomationNaming.sanitize(s2.displayName)).wav"
                    let key = Self.step1ArchiveKey(parentID: s2.parentTrackID, modelID: s2.fromModelID, stem: s2.fromStem)
                    add(key: key, stage: 1, trackID: s2.parentTrackID, modelID: s2.fromModelID, stem: s2.fromStem, title: title)
                }
                let allStems = s2.stemSelections.values.flatMap { $0 }
                let distinctStemCount = max(1, Set(allStems).count)
                for (modelID, stems) in s2.stemSelections.sorted(by: { $0.key < $1.key }) {
                    for stem in stems.sorted() {
                        let name = AutomationNaming.finalFileName(shortOutputName: s2.shortOutputName, stem: stem, stemCount: distinctStemCount)
                        let title = saveStep1 ? "Step 2/\(name)" : name
                        let key = Self.step2Key(s2ID: s2.id, modelID: modelID, stem: stem)
                        add(key: key, stage: 2, trackID: s2.parentTrackID, modelID: modelID, stem: stem, title: title)
                    }
                }
            }
        } else {
            for track in step1Tracks {
                let pairs = track.selectedStemPairs
                let count = Set(pairs.map { $0.stem }).count
                for pair in pairs {
                    let name = AutomationNaming.finalFileName(
                        shortOutputName: track.shortOutputName,
                        stem: pair.stem,
                        stemCount: count
                    )
                    let key = Self.step1Key(trackID: track.id, modelID: pair.modelID, stem: pair.stem)
                    add(key: key, stage: 1, trackID: track.id, modelID: pair.modelID, stem: pair.stem, title: name)
                }
            }
        }
        return items
    }

    private func markProduced(
        _ store: AutomationWizardStore,
        key: String,
        path: String,
        title: String,
        unitStartedAt: Date? = nil,
        output: AutomationProducedOutput? = nil
    ) {
        guard FileManager.default.fileExists(atPath: path) else {
            return
        }
        store.runProgress.producedFiles.append(path)
        if let output {
            store.runProgress.producedOutputs.append(output)
        }
        let bare = title.hasSuffix(".wav") ? title : title + ".wav"
        let now = Date()
        if let idx = store.runProgress.items.firstIndex(where: {
            $0.semanticKey == key
        }) {
            let started = store.runProgress.items[idx].startedAt ?? unitStartedAt
            store.runProgress.items[idx].status = .done
            store.runProgress.items[idx].title = bare
            store.runProgress.items[idx].elapsedSeconds = elapsedSince(started, now: now)
            store.runProgress.items[idx].startedAt = nil
        } else {
            store.runProgress.items.append(
                AutomationProgressItem(
                    semanticKey: key,
                    title: bare,
                    status: .done,
                    elapsedSeconds: elapsedSince(unitStartedAt, now: now)
                )
            )
        }
    }

    private func markItemRunning(_ store: AutomationWizardStore, key: String) {
        guard !key.isEmpty else { return }
        if let idx = store.runProgress.items.firstIndex(where: {
            $0.semanticKey == key && ($0.status == .pending || $0.status == .step1Done)
        }) {
            store.runProgress.items[idx].status = .running
            store.runProgress.items[idx].startedAt = Date()
        }
    }

    private func markItemFailed(_ store: AutomationWizardStore, key: String) {
        guard !key.isEmpty else { return }
        let now = Date()
        if let idx = store.runProgress.items.firstIndex(where: {
            $0.semanticKey == key && $0.status != .done
        }) {
            let started = store.runProgress.items[idx].startedAt
            store.runProgress.items[idx].status = .failed
            store.runProgress.items[idx].elapsedSeconds = elapsedSince(started, now: now)
            store.runProgress.items[idx].startedAt = nil
        }
    }

    private func markStep1Done(_ store: AutomationWizardStore, parentTrackID: UUID, modelID: String, stem: String, unitStartedAt: Date? = nil) {
        let now = Date()
        let norm = Self.normalizeStem(stem)
        for s2 in store.job.step2Tracks where s2.parentTrackID == parentTrackID && s2.fromModelID == modelID && Self.normalizeStem(s2.fromStem) == norm {
            for idx in store.runProgress.items.indices {
                if store.runProgress.items[idx].semanticKey.starts(with: "step2|\(s2.id.uuidString)|") {
                    store.runProgress.items[idx].status = .step1Done
                    let started = store.runProgress.items[idx].startedAt ?? unitStartedAt
                    store.runProgress.items[idx].step1ElapsedSeconds = elapsedSince(started, now: now)
                    store.runProgress.items[idx].startedAt = nil
                }
            }
        }
    }

    private func markStep2ItemsFailed(store: AutomationWizardStore, parentTrackID: UUID, modelID: String? = nil, stem: String? = nil) {
        let norm = stem.map { Self.normalizeStem($0) }
        for s2 in store.job.step2Tracks where s2.parentTrackID == parentTrackID {
            if let modelID, s2.fromModelID != modelID { continue }
            if let norm, Self.normalizeStem(s2.fromStem) != norm { continue }
            markStep2ItemsFailed(store: store, s2ID: s2.id)
        }
    }

    private func markStep2ItemsFailed(store: AutomationWizardStore, s2ID: UUID) {
        let now = Date()
        for idx in store.runProgress.items.indices {
            let item = store.runProgress.items[idx]
            if item.semanticKey.starts(with: "step2|\(s2ID.uuidString)|") {
                if store.runProgress.items[idx].status != .done {
                    let started = store.runProgress.items[idx].startedAt
                    store.runProgress.items[idx].status = .failed
                    store.runProgress.items[idx].elapsedSeconds = elapsedSince(started, now: now)
                    store.runProgress.items[idx].startedAt = nil
                }
            }
        }
    }

    private func elapsedSince(_ started: Date?, now: Date = Date()) -> Double? {
        guard let started else { return nil }
        return max(0, now.timeIntervalSince(started))
    }

    private func finishSessionClock(_ store: AutomationWizardStore) {
        if store.runProgress.sessionFinishedAt == nil {
            store.runProgress.sessionFinishedAt = Date()
        }
    }


    private func intermediateKey(parentID: UUID, modelID: String, stem: String) -> String {
        "\(parentID.uuidString)|\(modelID)|\(Self.normalizeStem(stem))"
    }

    /// Prefer `preferred`; if it already exists in `dir`, append `_fallbackTag` before extension.
    private func uniqueName(preferred: String, in dir: URL, fallbackTag: String) -> String {
        let fm = FileManager.default
        let preferredURL = dir.appendingPathComponent(preferred)
        if !fm.fileExists(atPath: preferredURL.path) {
            return preferred
        }
        let base = (preferred as NSString).deletingPathExtension
        let ext = (preferred as NSString).pathExtension
        let tag = AutomationNaming.sanitize(fallbackTag)
        let alt = ext.isEmpty ? "\(base)_\(tag)" : "\(base)_\(tag).\(ext)"
        return alt
    }

    /// Find Step-1 file for a Step-2 row using exact parentID + modelID + stem only.
    private func resolveIntermediate(
        s2: AutomationStep2TrackPlan,
        map: [String: URL],
        outputs: [Step1StemOutput],
        dir: URL
    ) -> URL? {
        let fm = FileManager.default
        let exact = intermediateKey(parentID: s2.parentTrackID, modelID: s2.fromModelID, stem: s2.fromStem)
        if let u = map[exact], fm.fileExists(atPath: u.path) { return u }

        if let out = outputs.first(where: {
            $0.parentID == s2.parentTrackID && $0.modelID == s2.fromModelID && Self.normalizeStem($0.stem) == Self.normalizeStem(s2.fromStem)
                && fm.fileExists(atPath: $0.url.path)
        }) {
            return out.url
        }
        return nil
    }

    /// Ready MIX name for a Step-1 stem kept without further split.
    nonisolated static func finalPassthroughName(_ s2: AutomationStep2TrackPlan) -> String {
        var base = s2.shortOutputName.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty { base = s2.displayName }
        base = AutomationNaming.sanitize(base)
        if base.lowercased().hasSuffix(".wav") { return base }
        return base + ".wav"
    }

    private func matchStemIndexed(_ wanted: String, in files: [StemFile], modelID: String = "", excluding: Set<Int>) -> (Int, StemFile)? {
        for (idx, file) in files.enumerated() where !excluding.contains(idx) {
            if let match = matchSingle(wanted, against: file, modelID: modelID) {
                return (idx, match)
            }
        }
        return nil
    }

    private func matchSingle(_ wanted: String, against file: StemFile, modelID: String) -> StemFile? {
        if isAnvuewKaraoke(modelID) {
            let w = Self.baseStemID(wanted)
            if isLeadWanted(w) {
                let candidates = ["lead", "lead_vocal", "lead_vocals", "vocals", "vocal"]
                if candidates.contains(where: { Self.baseStemID(file.stem) == $0 }) { return file }
                return nil
            }
            if isBackWanted(w) {
                let candidates = ["back", "back_vocal", "back_vocals", "backing", "instrumental", "instrument", "inst", "other"]
                if candidates.contains(where: { Self.baseStemID(file.stem) == $0 }) { return file }
                return nil
            }
        }
        if file.stem.caseInsensitiveCompare(wanted) == .orderedSame { return file }
        let w = Self.baseStemID(wanted)
        if Self.baseStemID(file.stem) == w { return file }
        if stemAliasGroup(w) == stemAliasGroup(Self.baseStemID(file.stem)) { return file }
        return nil
    }

    private func isAnvuewKaraoke(_ modelID: String) -> Bool {
        let id = modelID.lowercased()
        return id.contains("karaoke_anvuew")
            || id.contains("lead_back_karaoke")
            || id.contains("karaoke_bs_roformer_anvuew")
    }

    private func isLeadWanted(_ id: String) -> Bool {
        ["lead", "lead_vocal", "lead_vocals", "leadvocal"].contains(id)
    }

    private func isBackWanted(_ id: String) -> Bool {
        ["back", "back_vocal", "back_vocals", "backing", "backing_vocals", "bgv"].contains(id)
    }

    nonisolated static func baseStemID(_ s: String) -> String {
        var n = s.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        if let range = n.range(of: #"_+\d+$"#, options: .regularExpression) {
            n.removeSubrange(range)
        }
        return n
    }

    nonisolated static func normalizeStem(_ s: String) -> String { Self.baseStemID(s) }

    private func stemAliasGroup(_ id: String) -> String {
        switch id {
        case "lead", "lead_vocal", "lead_vocals", "leadvocal", "leadvocals",
             "vocals", "vocal":
            return "vocals_lead"
        case "back", "back_vocal", "back_vocals", "backing", "backing_vocal", "backing_vocals",
             "bgv", "bg_vocals",
             "instrumental", "instruments", "inst", "instrument", "karaoke", "no_vocals":
            return "back_instrumental"
        case "other", "rest", "remainder":
            return "other"
        case "drums", "drum":
            return "drums"
        case "no_drums", "nodrums", "no drums":
            return "no_drums"
        case "bass", "bass_guitar":
            return "bass"
        case "kick", "kick_drum", "bd":
            return "kick"
        case "snare", "snare_drum", "sd":
            return "snare"
        default:
            if id.contains("lead") || id.contains("vocal") { return "vocals_lead" }
            if id.contains("back") || id.contains("backing") || id.contains("instrument") {
                return "back_instrumental"
            }
            if id.contains("drum") { return "drums" }
            return id
        }
    }

    /// Safely publish using atomic link/copy + rename. Never overwrite an existing destination file.
    nonisolated static func publishSafely(from: URL, to: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: to.path) {
            throw AutomationRunnerError.destinationCollision(to.path)
        }
        let destDir = to.deletingLastPathComponent()
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        let tempURL = destDir.appendingPathComponent(".\(to.lastPathComponent).tmp.\(UUID().uuidString)")
        do {
            try fm.linkItem(at: from, to: tempURL)
        } catch {
            try fm.copyItem(at: from, to: tempURL)
        }
        if fm.fileExists(atPath: to.path) {
            try? fm.removeItem(at: tempURL)
            throw AutomationRunnerError.destinationCollision(to.path)
        }
        do {
            try fm.moveItem(at: tempURL, to: to)
        } catch {
            try? fm.removeItem(at: tempURL)
            throw error
        }
    }
}

enum AutomationRunnerError: LocalizedError {
    case validation(String)
    case destinationCollision(String)

    var errorDescription: String? {
        switch self {
        case .validation(let m): return m
        case .destinationCollision(let path): return "Destination file already exists: \(path)"
        }
    }
}
