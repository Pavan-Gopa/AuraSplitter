import XCTest
@testable import AuraSplitterApp

@MainActor
final class AutomationProcessRunnerInvariantsTests: XCTestCase {
    func testPublishSafelyDestinationCollisionThrowsAndPreservesExistingFile() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dest = tempDir.appendingPathComponent("output.wav")
        let originalContent = "ORIGINAL_AUDIO_CONTENT".data(using: .utf8)!
        try originalContent.write(to: dest)

        let src = tempDir.appendingPathComponent("new_output.wav")
        let newContent = "NEW_AUDIO_CONTENT".data(using: .utf8)!
        try newContent.write(to: src)

        XCTAssertThrowsError(try AutomationProcessRunner.publishSafely(from: src, to: dest)) { error in
            guard case AutomationRunnerError.destinationCollision(let path) = error else {
                XCTFail("Expected destinationCollision error, got \(error)")
                return
            }
            XCTAssertEqual(path, dest.path)
        }

        // 1. Existing destination must NOT be overwritten or deleted
        let readBackDest = try Data(contentsOf: dest)
        XCTAssertEqual(readBackDest, originalContent)

        // 2. Source file must NOT be consumed or deleted
        let readBackSrc = try Data(contentsOf: src)
        XCTAssertEqual(readBackSrc, newContent)

        // 3. Temporary file must be cleaned up
        let files = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        XCTAssertFalse(files.contains(where: { $0.contains(".tmp.") }))
    }

    func testPublishSafelyAtomicPublishSuccess() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let src = tempDir.appendingPathComponent("source.wav")
        let content = "BIT_PERFECT_AUDIO_DATA".data(using: .utf8)!
        try content.write(to: src)

        let dest = tempDir.appendingPathComponent("finals").appendingPathComponent("dest.wav")
        try AutomationProcessRunner.publishSafely(from: src, to: dest)

        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.path))
        let readBack = try Data(contentsOf: dest)
        XCTAssertEqual(readBack, content)

        // Source must be preserved (not consumed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: src.path))

        // No temp files left
        let destFolder = dest.deletingLastPathComponent()
        let files = try FileManager.default.contentsOfDirectory(atPath: destFolder.path)
        XCTAssertFalse(files.contains(where: { $0.contains(".tmp.") }))
    }

    func testPlanOutputItemsRetainsSeparateItemsForMultipleModelsSelectingSameStem() {
        let parentTrackID = UUID()
        var s2 = AutomationStep2TrackPlan(
            parentTrackID: parentTrackID,
            parentShortName: "Song",
            fromModelID: "model_step1",
            fromStem: "vocals",
            displayName: "Song_Vocals",
            shortOutputName: "Song_Vocals",
            isSelected: true
        )
        // Two distinct models select the same stem "vocals"
        s2.stemSelections = [
            "model_A": ["vocals"],
            "model_B": ["vocals"],
        ]

        let items = AutomationProcessRunner.planOutputItems(
            hasStep2: true,
            saveStep1: false,
            step1Tracks: [],
            step2Further: [s2],
            step2Passthrough: []
        )

        // Must NOT collapse into 1 item
        XCTAssertEqual(items.count, 2)

        let modelIDs = Set(items.compactMap(\.modelID))
        XCTAssertEqual(modelIDs, ["model_A", "model_B"])

        let keys = Set(items.map(\.semanticKey))
        XCTAssertEqual(keys.count, 2)
        XCTAssertTrue(keys.contains(AutomationProcessRunner.step2Key(s2ID: s2.id, modelID: "model_A", stem: "vocals")))
        XCTAssertTrue(keys.contains(AutomationProcessRunner.step2Key(s2ID: s2.id, modelID: "model_B", stem: "vocals")))
    }

    func testDuplicateAndPrefixTrackNamesProduceUniqueSemanticKeys() {
        let trackA = AutomationTrackPlan(
            sourceURL: URL(fileURLWithPath: "/tmp/Main.wav"),
            shortOutputName: "Main",
            isSelected: true,
            stemSelections: ["model1": ["vocals"]]
        )
        let trackB = AutomationTrackPlan(
            sourceURL: URL(fileURLWithPath: "/tmp/Main_Vocal.wav"),
            shortOutputName: "Main Vocal",
            isSelected: true,
            stemSelections: ["model1": ["vocals"]]
        )

        let items = AutomationProcessRunner.planOutputItems(
            hasStep2: false,
            saveStep1: false,
            step1Tracks: [trackA, trackB],
            step2Further: [],
            step2Passthrough: []
        )

        XCTAssertEqual(items.count, 2)
        XCTAssertNotEqual(items[0].semanticKey, items[1].semanticKey)
        XCTAssertTrue(items[0].semanticKey.contains(trackA.id.uuidString))
        XCTAssertTrue(items[1].semanticKey.contains(trackB.id.uuidString))
    }

    func testTruthfulSuccessfulVersusAttemptedCounts() {
        var progress = AutomationRunProgress()
        progress.totalUnits = 4

        // 1. First job succeeds
        progress.attemptedUnits += 1
        progress.completedUnits += 1

        // 2. Second job fails
        progress.attemptedUnits += 1
        // completedUnits remains 1

        XCTAssertEqual(progress.attemptedUnits, 2)
        XCTAssertEqual(progress.completedUnits, 1)
        XCTAssertEqual(progress.totalUnits, 4)
        XCTAssertEqual(progress.fraction, 0.25)
    }
}
