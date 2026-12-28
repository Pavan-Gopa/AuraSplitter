import Foundation

/// Abstraction so UpdateService can be tested without the network.
protocol ReleaseChecking {
    func latestRelease() async throws -> AppReleaseInfo?
}

/// Abstraction for downloading the update archive with progress.
protocol ReleaseDownloading {
    func download(from url: URL, to destination: URL, progress: @escaping (Double) -> Void) async throws
}

struct GitHubReleaseChecker: ReleaseChecking {
    let session: URLSession

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieAcceptPolicy = .never
            config.httpShouldSetCookies = false
            config.timeoutIntervalForRequest = 20
            config.timeoutIntervalForResource = 60
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: config)
        }
    }

    func latestRelease() async throws -> AppReleaseInfo? {
        var request = URLRequest(url: UpdateConstants.releasesAPIURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("AuraSplitter-Updater", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw UpdateError.network("GitHub returned a non-HTTP response")
            }
            switch http.statusCode {
            case 200:
                return try GitHubReleaseChecker.parse(data: data)
            case 404:
                return nil // No published releases yet.
            case 403, 429:
                if let fallback = try? await fetchAtomFallback() {
                    return fallback
                }
                throw UpdateError.network(Self.formatErrorMessage(statusCode: http.statusCode, data: data, http: http))
            default:
                throw UpdateError.network(Self.formatErrorMessage(statusCode: http.statusCode, data: data, http: http))
            }
        } catch let error as UpdateError {
            throw error
        } catch {
            if let fallback = try? await fetchAtomFallback() {
                return fallback
            }
            throw UpdateError.network(error.localizedDescription)
        }
    }

    private func fetchAtomFallback() async throws -> AppReleaseInfo? {
        var request = URLRequest(url: UpdateConstants.releasesAtomURL)
        request.setValue("application/atom+xml", forHTTPHeaderField: "Accept")
        request.setValue("AuraSplitter-Updater", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            return nil
        }
        return try GitHubReleaseChecker.parseAtom(data: data)
    }

    static func formatErrorMessage(statusCode: Int, data: Data, http: HTTPURLResponse) -> String {
        var msg = "GitHub API returned HTTP \(statusCode)"
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let message = json["message"] as? String, !message.isEmpty {
            msg += ": \(message)"
        }
        if let remaining = http.value(forHTTPHeaderField: "x-ratelimit-remaining") ?? (http.allHeaderFields["x-ratelimit-remaining"] as? String) {
            msg += " (x-ratelimit-remaining: \(remaining))"
        }
        return msg
    }
    enum UpdateError: LocalizedError {
        case network(String)
        case malformedPayload(String)

        var errorDescription: String? {
            switch self {
            case .network(let message): return message
            case .malformedPayload(let message): return message
            }
        }
    }

    // MARK: - Parsing

    static func parse(data: Data) throws -> AppReleaseInfo? {
        let payload: GitHubRelease
        do {
            payload = try JSONDecoder().decode(GitHubRelease.self, from: data)
        } catch {
            throw UpdateError.malformedPayload("Could not decode release payload: \(error.localizedDescription)")
        }
        if payload.draft { return nil }

        let zipAsset = preferredAsset(from: payload.assets, suffix: ".zip")
        guard let zipAsset else { return nil } // Release without an installable archive.
        guard let version = SemanticVersion(string: payload.tagName) else { return nil }

        return AppReleaseInfo(
            version: version,
            tagName: payload.tagName,
            title: payload.name ?? payload.tagName,
            notesURL: payload.htmlURL,
            downloadURL: URL(string: zipAsset.browserDownloadURL)!,
            downloadSizeBytes: zipAsset.size,
            zipSHA256: sha256FromBody(payload.body ?? "", assetName: zipAsset.name),
            dmgURL: preferredAsset(from: payload.assets, suffix: ".dmg").map { URL(string: $0.browserDownloadURL)! }
        )
    }

    static func parseAtom(data: Data) throws -> AppReleaseInfo? {
        let entries = AtomFeedParser().parse(data: data)
        var candidates: [(version: SemanticVersion, tag: String, entry: AtomFeedParser.Entry)] = []

        for entry in entries {
            var tag: String? = nil
            if let range = entry.linkHref.range(of: "/releases/tag/") {
                tag = String(entry.linkHref[range.upperBound...])
            } else if let lastSlash = entry.id.lastIndex(of: "/") {
                tag = String(entry.id[entry.id.index(after: lastSlash)...])
            }
            guard let rawTag = tag?.removingPercentEncoding?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTag.isEmpty else {
                continue
            }
            guard let version = SemanticVersion(string: rawTag), version.prerelease == nil else {
                continue
            }
            candidates.append((version: version, tag: rawTag, entry: entry))
        }

        guard let best = candidates.max(by: { $0.version < $1.version }) else {
            return nil
        }

        let tagName = best.tag
        let version = best.version
        let entry = best.entry
        let resolvedZipName = assetNameFromBody(entry.content) ?? "AuraSplitter-arm64.zip"
        let resolvedDmgName = resolvedZipName.hasSuffix(".zip")
            ? String(resolvedZipName.dropLast(4)) + ".dmg"
            : "AuraSplitter-arm64.dmg"
        let zipURLString = "https://github.com/\(UpdateConstants.repoOwner)/\(UpdateConstants.repoName)/releases/download/\(tagName)/\(resolvedZipName)"
        let dmgURLString = "https://github.com/\(UpdateConstants.repoOwner)/\(UpdateConstants.repoName)/releases/download/\(tagName)/\(resolvedDmgName)"

        return AppReleaseInfo(
            version: version,
            tagName: tagName,
            title: entry.title.isEmpty ? tagName : entry.title,
            notesURL: entry.linkHref.isEmpty ? nil : entry.linkHref,
            downloadURL: URL(string: zipURLString)!,
            downloadSizeBytes: nil,
            zipSHA256: sha256FromBody(entry.content, assetName: resolvedZipName),
            dmgURL: URL(string: dmgURLString)
        )
    }

    private static func assetNameFromBody(_ body: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"sha256\s*\(\s*([^)\s]+\.zip)\s*\)\s*[:=]\s*[0-9a-fA-F]{64}"#) else {
            return nil
        }
        let range = NSRange(body.startIndex..., in: body)
        guard let match = regex.firstMatch(in: body, range: range),
              let nameRange = Range(match.range(at: 1), in: body)
        else { return nil }
        return String(body[nameRange])
    }

    private static func preferredAsset(from assets: [GitHubAsset], suffix: String) -> GitHubAsset? {
        let matching = assets.filter { $0.name.lowercased().hasSuffix(suffix) && !$0.state.isEmpty && $0.state == "uploaded" }
        // Prefer arm64 builds, then the newest name for determinism.
        return matching.first { $0.name.lowercased().contains("arm64") } ?? matching.sorted { $0.name > $1.name }.first
    }

    /// Release body convention (written by script/release.sh):
    ///   sha256(AuraSplitter-1.2.3-arm64.zip) = <64 hex chars>
    static func sha256FromBody(_ body: String, assetName: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"sha256\s*\([^)]*\)\s*[:=]\s*([0-9a-fA-F]{64})"#) else {
            return nil
        }
        let range = NSRange(body.startIndex..., in: body)
        guard let match = regex.firstMatch(in: body, range: range),
              let hexRange = Range(match.range(at: 1), in: body)
        else { return nil }
        return body[hexRange].lowercased()
    }
}

final class AtomFeedParser: NSObject, XMLParserDelegate {
    struct Entry {
        var id: String = ""
        var linkHref: String = ""
        var title: String = ""
        var content: String = ""
    }

    private var entries: [Entry] = []
    private var currentEntry: Entry?
    private var currentElement = ""
    private var currentText = ""

    func parse(data: Data) -> [Entry] {
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
        return entries
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        currentElement = elementName
        currentText = ""
        if elementName == "entry" {
            currentEntry = Entry()
        } else if elementName == "link", currentEntry != nil {
            if let href = attributeDict["href"] {
                if attributeDict["rel"] == "alternate" || currentEntry?.linkHref.isEmpty == true {
                    currentEntry?.linkHref = href
                }
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        if elementName == "entry" {
            if let entry = currentEntry {
                entries.append(entry)
            }
            currentEntry = nil
        } else if currentEntry != nil {
            switch elementName {
            case "id":
                currentEntry?.id = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            case "title":
                currentEntry?.title = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            case "content":
                currentEntry?.content = currentText
            default:
                break
            }
        }
        currentElement = ""
    }
}

private struct GitHubRelease: Decodable {
    let tagName: String
    let name: String?
    let draft: Bool
    let prerelease: Bool
    let htmlURL: String
    let body: String?
    let assets: [GitHubAsset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case draft
        case prerelease
        case htmlURL = "html_url"
        case body
        case assets
    }
}

struct GitHubAsset: Decodable {
    let name: String
    let size: Int
    let state: String
    let browserDownloadURL: String

    enum CodingKeys: String, CodingKey {
        case name
        case size
        case state
        case browserDownloadURL = "browser_download_url"
    }
}

/// Downloads via URLSessionDownloadDelegate so real byte progress is reported.
final class ReleaseDownloadDelegate: NSObject, URLSessionDownloadDelegate {
    let progressHandler: (Double) -> Void
    let destinationURL: URL
    private var continuation: CheckedContinuation<URL, Error>?

    init(destinationURL: URL, progressHandler: @escaping (Double) -> Void) {
        self.destinationURL = destinationURL
        self.progressHandler = progressHandler
    }

    func start(_ session: URLSession, url: URL) async throws -> URL {
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let task = session.downloadTask(with: url)
            task.delegate = self
            task.resume()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        progressHandler(min(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite), 0.999))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The temp file is deleted when this method returns — capture it NOW.
        do {
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try FileManager.default.removeItem(at: destinationURL)
            }
            try FileManager.default.moveItem(at: location, to: destinationURL)
            continuation?.resume(returning: destinationURL)
        } catch {
            continuation?.resume(throwing: error)
        }
        continuation = nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return } // didFinish already resumed on success.
        continuation?.resume(throwing: error)
        continuation = nil
    }
}

struct URLSessionReleaseDownloader: ReleaseDownloading {
    func download(from url: URL, to destination: URL, progress: @escaping (Double) -> Void) async throws {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForResource = 30 * 60
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        let delegate = ReleaseDownloadDelegate(destinationURL: destination, progressHandler: progress)
        let finalURL = try await delegate.start(session, url: url)
        guard FileManager.default.fileExists(atPath: finalURL.path) else {
            throw GitHubReleaseChecker.UpdateError.network("Downloaded update archive went missing")
        }
        progress(1.0)
    }
}
