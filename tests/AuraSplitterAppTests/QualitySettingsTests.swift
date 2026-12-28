import AVFoundation
import XCTest

@testable import AuraSplitterApp

final class QualitySettingsTests: XCTestCase {
    func testOldPresetKeepsStepInSeconds() throws {
        let snapshot = ProcessSettingsSnapshot(settings: SeparationSettings())
        let data = try JSONEncoder().encode(snapshot)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "quality")
        object["mdxcOverlap"] = 12
        let old = try JSONDecoder().decode(
            ProcessSettingsSnapshot.self, from: JSONSerialization.data(withJSONObject: object))
        var restored = SeparationSettings()
        old.apply(to: &restored)
        XCTAssertEqual(restored.effectiveQuality.overlapLabel(restored.mdxcOverlap), "Step 12 s")
        XCTAssertEqual(SeparationSettings().effectiveQuality.overlap, "model")
    }

    func testSettingsRoundTrip() throws {
        var source = SeparationSettings()
        source.effectiveQuality.overlap = "factor"
        source.effectiveQuality.wet = 63
        source.effectiveQuality.cutoff = 15000
        source.effectiveQuality.separateChannels = true
        source.effectiveQuality.selectMethod("median")
        XCTAssertEqual(source.effectiveQuality.overlapLabel(4), "4× · 75%")
        XCTAssertEqual(source.effectiveQuality.parameters["weights"] as? [Int], [5, 5, 1])
        let snapshot = ProcessSettingsSnapshot(settings: source)
        let decoded = try JSONDecoder().decode(
            ProcessSettingsSnapshot.self, from: JSONEncoder().encode(snapshot))
        var restored = SeparationSettings()
        decoded.apply(to: &restored)
        XCTAssertEqual(restored, source)
    }

    func testLoopMixing() {
        let url = URL(fileURLWithPath: "/tmp/track.wav")
        var track = AuditionTrack(title: "A", url: url)
        track.gain = 0.6
        XCTAssertEqual(track.level(anySolo: false), 0.6)
        XCTAssertEqual(track.level(anySolo: true), 0)
        track.solo = true
        XCTAssertEqual(track.level(anySolo: true), 0.6)
        track.muted = true
        XCTAssertEqual(track.level(anySolo: true), 0)
    }

    func testExcerptPreservesRateAndTrimsEnd() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source.wav")
        let output = folder.appendingPathComponent("clip.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        let audio = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000 * 32))
        audio.frameLength = audio.frameCapacity
        for channel in 0..<2 {
            audio.floatChannelData?[channel].initialize(repeating: 0, count: Int(audio.frameLength))
        }
        try AVAudioFile(forWriting: source, settings: format.settings).write(from: audio)
        try AuditionAudio.excerpt(source, start: 1, to: output)
        XCTAssertEqual(try AuditionAudio.duration(output), 30, accuracy: 0.001)
        let tail = try AuditionAudio.buffer(source, start: 31, duration: 30)
        XCTAssertEqual(tail.frameLength, 48000)
        XCTAssertEqual(tail.format.channelCount, 2)
        XCTAssertThrowsError(try AuditionAudio.buffer(source, start: 33, duration: 1))
        XCTAssertEqual(try AuditionAudio.duration(source), 32, accuracy: 0.001)
    }
}
