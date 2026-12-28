import XCTest

@testable import AuraSplitterApp

final class SemanticVersionTests: XCTestCase {
    func testParsesPlainAndPrefixedTags() {
        XCTAssertEqual(SemanticVersion(string: "1.2.3")?.displayString, "1.2.3")
        XCTAssertEqual(SemanticVersion(string: "v2.10.0")?.displayString, "2.10.0")
        XCTAssertEqual(SemanticVersion(string: "  v0.1.0  ")?.displayString, "0.1.0")
    }

    func testRejectsNonSemver() {
        XCTAssertNil(SemanticVersion(string: "abc"))
        XCTAssertNil(SemanticVersion(string: "1.2"))
        XCTAssertNil(SemanticVersion(string: ""))
    }

    func testOrderingIncludesPrerelease() {
        let a = SemanticVersion(string: "1.0.0")!
        let b = SemanticVersion(string: "1.0.0-beta")!
        let c = SemanticVersion(string: "1.0.1")!
        XCTAssertTrue(b < a)
        XCTAssertTrue(a < c)
    }
}

final class GitHubReleaseParsingTests: XCTestCase {

final class MockURLProtocol: URLProtocol {
    static var requestHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.requestHandler else {
            XCTFail("Missing MockURLProtocol requestHandler")
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
    private func payload(assets: [[String: Any]], body: String = "", draft: Bool = false) -> Data {
        let obj: [String: Any] = [
            "tag_name": "v9.9.9",
            "name": "AuraSplitter 9.9.9",
            "draft": draft,
            "prerelease": false,
            "html_url": "https://github.com/Pavan-Gopa/KirtanSplitter/releases/tag/v9.9.9",
            "body": body,
            "assets": assets,
        ]
        return try! JSONSerialization.data(withJSONObject: obj)
    }

    func testParsesReleaseWithZipAssetAndSha256FromBody() throws {
        let assets: [[String: Any]] = [
            ["name": "AuraSplitter-9.9.9-arm64.zip", "size": 1234,
             "state": "uploaded", "browser_download_url": "https://example.org/a.zip"],
            ["name": "AuraSplitter-9.9.9-arm64.dmg", "size": 5000,
             "state": "uploaded", "browser_download_url": "https://example.org/a.dmg"],
        ]
        let shaHex = String(repeating: "ab", count: 32)
        let release = try XCTUnwrap(
            GitHubReleaseChecker.parse(
                data: payload(assets: assets, body: "notes\nsha256(AuraSplitter-9.9.9-arm64.zip) = \(shaHex)")
            )
        )
        XCTAssertEqual(release.version.displayString, "9.9.9")
        XCTAssertEqual(release.downloadURL.absoluteString, "https://example.org/a.zip")
        XCTAssertEqual(release.dmgURL?.absoluteString, "https://example.org/a.dmg")
        XCTAssertEqual(release.zipSHA256, shaHex)
        XCTAssertEqual(release.downloadSizeBytes, 1234)
    }

    func testDraftAndZiplessReleasesAreIgnored() {
        let dmgOnly: [[String: Any]] = [
            ["name": "AuraSplitter-9.9.9-arm64.dmg", "size": 1,
             "state": "uploaded", "browser_download_url": "https://example.org/a.dmg"],
        ]
        XCTAssertNil(try GitHubReleaseChecker.parse(data: payload(assets: dmgOnly)))
        XCTAssertNil(try GitHubReleaseChecker.parse(data: payload(assets: [], draft: true)))
    }

    func testDefaultSessionIsEphemeralAndCookieless() {
        let checker = GitHubReleaseChecker()
        let config = checker.session.configuration
        XCTAssertEqual(config.httpCookieAcceptPolicy, .never)
        XCTAssertFalse(config.httpShouldSetCookies)
    }

    func testFormatErrorMessageSurfacesJSONMessageAndRateLimit() {
        let json = #"{"message":"API rate limit exceeded for 127.0.0.1"}"#.data(using: .utf8)!
        let url = URL(string: "https://api.github.com")!
        let response = HTTPURLResponse(
            url: url,
            statusCode: 403,
            httpVersion: nil,
            headerFields: ["x-ratelimit-remaining": "0"]
        )!
        let formatted = GitHubReleaseChecker.formatErrorMessage(statusCode: 403, data: json, http: response)
        XCTAssertTrue(formatted.contains("403"))
        XCTAssertTrue(formatted.contains("API rate limit exceeded for 127.0.0.1"))
        XCTAssertTrue(formatted.contains("(x-ratelimit-remaining: 0)"))
    }

    func testAtomFallbackYieldsAppReleaseInfoForSampleFeed() throws {
        let sampleAtom = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <title>Release notes</title>
          <entry>
            <id>tag:github.com,2008:Repository/123/v1.1.7-beta.1</id>
            <link rel="alternate" type="text/html" href="https://github.com/Pavan-Gopa/AuraSplitter/releases/tag/v1.1.7-beta.1"/>
            <title>AuraSplitter 1.1.7 Beta</title>
            <content type="html">&lt;p&gt;Prerelease&lt;/p&gt;</content>
          </entry>
          <entry>
            <id>tag:github.com,2008:Repository/123/v1.1.6</id>
            <link rel="alternate" type="text/html" href="https://github.com/Pavan-Gopa/AuraSplitter/releases/tag/v1.1.6"/>
            <title>AuraSplitter 1.1.6</title>
            <content type="html">&lt;p&gt;sha256(AuraSplitter-1.1.6-arm64.zip) = 9b311c2625650384d442a2611e833c9f651d2839258d692fcc0da69c37cf97d2&lt;/p&gt;</content>
          </entry>
          <entry>
            <id>tag:github.com,2008:Repository/123/v1.1.5</id>
            <link rel="alternate" type="text/html" href="https://github.com/Pavan-Gopa/AuraSplitter/releases/tag/v1.1.5"/>
            <title>AuraSplitter 1.1.5</title>
            <content type="html">&lt;p&gt;Old version&lt;/p&gt;</content>
          </entry>
        </feed>
        """.data(using: .utf8)!

        let release = try XCTUnwrap(GitHubReleaseChecker.parseAtom(data: sampleAtom))
        XCTAssertEqual(release.tagName, "v1.1.6")
        XCTAssertEqual(release.version.displayString, "1.1.6")
        XCTAssertEqual(release.title, "AuraSplitter 1.1.6")
        XCTAssertEqual(
            release.downloadURL.absoluteString,
            "https://github.com/Pavan-Gopa/AuraSplitter/releases/download/v1.1.6/AuraSplitter-1.1.6-arm64.zip"
        )
        XCTAssertEqual(
            release.zipSHA256,
            "9b311c2625650384d442a2611e833c9f651d2839258d692fcc0da69c37cf97d2"
        )
        XCTAssertNil(release.downloadSizeBytes)
    }

    func testAtomFallbackUsesUnversionedAssetNameFromSha256Line() throws {
        let shaHex = String(repeating: "cd", count: 32)
        let sampleAtom = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <entry>
            <id>tag:github.com,2008:Repository/123/v1.3.0</id>
            <link rel="alternate" type="text/html" href="https://github.com/Pavan-Gopa/AuraSplitter/releases/tag/v1.3.0"/>
            <title>AuraSplitter 1.3.0</title>
            <content type="html">&lt;p&gt;sha256(AuraSplitter-arm64.zip) = \(shaHex)&lt;/p&gt;</content>
          </entry>
        </feed>
        """.data(using: .utf8)!

        let release = try XCTUnwrap(GitHubReleaseChecker.parseAtom(data: sampleAtom))
        XCTAssertEqual(release.version.displayString, "1.3.0")
        XCTAssertEqual(
            release.downloadURL.absoluteString,
            "https://github.com/Pavan-Gopa/AuraSplitter/releases/download/v1.3.0/AuraSplitter-arm64.zip"
        )
        XCTAssertEqual(release.zipSHA256, shaHex)
    }

    func testLatestReleaseSurfaces403BodyWhenAtomFails() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: config)
        let checker = GitHubReleaseChecker(session: session)

        MockURLProtocol.requestHandler = { req in
            if req.url?.path.contains("releases.atom") == true {
                return (HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
            }
            let body = #"{"message":"API rate limit exceeded for 127.0.0.1"}"#.data(using: .utf8)!
            let resp = HTTPURLResponse(url: req.url!, statusCode: 403, httpVersion: nil, headerFields: ["x-ratelimit-remaining": "0"])!
            return (resp, body)
        }

        do {
            _ = try await checker.latestRelease()
            XCTFail("Expected 403 error to be thrown")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("API rate limit exceeded for 127.0.0.1"))
            XCTAssertTrue(error.localizedDescription.contains("x-ratelimit-remaining: 0"))
        }
    }

    func testLatestReleaseFallsBackToAtomOn403() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: config)
        let checker = GitHubReleaseChecker(session: session)

        let sampleAtom = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <entry>
            <id>tag:github.com,2008:Repository/123/v1.1.6</id>
            <link rel="alternate" type="text/html" href="https://github.com/Pavan-Gopa/AuraSplitter/releases/tag/v1.1.6"/>
            <title>AuraSplitter 1.1.6</title>
            <content type="html">&lt;p&gt;Release notes&lt;/p&gt;</content>
          </entry>
        </feed>
        """.data(using: .utf8)!

        MockURLProtocol.requestHandler = { req in
            if req.url?.path.contains("releases.atom") == true {
                return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, sampleAtom)
            }
            let body = #"{"message":"API rate limit exceeded"}"#.data(using: .utf8)!
            let resp = HTTPURLResponse(url: req.url!, statusCode: 403, httpVersion: nil, headerFields: ["x-ratelimit-remaining": "0"])!
            return (resp, body)
        }

        let release = try await checker.latestRelease()
        XCTAssertEqual(release?.tagName, "v1.1.6")
        XCTAssertEqual(release?.version.displayString, "1.1.6")
    }
}

final class UpdateInstallGateTests: XCTestCase {
    func testBusyWinsOverUnsavedWork() {
        XCTAssertEqual(
            UpdateInstallGate.evaluate(isBusy: true, unsavedReasons: ["queue"]),
            .busy
        )
    }

    func testUnsavedWorkReportedWhenIdle() {
        XCTAssertEqual(
            UpdateInstallGate.evaluate(isBusy: false, unsavedReasons: ["3 file(s)"]),
            .unsavedWork(reasons: ["3 file(s)"])
        )
    }

    func testAllowedWhenIdleAndSaved() {
        XCTAssertEqual(UpdateInstallGate.evaluate(isBusy: false, unsavedReasons: []), .allowed)
    }
}

final class UpdateInstallerScriptTests: XCTestCase {
    private func render(
        pid: pid_t,
        current: String,
        staged: String,
        relaunch: Bool
    ) -> String {
        let plan = UpdateInstaller.InstallPlan(
            pidToWaitFor: pid,
            currentAppBundleURL: URL(fileURLWithPath: current),
            stagedAppBundleURL: URL(fileURLWithPath: staged),
            logFileURL: URL(fileURLWithPath: "/tmp/installer.log"),
            relaunchAfterInstall: relaunch
        )
        return UpdateInstaller.renderScript(plan: plan)
    }

    func testScriptWaitsForPidSwapsBundlesAndRelaunches() {
        let script = render(
            pid: 42_042,
            current: "/Applications/AuraSplitter.app",
            staged: "/tmp/staging/AuraSplitter.app",
            relaunch: true
        )
        XCTAssertTrue(script.contains("WAIT_PID=42042"))
        XCTAssertTrue(script.contains("'/Applications/AuraSplitter.app'"))
        XCTAssertTrue(script.contains("'/tmp/staging/AuraSplitter.app'"))
        XCTAssertTrue(script.contains("RELAUNCH=1"))
        XCTAssertTrue(script.contains("open -n"))
        // Rollback path exists for failed installs.
        XCTAssertTrue(script.contains("mv \"$BACKUP\" \"$CURRENT_APP\""))
    }

    func testRelaunchDisabledKeepsOpenBehindRuntimeFlag() {
        let script = render(
            pid: 7,
            current: "/a/AuraSplitter.app",
            staged: "/b/AuraSplitter.app",
            relaunch: false
        )
        XCTAssertTrue(script.contains("RELAUNCH=0"))
        // `open` stays guarded by the runtime flag rather than being stripped.
        XCTAssertTrue(script.contains("[ \"$RELAUNCH\" = \"1\" ]"))
    }
}
