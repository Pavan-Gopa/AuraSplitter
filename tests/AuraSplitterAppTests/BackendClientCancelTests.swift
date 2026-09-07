import XCTest
@testable import AuraSplitterApp

@MainActor
final class BackendClientCancelTests: XCTestCase {
    func testPostAckTerminalWithCancelledCodeDoesNotSetErrorMessage() {
        let client = BackendClient()
        let payload = """
        {"type":"error","code":"cancelled","error":"Operation cancelled"}
        """
        client.parseMessage(payload)
        XCTAssertNil(client.errorMessage, "post-ACK terminal with code=cancelled must not set errorMessage")
    }

    func testNeedsRecoveryCodeDoesNotSetErrorMessage() {
        let client = BackendClient()
        let payload = """
        {"type":"error","code":"needs_recovery","error":"Backend requires explicit worker recovery before new jobs can be admitted"}
        """
        client.parseMessage(payload)
        XCTAssertNil(client.errorMessage, "error with code=needs_recovery must not set errorMessage")
    }

    func testPostAckTerminalWithCancelledCodeAndRequestIDDoesNotSetErrorMessageAndPrunesSet() {
        let client = BackendClient()
        let requestID = "req-cancel-123"
        client.cancelledRequestIDs.insert(requestID)

        let payload = """
        {"type":"error","id":"\(requestID)","error":"Operation cancelled","code":"cancelled","cleanupConfirmed":true}
        """
        client.parseMessage(payload)

        XCTAssertNil(client.errorMessage, "Cancelled terminal must not set errorMessage")
        XCTAssertFalse(client.cancelledRequestIDs.contains(requestID), "Terminal error must prune requestID from cancelledRequestIDs")
    }

    func testPostAckTerminalWithCancelledRequestIDAndNilCodeDoesNotSetErrorMessageAndPrunesSet() {
        let client = BackendClient()
        let requestID = "req-cancel-456"
        client.cancelledRequestIDs.insert(requestID)

        let payload = """
        {"type":"error","id":"\(requestID)","error":"Operation cancelled"}
        """
        client.parseMessage(payload)

        XCTAssertNil(client.errorMessage, "Cancelled request without code must not set errorMessage")
        XCTAssertFalse(client.cancelledRequestIDs.contains(requestID), "Terminal error must prune requestID from cancelledRequestIDs")
    }

    func testGenuineErrorSetsErrorMessageEvenIfRequestIDWasInCancelledRequestIDs() {
        let client = BackendClient()
        let requestID = "req-fail-789"
        client.cancelledRequestIDs.insert(requestID)

        let payload = """
        {"type":"error","id":"\(requestID)","error":"Worker crashed with signal 9","code":"worker_error"}
        """
        client.parseMessage(payload)

        XCTAssertEqual(client.errorMessage, "Worker crashed with signal 9", "Non-cancelled error code must set errorMessage even if request was in cancelledRequestIDs")
        XCTAssertFalse(client.cancelledRequestIDs.contains(requestID), "Terminal error must prune requestID from cancelledRequestIDs")
    }

    func testGenuineErrorWithoutCancelledRequestIDSetsErrorMessage() {
        let client = BackendClient()
        let payload = """
        {"type":"error","id":"req-oom-001","error":"GPU memory exhausted","code":"out_of_memory"}
        """
        client.parseMessage(payload)

        XCTAssertEqual(client.errorMessage, "GPU memory exhausted")
    }

    func testUncodedErrorWithoutCancelledRequestIDSetsErrorMessage() {
        let client = BackendClient()
        let payload = """
        {"type":"error","error":"Unexpected failure"}
        """
        client.parseMessage(payload)

        XCTAssertEqual(client.errorMessage, "Unexpected failure")
    }

    func testSuppressionPredicateMatrix() {
        // code == "cancelled" or "needs_recovery" always suppresses
        XCTAssertTrue(BackendClient.shouldSuppressErrorMessage(code: "cancelled", requestID: nil, cancelledRequestIDs: []))
        XCTAssertTrue(BackendClient.shouldSuppressErrorMessage(code: "cancelled", requestID: "r1", cancelledRequestIDs: ["r1"]))
        XCTAssertTrue(BackendClient.shouldSuppressErrorMessage(code: "cancelled", requestID: "r2", cancelledRequestIDs: []))
        XCTAssertTrue(BackendClient.shouldSuppressErrorMessage(code: "needs_recovery", requestID: nil, cancelledRequestIDs: []))
        XCTAssertTrue(BackendClient.shouldSuppressErrorMessage(code: "needs_recovery", requestID: "r1", cancelledRequestIDs: ["r1"]))
        XCTAssertTrue(BackendClient.shouldSuppressErrorMessage(code: "needs_recovery", requestID: "r2", cancelledRequestIDs: []))

        // code != "cancelled" && code != "needs_recovery" (genuine error codes) never suppress
        XCTAssertFalse(BackendClient.shouldSuppressErrorMessage(code: "worker_error", requestID: "r1", cancelledRequestIDs: ["r1"]))
        XCTAssertFalse(BackendClient.shouldSuppressErrorMessage(code: "timeout", requestID: "r1", cancelledRequestIDs: ["r1"]))
        XCTAssertFalse(BackendClient.shouldSuppressErrorMessage(code: "preflight_failed", requestID: "r1", cancelledRequestIDs: ["r1"]))
        // code == nil suppresses only when requestID is in cancelledRequestIDs
        XCTAssertTrue(BackendClient.shouldSuppressErrorMessage(code: nil, requestID: "r1", cancelledRequestIDs: ["r1"]))
        XCTAssertFalse(BackendClient.shouldSuppressErrorMessage(code: nil, requestID: "r2", cancelledRequestIDs: ["r1"]))
        XCTAssertFalse(BackendClient.shouldSuppressErrorMessage(code: nil, requestID: nil, cancelledRequestIDs: ["r1"]))
        XCTAssertFalse(BackendClient.shouldSuppressErrorMessage(code: nil, requestID: nil, cancelledRequestIDs: []))
    }

    func testCancelDisconnectWithNWError54DoesNotSetErrorMessageAndResumesPendingAsCancelled() async {
        let client = BackendClient()
        client.isProcessing = true
        client.isCancelling = true

        let expectation = expectation(description: "Continuation resumed with cancelled error")
        let requestID = "req-test-sep"

        Task {
            do {
                _ = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[String: Any], Error>) in
                    client.pendingRequests[requestID] = continuation
                }
                XCTFail("Should not have succeeded")
            } catch BackendClientError.cancelled {
                expectation.fulfill()
            } catch {
                XCTFail("Expected BackendClientError.cancelled, got \(error)")
            }
        }

        try? await Task.sleep(nanoseconds: 50_000_000)

        let nwError = NSError(domain: "NSPOSIXErrorDomain", code: 54, userInfo: [NSLocalizedDescriptionKey: "Connection reset by peer"])
        client.handleConnectionLost(error: nwError)

        await fulfillment(of: [expectation], timeout: 2.0)

        XCTAssertNil(client.errorMessage, "cancel-disconnect with NWError 54 must NOT set errorMessage")
        XCTAssertFalse(client.isCancelling, "isCancelling must reset to false")
        XCTAssertFalse(client.isProcessing, "isProcessing must reset to false")
        XCTAssertEqual(client.currentStage, "Cancelled")
        XCTAssertEqual(client.statusLine, "Cancelled by user")
    }

    func testCancelDisconnectWithNilErrorDoesNotSetErrorMessageAndResumesPendingAsCancelled() async {
        let client = BackendClient()
        client.isProcessing = true
        client.isCancelling = true

        let expectation = expectation(description: "Continuation resumed with cancelled error")
        let requestID = "req-test-eof"

        Task {
            do {
                _ = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[String: Any], Error>) in
                    client.pendingRequests[requestID] = continuation
                }
                XCTFail("Should not have succeeded")
            } catch BackendClientError.cancelled {
                expectation.fulfill()
            } catch {
                XCTFail("Expected BackendClientError.cancelled, got \(error)")
            }
        }

        try? await Task.sleep(nanoseconds: 50_000_000)

        client.handleConnectionLost(error: nil)

        await fulfillment(of: [expectation], timeout: 2.0)

        XCTAssertNil(client.errorMessage, "cancel-disconnect with nil error must NOT set errorMessage")
        XCTAssertFalse(client.isCancelling)
        XCTAssertFalse(client.isProcessing)
    }

    func testDisconnectWhileNotCancellingSetsBackendErrorOnPendingRequests() async {
        let client = BackendClient()
        client.isProcessing = true
        client.isCancelling = false

        let expectation = expectation(description: "Continuation resumed with backend error")
        let requestID = "req-test-fail"

        Task {
            do {
                _ = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[String: Any], Error>) in
                    client.pendingRequests[requestID] = continuation
                }
                XCTFail("Should not have succeeded")
            } catch BackendClientError.backend(let msg) {
                XCTAssertTrue(msg.contains("Connection reset by peer"))
                expectation.fulfill()
            } catch {
                XCTFail("Expected BackendClientError.backend, got \(error)")
            }
        }

        try? await Task.sleep(nanoseconds: 50_000_000)

        let nwError = NSError(domain: "NSPOSIXErrorDomain", code: 54, userInfo: [NSLocalizedDescriptionKey: "Connection reset by peer"])
        client.handleConnectionLost(error: nwError)

        await fulfillment(of: [expectation], timeout: 2.0)

        XCTAssertEqual(client.currentStage, "Backend unavailable")
        XCTAssertEqual(client.statusLine, "Backend disconnected")
    }

    func testCancelOperationTimesOutWithinTwoAndAHalfSecondsWhenBackendDoesNotRespond() async {
        let client = BackendClient()
        client.isReady = true
        client.isProcessing = true
        client.inputPipe = Pipe()

        let activeExpectation = expectation(description: "Active operation resumed as cancelled")
        let activeRequestID = "req-active-sep"
        Task {
            do {
                _ = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[String: Any], Error>) in
                    client.pendingRequests[activeRequestID] = continuation
                }
                XCTFail("Should not have succeeded")
            } catch BackendClientError.cancelled {
                activeExpectation.fulfill()
            } catch {
                XCTFail("Expected BackendClientError.cancelled, got \(error)")
            }
        }

        let cancelExpectation = expectation(description: "Cancel returns within 2.5s when no ACK arrives")
        let start = Date()

        Task { @MainActor in
            await client.cancelCurrentOperation()
            cancelExpectation.fulfill()
        }

        await fulfillment(of: [activeExpectation, cancelExpectation], timeout: 3.0)

        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThanOrEqual(elapsed, 2.5, "Cancel operation must return within ~2.5s when no ACK arrives, elapsed: \(elapsed)s")
        XCTAssertGreaterThanOrEqual(elapsed, 1.8, "Cancel operation must wait for the ~2s timeout before returning, elapsed: \(elapsed)s")
        XCTAssertNil(client.errorMessage, "Timeout cancel must NOT set errorMessage")
        XCTAssertFalse(client.isCancelling, "isCancelling must reset to false")
        XCTAssertFalse(client.isProcessing, "isProcessing must reset to false")
        XCTAssertEqual(client.currentStage, "Cancelled")
        XCTAssertEqual(client.statusLine, "Cancelled by user")
    }

    func testSendRequestObservesTaskCancellationAndResumesContinuation() async {
        let client = BackendClient()
        client.isReady = true
        client.inputPipe = Pipe()

        let expectation = expectation(description: "sendRequest throws cancelled on task cancellation")
        let requestID = "req-send-to-cancel"

        let task = Task {
            do {
                _ = try await client.sendRequest(method: "test_method", params: [:], requestID: requestID)
                XCTFail("sendRequest should have been cancelled")
            } catch BackendClientError.cancelled {
                expectation.fulfill()
            } catch {
                XCTFail("Expected BackendClientError.cancelled, got \(error)")
            }
        }

        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNotNil(client.pendingRequests[requestID], "Continuation should be registered in pendingRequests")

        task.cancel()

        await fulfillment(of: [expectation], timeout: 2.0)
        XCTAssertNil(client.pendingRequests[requestID], "Continuation should be removed from pendingRequests")
    }
}
