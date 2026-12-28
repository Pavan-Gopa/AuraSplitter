import CryptoKit
import Foundation
import XCTest
@testable import AuraSplitterApp

final class LokExchangeTests: XCTestCase {
    private func writeDummyFile(at url: URL, contents: String) throws -> String {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data(contents.utf8)
        try data.write(to: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func testLoadsLokExchangeManifestPlansNonOverlappingPlacementsAndRejectsExclusionCollisions() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AuraLokExchangeTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sid = UUID()
        let inRel = "inputs/01_mic.wav"
        let inSHA = try writeDummyFile(at: dir.appendingPathComponent(inRel), contents: "dry-input-audio")

        let outVocalsRel = "outputs/01_mic_vocals.wav"
        let outVocalsSHA = try writeDummyFile(at: dir.appendingPathComponent(outVocalsRel), contents: "vocals-stem")

        // Source dry audio was rendered after removing exclusion zone [12_000 ..< 16_000):
        // segment 0: [0 ..< 12_000) -> timeline 0..<12_000 (outputStart 0)
        // segment 1: [16_000 ..< 48_000) -> timeline 16_000..<48_000 (outputStart 12_000)
        let manifest = LokExchangeManifest(
            exchangeID: UUID(),
            takeID: UUID(),
            takeTitle: "Desk Take 1",
            lokFileRelativePath: "DeskTake1.lok",
            sourceTracks: [
                LokExchangeSourceTrack(
                    sourceTrackID: sid,
                    name: "Lead Mic",
                    slotIndex: 0,
                    relativeWAVPath: inRel,
                    takeRelativeWAVPath: nil,
                    sha256: inSHA,
                    durationSamples48: 44_000,
                    sampleRate: 48_000,
                    channels: 2,
                    dryRendered: true
                ),
            ],
            exclusionZones: [LokExchangeTimeRange(start48: 12_000, end48: 16_000)],
            retainedSegments: [
                LokExchangeRetainedSegment(sourceStart48: 0, sourceEnd48: 12_000, outputStart48: 0),
                LokExchangeRetainedSegment(sourceStart48: 16_000, sourceEnd48: 48_000, outputStart48: 12_000),
            ],
            placements: []
        )
        let manifestURL = dir.appendingPathComponent("job.lokexchange")
        try manifest.saveAtomically(to: manifestURL)

        let session = try LokExchangeSession.open(manifestURL: manifestURL, verifySourceHashes: true)
        XCTAssertEqual(session.sourceFileURLs.count, 1)

        // Planned placements automatically split around exclusion zone [12_000 ..< 16_000)!
        let planned = try session.buildPlacements(forSourceTrackID: sid, stemKind: "vocals", stemName: "Vocals", outputWAVURL: dir.appendingPathComponent(outVocalsRel))
        XCTAssertEqual(planned.count, 2)
        XCTAssertEqual(planned[0].timelineStart48, 0)
        XCTAssertEqual(planned[0].durationSamples48, 12_000)
        XCTAssertEqual(planned[0].sourceOffset48, 0)
        XCTAssertEqual(planned[1].timelineStart48, 16_000)
        XCTAssertEqual(planned[1].durationSamples48, 32_000)
        XCTAssertEqual(planned[1].sourceOffset48, 12_000)
        XCTAssertEqual(planned[0].sha256, outVocalsSHA)

        var updated = try session.writingPlacements(planned, to: manifestURL)
        XCTAssertEqual(updated.placements.count, 2)

        // Injecting an exclusion collision or overlapping same-stem placement must fail validation.
        updated.placements.append(LokExchangeStemPlacement(
            placementID: UUID(),
            sourceTrackID: sid,
            stemKind: "vocals",
            stemName: "Vocals",
            relativeWAVPath: outVocalsRel,
            sha256: outVocalsSHA,
            timelineStart48: 14_000,
            sourceOffset48: 0,
            durationSamples48: 4_000,
            sampleRate: 48_000,
            channels: 2
        ))
        XCTAssertThrowsError(try updated.validatePlacements(exchangeDirectory: dir, verifyHashes: true))
    }

    @MainActor
    func testInboxCapturesLokExchangeURLsAndIgnoresOtherExtensions() {
        let inbox = LokExchangeInbox.shared
        inbox.clearAll()
        let exchangeURL = URL(fileURLWithPath: "/tmp/test_job.lokexchange")
        let wavURL = URL(fileURLWithPath: "/tmp/test_song.wav")

        let accepted = inbox.enqueueOpenedURLs([wavURL, exchangeURL])
        XCTAssertEqual(accepted, [exchangeURL])
        XCTAssertEqual(inbox.pendingURLs, [exchangeURL])
        XCTAssertEqual(inbox.dequeueNext(), exchangeURL)
        XCTAssertNil(inbox.dequeueNext())
    }

    func testStep1IntermediatePathsAreExcludedFromPlacementsAndManifest() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AuraLokStep1Tests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sid = UUID()
        let inRel = "inputs/01_mic.wav"
        let inSHA = try writeDummyFile(at: dir.appendingPathComponent(inRel), contents: "dry")
        let step1URL = dir.appendingPathComponent("outputs/_AutomationStep1/01_mic_step1.wav")
        _ = try writeDummyFile(at: step1URL, contents: "step1-temp")
        let step1ArchiveURL = dir.appendingPathComponent("outputs/Step 1/01_mic_step1.wav")
        _ = try writeDummyFile(at: step1ArchiveURL, contents: "step1-archive")
        let finalURL = dir.appendingPathComponent("outputs/Step 2/01_mic_vocals.wav")
        let finalSHA = try writeDummyFile(at: finalURL, contents: "final-vocals")

        let manifest = LokExchangeManifest(
            exchangeID: UUID(),
            takeID: UUID(),
            takeTitle: "TwoStepTake",
            sourceTracks: [
                LokExchangeSourceTrack(
                    sourceTrackID: sid, name: "Lead", slotIndex: 0,
                    relativeWAVPath: inRel, takeRelativeWAVPath: nil,
                    sha256: inSHA, durationSamples48: 48_000,
                    sampleRate: 48_000, channels: 2, dryRendered: true
                ),
            ]
        )
        let manifestURL = dir.appendingPathComponent("job.lokexchange")
        try manifest.saveAtomically(to: manifestURL)
        let session = try LokExchangeSession.open(manifestURL: manifestURL, verifySourceHashes: true)

        XCTAssertTrue(try session.buildPlacements(forSourceTrackID: sid, stemKind: "vocals", stemName: "Vocals", outputWAVURL: step1URL).isEmpty)
        XCTAssertTrue(try session.buildPlacements(forSourceTrackID: sid, stemKind: "vocals", stemName: "Vocals", outputWAVURL: step1ArchiveURL).isEmpty)

        let finalPlacements = try session.buildPlacements(
            forSourceTrackID: sid, stemKind: "vocals", stemName: "Vocals", outputWAVURL: finalURL
        )
        XCTAssertEqual(finalPlacements.count, 1)
        XCTAssertEqual(finalPlacements[0].stage, "final")
        XCTAssertEqual(finalPlacements[0].isFinal, true)
        XCTAssertEqual(finalPlacements[0].sha256, finalSHA)
        let written = try session.writingPlacements(finalPlacements)
        XCTAssertEqual(written.placements.count, 1)

        // R3-06: Repeated finalization with identical outputs yields the exact same deterministic placementID and zero duplicates.
        let repeatPlacements = try session.buildPlacements(
            forSourceTrackID: sid, stemKind: "vocals", stemName: "Vocals", outputWAVURL: finalURL
        )
        XCTAssertEqual(repeatPlacements, finalPlacements)
        let rewritten = try session.writingPlacements(finalPlacements + repeatPlacements)
        XCTAssertEqual(rewritten.placements.count, 1)
    }

    @MainActor
    func testAutomationWizardStoreInExchangeModeOpensDirectlyOnMatrixAndEmitsFinalPlacements() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AuraExchangeWizard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let inputsDir = root.appendingPathComponent("inputs", isDirectory: true)
        let outputsDir = root.appendingPathComponent("outputs", isDirectory: true)
        try FileManager.default.createDirectory(at: inputsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outputsDir, withIntermediateDirectories: true)

        let srcID = UUID()
        let srcURL = inputsDir.appendingPathComponent("01_Sax.wav")
        let srcSHA = try writeDummyFile(at: srcURL, contents: "sax-dry-wav")

        let manifest = LokExchangeManifest(
            exchangeID: UUID(),
            takeID: UUID(),
            takeTitle: "Concert",
            sampleRate: 48_000,
            channels: 1,
            sourceTracks: [
                LokExchangeSourceTrack(
                    sourceTrackID: srcID,
                    name: "Sax",
                    slotIndex: 0,
                    relativeWAVPath: "inputs/01_Sax.wav",
                    takeRelativeWAVPath: nil,
                    sha256: srcSHA,
                    durationSamples48: 24_000,
                    sampleRate: 48_000,
                    channels: 1,
                    dryRendered: true
                ),
            ]
        )
        let manifestURL = root.appendingPathComponent("job.lokexchange")
        try manifest.saveAtomically(to: manifestURL)
        let session = try LokExchangeSession.open(manifestURL: manifestURL, verifySourceHashes: true)

        let store = AutomationWizardStore(exchangeSession: session)
        XCTAssertTrue(store.isExchangeMode)
        XCTAssertEqual(store.step, .matrix)
        XCTAssertFalse(store.canGoBack)
        XCTAssertFalse(store.job.saveStep1Outputs)
        XCTAssertEqual(store.job.tracks.map(\.id), [srcID])
        XCTAssertEqual(store.job.tracks.map(\.shortOutputName), ["Sax"])

        let finalStemURL = outputsDir.appendingPathComponent("Sax_vocals.wav")
        let step1URL = outputsDir.appendingPathComponent("Step 1/Sax(Vocal).wav")
        _ = try writeDummyFile(at: finalStemURL, contents: "vocals-final-wav")
        _ = try writeDummyFile(at: step1URL, contents: "vocals-step1-wav")

        store.runProgress.phase = .completed
        store.runProgress.producedOutputs = [
            AutomationProducedOutput(
                sourceTrackID: srcID,
                sourceURL: srcURL,
                stemKind: "vocals",
                stemName: "Sax · Vocal",
                outputURL: step1URL,
                stage: "step1",
                isFinal: false
            ),
            AutomationProducedOutput(
                sourceTrackID: srcID,
                sourceURL: srcURL,
                stemKind: "vocals",
                stemName: "Sax · Vocal",
                outputURL: finalStemURL,
                stage: "final",
                isFinal: true
            ),
        ]

        let resultURL = try XCTUnwrap(try store.emitExchangeResultIfNeeded())
        XCTAssertTrue(store.didEmitExchangeResult)
        let written = try LokExchangeManifest.load(from: resultURL)
        XCTAssertEqual(written.placements.count, 1)
        XCTAssertEqual(written.placements[0].relativeWAVPath, "outputs/Sax_vocals.wav")
        XCTAssertEqual(written.placements[0].isFinal, true)
    }

    func testDeferredSourceHashVerificationMatchesValidFilesAndRejectsCorruptFiles() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AuraDeferredVerify-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let srcID = UUID()
        let wavURL = root.appendingPathComponent("inputs/01_Lead.wav")
        let sha = try writeDummyFile(at: wavURL, contents: "valid-dry-stem")

        let manifest = LokExchangeManifest(
            exchangeID: UUID(),
            takeID: UUID(),
            takeTitle: "Verify Test",
            sourceTracks: [
                LokExchangeSourceTrack(
                    sourceTrackID: srcID, name: "Lead", slotIndex: 0,
                    relativeWAVPath: "inputs/01_Lead.wav", takeRelativeWAVPath: nil,
                    sha256: sha, durationSamples48: 48_000,
                    sampleRate: 48_000, channels: 2, dryRendered: true
                ),
            ]
        )
        let manifestURL = root.appendingPathComponent("job.lokexchange")
        try manifest.saveAtomically(to: manifestURL)

        let session = try LokExchangeSession.open(manifestURL: manifestURL, verifySourceHashes: false)
        XCTAssertNoThrow(try LokExchangeSession.verifySourceHashes(for: session))

        try Data("tampered".utf8).write(to: wavURL)
        XCTAssertThrowsError(try LokExchangeSession.verifySourceHashes(for: session)) { error in
            guard case LokExchangeError.hashMismatch = error else {
                XCTFail("Expected hashMismatch, got \(error)")
                return
            }
        }
    }
}
