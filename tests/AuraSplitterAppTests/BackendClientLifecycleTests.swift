import XCTest
@testable import AuraSplitterApp

@MainActor
final class BackendClientLifecycleTests: XCTestCase {
    func testShouldAdoptExistingBackendWhenLifecycleSetAndParentPidMatches() {
        let currentPid = 1234
        XCTAssertTrue(
            BackendClient.shouldAdoptExistingBackend(
                lifecycleVersion: 1,
                parentPid: currentPid,
                currentPid: currentPid
            ),
            "Must adopt when lifecycleVersion is present and parentPid equals currentPid"
        )
    }

    func testShouldRefuseAdoptionWhenLifecycleVersionIsNil() {
        let currentPid = 1234
        XCTAssertFalse(
            BackendClient.shouldAdoptExistingBackend(
                lifecycleVersion: nil,
                parentPid: currentPid,
                currentPid: currentPid
            ),
            "Must refuse when lifecycleVersion is nil (legacy in-process backend)"
        )
    }

    func testShouldRefuseAdoptionWhenParentPidIsNil() {
        let currentPid = 1234
        XCTAssertFalse(
            BackendClient.shouldAdoptExistingBackend(
                lifecycleVersion: 1,
                parentPid: nil,
                currentPid: currentPid
            ),
            "Must refuse when parentPid is nil"
        )
    }

    func testShouldRefuseAdoptionWhenParentPidMismatches() {
        let currentPid = 1234
        let otherPid = 5678
        XCTAssertFalse(
            BackendClient.shouldAdoptExistingBackend(
                lifecycleVersion: 1,
                parentPid: otherPid,
                currentPid: currentPid
            ),
            "Must refuse when parentPid does not match currentPid"
        )
    }

    func testIsLoopbackHost() {
        XCTAssertTrue(BackendClient.isLoopbackHost("127.0.0.1"))
        XCTAssertTrue(BackendClient.isLoopbackHost("localhost"))
        XCTAssertTrue(BackendClient.isLoopbackHost("::1"))
        XCTAssertTrue(BackendClient.isLoopbackHost(" 127.0.0.1 "))
        XCTAssertFalse(BackendClient.isLoopbackHost("0.0.0.0"))
        XCTAssertFalse(BackendClient.isLoopbackHost("192.168.1.10"))
        XCTAssertFalse(BackendClient.isLoopbackHost("example.com"))
    }

    func testReclaimBackendListenerWithKnownPIDTerminatesKnownPID() async {
        let client = BackendClient()
        var terminatedPIDs: [Int] = []
        client.processTerminator = { pid in
            terminatedPIDs.append(pid)
        }
        var resolverCalled = false
        client.tcpListenPIDResolver = { _, _ in
            resolverCalled = true
            return 9999
        }

        await client.reclaimBackendListener(host: "127.0.0.1", port: 51273, knownPID: 4321)

        XCTAssertEqual(terminatedPIDs, [4321], "Must terminate known PID directly")
        XCTAssertFalse(resolverCalled, "Must not call resolver when known PID is provided")
    }

    func testReclaimBackendListenerWithoutKnownPIDResolvesUniqueListenPID() async {
        let client = BackendClient()
        var terminatedPIDs: [Int] = []
        client.processTerminator = { pid in
            terminatedPIDs.append(pid)
        }
        client.tcpListenPIDResolver = { host, port in
            XCTAssertEqual(host, "127.0.0.1")
            XCTAssertEqual(port, 51273)
            return 8765
        }

        await client.reclaimBackendListener(host: "127.0.0.1", port: 51273, knownPID: nil)

        XCTAssertEqual(terminatedPIDs, [8765], "Must terminate resolved loopback listen PID")
    }

    func testReclaimBackendListenerOnNonLoopbackHostDoesNotResolveOrTerminate() async {
        let client = BackendClient()
        var terminatedPIDs: [Int] = []
        client.processTerminator = { pid in
            terminatedPIDs.append(pid)
        }
        var resolverCalled = false
        client.tcpListenPIDResolver = { _, _ in
            resolverCalled = true
            return 8765
        }

        await client.reclaimBackendListener(host: "192.168.1.50", port: 51273, knownPID: nil)

        XCTAssertTrue(terminatedPIDs.isEmpty, "Must never terminate processes on non-loopback host")
        XCTAssertFalse(resolverCalled, "Must not invoke resolver on non-loopback host")
    }

    func testReclaimBackendListenerNeverTerminatesSelfAppPID() async {
        let client = BackendClient()
        var terminatedPIDs: [Int] = []
        client.processTerminator = { pid in
            terminatedPIDs.append(pid)
        }
        let currentPid = Int(ProcessInfo.processInfo.processIdentifier)
        client.tcpListenPIDResolver = { _, _ in
            currentPid
        }

        // Neither via knownPID nor via resolver
        await client.reclaimBackendListener(host: "127.0.0.1", port: 51273, knownPID: currentPid)
        XCTAssertTrue(terminatedPIDs.isEmpty, "Must never terminate app's own PID via knownPID")

        await client.reclaimBackendListener(host: "127.0.0.1", port: 51273, knownPID: nil)
        XCTAssertTrue(terminatedPIDs.isEmpty, "Must never terminate app's own PID via resolver")
    }
}
