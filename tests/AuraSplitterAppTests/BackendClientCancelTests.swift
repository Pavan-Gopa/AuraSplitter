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
        // code == "cancelled" always suppresses
        XCTAssertTrue(BackendClient.shouldSuppressErrorMessage(code: "cancelled", requestID: nil, cancelledRequestIDs: []))
        XCTAssertTrue(BackendClient.shouldSuppressErrorMessage(code: "cancelled", requestID: "r1", cancelledRequestIDs: ["r1"]))
        XCTAssertTrue(BackendClient.shouldSuppressErrorMessage(code: "cancelled", requestID: "r2", cancelledRequestIDs: []))

        // code != "cancelled" (genuine error codes) never suppress
        XCTAssertFalse(BackendClient.shouldSuppressErrorMessage(code: "worker_error", requestID: "r1", cancelledRequestIDs: ["r1"]))
        XCTAssertFalse(BackendClient.shouldSuppressErrorMessage(code: "timeout", requestID: "r1", cancelledRequestIDs: ["r1"]))
        XCTAssertFalse(BackendClient.shouldSuppressErrorMessage(code: "preflight_failed", requestID: "r1", cancelledRequestIDs: ["r1"]))

        // code == nil suppresses only when requestID is in cancelledRequestIDs
        XCTAssertTrue(BackendClient.shouldSuppressErrorMessage(code: nil, requestID: "r1", cancelledRequestIDs: ["r1"]))
        XCTAssertFalse(BackendClient.shouldSuppressErrorMessage(code: nil, requestID: "r2", cancelledRequestIDs: ["r1"]))
        XCTAssertFalse(BackendClient.shouldSuppressErrorMessage(code: nil, requestID: nil, cancelledRequestIDs: ["r1"]))
        XCTAssertFalse(BackendClient.shouldSuppressErrorMessage(code: nil, requestID: nil, cancelledRequestIDs: []))
    }
}
