import Network
import XCTest
@testable import AuraSplitterApp

@MainActor
final class CancelStaleProcessControlTests: XCTestCase {
    private func pipeClient() -> BackendClient {
        let client = BackendClient()
        client.isReady = true
        client.inputPipe = Pipe()
        return client
    }

    private func waitForRequests(_ count: Int, client: BackendClient) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while client.pendingRequests.count != count, ContinuousClock.now < deadline {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return client.pendingRequests.count == count
    }

    private func separateExpectingCancellation(
        client: BackendClient,
        completed: XCTestExpectation
    ) -> Task<Void, Never> {
        Task {
            defer { completed.fulfill() }
            do {
                _ = try await client.separate(
                    inputURL: URL(fileURLWithPath: "/unused-test-input.wav"),
                    outputDirectory: URL(fileURLWithPath: "/unused-test-output"),
                    settings: SeparationSettings(),
                    processPreset: nil
                )
                XCTFail("Cancelled separation must not publish a result")
            } catch BackendClientError.cancelled {
                // This is the typed error ContentView handles without a Failed-file alert.
            } catch {
                XCTFail("Cancel reached the Failed-file error branch: \(error)")
            }
        }
    }

    func testRealSeparationCancelWithoutACKReturnsAndDoesNotBecomeFileFailure() async {
        let client = pipeClient()
        defer { client.handleConnectionLost(error: nil) }
        let separated = expectation(description: "Separation exits with cancellation")
        let separation = separateExpectingCancellation(client: client, completed: separated)
        defer { separation.cancel() }
        let registered = await waitForRequests(1, client: client)
        guard registered else { return XCTFail("Separation request was not registered") }
        let cancelled = expectation(description: "Cancel exits without ACK")
        let start = ContinuousClock.now
        let cancel = Task {
            await client.cancelCurrentOperation()
            cancelled.fulfill()
        }
        defer { cancel.cancel() }

        await fulfillment(of: [separated, cancelled], timeout: 2.5)

        XCTAssertLessThanOrEqual(start.duration(to: .now), .seconds(2.5))
        XCTAssertFalse(client.isCancelling)
        XCTAssertFalse(client.isProcessing)
        XCTAssertFalse(client.isReady)
        XCTAssertNil(client.errorMessage)
        let presentation = ProcessingControlPresentation(
            isReady: client.isReady, isProcessing: client.isProcessing, isCancelling: client.isCancelling
        )
        XCTAssertEqual(presentation.primaryTitle, "Restart")
        XCTAssertFalse(presentation.isPrimaryDisabled(hasSelectedSources: false))
    }

    func testCancelACKKeepsBackendReadyAndLateTerminalCannotBecomeFileFailure() async throws {
        let client = pipeClient()
        defer { client.handleConnectionLost(error: nil) }
        let separated = expectation(description: "ACK cancels separation")
        let separation = separateExpectingCancellation(client: client, completed: separated)
        defer { separation.cancel() }
        let registered = await waitForRequests(1, client: client)
        guard registered else { return XCTFail("Separation request was not registered") }
        let separationID = try XCTUnwrap(client.pendingRequests.keys.first)
        let cancelled = expectation(description: "ACK completes Cancel")
        let cancel = Task {
            await client.cancelCurrentOperation()
            cancelled.fulfill()
        }
        defer { cancel.cancel() }
        let cancelRegistered = await waitForRequests(2, client: client)
        guard cancelRegistered else { return XCTFail("Cancel request was not registered") }
        let cancelID = try XCTUnwrap(client.pendingRequests.keys.first { $0 != separationID })
        client.parseMessage("""
        {"type":"response","id":"\(cancelID)","result":{"status":"cancelling"}}
        """)
        await fulfillment(of: [separated, cancelled], timeout: 1)
        client.parseMessage("""
        {"type":"error","id":"\(separationID)","code":"cancelled","error":"Operation cancelled","cleanupConfirmed":true}
        """)

        XCTAssertTrue(client.isReady)
        XCTAssertFalse(client.isProcessing)
        XCTAssertFalse(client.isCancelling)
        XCTAssertNil(client.errorMessage)
        XCTAssertNil(client.lastSummary)
    }

    func testRealSeparationResetDuringCancelHasCancellationErrorNotBackendError() async {
        let client = pipeClient()
        defer { client.handleConnectionLost(error: nil) }
        let separated = expectation(description: "Reset cancels separation")
        let separation = separateExpectingCancellation(client: client, completed: separated)
        defer { separation.cancel() }
        let registered = await waitForRequests(1, client: client)
        guard registered else { return XCTFail("Separation request was not registered") }
        let cancelled = expectation(description: "Reset unblocks Cancel")
        let cancel = Task {
            await client.cancelCurrentOperation()
            cancelled.fulfill()
        }
        defer { cancel.cancel() }
        let cancelRegistered = await waitForRequests(2, client: client)
        guard cancelRegistered else { return XCTFail("Cancel request was not registered") }

        client.handleConnectionLost(error: NWError.posix(.ECONNRESET))
        await fulfillment(of: [separated, cancelled], timeout: 1)

        XCTAssertFalse(client.isCancelling)
        XCTAssertFalse(client.isProcessing)
        XCTAssertNil(client.errorMessage)
    }

    func testAutomationCancelUnblocksBackendRequestWithoutACK() async {
        let store = AutomationWizardStore()
        store.runProgress.phase = .running
        let client = pipeClient()
        defer { client.handleConnectionLost(error: nil) }
        let separated = expectation(description: "Wizard Cancel stops backend separation")
        let separation = separateExpectingCancellation(client: client, completed: separated)
        defer { separation.cancel() }
        let registered = await waitForRequests(1, client: client)
        guard registered else { return XCTFail("Separation request was not registered") }

        store.cancelProcess(backend: client)
        await fulfillment(of: [separated], timeout: 2.5)

        XCTAssertEqual(store.runProgress.phase, .cancelled)
        XCTAssertFalse(store.isProcessing)
        XCTAssertNil(store.stepError)
        XCTAssertFalse(client.isProcessing)
        XCTAssertFalse(client.isCancelling)
        XCTAssertNil(client.errorMessage)
    }

    func testReadyHandshakeForeignParentCannotBeAdopted() {
        let client = BackendClient()
        let currentPID = Int(ProcessInfo.processInfo.processIdentifier)
        client.parseMessage("""
        {"type":"ready","lifecycleVersion":1,"parentPid":\(currentPID + 1),"pid":4242}
        """)
        XCTAssertFalse(BackendClient.shouldAdoptExistingBackend(
            lifecycleVersion: client.lifecycleVersion,
            parentPid: client.backendParentPID,
            currentPid: currentPID
        ))
    }

    func testLifecycleZeroIsPresentButStillRequiresOwningParent() {
        XCTAssertTrue(BackendClient.shouldAdoptExistingBackend(
            lifecycleVersion: 0, parentPid: 1234, currentPid: 1234
        ))
        XCTAssertFalse(BackendClient.shouldAdoptExistingBackend(
            lifecycleVersion: 0, parentPid: 5678, currentPid: 1234
        ))
        XCTAssertFalse(BackendClient.shouldAdoptExistingBackend(
            lifecycleVersion: 0, parentPid: nil, currentPid: 1234
        ))
    }

    func testStaleConnectionCannotReplaceNewHandshakeOrSurfaceFailure() {
        let client = BackendClient()
        client.handleConnectionLost(error: nil, generation: 0)
        client.parseMessage("""
        {"type":"ready","lifecycleVersion":1,"parentPid":1234,"pid":4242}
        """, generation: 1)
        client.parseMessage("""
        {"type":"ready","parentPid":5678,"pid":9999}
        """, generation: 0)
        client.parseMessage("""
        {"type":"error","error":"Old connection failed"}
        """, generation: 0)
        client.handleConnectionLost(error: NWError.posix(.ECONNRESET), generation: 0)

        XCTAssertTrue(client.isReady)
        XCTAssertTrue(BackendClient.shouldAdoptExistingBackend(
            lifecycleVersion: client.lifecycleVersion,
            parentPid: client.backendParentPID,
            currentPid: 1234
        ))
        XCTAssertNil(client.errorMessage)
    }

    func testCancellingTakesPrecedenceOverRunningAndUnavailableAndSourceSelection() {
        for isReady in [false, true] {
            for isProcessing in [false, true] {
                let presentation = ProcessingControlPresentation(
                    isReady: isReady, isProcessing: isProcessing, isCancelling: true
                )
                XCTAssertEqual(presentation.primaryTitle, "Cancelling")
                XCTAssertTrue(presentation.isPrimaryDisabled(hasSelectedSources: false))
                XCTAssertTrue(presentation.isPrimaryDisabled(hasSelectedSources: true))
                XCTAssertTrue(presentation.isBusy)
            }
        }
    }

    func testRunningCanAlwaysCancelEvenAfterSourcesDisappearOrBackendBecomesUnavailable() {
        let presentation = ProcessingControlPresentation(isReady: false, isProcessing: true, isCancelling: false)
        XCTAssertEqual(presentation.primaryTitle, "Cancel")
        XCTAssertFalse(presentation.isPrimaryDisabled(hasSelectedSources: false))
    }

    func testIdleCannotStartWithoutSelectedSources() {
        let presentation = ProcessingControlPresentation(isReady: true, isProcessing: false, isCancelling: false)
        XCTAssertTrue(presentation.isPrimaryDisabled(hasSelectedSources: false))
        XCTAssertFalse(presentation.isPrimaryDisabled(hasSelectedSources: true))
    }
}
