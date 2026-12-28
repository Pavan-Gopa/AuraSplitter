import Foundation
import Network

enum BackendClientError: Error, LocalizedError, Equatable {
    case notRunning
    case launchFailed(String)
    case invalidResponse(String)
    case backend(String)
    case timeout
    case cancelled
    case needsRecovery
    case busy

    var errorDescription: String? {
        switch self {
        case .notRunning:
            return "Backend is not running."
        case .launchFailed(let message):
            return message
        case .invalidResponse(let message):
            return "Invalid backend response: \(message)"
        case .backend(let message):
            return message
        case .timeout:
            return "Backend startup timed out."
        case .cancelled:
            return "Operation cancelled."
        case .needsRecovery:
            return "Worker recovery required."
        case .busy:
            return "Backend is busy."
        }
    }
}

@MainActor
final class BackendClient: ObservableObject {
    @Published var isReady = false
    @Published var isProcessing = false
    @Published var isCancelling = false
    @Published var progress: Double = 0
    @Published var currentStage = "Backend stopped"
    @Published var statusLine = "Not started"
    @Published var errorMessage: String?
    @Published var backendLog = ""
    @Published var presets: [SeparationPreset] = []
    @Published var models: [SeparatorModel] = []
    @Published var runtimeStats: RuntimeSnapshot?
    @Published var modelCache: ModelCache?
    @Published var lastSummary: SeparationSummary?
    @Published var renderEstimate: RenderEstimate?
    @Published var backendLogPath: String?
    @Published var previewProgress: AudioPreviewProgress?

    private var process: Process?
    private var connection: NWConnection?
    var inputPipe: Pipe?
    var cancelTimeoutNanoseconds: UInt64 = 2_000_000_000
    private var outputBuffer = ""
    var pendingRequests: [String: CheckedContinuation<[String: Any], Error>] = [:]
    private var requestCounter = 0
    private var telemetryTask: Task<Void, Never>?
    private var isTelemetryRequestInFlight = false
    private var backendPaths: BackendPaths?
    private let networkQueue = DispatchQueue(label: "AuraSplitter.BackendConnection")
    private var analysisProgressSinks: [String: ([String: Any]) -> Void] = [:]
    /// Serializes start / cancel-restart / manual restart so they cannot thrash the TCP port.
    private var isPerformingBackendLifecycle = false
    /// Set when the active NWConnection fails; aborts waitUntilReady early.
    private var connectionFailure: Error?
    private var lastProgressUpdate = Date.distantPast
    private let progressThrottleInterval: TimeInterval = 0.15
    private(set) var lifecycleVersion: Int?
    private(set) var serverInstanceID: String?
    private(set) var workerGeneration: Int?
    private(set) var workerState: String?
    private(set) var backendPID: Int?
    private(set) var backendParentPID: Int?
    var tcpListenPIDResolver: (String, Int) -> Int? = BackendClient.defaultTCPListenPIDResolver
    var processTerminator: (Int) -> Void = { pid in kill(pid_t(pid), SIGTERM) }
    private var connectionGeneration = 0
    private var activeRequestID: String?
    var cancelledRequestIDs = Set<String>()
    private var activeRecoveryTask: Task<[String: Any], Error>?

    var isBusy: Bool {
        isProcessing || isCancelling || isPerformingBackendLifecycle
    }

    var modelSetupMessage: String? {
        guard isProcessing else { return nil }
        if currentStage.contains("Downloading and converting model for MLX") ||
            currentStage.contains("Converting model for MLX") {
            return currentStage
        }
        return nil
    }

    func start() async throws {
        if isReady { return }

        let paths = resolveBackendPaths()
        backendPaths = paths
        if let tcpPort = paths.tcpPort {
            try await ensureTCPBackendRunning(paths: paths, port: tcpPort, forceRelaunch: false)
            return
        }

        guard FileManager.default.fileExists(atPath: paths.python) else {
            throw BackendClientError.launchFailed("Python not found at \(paths.python). Run script/setup_backend.sh first.")
        }
        guard FileManager.default.fileExists(atPath: paths.server) else {
            throw BackendClientError.launchFailed("Backend server not found at \(paths.server).")
        }
        guard FileManager.default.fileExists(atPath: paths.backendLauncher) else {
            throw BackendClientError.launchFailed("Backend launcher not found at \(paths.backendLauncher).")
        }

        currentStage = "Starting backend"
        statusLine = "Launching Python backend"
        try? FileManager.default.createDirectory(
            at: URL(fileURLWithPath: paths.runtimeDir),
            withIntermediateDirectories: true
        )

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [paths.backendLauncher]
        proc.currentDirectoryURL = URL(fileURLWithPath: paths.runtimeDir)

        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONUNBUFFERED"] = "1"
        environment["PYTHONPATH"] = paths.pythonPath
        environment["KIRTAN_SPLITTER_PROJECT_ROOT"] = paths.projectRoot
        environment["KIRTAN_SPLITTER_PYTHON"] = paths.python
        environment["KIRTAN_SPLITTER_BACKEND_SERVER"] = paths.server
        environment["KIRTAN_SPLITTER_MODEL_DIR"] = paths.modelDir
        environment["KIRTAN_SPLITTER_LOG_FILE"] = paths.logFile
        if let ffmpeg = paths.ffmpeg {
            environment["KIRTAN_SPLITTER_FFMPEG"] = ffmpeg
            environment["PATH"] = URL(fileURLWithPath: ffmpeg).deletingLastPathComponent().path + ":" + (environment["PATH"] ?? "")
        }
        if let ffprobe = paths.ffprobe {
            environment["KIRTAN_SPLITTER_FFPROBE"] = ffprobe
        }
        environment["MLX_USE_FAST_SDP"] = "1"
        proc.environment = environment

        connectionGeneration += 1
        let currentGen = connectionGeneration

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor [weak self] in
                guard let self, self.connectionGeneration == currentGen else { return }
                self.handleStdout(text, generation: currentGen)
            }
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor [weak self] in
                guard let self, self.connectionGeneration == currentGen else { return }
                self.appendLog(text)
            }
        }

        self.process = proc
        self.inputPipe = stdinPipe

        do {
            try proc.run()
        } catch {
            throw BackendClientError.launchFailed(error.localizedDescription)
        }

        do {
            try await waitUntilReady(timeoutSeconds: 30)
        } catch {
            proc.terminate()
            self.process = nil
            self.inputPipe = nil
            throw error
        }
        statusLine = "Backend ready"
        startTelemetryLoop()
    }

    /// Connect-only: assumes a backend is already listening on the port.
    private func connectTCPBackend(paths: BackendPaths, port: Int, timeoutSeconds: Double) async throws {
        guard let endpointPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw BackendClientError.launchFailed("Invalid backend TCP port: \(port)")
        }

        connectionGeneration += 1
        let currentGen = connectionGeneration

        connection?.cancel()
        connection = nil
        isReady = false
        backendPID = nil
        backendParentPID = nil
        lifecycleVersion = nil
        serverInstanceID = nil
        workerGeneration = nil
        workerState = nil
        connectionFailure = nil
        outputBuffer = ""
        currentStage = "Connecting backend"
        statusLine = "Connecting to local backend"

        let conn = NWConnection(host: NWEndpoint.Host(paths.tcpHost ?? "127.0.0.1"), port: endpointPort, using: .tcp)
        connection = conn
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self, self.connectionGeneration == currentGen else { return }
                if case .failed(let error) = state {
                    self.connectionFailure = error
                    self.appendLog("Backend connection failed: \(error.localizedDescription)\n")
                }
            }
        }
        conn.start(queue: networkQueue)
        receiveFromConnection(conn, generation: currentGen)

        do {
            try await waitUntilReady(timeoutSeconds: timeoutSeconds)
        } catch {
            conn.cancel()
            if connection === conn {
                connection = nil
            }
            throw error
        }
        statusLine = "Backend ready"
        startTelemetryLoop()
    }

    /// Single-flight start/restart for the detached TCP worker.
    private func ensureTCPBackendRunning(paths: BackendPaths, port: Int, forceRelaunch: Bool) async throws {
        if isPerformingBackendLifecycle {
            let waitStarted = Date()
            while isPerformingBackendLifecycle {
                if Date().timeIntervalSince(waitStarted) > 60 {
                    throw BackendClientError.timeout
                }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            if isReady { return }
        } else if isReady, !forceRelaunch {
            return
        }

        isPerformingBackendLifecycle = true
        defer { isPerformingBackendLifecycle = false }

        let host = paths.tcpHost ?? "127.0.0.1"
        telemetryTask?.cancel()
        telemetryTask = nil

        if forceRelaunch {
            currentStage = "Restarting backend"
            statusLine = "Stopping previous backend worker"
            isReady = false
            connection?.cancel()
            connection = nil

            if isTCPPortOpen(host: host, port: port) {
                await reclaimBackendListener(host: host, port: port, knownPID: backendPID)
            }

            try launchDetachedTCPBackend(paths: paths, port: port)
            try await waitForTCPPortToOpen(host: host, port: port, timeoutSeconds: 20.0)
            try await connectTCPBackend(paths: paths, port: port, timeoutSeconds: 20.0)
            errorMessage = nil
            return
        }

        let portOpen = isTCPPortOpen(host: host, port: port)
        if !portOpen {
            currentStage = "Starting backend"
            statusLine = "Launching backend worker"
            isReady = false
            connection?.cancel()
            connection = nil

            try launchDetachedTCPBackend(paths: paths, port: port)
            try await waitForTCPPortToOpen(host: host, port: port, timeoutSeconds: 20.0)
            try await connectTCPBackend(paths: paths, port: port, timeoutSeconds: 20.0)
            errorMessage = nil
            return
        }

        // Port is open: connect and wait for ready (short, ~2s).
        // If shouldAdoptExistingBackend is false, refuse: disconnect, reclaim listener, launchDetachedTCPBackend with --parent-pid of this app, reconnect.
        var adopted = false
        do {
            try await connectTCPBackend(paths: paths, port: port, timeoutSeconds: 2.0)
            let currentPid = Int(ProcessInfo.processInfo.processIdentifier)
            if Self.shouldAdoptExistingBackend(
                lifecycleVersion: self.lifecycleVersion,
                parentPid: self.backendParentPID,
                currentPid: currentPid
            ) {
                adopted = true
            }
        } catch {
            adopted = false
        }

        if adopted {
            errorMessage = nil
            return
        }

        currentStage = "Starting backend"
        statusLine = "Reclaiming backend worker"
        isReady = false
        connection?.cancel()
        connection = nil

        let stalePID = self.backendPID
        self.backendPID = nil
        self.backendParentPID = nil
        self.lifecycleVersion = nil

        await reclaimBackendListener(host: host, port: port, knownPID: stalePID)

        try launchDetachedTCPBackend(paths: paths, port: port)
        try await waitForTCPPortToOpen(host: host, port: port, timeoutSeconds: 20.0)
        try await connectTCPBackend(paths: paths, port: port, timeoutSeconds: 20.0)
        errorMessage = nil
    }

    func stop() {
        process?.terminate()
        connection?.cancel()
        process = nil
        connection = nil
        inputPipe = nil
        cancelPendingRequests(throwing: BackendClientError.cancelled)
        isReady = false
        backendPID = nil
        backendParentPID = nil
        lifecycleVersion = nil
        serverInstanceID = nil
        workerGeneration = nil
        workerState = nil
        isProcessing = false
        isCancelling = false
        statusLine = "Backend stopped"
        currentStage = "Backend stopped"
        telemetryTask?.cancel()
        telemetryTask = nil
    }

    func loadInitialData() async {
        do {
            presets = try await listPresets()
            models = try await listModels(limit: 500)
            runtimeStats = try await fetchRuntimeStats()
            modelCache = try await fetchModelCache()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func listPresets() async throws -> [SeparationPreset] {
        let result = try await sendRequest(method: "list_presets", params: [:])
        return try decodeArray(SeparationPreset.self, from: result, key: "presets")
    }

    func listModels(limit: Int = 120) async throws -> [SeparatorModel] {
        let result = try await sendRequest(method: "list_models", params: ["limit": limit])
        return try decodeArray(SeparatorModel.self, from: result, key: "models")
    }

    func fetchRuntimeStats() async throws -> RuntimeSnapshot {
        let result = try await sendRequest(method: "runtime_stats", params: [:])
        return try decodeObject(RuntimeSnapshot.self, from: result)
    }

    func fetchModelCache() async throws -> ModelCache {
        let result = try await sendRequest(method: "model_cache", params: [:])
        return try decodeObject(ModelCache.self, from: result)
    }

    func analyzeAudio(
        url: URL,
        busyTimeoutSeconds: Double = 60.0,
        busyPollIntervalNanoseconds: UInt64 = 200_000_000
    ) async throws -> AudioAnalysis {
        if LocalAudioAnalyzer.canAnalyzeLocally(url) {
            do {
                let analysis = try await Task.detached(priority: .userInitiated) {
                    try LocalAudioAnalyzer.analyze(url: url)
                }.value
                previewProgress = AudioPreviewProgress(completedWith: analysis)
                return analysis
            } catch {
                // Fall through to the backend progressive path.
            }
        }

        var activeRequestID = nextRequestID()
        let params: [String: Any] = [
            "path": url.path,
            "waveformPoints": AudioPreviewAnalysisResolution.waveformPoints,
            "spectrogramColumns": AudioPreviewAnalysisResolution.spectrogramColumns,
            "spectrogramBins": AudioPreviewAnalysisResolution.spectrogramBins,
            "binaryPayload": true,
            "progressive": true,
        ]

        let progress = AudioPreviewProgress(path: url.path)
        previewProgress = progress
        analysisProgressSinks[activeRequestID] = { [weak self] message in
            self?.applyAnalysisProgress(message)
        }
        defer {
            analysisProgressSinks.removeValue(forKey: activeRequestID)
            previewProgress?.phase = .complete
            previewProgress?.isSpectrogramLoading = false
        }

        var result: [String: Any]
        do {
            result = try await sendRequest(method: "analyze_audio", params: params, requestID: activeRequestID)
        } catch BackendClientError.busy {
            if isCancelling || Task.isCancelled {
                throw BackendClientError.cancelled
            }
            let start = Date()
            while true {
                if Date().timeIntervalSince(start) >= busyTimeoutSeconds {
                    throw BackendClientError.busy
                }
                do {
                    try await Task.sleep(nanoseconds: busyPollIntervalNanoseconds)
                } catch {
                    throw BackendClientError.cancelled
                }
                if isCancelling || Task.isCancelled {
                    throw BackendClientError.cancelled
                }
                analysisProgressSinks.removeValue(forKey: activeRequestID)
                let retryRequestID = nextRequestID()
                activeRequestID = retryRequestID
                analysisProgressSinks[retryRequestID] = { [weak self] message in
                    self?.applyAnalysisProgress(message)
                }
                do {
                    result = try await sendRequest(method: "analyze_audio", params: params, requestID: retryRequestID)
                    break
                } catch BackendClientError.busy {
                    continue
                } catch is CancellationError {
                    throw BackendClientError.cancelled
                }
            }
        }
        var analysis = try decodeObject(AudioAnalysis.self, from: result)
        if let payloadPath = analysis.binaryPayloadPath {
            let payload = try AudioAnalysis.readKsbin(at: URL(fileURLWithPath: payloadPath))
            analysis.waveformPeaks = payload.waveformPeaks
            analysis.spectrogram = payload.spectrogram
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: payloadPath))
        }
        previewProgress = AudioPreviewProgress(completedWith: analysis)
        return analysis
    }

    private func applyAnalysisProgress(_ message: [String: Any]) {
        guard var progress = previewProgress else { return }
        let payload = message["result"] as? [String: Any] ?? [:]
        let phase = payload["phase"] as? String ?? ""
        switch phase {
        case "waveform_preview":
            progress.phase = .waveformPreview
            if let waveform = payload["waveformPeaks"] as? [Double] {
                progress.previewWaveform = waveform
            }
            progress.durationSeconds = payload["durationSeconds"] as? Double ?? progress.durationSeconds
            progress.channels = payload["channels"] as? Int ?? progress.channels
            progress.sampleRate = payload["sampleRate"] as? Int ?? progress.sampleRate
            progress.peakDb = payload["peakDb"] as? Double ?? progress.peakDb
            progress.clipped = payload["clipped"] as? Bool ?? progress.clipped
        case "waveform_full":
            progress.phase = .waveformFull
            if let path = payload["binaryPayloadPath"] as? String,
               let payload = try? AudioAnalysis.readKsbin(at: URL(fileURLWithPath: path)) {
                progress.fullWaveform = payload.waveformPeaks
                try? FileManager.default.removeItem(at: URL(fileURLWithPath: path))
            }
        case "spectrogram_chunk":
            progress.phase = .spectrogramChunking
            if let path = payload["binaryPayloadPath"] as? String,
               let chunk = try? AudioAnalysis.readKsbin(at: URL(fileURLWithPath: path)) {
                let spec = chunk.spectrogram
                let start = payload["columnsStart"] as? Int ?? 0
                let totalColumns = payload["totalColumns"] as? Int ?? spec.columns
                let totalBins = payload["bins"] as? Int ?? spec.bins
                progress.applySpectrogramChunk(spec, columnsStart: start, totalColumns: totalColumns, totalBins: totalBins)
                try? FileManager.default.removeItem(at: URL(fileURLWithPath: path))
            }
        default:
            break
        }
        previewProgress = progress
    }

    func deleteModelCacheItem(_ item: ModelCacheItem) async {
        guard !isProcessing else { return }
        do {
            let result = try await sendRequest(method: "delete_model_cache_item", params: ["path": item.path])
            modelCache = try decodeObject(ModelCache.self, from: result)
            runtimeStats = try? await fetchRuntimeStats()
            statusLine = "Deleted \(item.filename)"
        } catch {
            errorMessage = error.localizedDescription
            appendLog("Model cache delete failed: \(error.localizedDescription)\n")
        }
    }

    func deleteModelGroupSource(_ group: ModelCacheGroup) async {
        guard !isProcessing else { return }
        do {
            let result = try await sendRequest(method: "delete_model_group_source", params: ["groupID": group.id])
            modelCache = try decodeObject(ModelCache.self, from: result)
            runtimeStats = try? await fetchRuntimeStats()
            statusLine = "Deleted source for \(group.displayName)"
        } catch {
            errorMessage = error.localizedDescription
            appendLog("Model source delete failed: \(error.localizedDescription)\n")
        }
    }

    func deleteModelGroup(_ group: ModelCacheGroup) async {
        guard !isProcessing else { return }
        do {
            let result = try await sendRequest(method: "delete_model_group", params: ["groupID": group.id])
            modelCache = try decodeObject(ModelCache.self, from: result)
            models = (try? await listModels(limit: 120)) ?? models
            runtimeStats = try? await fetchRuntimeStats()
            statusLine = "Removed cached model \(group.displayName)"
        } catch {
            errorMessage = error.localizedDescription
            appendLog("Model group delete failed: \(error.localizedDescription)\n")
        }
    }

    func clearModelCache() async {
        guard !isProcessing else { return }
        do {
            _ = try await sendRequest(method: "clear_cache", params: [:])
            runtimeStats = try? await fetchRuntimeStats()
            statusLine = "Unloaded hot model from GPU memory"
        } catch {
            errorMessage = error.localizedDescription
            appendLog("Clear model cache failed: \(error.localizedDescription)\n")
        }
    }

    func manualEnsemble(
        inputPaths: [String],
        weights: [Double],
        method: String,
        outputDirectory: URL,
        outputName: String,
        outputFormat: String,
        flacCompressionLevel: Int
    ) async throws -> SeparationSummary {
        guard !isCancelling else {
            throw BackendClientError.cancelled
        }
        isProcessing = true
        isCancelling = false
        progress = 0
        currentStage = "Blending stems"
        statusLine = "Running manual ensemble"
        defer { isProcessing = false }

        let params: [String: Any] = [
            "inputPaths": inputPaths,
            "weights": weights,
            "method": method,
            "outputDir": outputDirectory.path,
            "outputName": outputName,
            "outputFormat": outputFormat,
            "flacCompressionLevel": flacCompressionLevel,
        ]
        let requestID = nextRequestID()
        let result = try await withTaskCancellationHandler {
            try await sendRequest(method: "manual_ensemble", params: params, requestID: requestID)
        } onCancel: {
            Task { @MainActor [weak self] in
                await self?.cancelCurrentOperation()
            }
        }
        let summary = try decodeObject(SeparationSummary.self, from: result)
        progress = 1
        currentStage = "Complete"
        statusLine = "Done · Manual Ensemble"
        lastSummary = summary
        if let cache = summary.modelCache {
            modelCache = cache
        }
        return summary
    }

    func clearBackendLog() {
        backendLog = ""
        guard let backendLogPath else { return }
        try? "".write(toFile: backendLogPath, atomically: true, encoding: .utf8)
    }

    @discardableResult
    func fetchRenderEstimate(
        inputURL: URL,
        durationSeconds: Double?,
        settings: SeparationSettings,
        processPreset: ProcessSettingsPreset?
    ) async throws -> RenderEstimate {
        let isDirty = processPreset?.isDirty(settings: settings) ?? true
        let presetTitle = isDirty ? "Custom" : (processPreset?.title ?? "Default")
        let presetID = isDirty ? "custom" : (processPreset?.id ?? "builtin.default")

        var params: [String: Any] = [
            "inputPath": inputURL.path,
            "preset": settings.presetID,
            "processPresetID": presetID,
            "processPresetTitle": presetTitle,
            "mdxcSegmentSize": settings.mdxcSegmentSize,
            "mdxcOverlap": settings.mdxcOverlap,
            "quality": settings.effectiveQuality.parameters,
            "mdxcBatchSize": settings.mdxcBatchSize,
            "chunkDuration": settings.chunkDuration,
            "speedMode": settings.speedMode,
            "performanceFlags": settings.performanceFlags,
        ]
        if let modelOverride = settings.modelOverride, !modelOverride.isEmpty {
            params["modelFilename"] = modelOverride
        }
        if let durationSeconds, durationSeconds > 0 {
            params["durationSeconds"] = durationSeconds
        }
        if let gpuCoreCount = runtimeStats?.gpu.gpuCoreCount {
            params["gpuCoreCount"] = gpuCoreCount
        }

        let result = try await sendRequest(method: "render_estimate", params: params)
        let estimate = try decodeObject(RenderEstimate.self, from: result)
        renderEstimate = estimate
        return estimate
    }

    private func sendSeparateRequest(params: [String: Any], requestID: String) async throws -> [String: Any] {
        activeRequestID = requestID
        defer {
            if activeRequestID == requestID {
                activeRequestID = nil
            }
        }
        return try await withTaskCancellationHandler {
            try await sendRequest(method: "separate", params: params, requestID: requestID)
        } onCancel: {
            Task { @MainActor [weak self] in
                await self?.cancelCurrentOperation()
            }
        }
    }

    func separate(
        inputURL: URL,
        outputDirectory: URL,
        settings: SeparationSettings,
        processPreset: ProcessSettingsPreset?,
        audition: Bool = false,
        busyTimeoutSeconds: Double = 15.0,
        busyPollIntervalNanoseconds: UInt64 = 200_000_000
    ) async throws -> SeparationSummary {
        guard !isCancelling else {
            throw BackendClientError.cancelled
        }

        isProcessing = true
        isCancelling = false
        progress = 0
        currentStage = "Preparing"
        statusLine = "Starting separation"
        defer {
            isProcessing = false
        }

        if isCancelling || Task.isCancelled {
            throw BackendClientError.cancelled
        }

        if activeRecoveryTask != nil {
            currentStage = "Recovering worker"
            statusLine = "Restarting worker…"
            do {
                _ = try await recoverWorker(updateStage: true)
            } catch is CancellationError {
                currentStage = "Cancelled"
                statusLine = "Cancelled by user"
                throw BackendClientError.cancelled
            }
        }

        if isCancelling || Task.isCancelled {
            throw BackendClientError.cancelled
        }

        let isDirty = processPreset?.isDirty(settings: settings) ?? true
        let presetTitle = isDirty ? "Custom" : (processPreset?.title ?? "Default")
        let presetID = isDirty ? "custom" : (processPreset?.id ?? "builtin.default")

        var params: [String: Any] = [
            "inputPath": inputURL.path,
            "outputDir": outputDirectory.path,
            "preset": settings.presetID,
            "outputFormat": settings.outputFormat,
            "flacCompressionLevel": settings.flacCompressionLevel,
            "speedMode": settings.speedMode,
            "mdxcSegmentSize": settings.mdxcSegmentSize,
            "mdxcOverlap": settings.mdxcOverlap,
            "quality": settings.effectiveQuality.parameters,
            "mdxcBatchSize": settings.mdxcBatchSize,
            "mdxcOverrideModelSegmentSize": settings.effectiveMDXCOverrideModelSegmentSize,
            "saveConvertedSafetensors": settings.saveConvertedSafetensors,
            "performanceFlags": settings.performanceFlags,
            "processPresetID": presetID,
            "processPresetTitle": presetTitle,
        ]
        if let modelOverride = settings.modelOverride, !modelOverride.isEmpty {
            params["modelFilename"] = modelOverride
        }
        if let chunkDuration = settings.chunkDurationForBackend {
            params["chunkDuration"] = chunkDuration
        }

        let initialRequestID = nextRequestID()
        var result: [String: Any]
        do {
            result = try await sendSeparateRequest(params: params, requestID: initialRequestID)
        } catch BackendClientError.cancelled {
            currentStage = "Cancelled"
            statusLine = "Cancelled by user"
            throw BackendClientError.cancelled
        } catch BackendClientError.needsRecovery {
            if isCancelling || Task.isCancelled {
                currentStage = "Cancelled"
                statusLine = "Cancelled by user"
                throw BackendClientError.cancelled
            }
            currentStage = "Recovering worker"
            statusLine = "Restarting worker…"
            do {
                _ = try await recoverWorker(updateStage: true)
            } catch is CancellationError {
                currentStage = "Cancelled"
                statusLine = "Cancelled by user"
                throw BackendClientError.cancelled
            }
            if isCancelling || Task.isCancelled {
                currentStage = "Cancelled"
                statusLine = "Cancelled by user"
                throw BackendClientError.cancelled
            }
            let retryRequestID = nextRequestID()
            do {
                result = try await sendSeparateRequest(params: params, requestID: retryRequestID)
            } catch BackendClientError.cancelled {
                currentStage = "Cancelled"
                statusLine = "Cancelled by user"
                throw BackendClientError.cancelled
            } catch is CancellationError {
                currentStage = "Cancelled"
                statusLine = "Cancelled by user"
                throw BackendClientError.cancelled
            }
        } catch BackendClientError.busy {
            if isCancelling || Task.isCancelled {
                currentStage = "Cancelled"
                statusLine = "Cancelled by user"
                throw BackendClientError.cancelled
            }
            let start = Date()
            while true {
                if Date().timeIntervalSince(start) >= busyTimeoutSeconds {
                    throw BackendClientError.busy
                }
                do {
                    try await Task.sleep(nanoseconds: busyPollIntervalNanoseconds)
                } catch {
                    currentStage = "Cancelled"
                    statusLine = "Cancelled by user"
                    throw BackendClientError.cancelled
                }
                if isCancelling || Task.isCancelled {
                    currentStage = "Cancelled"
                    statusLine = "Cancelled by user"
                    throw BackendClientError.cancelled
                }
                let retryRequestID = nextRequestID()
                do {
                    result = try await sendSeparateRequest(params: params, requestID: retryRequestID)
                    break
                } catch BackendClientError.busy {
                    continue
                } catch BackendClientError.cancelled {
                    currentStage = "Cancelled"
                    statusLine = "Cancelled by user"
                    throw BackendClientError.cancelled
                } catch is CancellationError {
                    currentStage = "Cancelled"
                    statusLine = "Cancelled by user"
                    throw BackendClientError.cancelled
                }
            }
        }
        let summary = try decodeObject(SeparationSummary.self, from: result)
        progress = 1
        currentStage = "Complete"
        let report = LastRunReport(summary: summary)
        statusLine = "Done · \(report.statusLineSummary)"
        if !audition { lastSummary = summary }
        if let cache = summary.modelCache {
            modelCache = cache
        } else {
            modelCache = try? await fetchModelCache()
        }
        if audition { return summary }
        presets = (try? await listPresets()) ?? presets
        _ = try? await fetchRenderEstimate(
            inputURL: inputURL,
            durationSeconds: nil,
            settings: settings,
            processPreset: processPreset
        )
        return summary
    }

    func cancelCurrentOperation() async {
        guard !isCancelling else { return }
        guard isProcessing || !pendingRequests.isEmpty else { return }

        let paths = backendPaths ?? resolveBackendPaths()
        backendPaths = paths
        isCancelling = true
        errorMessage = nil
        currentStage = "Cancelling"
        statusLine = "Cancelling current operation"

        let targetID = activeRequestID
        var cancelParams: [String: Any] = ["reason": "User cancelled operation"]
        if let targetID {
            cancelParams["targetRequestID"] = targetID
        }

        let cancelRequestID = nextRequestID()
        var cancelAcked = false

        let timeoutNanos = cancelTimeoutNanoseconds
        let timeoutTask = Task { [weak self] in
            guard (try? await Task.sleep(nanoseconds: timeoutNanos)) != nil else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                if let continuation = self.pendingRequests.removeValue(forKey: cancelRequestID) {
                    continuation.resume(throwing: BackendClientError.timeout)
                }
            }
        }

        do {
            let resp = try await sendRequest(method: "cancel", params: cancelParams, requestID: cancelRequestID)
            timeoutTask.cancel()
            if let status = resp["status"] as? String, status == "cancelling" {
                cancelAcked = true
            }
        } catch {
            timeoutTask.cancel()
            if let continuation = pendingRequests.removeValue(forKey: cancelRequestID) {
                continuation.resume(throwing: error)
            }
            appendLog("Backend cancel request failed: \(error.localizedDescription)\n")
        }
        guard isCancelling else { return }

        if cancelAcked {
            if let targetID {
                cancelledRequestIDs.insert(targetID)
                if let continuation = pendingRequests.removeValue(forKey: targetID) {
                    continuation.resume(throwing: BackendClientError.cancelled)
                }
            } else {
                cancelPendingRequests(throwing: BackendClientError.cancelled)
            }
            isProcessing = false
            currentStage = "Cancelled"
            statusLine = "Cancelled by user"
            isCancelling = false

            Task { [weak self] in
                guard let self else { return }
                _ = try? await self.recoverWorker()
            }
            return
        }

        // Timeout, send failure, or unacknowledged:
        // Resume pending as BackendClientError.cancelled (not backend(NWError)),
        // isCancelling=false, isProcessing=false, then forceRelaunch (reclaim+own worker)
        // so the next Start is not stuck on the dead listener.
        if let targetID {
            cancelledRequestIDs.insert(targetID)
        }
        cancelPendingRequests(throwing: BackendClientError.cancelled)
        isProcessing = false
        isCancelling = false
        currentStage = "Cancelled"
        statusLine = "Cancelled by user"
        connection?.cancel()
        connection = nil
        isReady = false

        if let port = paths.tcpPort {
            Task { [weak self] in
                guard let self else { return }
                try? await self.ensureTCPBackendRunning(paths: paths, port: port, forceRelaunch: true)
            }
        }
    }

    @discardableResult
    func recoverWorker(
        timeoutSeconds: Double = 40.0,
        pollIntervalNanoseconds: UInt64 = 200_000_000,
        updateStage: Bool = false
    ) async throws -> [String: Any] {
        if let existing = activeRecoveryTask {
            return try await withTaskCancellationHandler {
                try await existing.value
            } onCancel: {
                existing.cancel()
            }
        }
        let task = Task { @MainActor [weak self] () -> [String: Any] in
            guard let self else { throw BackendClientError.notRunning }
            defer { self.activeRecoveryTask = nil }
            return try await self.performWorkerRecovery(
                timeoutSeconds: timeoutSeconds,
                pollIntervalNanoseconds: pollIntervalNanoseconds,
                updateStage: updateStage
            )
        }
        activeRecoveryTask = task
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func performWorkerRecovery(
        timeoutSeconds: Double,
        pollIntervalNanoseconds: UInt64,
        updateStage: Bool
    ) async throws -> [String: Any] {
        let start = Date()
        while true {
            if isCancelling || Task.isCancelled {
                throw BackendClientError.cancelled
            }
            do {
                if updateStage {
                    currentStage = "Recovering worker"
                    statusLine = "Restarting worker…"
                }
                let resp = try await sendRequest(method: "recover_worker", params: [:])
                if let gen = resp["workerGeneration"] as? Int {
                    workerGeneration = gen
                }
                if let state = resp["workerState"] as? String {
                    workerState = state
                }
                isReady = true
                if updateStage {
                    currentStage = "Ready"
                    statusLine = "Backend ready."
                }
                return resp
            } catch BackendClientError.busy {
                if Date().timeIntervalSince(start) >= timeoutSeconds {
                    throw BackendClientError.timeout
                }
                try await Task.sleep(nanoseconds: pollIntervalNanoseconds)
            }
        }
    }

    func restartBackend() async {
        if isCancelling, isPerformingBackendLifecycle { return }
        if isProcessing { return }

        let paths = backendPaths ?? resolveBackendPaths()
        backendPaths = paths
        errorMessage = nil

        if isReady && lifecycleVersion != nil {
            currentStage = "Recovering worker"
            statusLine = "Restarting worker…"
            do {
                let resp = try await sendRequest(method: "recover_worker", params: [:])
                if let gen = resp["workerGeneration"] as? Int {
                    workerGeneration = gen
                }
                isReady = true
                currentStage = "Ready"
                statusLine = "Backend ready."
                await loadInitialData()
                return
            } catch {
                errorMessage = "Worker recovery failed: \(error.localizedDescription)"
                currentStage = "Backend stopped"
                statusLine = "Backend recovery failed"
                return
            }
        }

        if isReady && lifecycleVersion == nil {
            statusLine = "Restart required"
            errorMessage = "Restart required: legacy backend does not support in-place recovery"
            return
        }

        currentStage = "Starting backend"
        statusLine = "Launching backend worker"
        isReady = false
        cancelPendingRequests(throwing: BackendClientError.cancelled)
        connection?.cancel()
        connection = nil
        outputBuffer = ""

        do {
            if let port = paths.tcpPort {
                try await ensureTCPBackendRunning(paths: paths, port: port, forceRelaunch: false)
            } else {
                process?.terminate()
                process = nil
                try await start()
            }
            await loadInitialData()
            currentStage = "Ready"
            statusLine = "Backend ready."
            errorMessage = nil
        } catch {
            errorMessage = "Backend restart failed: \(error.localizedDescription)"
            currentStage = "Backend stopped"
            statusLine = "Backend restart failed"
        }
    }

    func sendRequest(method: String, params: [String: Any], requestID explicitRequestID: String? = nil) async throws -> [String: Any] {
        guard isReady, inputPipe != nil || connection != nil else {
            throw BackendClientError.notRunning
        }

        let requestID = explicitRequestID ?? nextRequestID()
        let request: [String: Any] = ["id": requestID, "method": method, "params": params]
        let data = try JSONSerialization.data(withJSONObject: request)

        return try await withTaskCancellationHandler(
            operation: {
                if Task.isCancelled {
                    throw BackendClientError.cancelled
                }
                return try await withCheckedThrowingContinuation { continuation in
                    if Task.isCancelled {
                        continuation.resume(throwing: BackendClientError.cancelled)
                        return
                    }
                    self.pendingRequests[requestID] = continuation

                    var line = data
                    line.append(contentsOf: "\n".utf8)
                    if let pipe = self.inputPipe {
                        pipe.fileHandleForWriting.write(line)
                    } else if let connection = self.connection {
                        let currentGen = self.connectionGeneration
                        connection.send(content: line, completion: .contentProcessed { [weak self] error in
                            guard let error else { return }
                            Task { @MainActor [weak self] in
                                guard let self, self.connectionGeneration == currentGen else { return }
                                if let continuation = self.pendingRequests.removeValue(forKey: requestID) {
                                    continuation.resume(throwing: BackendClientError.backend(error.localizedDescription))
                                }
                            }
                        })
                    }
                }
            },
            onCancel: {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let continuation = self.pendingRequests.removeValue(forKey: requestID) {
                        continuation.resume(throwing: BackendClientError.cancelled)
                    }
                }
            }
        )
    }

    private func launchDetachedTCPBackend(paths: BackendPaths, port: Int) throws {
        guard FileManager.default.fileExists(atPath: paths.python) else {
            throw BackendClientError.launchFailed("Python not found at \(paths.python).")
        }
        guard FileManager.default.fileExists(atPath: paths.server) else {
            throw BackendClientError.launchFailed("Backend server not found at \(paths.server).")
        }

        let logURL = URL(fileURLWithPath: paths.logFile)
        try? FileManager.default.createDirectory(
            at: logURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        var environment = [
            "PYTHONUNBUFFERED=1",
            "PYTHONPATH=\(paths.pythonPath)",
            "KIRTAN_SPLITTER_MODEL_DIR=\(paths.modelDir)",
            "KIRTAN_SPLITTER_LOG_FILE=\(paths.logFile)",
            "MLX_USE_FAST_SDP=1",
        ]
        if let ffmpeg = paths.ffmpeg {
            environment.append("KIRTAN_SPLITTER_FFMPEG=\(ffmpeg)")
            let toolDirectory = URL(fileURLWithPath: ffmpeg).deletingLastPathComponent().path
            environment.append("PATH=\(toolDirectory):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin")
        }
        if let ffprobe = paths.ffprobe {
            environment.append("KIRTAN_SPLITTER_FFPROBE=\(ffprobe)")
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        proc.arguments = [
            "-MPOSIX=setsid",
            "-e",
            "exit 0 if fork; setsid(); exec @ARGV or die $!",
            "/usr/bin/env",
        ] + environment + [
            paths.python,
            paths.server,
            "--model-dir",
            paths.modelDir,
            "--log-file",
            paths.logFile,
            "--tcp-host",
            paths.tcpHost ?? "127.0.0.1",
            "--tcp-port",
            "\(port)",
            "--parent-pid",
            "\(ProcessInfo.processInfo.processIdentifier)",
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            throw BackendClientError.launchFailed("Backend launcher exited with status \(proc.terminationStatus).")
        }
    }

    static func isLoopbackHost(_ host: String) -> Bool {
        let normalized = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized == "127.0.0.1" || normalized == "localhost" || normalized == "::1" || normalized == "::ffff:127.0.0.1"
    }

    static func shouldAdoptExistingBackend(
        lifecycleVersion: Int?,
        parentPid: Int?,
        currentPid: Int
    ) -> Bool {
        guard lifecycleVersion != nil else { return false }
        guard let parentPid else { return false }
        return parentPid == currentPid
    }

    static func defaultTCPListenPIDResolver(host: String, port: Int) -> Int? {
        guard isLoopbackHost(host) else { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        proc.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-t"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            guard let output = String(data: data, encoding: .utf8) else { return nil }
            let appPID = Int(ProcessInfo.processInfo.processIdentifier)
            let pids = output
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .compactMap { Int($0) }
                .filter { $0 > 0 && $0 != appPID }
            let uniquePids = Array(Set(pids))
            guard uniquePids.count == 1, let uniquePID = uniquePids.first else {
                return nil
            }
            return uniquePID
        } catch {
            return nil
        }
    }

    func reclaimBackendListener(host: String, port: Int, knownPID: Int?) async {
        let appPID = Int(ProcessInfo.processInfo.processIdentifier)
        var targetPID: Int? = nil

        if let knownPID, knownPID > 0, knownPID != appPID {
            targetPID = knownPID
        } else if Self.isLoopbackHost(host) {
            if let resolvedPID = tcpListenPIDResolver(host, port), resolvedPID > 0, resolvedPID != appPID {
                targetPID = resolvedPID
            }
        }

        if let targetPID {
            appendLog("Reclaiming backend listener PID \(targetPID) on \(host):\(port)\n")
            processTerminator(targetPID)
            _ = try? await waitForTCPPortToClose(host: host, port: port, timeoutSeconds: 3.0, throwOnTimeout: false)
        }
    }

    private func waitForTCPPortToClose(host: String, port: Int, timeoutSeconds: Double, throwOnTimeout: Bool) async throws {
        let startedAt = Date()
        while isTCPPortOpen(host: host, port: port) {
            if Date().timeIntervalSince(startedAt) >= timeoutSeconds {
                if throwOnTimeout {
                    throw BackendClientError.launchFailed(
                        "Backend port \(host):\(port) stayed busy after stop. Try Restart again."
                    )
                }
                return
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private func waitForTCPPortToOpen(host: String, port: Int, timeoutSeconds: Double) async throws {
        let startedAt = Date()
        while !isTCPPortOpen(host: host, port: port) {
            if Date().timeIntervalSince(startedAt) >= timeoutSeconds {
                throw BackendClientError.launchFailed(
                    "Backend did not open \(host):\(port) in time."
                )
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        // Brief settle so accept() is ready before the first client connect.
        try await Task.sleep(nanoseconds: 150_000_000)
    }

    private func isTCPPortOpen(host: String, port: Int) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        proc.arguments = ["-z", host, "\(port)"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }

    private func receiveFromConnection(_ connection: NWConnection, generation: Int) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self, weak connection] data, _, isComplete, error in
            Task { @MainActor [weak self] in
                guard let self, self.connectionGeneration == generation else { return }

                if let data, !data.isEmpty, let text = String(data: data, encoding: .utf8) {
                    self.handleStdout(text, generation: generation)
                }

                if let error {
                    self.appendLog("Backend connection receive failed: \(error.localizedDescription)\n")
                    self.handleConnectionLost(error: error, generation: generation)
                    return
                }

                if isComplete {
                    self.appendLog("Backend connection closed (EOF)\n")
                    self.handleConnectionLost(error: nil, generation: generation)
                    return
                }

                guard let connection else { return }
                self.receiveFromConnection(connection, generation: generation)
            }
        }
    }

    func handleConnectionLost(error: Error?, generation: Int? = nil) {
        if let generation {
            guard connectionGeneration == generation else { return }
        }
        connectionGeneration += 1
        isReady = false
        connection?.cancel()
        connection = nil

        if isCancelling {
            currentStage = "Cancelled"
            statusLine = "Cancelled by user"
            cancelPendingRequests(throwing: BackendClientError.cancelled)
            isCancelling = false
            isProcessing = false

            if let paths = backendPaths, let port = paths.tcpPort {
                Task { [weak self] in
                    guard let self else { return }
                    try? await self.ensureTCPBackendRunning(paths: paths, port: port, forceRelaunch: true)
                }
            }
            return
        }

        currentStage = "Backend unavailable"
        statusLine = "Backend disconnected"
        let clientError = BackendClientError.backend(error?.localizedDescription ?? "Backend disconnected unexpectedly")
        cancelPendingRequests(throwing: clientError)
    }

    private func handleStdout(_ text: String, generation: Int) {
        guard connectionGeneration == generation else { return }
        outputBuffer += text
        while let newline = outputBuffer.range(of: "\n") {
            let line = String(outputBuffer[..<newline.lowerBound])
            outputBuffer.removeSubrange(..<newline.upperBound)
            guard !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            parseMessage(line, generation: generation)
        }
    }

    static func shouldSuppressErrorMessage(
        code: String?,
        requestID: String?,
        cancelledRequestIDs: Set<String>
    ) -> Bool {
        if code == "cancelled" || code == "needs_recovery" {
            return true
        }
        if let code, code != "cancelled" && code != "needs_recovery" {
            return false
        }
        if let requestID, cancelledRequestIDs.contains(requestID) {
            return true
        }
        return false
    }

    func parseMessage(_ line: String, generation: Int? = nil) {
        let expectedGeneration = generation ?? connectionGeneration
        guard connectionGeneration == expectedGeneration else { return }
        guard
            let data = line.data(using: .utf8),
            let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            appendLog("Unparsed backend line: \(line)\n")
            return
        }

        let type = message["type"] as? String ?? ""
        let requestID = message["id"] as? String

        switch type {
        case "ready":
            isReady = true
            backendLogPath = message["logFile"] as? String
            lifecycleVersion = message["lifecycleVersion"] as? Int
            serverInstanceID = message["serverInstanceID"] as? String
            workerGeneration = message["workerGeneration"] as? Int
            workerState = message["workerState"] as? String
            backendPID = message["pid"] as? Int
            backendParentPID = message["parentPid"] as? Int
            statusLine = "Backend ready"
            currentStage = "Ready"
            refreshBackendLogFromFile()

        case "progress":
            let now = Date()
            let isFinal = (message["progress"] as? Double ?? 0) >= 1.0
            guard isFinal || now.timeIntervalSince(lastProgressUpdate) >= progressThrottleInterval else {
                if let requestID, let sink = analysisProgressSinks[requestID] {
                    sink(message)
                }
                return
            }
            lastProgressUpdate = now
            if isCancelling || (requestID != nil && cancelledRequestIDs.contains(requestID!)) {
                return
            }
            currentStage = (message["message"] as? String) ?? (message["stage"] as? String) ?? "Working"
            progress = message["progress"] as? Double ?? progress
            statusLine = currentStage
            if let runtime = message["runtime"] as? [String: Any],
               let snapshot = try? decodeObject(RuntimeSnapshot.self, from: runtime) {
                runtimeStats = snapshot
                if let cacheSummary = snapshot.modelCache {
                    mergeModelCacheSummary(cacheSummary)
                }
            }
            if let requestID, let sink = analysisProgressSinks[requestID] {
                sink(message)
            }
            refreshBackendLogFromFile()

        case "response":
            if let requestID {
                cancelledRequestIDs.remove(requestID)
            }
            guard let requestID, let continuation = pendingRequests.removeValue(forKey: requestID) else { return }
            refreshBackendLogFromFile()
            continuation.resume(returning: message["result"] as? [String: Any] ?? [:])

        case "error":
            let backendError = (message["error"] as? String) ?? "Unknown backend error"
            let code = message["code"] as? String
            let cleanupConfirmed = message["cleanupConfirmed"] as? Bool
            if cleanupConfirmed == false && code != "busy" {
                isReady = false
                currentStage = "Backend unavailable"
                statusLine = "Backend unavailable: cleanup unconfirmed"
            }
            appendLog("Backend error: \(backendError)\n")
            refreshBackendLogFromFile()
            let shouldSuppress = Self.shouldSuppressErrorMessage(
                code: code,
                requestID: requestID,
                cancelledRequestIDs: cancelledRequestIDs
            )
            if let requestID {
                cancelledRequestIDs.remove(requestID)
            }
            if let requestID, let continuation = pendingRequests.removeValue(forKey: requestID) {
                if code == "cancelled" {
                    continuation.resume(throwing: BackendClientError.cancelled)
                } else if code == "timeout" {
                    continuation.resume(throwing: BackendClientError.timeout)
                } else if code == "needs_recovery" {
                    continuation.resume(throwing: BackendClientError.needsRecovery)
                } else if code == "busy" {
                    continuation.resume(throwing: BackendClientError.busy)
                } else {
                    continuation.resume(throwing: BackendClientError.backend(backendError))
                }
            } else if !shouldSuppress {
                errorMessage = backendError
            }

        default:
            appendLog("Unknown backend message: \(line)\n")
        }
    }
    private func cancelPendingRequests(throwing error: Error) {
        let continuations = pendingRequests.values
        pendingRequests.removeAll()
        for continuation in continuations {
            continuation.resume(throwing: error)
        }
    }

    private func appendLog(_ text: String) {
        backendLog += text
        if backendLog.count > 20_000 {
            backendLog.removeFirst(backendLog.count - 20_000)
        }
    }

    private func refreshBackendLogFromFile() {
        guard let backendLogPath,
              let text = FileHelpers.readTrailingText(path: backendLogPath, maxBytes: 120_000),
              !text.isEmpty
        else { return }
        backendLog = text
    }

    private func waitUntilReady(timeoutSeconds: Double) async throws {
        let start = Date()
        while !isReady {
            if let connectionFailure {
                let message = connectionFailure.localizedDescription
                self.connectionFailure = nil
                throw BackendClientError.backend("Connection failed: \(message)")
            }
            if Date().timeIntervalSince(start) > timeoutSeconds {
                throw BackendClientError.timeout
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        connectionFailure = nil
    }

    private func nextRequestID() -> String {
        requestCounter += 1
        return "req_\(requestCounter)"
    }

    private func decodeArray<T: Decodable>(_ type: T.Type, from result: [String: Any], key: String) throws -> [T] {
        guard let value = result[key] else {
            throw BackendClientError.invalidResponse("Missing \(key)")
        }
        let data = try JSONSerialization.data(withJSONObject: value)
        return try JSONDecoder().decode([T].self, from: data)
    }

    private func decodeObject<T: Decodable>(_ type: T.Type, from result: [String: Any]) throws -> T {
        let data = try JSONSerialization.data(withJSONObject: result)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func startTelemetryLoop() {
        telemetryTask?.cancel()
        telemetryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                await self?.refreshTelemetryIfIdle()
            }
        }
    }

    private func refreshTelemetryIfIdle() async {
        guard isReady, !isProcessing, !isTelemetryRequestInFlight else { return }
        isTelemetryRequestInFlight = true
        defer { isTelemetryRequestInFlight = false }

        do {
            runtimeStats = try await fetchRuntimeStats()
            modelCache = try await fetchModelCache()
        } catch {
            appendLog("Telemetry refresh failed: \(error.localizedDescription)\n")
        }
    }
    private func mergeModelCacheSummary(_ summary: ModelCacheSummary) {
        guard modelCache == nil else { return }
        modelCache = ModelCache(modelDir: summary.modelDir, totalBytes: summary.totalBytes, items: [], groups: [])
    }

    private func resolveBackendPaths() -> BackendPaths {
        let env = ProcessInfo.processInfo.environment
        let info = Bundle.main.infoDictionary ?? [:]
        let bundleResources = Bundle.main.resourceURL
        let bundleBackend = bundleResources?.appendingPathComponent("backend", isDirectory: true)
        let bundlePythonRoot = bundleResources?.appendingPathComponent("python", isDirectory: true)
        let bundlePython = bundlePythonRoot?.appendingPathComponent("bin/python3.11").path
        let bundlePythonPath = bundlePythonRoot?.appendingPathComponent("lib/python3.11/site-packages").path
        let bundleServer = bundleBackend?.appendingPathComponent("server.py").path
        let bundleLauncher = bundleResources?.appendingPathComponent("run_backend.sh").path
        let bundleFFmpeg = bundleResources?.appendingPathComponent("bin/ffmpeg").path
        let bundleFFprobe = bundleResources?.appendingPathComponent("bin/ffprobe").path

        let bundledProjectRoot = info["AuraSplitterProjectRoot"] as? String
        let bundledPython = info["AuraSplitterPython"] as? String
        let bundledPythonPath = info["AuraSplitterPythonPath"] as? String
        let bundledServer = info["AuraSplitterBackendServer"] as? String
        let bundledBackendLauncher = info["AuraSplitterBackendLauncher"] as? String
        let bundledModelDir = info["AuraSplitterModelDir"] as? String
        let bundledLogFile = info["AuraSplitterLogFile"] as? String
        let bundledTCPHost = info["AuraSplitterBackendHost"] as? String
        let bundledTCPPort = info["AuraSplitterBackendPort"] as? String

        let isBundled = bundlePython.flatMap(FileManager.default.isExecutableFile(atPath:)) == true
            && bundleServer.map(FileManager.default.fileExists(atPath:)) == true
        let projectRoot = env["KIRTAN_SPLITTER_PROJECT_ROOT"]
            ?? (isBundled ? (bundleResources?.path ?? FileManager.default.currentDirectoryPath) : nil)
            ?? bundledProjectRoot
            ?? FileManager.default.currentDirectoryPath
        let backendDir = URL(fileURLWithPath: projectRoot).appendingPathComponent("backend").path
        let python = env["KIRTAN_SPLITTER_PYTHON"]
            ?? (isBundled ? bundlePython : nil)
            ?? bundledPython
            ?? URL(fileURLWithPath: projectRoot).appendingPathComponent(".venv/bin/python").path
        let server = env["KIRTAN_SPLITTER_BACKEND_SERVER"]
            ?? (isBundled ? bundleServer : nil)
            ?? bundledServer
            ?? URL(fileURLWithPath: backendDir).appendingPathComponent("server.py").path
        let backendLauncher = env["KIRTAN_SPLITTER_BACKEND_LAUNCHER"]
            ?? (isBundled ? bundleLauncher : nil)
            ?? bundledBackendLauncher
            ?? URL(fileURLWithPath: projectRoot).appendingPathComponent("script/run_backend.sh").path
        let pythonPath = env["KIRTAN_SPLITTER_PYTHONPATH"]
            ?? (isBundled ? [bundleBackend?.path, bundlePythonPath].compactMap { $0 }.joined(separator: ":") : nil)
            ?? bundledPythonPath
            ?? [
                backendDir,
                URL(fileURLWithPath: projectRoot).appendingPathComponent(".venv/lib/python3.11/site-packages").path,
            ].joined(separator: ":")
        ModelStoragePaths.prepareApplicationSupportAndMigrateLegacy()
        let defaultModelDir = ModelStoragePaths.defaultModelDirectory()
        let modelDir = env["KIRTAN_SPLITTER_MODEL_DIR"]
            ?? bundledModelDir
            ?? defaultModelDir
        if env["KIRTAN_SPLITTER_MODEL_DIR"] == nil && modelDir == defaultModelDir {
            ModelStoragePaths.prepareDefaultModelDirectoryAndMigrateLegacyCache()
        } else {
            ModelStoragePaths.prepareModelDirectory(modelDir)
        }
        let logFile = env["KIRTAN_SPLITTER_LOG_FILE"]
            ?? bundledLogFile
            ?? ModelStoragePaths.defaultLogFile()
        let runtimeDir = ModelStoragePaths.defaultRuntimeDirectory()
        let tcpHost = env["KIRTAN_SPLITTER_BACKEND_HOST"] ?? bundledTCPHost
        let tcpPort = (env["KIRTAN_SPLITTER_BACKEND_PORT"] ?? bundledTCPPort).flatMap(Int.init)
        let ffmpeg = env["KIRTAN_SPLITTER_FFMPEG"]
            ?? (bundleFFmpeg.flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil })
        let ffprobe = env["KIRTAN_SPLITTER_FFPROBE"]
            ?? (bundleFFprobe.flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil })

        return BackendPaths(
            projectRoot: projectRoot,
            backendDir: isBundled ? (bundleBackend?.path ?? backendDir) : backendDir,
            python: python,
            pythonPath: pythonPath,
            server: server,
            backendLauncher: backendLauncher,
            modelDir: modelDir,
            logFile: logFile,
            runtimeDir: runtimeDir,
            tcpHost: tcpHost,
            tcpPort: tcpPort,
            ffmpeg: ffmpeg,
            ffprobe: ffprobe
        )
    }

}

private struct BackendPaths {
    let projectRoot: String
    let backendDir: String
    let python: String
    let pythonPath: String
    let server: String
    let backendLauncher: String
    let modelDir: String
    let logFile: String
    let runtimeDir: String
    let tcpHost: String?
    let tcpPort: Int?
    let ffmpeg: String?
    let ffprobe: String?
}
