import XCTest
@testable import AuraSplitterApp

@MainActor
final class BackendClientRecoveryTests: XCTestCase {
    private final class MethodRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _methods: [String] = []

        func record(_ method: String) {
            lock.lock()
            defer { lock.unlock() }
            _methods.append(method)
        }

        var methods: [String] {
            lock.lock()
            defer { lock.unlock() }
            return _methods
        }
    }

    private func pipeClient(onMethod: (@Sendable (String) -> Void)? = nil) -> BackendClient {
        let client = BackendClient()
        client.isReady = true
        let pipe = Pipe()
        client.inputPipe = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak client] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            for line in text.split(separator: "\n") {
                guard let lineData = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                      let id = obj["id"] as? String,
                      let method = obj["method"] as? String else { continue }
                onMethod?(method)
                if method == "model_cache" {
                    Task { @MainActor in
                        client?.parseMessage("""
                        {"type":"response","id":"\(id)","result":{"groups":[],"totalBytes":0}}
                        """)
                    }
                } else if method == "list_presets" {
                    Task { @MainActor in
                        client?.parseMessage("""
                        {"type":"response","id":"\(id)","result":{"presets":[]}}
                        """)
                    }
                } else if method == "render_estimate" {
                    Task { @MainActor in
                        client?.parseMessage("""
                        {"type":"response","id":"\(id)","result":{"estimatedDurationSeconds":10.0}}
                        """)
                    }
                }
            }
        }
        return client
    }

    private func waitForRequests(_ count: Int, client: BackendClient, timeout: TimeInterval = 2.0) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while client.pendingRequests.count != count, Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return client.pendingRequests.count == count
    }

    func testNeedsRecoveryCodeDoesNotSetErrorMessage() {
        let client = BackendClient()
        let payload = """
        {"type":"error","code":"needs_recovery","error":"Backend requires explicit worker recovery before new jobs can be admitted","cleanupConfirmed":true}
        """
        client.parseMessage(payload)
        XCTAssertNil(client.errorMessage, "needs_recovery code must not set errorMessage")
    }

    func testNeedsRecoveryWithRequestIDResumesNeedsRecoveryAndDoesNotSetErrorMessage() async {
        let client = pipeClient()
        let requestID = "req-test-needs-rec"
        let expectation = expectation(description: "Continuation resumed with needsRecovery")

        Task {
            do {
                _ = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[String: Any], Error>) in
                    client.pendingRequests[requestID] = continuation
                }
                XCTFail("Should have thrown needsRecovery")
            } catch BackendClientError.needsRecovery {
                expectation.fulfill()
            } catch {
                XCTFail("Expected BackendClientError.needsRecovery, got \(error)")
            }
        }

        try? await Task.sleep(nanoseconds: 20_000_000)
        client.parseMessage("""
        {"type":"error","id":"\(requestID)","code":"needs_recovery","error":"Backend requires explicit worker recovery before new jobs can be admitted","cleanupConfirmed":true}
        """)

        await fulfillment(of: [expectation], timeout: 2.0)
        XCTAssertNil(client.errorMessage, "needs_recovery with requestID must not set errorMessage")
    }

    func testSeparateOnNeedsRecoveryRecoversWorkerThenSeparatesAndSucceeds() async throws {
        let recorder = MethodRecorder()
        let client = pipeClient(onMethod: { recorder.record($0) })
        let separated = expectation(description: "Separation completes successfully after recovery")

        Task {
            do {
                let summary = try await client.separate(
                    inputURL: URL(fileURLWithPath: "/tmp/song.wav"),
                    outputDirectory: URL(fileURLWithPath: "/tmp/out"),
                    settings: SeparationSettings(),
                    processPreset: nil
                )
                XCTAssertEqual(summary.files.map(\.path), ["/tmp/out/vocals.flac"])
                separated.fulfill()
            } catch {
                XCTFail("Separate failed unexpectedly: \(error)")
            }
        }

        // 1. Initial separate request
        guard await waitForRequests(1, client: client) else {
            return XCTFail("Initial separate request not registered")
        }
        let initialSepID = try XCTUnwrap(client.pendingRequests.keys.first)

        // Backend responds with needs_recovery
        client.parseMessage("""
        {"type":"error","id":"\(initialSepID)","code":"needs_recovery","error":"Backend requires explicit worker recovery before new jobs can be admitted","cleanupConfirmed":true}
        """)

        // 2. Client automatically sends recover_worker
        guard await waitForRequests(1, client: client) else {
            return XCTFail("recover_worker request not registered")
        }
        let recoverReqID = try XCTUnwrap(client.pendingRequests.keys.first)
        XCTAssertNotEqual(recoverReqID, initialSepID)

        // Backend responds with recover_worker success
        client.parseMessage("""
        {"type":"response","id":"\(recoverReqID)","result":{"status":"ok","workerGeneration":2,"workerState":"idle"}}
        """)

        // 3. Client retries original separate
        guard await waitForRequests(1, client: client) else {
            return XCTFail("Retried separate request not registered")
        }
        let retrySepID = try XCTUnwrap(client.pendingRequests.keys.first)
        XCTAssertNotEqual(retrySepID, recoverReqID)
        XCTAssertNotEqual(retrySepID, initialSepID)

        // Backend completes separation
        client.parseMessage("""
        {"type":"response","id":"\(retrySepID)","result":{"model":"test-model","elapsedSeconds":1.5,"files":[{"stem":"vocals","path":"/tmp/out/vocals.flac","sizeBytes":1024}]}}
        """)

        await fulfillment(of: [separated], timeout: 2.0)
        XCTAssertNil(client.errorMessage, "No error message should be set on successful recovery and separation")
        XCTAssertEqual(client.currentStage, "Complete")
        let recordedMethods = recorder.methods
        let operationalMethods = recordedMethods.filter { $0 == "separate" || $0 == "recover_worker" }
        XCTAssertEqual(operationalMethods, ["separate", "recover_worker", "separate"], "needs_recovery must send recover_worker then retry separate")
    }

    func testSeparateOnNeedsRecoveryThrowsLeftoverNeedsRecoveryWhenRetryFailsWithNeedsRecovery() async throws {
        let client = pipeClient()
        let failedExpectation = expectation(description: "Separate throws needsRecovery when retry also fails with needs_recovery")

        Task {
            do {
                _ = try await client.separate(
                    inputURL: URL(fileURLWithPath: "/tmp/song.wav"),
                    outputDirectory: URL(fileURLWithPath: "/tmp/out"),
                    settings: SeparationSettings(),
                    processPreset: nil
                )
                XCTFail("Separate should have failed with needsRecovery")
            } catch BackendClientError.needsRecovery {
                failedExpectation.fulfill()
            } catch {
                XCTFail("Expected BackendClientError.needsRecovery, got \(error)")
            }
        }

        // 1. Initial separate request
        guard await waitForRequests(1, client: client) else {
            return XCTFail("Initial separate request not registered")
        }
        let initialSepID = try XCTUnwrap(client.pendingRequests.keys.first)

        // Backend responds with needs_recovery
        client.parseMessage("""
        {"type":"error","id":"\(initialSepID)","code":"needs_recovery","error":"Backend requires explicit worker recovery before new jobs can be admitted","cleanupConfirmed":true}
        """)

        // 2. Client automatically sends recover_worker
        guard await waitForRequests(1, client: client) else {
            return XCTFail("recover_worker request not registered")
        }
        let recoverReqID = try XCTUnwrap(client.pendingRequests.keys.first)
        XCTAssertNotEqual(recoverReqID, initialSepID)

        // Backend responds with recover_worker success
        client.parseMessage("""
        {"type":"response","id":"\(recoverReqID)","result":{"status":"ok","workerGeneration":2,"workerState":"idle"}}
        """)

        // 3. Client retries original separate
        guard await waitForRequests(1, client: client) else {
            return XCTFail("Retried separate request not registered")
        }
        let retrySepID = try XCTUnwrap(client.pendingRequests.keys.first)
        XCTAssertNotEqual(retrySepID, recoverReqID)
        XCTAssertNotEqual(retrySepID, initialSepID)

        // Backend responds with needs_recovery on retry
        client.parseMessage("""
        {"type":"error","id":"\(retrySepID)","code":"needs_recovery","error":"Backend requires explicit worker recovery before new jobs can be admitted","cleanupConfirmed":true}
        """)

        await fulfillment(of: [failedExpectation], timeout: 2.0)
        XCTAssertFalse(client.isProcessing, "Client must not remain in processing state")
    }

    func testRecoverWhileBusyRetriesThenSucceeds() async throws {
        let client = pipeClient()
        let recovered = expectation(description: "recoverWorker completes after busy retry")

        Task {
            do {
                let resp = try await client.recoverWorker(
                    timeoutSeconds: 5.0,
                    pollIntervalNanoseconds: 20_000_000
                )
                XCTAssertEqual(resp["status"] as? String, "ok")
                recovered.fulfill()
            } catch {
                XCTFail("recoverWorker failed: \(error)")
            }
        }

        // 1. First recover_worker request
        guard await waitForRequests(1, client: client) else {
            return XCTFail("First recover request not registered")
        }
        let req1 = try XCTUnwrap(client.pendingRequests.keys.first)

        // Supervisor returns busy (worker is stopping)
        client.parseMessage("""
        {"type":"error","id":"\(req1)","code":"busy","error":"Backend is busy; cannot recover worker","cleanupConfirmed":false}
        """)

        // 2. Client retries recover_worker after poll interval
        guard await waitForRequests(1, client: client) else {
            return XCTFail("Retried recover request not registered")
        }
        let req2 = try XCTUnwrap(client.pendingRequests.keys.first)
        XCTAssertNotEqual(req2, req1)

        // Supervisor returns success
        client.parseMessage("""
        {"type":"response","id":"\(req2)","result":{"status":"ok","workerGeneration":3,"workerState":"idle"}}
        """)

        await fulfillment(of: [recovered], timeout: 2.0)
        XCTAssertEqual(client.workerGeneration, 3)
        XCTAssertNil(client.errorMessage)
    }

    func testSeparateOnBusyRetriesWithoutRecoverWorkerThenSucceeds() async throws {
        let recorder = MethodRecorder()
        let client = pipeClient(onMethod: { recorder.record($0) })
        let separated = expectation(description: "Separation completes successfully after busy retry")

        Task {
            do {
                let summary = try await client.separate(
                    inputURL: URL(fileURLWithPath: "/tmp/song.wav"),
                    outputDirectory: URL(fileURLWithPath: "/tmp/out"),
                    settings: SeparationSettings(),
                    processPreset: nil,
                    busyPollIntervalNanoseconds: 20_000_000
                )
                XCTAssertEqual(summary.files.map(\.path), ["/tmp/out/vocals.flac"])
                separated.fulfill()
            } catch {
                XCTFail("Separate failed unexpectedly: \(error)")
            }
        }

        // 1. Initial separate request
        guard await waitForRequests(1, client: client) else {
            return XCTFail("Initial separate request not registered")
        }
        let initialSepID = try XCTUnwrap(client.pendingRequests.keys.first)

        // Backend responds with busy
        client.parseMessage("""
        {"type":"error","id":"\(initialSepID)","code":"busy","error":"Backend is busy with another job"}
        """)

        // 2. Client waits poll interval and retries separate directly (NO recover_worker)
        guard await waitForRequests(1, client: client) else {
            return XCTFail("Retried separate request not registered")
        }
        let retrySepID = try XCTUnwrap(client.pendingRequests.keys.first)
        XCTAssertNotEqual(retrySepID, initialSepID)

        // Backend completes separation
        client.parseMessage("""
        {"type":"response","id":"\(retrySepID)","result":{"model":"test-model","elapsedSeconds":1.5,"files":[{"stem":"vocals","path":"/tmp/out/vocals.flac","sizeBytes":1024}]}}
        """)

        await fulfillment(of: [separated], timeout: 2.0)
        XCTAssertNil(client.errorMessage, "No error message should be set on successful busy retry and separation")
        XCTAssertEqual(client.currentStage, "Complete")

        let methods = recorder.methods
        let operationalMethods = methods.filter { $0 == "separate" || $0 == "recover_worker" }
        XCTAssertEqual(operationalMethods, ["separate", "separate"], "Must only send separate methods; zero recover_worker")
        XCTAssertEqual(methods.filter { $0 == "recover_worker" }.count, 0, "Zero recover_worker calls allowed on busy")
    }

    func testAnalyzeAudioOnBusyRetriesWithoutRecoverWorkerThenSucceeds() async throws {
        let recorder = MethodRecorder()
        let client = pipeClient(onMethod: { recorder.record($0) })
        let analyzed = expectation(description: "Analysis completes successfully after busy retry")

        Task {
            do {
                let analysis = try await client.analyzeAudio(
                    url: URL(fileURLWithPath: "/tmp/nonexistent-large-file.wav"),
                    busyPollIntervalNanoseconds: 20_000_000
                )
                XCTAssertEqual(analysis.path, "/tmp/nonexistent-large-file.wav")
                analyzed.fulfill()
            } catch {
                XCTFail("analyzeAudio failed unexpectedly: \(error)")
            }
        }

        // 1. Initial analyze_audio request
        guard await waitForRequests(1, client: client) else {
            return XCTFail("Initial analyze_audio request not registered")
        }
        let initialID = try XCTUnwrap(client.pendingRequests.keys.first)

        // Backend responds with busy
        client.parseMessage("""
        {"type":"error","id":"\(initialID)","code":"busy","error":"Backend is busy with another job"}
        """)

        // 2. Client waits poll interval and retries analyze_audio directly (NO recover_worker)
        guard await waitForRequests(1, client: client) else {
            return XCTFail("Retried analyze_audio request not registered")
        }
        let retryID = try XCTUnwrap(client.pendingRequests.keys.first)
        XCTAssertNotEqual(retryID, initialID)

        // Backend completes analysis
        client.parseMessage("""
        {"type":"response","id":"\(retryID)","result":{"path":"/tmp/nonexistent-large-file.wav","filename":"nonexistent-large-file.wav","durationSeconds":12.0,"sampleRate":44100,"channels":2,"peakDb":-1.5,"clipped":false,"waveformPeaks":[0.1,0.2],"spectrogram":{"columns":2,"bins":2,"values":[0.1,0.2,0.3,0.4]}}}
        """)

        await fulfillment(of: [analyzed], timeout: 2.0)
        XCTAssertNil(client.errorMessage, "No error message should be set on successful busy retry and analysis")

        let methods = recorder.methods
        let operationalMethods = methods.filter { $0 == "analyze_audio" || $0 == "recover_worker" }
        XCTAssertEqual(operationalMethods, ["analyze_audio", "analyze_audio"], "Must only send analyze_audio methods; zero recover_worker")
        XCTAssertEqual(methods.filter { $0 == "recover_worker" }.count, 0, "Zero recover_worker calls allowed on busy")
    }

    func testAnalyzeAudioOnBusyExceedingCeilingThrowsBusyWithoutRecoverWorker() async throws {
        let recorder = MethodRecorder()
        let client = pipeClient(onMethod: { recorder.record($0) })
        let failedExpectation = expectation(description: "analyzeAudio throws busy when ceiling is exceeded")

        Task {
            do {
                _ = try await client.analyzeAudio(
                    url: URL(fileURLWithPath: "/tmp/nonexistent-large-file.wav"),
                    busyTimeoutSeconds: 0.05,
                    busyPollIntervalNanoseconds: 10_000_000
                )
                XCTFail("analyzeAudio should have thrown .busy")
            } catch BackendClientError.busy {
                failedExpectation.fulfill()
            } catch {
                XCTFail("Expected BackendClientError.busy, got \(error)")
            }
        }

        // 1. Initial analyze_audio request
        guard await waitForRequests(1, client: client) else {
            return XCTFail("Initial analyze_audio request not registered")
        }
        let initialID = try XCTUnwrap(client.pendingRequests.keys.first)

        // Backend responds with busy
        client.parseMessage("""
        {"type":"error","id":"\(initialID)","code":"busy","error":"Backend is busy with another job"}
        """)

        // Loop responding with busy until ceiling reached
        let deadline = Date().addingTimeInterval(1.0)
        while Date() < deadline {
            if await waitForRequests(1, client: client, timeout: 0.1) {
                if let reqID = client.pendingRequests.keys.first {
                    client.parseMessage("""
                    {"type":"error","id":"\(reqID)","code":"busy","error":"Backend is busy with another job"}
                    """)
                }
            }
        }

        await fulfillment(of: [failedExpectation], timeout: 2.0)
        let methods = recorder.methods
        XCTAssertEqual(methods.filter { $0 == "analyze_audio" }.count >= 2, true, "analyzeAudio must have retried at least once before the ceiling")
        XCTAssertEqual(methods.filter { $0 == "recover_worker" }.count, 0, "Zero recover_worker calls allowed on busy")
    }

    func testSeparateOnBusyExceedingCeilingThrowsBusyWithoutRecoverWorker() async throws {
        let recorder = MethodRecorder()
        let client = pipeClient(onMethod: { recorder.record($0) })
        let failedExpectation = expectation(description: "Separate throws busy when ceiling is exceeded")

        Task {
            do {
                _ = try await client.separate(
                    inputURL: URL(fileURLWithPath: "/tmp/song.wav"),
                    outputDirectory: URL(fileURLWithPath: "/tmp/out"),
                    settings: SeparationSettings(),
                    processPreset: nil,
                    busyTimeoutSeconds: 0.05,
                    busyPollIntervalNanoseconds: 10_000_000
                )
                XCTFail("Separate should have thrown .busy")
            } catch BackendClientError.busy {
                failedExpectation.fulfill()
            } catch {
                XCTFail("Expected BackendClientError.busy, got \(error)")
            }
        }

        // 1. Initial separate request
        guard await waitForRequests(1, client: client) else {
            return XCTFail("Initial separate request not registered")
        }
        let initialSepID = try XCTUnwrap(client.pendingRequests.keys.first)

        // Backend responds with busy
        client.parseMessage("""
        {"type":"error","id":"\(initialSepID)","code":"busy","error":"Backend is busy with another job"}
        """)

        // Loop responding with busy until ceiling reached
        let deadline = Date().addingTimeInterval(1.0)
        while Date() < deadline {
            if await waitForRequests(1, client: client, timeout: 0.1) {
                if let reqID = client.pendingRequests.keys.first {
                    client.parseMessage("""
                    {"type":"error","id":"\(reqID)","code":"busy","error":"Backend is busy with another job"}
                    """)
                }
            }
            if !client.isProcessing {
                break
            }
        }

        await fulfillment(of: [failedExpectation], timeout: 2.0)
        XCTAssertFalse(client.isProcessing, "Client must not remain in processing state")
        let methods = recorder.methods
        XCTAssertEqual(methods.filter { $0 == "recover_worker" }.count, 0, "Zero recover_worker calls allowed on busy")
    }

    func testCancelACKThenFollowingSeparateSendsRecoverWorkerThenSeparateAndSucceeds() async throws {
        let client = pipeClient()
        let cancelAckedExpectation = expectation(description: "Cancel ACK received and operation cancelled")

        let sepTask = Task {
            do {
                _ = try await client.separate(
                    inputURL: URL(fileURLWithPath: "/tmp/cancelled.wav"),
                    outputDirectory: URL(fileURLWithPath: "/tmp/out"),
                    settings: SeparationSettings(),
                    processPreset: nil
                )
                XCTFail("Cancelled separate should not complete")
            } catch BackendClientError.cancelled {
                cancelAckedExpectation.fulfill()
            } catch {
                XCTFail("Expected cancelled error, got \(error)")
            }
        }

        // Wait for separation request
        guard await waitForRequests(1, client: client) else {
            return XCTFail("Separate request not registered")
        }
        let sepID = try XCTUnwrap(client.pendingRequests.keys.first)

        // Initiate cancel
        let cancelDone = expectation(description: "Cancel returns on ACK")
        Task {
            await client.cancelCurrentOperation()
            cancelDone.fulfill()
        }

        // Wait for cancel request
        guard await waitForRequests(2, client: client) else {
            return XCTFail("Cancel request not registered")
        }
        let cancelID = try XCTUnwrap(client.pendingRequests.keys.first { $0 != sepID })

        // Backend ACKs cancel
        client.parseMessage("""
        {"type":"response","id":"\(cancelID)","result":{"status":"cancelling"}}
        """)

        await fulfillment(of: [cancelAckedExpectation, cancelDone], timeout: 2.0)
        _ = await sepTask.result

        // UI state immediately reflects cancelled
        XCTAssertFalse(client.isCancelling)
        XCTAssertFalse(client.isProcessing)
        XCTAssertEqual(client.currentStage, "Cancelled")
        XCTAssertEqual(client.statusLine, "Cancelled by user")

        // Background recovery is kicked: wait for recover_worker request
        guard await waitForRequests(1, client: client) else {
            return XCTFail("Background recover_worker request not registered")
        }
        let recoverReqID = try XCTUnwrap(client.pendingRequests.keys.first)

        // Supervisor returns recover success
        client.parseMessage("""
        {"type":"response","id":"\(recoverReqID)","result":{"status":"ok","workerGeneration":2,"workerState":"idle"}}
        """)

        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(client.isReady)

        // Now user starts a following separate: it sends separate and succeeds
        let nextSepDone = expectation(description: "Following separate succeeds")
        Task {
            do {
                let summary = try await client.separate(
                    inputURL: URL(fileURLWithPath: "/tmp/next.wav"),
                    outputDirectory: URL(fileURLWithPath: "/tmp/out"),
                    settings: SeparationSettings(),
                    processPreset: nil
                )
                XCTAssertEqual(summary.files.map(\.path), ["/tmp/out/vocals.flac"])
                nextSepDone.fulfill()
            } catch {
                XCTFail("Following separate failed: \(error)")
            }
        }

        guard await waitForRequests(1, client: client) else {
            return XCTFail("Following separate request not registered")
        }
        let nextSepID = try XCTUnwrap(client.pendingRequests.keys.first)
        client.parseMessage("""
        {"type":"response","id":"\(nextSepID)","result":{"model":"test-model","elapsedSeconds":2.0,"files":[{"stem":"vocals","path":"/tmp/out/vocals.flac","sizeBytes":2048}]}}
        """)

        await fulfillment(of: [nextSepDone], timeout: 2.0)
        XCTAssertNil(client.errorMessage)
        XCTAssertEqual(client.currentStage, "Complete")
    }

    func testCancelledJobIsNotReplayed() async throws {
        let client = pipeClient()
        let cancelExpectation = expectation(description: "Cancelled separate exits with cancelled error")

        Task {
            do {
                _ = try await client.separate(
                    inputURL: URL(fileURLWithPath: "/tmp/song.wav"),
                    outputDirectory: URL(fileURLWithPath: "/tmp/out"),
                    settings: SeparationSettings(),
                    processPreset: nil
                )
                XCTFail("Cancelled separate should not succeed")
            } catch BackendClientError.cancelled {
                cancelExpectation.fulfill()
            } catch {
                XCTFail("Expected cancelled error, got \(error)")
            }
        }

        guard await waitForRequests(1, client: client) else {
            return XCTFail("Separate request not registered")
        }
        let sepID = try XCTUnwrap(client.pendingRequests.keys.first)

        // Cancel
        Task {
            await client.cancelCurrentOperation()
        }

        guard await waitForRequests(2, client: client) else {
            return XCTFail("Cancel request not registered")
        }
        let cancelID = try XCTUnwrap(client.pendingRequests.keys.first { $0 != sepID })

        // ACK cancel
        client.parseMessage("""
        {"type":"response","id":"\(cancelID)","result":{"status":"cancelling"}}
        """)

        await fulfillment(of: [cancelExpectation], timeout: 2.0)

        // Worker recovery request was sent in background
        guard await waitForRequests(1, client: client) else {
            return XCTFail("Background recover request not registered")
        }
        let recoverReqID = try XCTUnwrap(client.pendingRequests.keys.first)

        client.parseMessage("""
        {"type":"response","id":"\(recoverReqID)","result":{"status":"ok","workerGeneration":2,"workerState":"idle"}}
        """)

        // Wait a moment to ensure no replay happens
        try? await Task.sleep(nanoseconds: 50_000_000)

        // No new requests should be pending: cancelled job must NOT replay
        XCTAssertTrue(client.pendingRequests.isEmpty, "No automatic second separate should be registered")
        XCTAssertFalse(client.isProcessing, "Client must not be processing")
        XCTAssertNil(client.errorMessage, "No error message should be set")
    }

    func testTaskCancellationDuringRecoveryThrowsCancelledWithoutReplaying() async throws {
        let client = pipeClient()
        let cancelledExpectation = expectation(description: "Separate exits with cancelled on Task cancellation")

        let task = Task {
            do {
                _ = try await client.separate(
                    inputURL: URL(fileURLWithPath: "/tmp/song.wav"),
                    outputDirectory: URL(fileURLWithPath: "/tmp/out"),
                    settings: SeparationSettings(),
                    processPreset: nil
                )
                XCTFail("Should have thrown cancelled")
            } catch BackendClientError.cancelled {
                cancelledExpectation.fulfill()
            } catch {
                XCTFail("Expected BackendClientError.cancelled, got \(error)")
            }
        }

        guard await waitForRequests(1, client: client) else {
            return XCTFail("Separate request not registered")
        }
        let initialSepID = try XCTUnwrap(client.pendingRequests.keys.first)

        // Backend responds with needs_recovery
        client.parseMessage("""
        {"type":"error","id":"\(initialSepID)","code":"needs_recovery","error":"Backend requires explicit worker recovery before new jobs can be admitted","cleanupConfirmed":true}
        """)

        // Client sends recover_worker
        guard await waitForRequests(1, client: client) else {
            return XCTFail("recover_worker request not registered")
        }

        // Cancel the task while in recovery
        task.cancel()

        await fulfillment(of: [cancelledExpectation], timeout: 2.0)
        XCTAssertFalse(client.isProcessing)
    }
}
