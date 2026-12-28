import CryptoKit
import Foundation

struct LokExchangeTimeRange: Codable, Equatable, Hashable, Sendable {
    let start48: Int64
    let end48: Int64

    var duration48: Int64 { max(0, end48 - start48) }

    func overlaps(_ other: LokExchangeTimeRange) -> Bool {
        max(start48, other.start48) < min(end48, other.end48)
    }
}

struct LokExchangeRetainedSegment: Codable, Equatable, Sendable {
    let sourceStart48: Int64
    let sourceEnd48: Int64
    let outputStart48: Int64

    var duration48: Int64 { max(0, sourceEnd48 - sourceStart48) }
    var outputEnd48: Int64 { outputStart48 + duration48 }
}

struct LokExchangeSourceTrack: Codable, Equatable, Identifiable, Sendable {
    var id: UUID { sourceTrackID }
    let sourceTrackID: UUID
    var name: String
    var slotIndex: Int
    var relativeWAVPath: String
    var takeRelativeWAVPath: String?
    var sha256: String
    var durationSamples48: Int64
    var sampleRate: Double
    var channels: Int
    var dryRendered: Bool
}

struct LokExchangeStemPlacement: Codable, Equatable, Identifiable, Sendable {
    var id: UUID { placementID }
    let placementID: UUID
    let sourceTrackID: UUID
    var stemKind: String
    var stemName: String
    var relativeWAVPath: String
    var sha256: String
    var timelineStart48: Int64
    var sourceOffset48: Int64
    var durationSamples48: Int64
    var sampleRate: Double
    var channels: Int
    var stage: String?
    var isFinal: Bool?

    init(
        placementID: UUID,
        sourceTrackID: UUID,
        stemKind: String,
        stemName: String,
        relativeWAVPath: String,
        sha256: String,
        timelineStart48: Int64,
        sourceOffset48: Int64,
        durationSamples48: Int64,
        sampleRate: Double,
        channels: Int,
        stage: String? = nil,
        isFinal: Bool? = nil
    ) {
        self.placementID = placementID
        self.sourceTrackID = sourceTrackID
        self.stemKind = stemKind
        self.stemName = stemName
        self.relativeWAVPath = relativeWAVPath
        self.sha256 = sha256
        self.timelineStart48 = timelineStart48
        self.sourceOffset48 = sourceOffset48
        self.durationSamples48 = durationSamples48
        self.sampleRate = sampleRate
        self.channels = channels
        self.stage = stage
        self.isFinal = isFinal
    }

    var timelineRange: LokExchangeTimeRange {
        LokExchangeTimeRange(start48: timelineStart48, end48: timelineStart48 + max(0, durationSamples48))
    }

    var isIntermediateStep1: Bool {
        if isFinal == false { return true }
        if let stage, stage.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "step1" {
            return true
        }
        return Self.isIntermediateStep1Path(relativeWAVPath)
    }

    static func isIntermediateStep1Path(_ path: String) -> Bool {
        let comps = path
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        return comps.contains("_automationstep1") || comps.contains("step 1")
    }
}

enum LokExchangeError: LocalizedError, Equatable, Sendable {
    case unsupportedSchemaVersion(Int)
    case unsafeRelativePath(String)
    case invalidPlacementDuration(UUID)
    case exclusionZoneCollision(placementID: UUID, zone: LokExchangeTimeRange)
    case overlappingPlacements(first: UUID, second: UUID, stemKind: String)
    case missingReferencedFile(String)
    case hashMismatch(path: String, expected: String, actual: String)
    case unknownSourceTrack(UUID)

    var errorDescription: String? {
        switch self {
        case .unsupportedSchemaVersion(let version):
            return "Unsupported .lokexchange schema version \(version)."
        case .unsafeRelativePath(let path):
            return "Exchange manifest path \"\(path)\" escapes the exchange folder."
        case .invalidPlacementDuration(let id):
            return "Exchange placement \(id.uuidString) has non-positive duration."
        case .exclusionZoneCollision(let id, let zone):
            return "Stem placement \(id.uuidString) overlaps excluded timeline range [\(zone.start48)..<\(zone.end48))."
        case .overlappingPlacements(let first, let second, let stemKind):
            return "Stem placements \(first.uuidString) and \(second.uuidString) overlap for \"\(stemKind)\"."
        case .missingReferencedFile(let path):
            return "Exchange audio file is missing: \(path)."
        case .hashMismatch(let path, let expected, let actual):
            return "Exchange SHA-256 mismatch at \(path): expected \(expected), got \(actual)."
        case .unknownSourceTrack(let id):
            return "Unknown source track \(id.uuidString)."
        }
    }
}

struct LokExchangeManifest: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let exchangeID: UUID
    let takeID: UUID
    var takeTitle: String
    var lokFileRelativePath: String?
    let sampleRate: Double
    let channels: Int
    let createdAt: Date
    var sourceTracks: [LokExchangeSourceTrack]
    var exclusionZones: [LokExchangeTimeRange]
    var retainedSegments: [LokExchangeRetainedSegment]
    var placements: [LokExchangeStemPlacement]

    init(
        schemaVersion: Int = LokExchangeManifest.currentSchemaVersion,
        exchangeID: UUID,
        takeID: UUID,
        takeTitle: String,
        lokFileRelativePath: String? = nil,
        sampleRate: Double = 48_000,
        channels: Int = 2,
        createdAt: Date = Date(),
        sourceTracks: [LokExchangeSourceTrack],
        exclusionZones: [LokExchangeTimeRange] = [],
        retainedSegments: [LokExchangeRetainedSegment] = [],
        placements: [LokExchangeStemPlacement] = []
    ) {
        self.schemaVersion = schemaVersion
        self.exchangeID = exchangeID
        self.takeID = takeID
        self.takeTitle = takeTitle
        self.lokFileRelativePath = lokFileRelativePath
        self.sampleRate = sampleRate
        self.channels = channels
        self.createdAt = createdAt
        self.sourceTracks = sourceTracks
        self.exclusionZones = exclusionZones
        self.retainedSegments = retainedSegments
        self.placements = placements
    }

    static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0") else {
            return false
        }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".."
        }
    }

    static func resolveSafeURL(relativePath: String, inside directory: URL) throws -> URL {
        guard isSafeRelativePath(relativePath) else {
            throw LokExchangeError.unsafeRelativePath(relativePath)
        }
        let baseStd = directory.standardizedFileURL.resolvingSymlinksInPath()
        let resolved = baseStd.appendingPathComponent(relativePath, isDirectory: false).resolvingSymlinksInPath()
        let basePrefix = baseStd.path.hasSuffix("/") ? baseStd.path : baseStd.path + "/"
        guard resolved.path.hasPrefix(basePrefix) else {
            throw LokExchangeError.unsafeRelativePath(relativePath)
        }
        return resolved
    }

    static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 4_194_304) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func validatePlacements(exchangeDirectory: URL? = nil, verifyHashes: Bool = false) throws {
        guard schemaVersion == Self.currentSchemaVersion else {
            throw LokExchangeError.unsupportedSchemaVersion(schemaVersion)
        }
        let knownSourceIDs = Set(sourceTracks.map(\.sourceTrackID))
        var seenByBucket: [String: [LokExchangeStemPlacement]] = [:]

        for placement in placements {
            if !knownSourceIDs.isEmpty && !knownSourceIDs.contains(placement.sourceTrackID) {
                throw LokExchangeError.unknownSourceTrack(placement.sourceTrackID)
            }
            guard placement.durationSamples48 > 0 else {
                throw LokExchangeError.invalidPlacementDuration(placement.placementID)
            }
            guard Self.isSafeRelativePath(placement.relativeWAVPath) else {
                throw LokExchangeError.unsafeRelativePath(placement.relativeWAVPath)
            }
            let range = placement.timelineRange
            for zone in exclusionZones where zone.duration48 > 0 {
                if range.overlaps(zone) {
                    throw LokExchangeError.exclusionZoneCollision(placementID: placement.placementID, zone: zone)
                }
            }
            let bucketKey = "\(placement.sourceTrackID.uuidString)::\(placement.stemKind.lowercased())"
            for existing in seenByBucket[bucketKey, default: []] where existing.timelineRange.overlaps(range) {
                throw LokExchangeError.overlappingPlacements(
                    first: existing.placementID,
                    second: placement.placementID,
                    stemKind: placement.stemKind
                )
            }
            seenByBucket[bucketKey, default: []].append(placement)

            if let exchangeDirectory {
                let resolved = try Self.resolveSafeURL(relativePath: placement.relativeWAVPath, inside: exchangeDirectory)
                guard FileManager.default.fileExists(atPath: resolved.path) else {
                    throw LokExchangeError.missingReferencedFile(placement.relativeWAVPath)
                }
                if verifyHashes {
                    let actual = try Self.sha256Hex(ofFileAt: resolved)
                    let expected = placement.sha256.lowercased()
                    guard actual == expected else {
                        throw LokExchangeError.hashMismatch(
                            path: placement.relativeWAVPath,
                            expected: expected,
                            actual: actual
                        )
                    }
                }
            }
        }
    }

    static func load(from url: URL) throws -> LokExchangeManifest {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(LokExchangeManifest.self, from: data)
        guard manifest.schemaVersion == currentSchemaVersion else {
            throw LokExchangeError.unsupportedSchemaVersion(manifest.schemaVersion)
        }
        return manifest
    }

    func saveAtomically(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(self).write(to: url, options: [.atomic])
    }
}

/// Active `.lokexchange` session opened inside AuraSplitter from ULPone.
struct LokExchangeSession: Equatable, Sendable {
    let manifestURL: URL
    let exchangeDirectory: URL
    let manifest: LokExchangeManifest
    let sourceFileURLs: [UUID: URL]
    let outputDirectory: URL

    static func open(manifestURL: URL, verifySourceHashes: Bool = true) throws -> LokExchangeSession {
        let resolvedManifest = manifestURL.standardizedFileURL.resolvingSymlinksInPath()
        let exchangeDir = resolvedManifest.deletingLastPathComponent()
        let manifest = try LokExchangeManifest.load(from: resolvedManifest)

        var sourceURLs: [UUID: URL] = [:]
        for src in manifest.sourceTracks {
            let resolved = try LokExchangeManifest.resolveSafeURL(relativePath: src.relativeWAVPath, inside: exchangeDir)
            guard FileManager.default.fileExists(atPath: resolved.path) else {
                throw LokExchangeError.missingReferencedFile(src.relativeWAVPath)
            }
            if verifySourceHashes {
                let actual = try LokExchangeManifest.sha256Hex(ofFileAt: resolved)
                let expected = src.sha256.lowercased()
                guard actual == expected else {
                    throw LokExchangeError.hashMismatch(
                        path: src.relativeWAVPath,
                        expected: expected,
                        actual: actual
                    )
                }
            }
            sourceURLs[src.sourceTrackID] = resolved
        }

        let outputDir = exchangeDir.appendingPathComponent("outputs", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        return LokExchangeSession(
            manifestURL: resolvedManifest,
            exchangeDirectory: exchangeDir,
            manifest: manifest,
            sourceFileURLs: sourceURLs,
            outputDirectory: outputDir
        )
    }

    /// Background-safe source SHA-256 verification so opening large Mix Exchange manifests
    /// does not block `@MainActor` while computing multi-GB file hashes.
    nonisolated static func verifySourceHashes(for session: LokExchangeSession) throws {
        for src in session.manifest.sourceTracks {
            try Task.checkCancellation()
            let resolved = try LokExchangeManifest.resolveSafeURL(
                relativePath: src.relativeWAVPath,
                inside: session.exchangeDirectory
            )
            let actual = try LokExchangeManifest.sha256Hex(ofFileAt: resolved)
            let expected = src.sha256.lowercased()
            guard actual == expected else {
                throw LokExchangeError.hashMismatch(
                    path: src.relativeWAVPath,
                    expected: expected,
                    actual: actual
                )
            }
        }
    }

    /// Maps a separated final output stem WAV back onto non-excluded timeline segments,
    /// rejecting Step-1 intermediate artifacts automatically unless explicitly permitted.
    func buildPlacements(
        forSourceTrackID sourceTrackID: UUID,
        stemKind: String,
        stemName: String,
        outputWAVURL: URL,
        stage: String = "final",
        isFinal: Bool = true
    ) throws -> [LokExchangeStemPlacement] {
        guard let track = manifest.sourceTracks.first(where: { $0.sourceTrackID == sourceTrackID }) else {
            throw LokExchangeError.unknownSourceTrack(sourceTrackID)
        }
        if !isFinal || stage.lowercased() == "step1" || LokExchangeStemPlacement.isIntermediateStep1Path(outputWAVURL.path) {
            return []
        }
        let exPrefix = exchangeDirectory.path.hasSuffix("/") ? exchangeDirectory.path : exchangeDirectory.path + "/"
        let outStd = outputWAVURL.standardizedFileURL.resolvingSymlinksInPath()
        guard outStd.path.hasPrefix(exPrefix) else {
            throw LokExchangeError.unsafeRelativePath(outputWAVURL.path)
        }
        let relPath = String(outStd.path.dropFirst(exPrefix.count))
        guard LokExchangeManifest.isSafeRelativePath(relPath) else {
            throw LokExchangeError.unsafeRelativePath(relPath)
        }
        let sha = try LokExchangeManifest.sha256Hex(ofFileAt: outStd)

        let segments: [LokExchangeRetainedSegment]
        if manifest.retainedSegments.isEmpty {
            segments = [LokExchangeRetainedSegment(
                sourceStart48: 0,
                sourceEnd48: track.durationSamples48,
                outputStart48: 0
            )]
        } else {
            segments = manifest.retainedSegments
        }

        return segments.compactMap { seg -> LokExchangeStemPlacement? in
            let segDur = seg.duration48
            guard segDur > 0 else { return nil }
            let stableID = Self.deterministicPlacementID(
                exchangeID: manifest.exchangeID,
                sourceTrackID: sourceTrackID,
                stemKind: stemKind,
                timelineStart48: seg.sourceStart48,
                sourceOffset48: seg.outputStart48,
                durationSamples48: segDur,
                sha256: sha
            )
            return LokExchangeStemPlacement(
                placementID: stableID,
                sourceTrackID: sourceTrackID,
                stemKind: stemKind,
                stemName: stemName,
                relativeWAVPath: relPath,
                sha256: sha,
                timelineStart48: seg.sourceStart48,
                sourceOffset48: seg.outputStart48,
                durationSamples48: segDur,
                sampleRate: manifest.sampleRate,
                channels: manifest.channels,
                stage: stage,
                isFinal: isFinal
            )
        }
    }

    /// Generates a deterministic UUID from semantic stem placement identity so re-runs for identical
    /// audio outputs never mint duplicate random IDs (`R3-06`).
    static func deterministicPlacementID(
        exchangeID: UUID,
        sourceTrackID: UUID,
        stemKind: String,
        timelineStart48: Int64,
        sourceOffset48: Int64,
        durationSamples48: Int64,
        sha256: String
    ) -> UUID {
        let seed = "\(exchangeID.uuidString.lowercased())|\(sourceTrackID.uuidString.lowercased())|\(stemKind.lowercased())|\(timelineStart48)|\(sourceOffset48)|\(durationSamples48)|\(sha256.lowercased())"
        var digest = Array(SHA256.hash(data: Data(seed.utf8)))
        // Set RFC 4122 version 5 + variant bits cleanly.
        digest[6] = (digest[6] & 0x0F) | 0x50
        digest[8] = (digest[8] & 0x3F) | 0x80
        return UUID(uuid: (
            digest[0], digest[1], digest[2], digest[3],
            digest[4], digest[5], digest[6], digest[7],
            digest[8], digest[9], digest[10], digest[11],
            digest[12], digest[13], digest[14], digest[15]
        ))
    }

    func writingPlacements(_ placements: [LokExchangeStemPlacement], to targetURL: URL? = nil) throws -> LokExchangeManifest {
        var updated = manifest
        var seen: Set<UUID> = []
        updated.placements = placements.filter { !$0.isIntermediateStep1 && seen.insert($0.placementID).inserted }
        let dest = targetURL ?? exchangeDirectory.appendingPathComponent("result.lokexchange")
        try updated.validatePlacements(exchangeDirectory: exchangeDirectory, verifyHashes: true)
        try updated.saveAtomically(to: dest)
        return updated
    }
}

/// Coordinates `.lokexchange` manifests handed off from ULPone via `application(_:open:)`.
@MainActor
final class LokExchangeInbox: ObservableObject {
    static let shared = LokExchangeInbox()

    @Published private(set) var pendingURLs: [URL] = []

    @discardableResult
    func enqueueOpenedURLs(_ urls: [URL]) -> [URL] {
        let accepted = urls.filter { $0.pathExtension.lowercased() == "lokexchange" }
        for url in accepted where !pendingURLs.contains(url) {
            pendingURLs.append(url)
        }
        return accepted
    }

    func dequeueNext() -> URL? {
        guard !pendingURLs.isEmpty else { return nil }
        return pendingURLs.removeFirst()
    }

    func clearAll() {
        pendingURLs.removeAll()
    }
}
