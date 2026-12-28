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
        source.effectiveQuality.universrBandwidth = 16000
        source.effectiveQuality.separateChannels = true
        source.effectiveQuality.selectMethod("median_wave")
        XCTAssertEqual(source.effectiveQuality.overlapLabel(4), "4× · 75%")
        XCTAssertEqual(source.effectiveQuality.parameters["weights"] as? [Int], [5, 5, 1])
        XCTAssertEqual(source.effectiveQuality.parameters["method"] as? String, "median_wave")
        XCTAssertEqual(source.effectiveQuality.parameters["universrBandwidth"] as? Int, 16000)
        let snapshot = ProcessSettingsSnapshot(settings: source)
        let decoded = try JSONDecoder().decode(
            ProcessSettingsSnapshot.self, from: JSONEncoder().encode(snapshot))
        var restored = SeparationSettings()
        decoded.apply(to: &restored)
        XCTAssertEqual(restored, source)
    }

    func testBuiltInProcessPresetsScaleOverlapFactorAndPreserveModelSpecificQuality() {
        let byID = Dictionary(uniqueKeysWithValues: ProcessSettingsPreset.builtIn.map { ($0.id, $0) })
        XCTAssertEqual(byID["builtin.default"]?.snapshot.quality.overlap, "model")
        XCTAssertEqual(byID["builtin.fast"]?.snapshot.quality.overlap, "factor")
        XCTAssertEqual(byID["builtin.fast"]?.snapshot.mdxcOverlap, 2)
        XCTAssertEqual(byID["builtin.heavy"]?.snapshot.quality.overlap, "factor")
        XCTAssertEqual(byID["builtin.heavy"]?.snapshot.mdxcOverlap, 4)
        XCTAssertEqual(byID["builtin.max"]?.snapshot.quality.overlap, "factor")
        XCTAssertEqual(byID["builtin.max"]?.snapshot.mdxcOverlap, 6)
        XCTAssertEqual(byID["builtin.extreme"]?.snapshot.quality.overlap, "factor")
        XCTAssertEqual(byID["builtin.extreme"]?.snapshot.mdxcOverlap, 8)

        let heavy = byID["builtin.heavy"]!
        var settings = SeparationSettings()
        heavy.apply(to: &settings)
        XCTAssertFalse(heavy.isDirty(settings: settings))

        // Tweaking model-specific controls (Apollo / UniverSR / Ensemble) must NOT dirty a built-in Process Preset.
        settings.effectiveQuality.wet = 42
        settings.effectiveQuality.cutoff = 14000
        settings.effectiveQuality.universrBandwidth = 12000
        settings.effectiveQuality.selectMethod("minimum")
        XCTAssertFalse(heavy.isDirty(settings: settings))

        // Switching to Max must preserve model-specific wet/cutoff/bandwidth/ensemble settings.
        let maxPreset = byID["builtin.max"]!
        maxPreset.apply(to: &settings)
        XCTAssertEqual(settings.mdxcOverlap, 6)
        XCTAssertEqual(settings.effectiveQuality.wet, 42)
        XCTAssertEqual(settings.effectiveQuality.cutoff, 14000)
        XCTAssertEqual(settings.effectiveQuality.universrBandwidth, 12000)
        XCTAssertEqual(settings.effectiveQuality.method, "minimum")
        XCTAssertFalse(maxPreset.isDirty(settings: settings))
    }

    func testLoopMixingAndPhaseInvert() {
        let url = URL(fileURLWithPath: "/tmp/track.wav")
        var track = AuditionTrack(title: "A", url: url)
        track.gain = 0.6
        XCTAssertEqual(track.level(anySolo: false), 0.6)
        XCTAssertEqual(track.signedLevel(anySolo: false), 0.6)
        XCTAssertEqual(track.level(anySolo: true), 0)
        track.solo = true
        XCTAssertEqual(track.level(anySolo: true), 0.6)
        track.inverted = true
        XCTAssertEqual(track.signedLevel(anySolo: true), -0.6)
        track.muted = true
        XCTAssertEqual(track.level(anySolo: true), 0)
        XCTAssertEqual(track.signedLevel(anySolo: true), 0)
    }

    func testExportMixUnitySummingAndPhaseNullCancellation() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }

        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
        let frameCount = AVAudioFrameCount(4410) // 0.1 s

        func writeConst(_ url: URL, value: Float) throws {
            let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
            buf.frameLength = frameCount
            for ch in 0..<2 {
                buf.floatChannelData?[ch].initialize(repeating: value, count: Int(frameCount))
            }
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: buf)
        }

        let fileA = folder.appendingPathComponent("a.wav")
        let fileB = folder.appendingPathComponent("b.wav")
        try writeConst(fileA, value: 0.3)
        try writeConst(fileB, value: 0.2)

        // 1. Unity summing: 0.3 + 0.2 == 0.5 (not divided by 2!)
        let sumOut = folder.appendingPathComponent("sum.wav")
        let tracks = [
            AuditionTrack(title: "A", url: fileA, gain: 1.0),
            AuditionTrack(title: "B", url: fileB, gain: 1.0),
        ]
        try AuditionAudio.exportMix(tracks: tracks, masterGain: 1.0, start: 0, end: 0.1, to: sumOut)
        let sumBuf = try AuditionAudio.buffer(sumOut, start: 0, duration: 0.1)
        XCTAssertEqual(sumBuf.floatChannelData?[0][100] ?? 0, 0.5, accuracy: 1e-4)

        // 2. Phase null test: A + (-A) == 0.0
        let nullOut = folder.appendingPathComponent("null.wav")
        var inverted = AuditionTrack(title: "A inv", url: fileA, gain: 1.0)
        inverted.inverted = true
        try AuditionAudio.exportMix(
            tracks: [AuditionTrack(title: "A", url: fileA, gain: 1.0), inverted],
            masterGain: 1.0,
            start: 0,
            end: 0.1,
            to: nullOut
        )
        let nullBuf = try AuditionAudio.buffer(nullOut, start: 0, duration: 0.1)
        let maxAbs = (0..<Int(nullBuf.frameLength)).reduce(Float(0)) { acc, i in
            max(acc, abs(nullBuf.floatChannelData?[0][i] ?? 0))
        }
        XCTAssertLessThan(maxAbs, 1e-5)
    }

    func testStemRoleStyleResidualsAndNewUVR6Roles() {
        // Residual stems must not inherit the icon of the removed instrument.
        XCTAssertNotEqual(StemRoleStyle.systemImage(for: "no_bass"), StemRoleStyle.systemImage(for: "bass"))
        XCTAssertNotEqual(StemRoleStyle.systemImage(for: "no_keys"), StemRoleStyle.systemImage(for: "keys"))
        XCTAssertNotEqual(StemRoleStyle.systemImage(for: "no_drums"), StemRoleStyle.systemImage(for: "drums"))
        XCTAssertNotEqual(StemRoleStyle.systemImage(for: "no_orchestra"), StemRoleStyle.systemImage(for: "orchestra"))

        // Dedicated non-generic symbols for new UVR6 roles.
        for role in ["restored", "upscaled", "denoised", "noreverb", "reverb", "center", "wide", "soprano", "alto", "tenor", "ensemble"] {
            XCTAssertNotEqual(
                StemRoleStyle.systemImage(for: role),
                "waveform",
                "Expected dedicated icon for role '\(role)'"
            )
        }
    }

    func testPreviewAnalysisDiskCacheAsyncRoundTrip() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let dummyAudio = folder.appendingPathComponent("sample.wav")
        try Data([0, 1, 2, 3]).write(to: dummyAudio)

        let cache = PreviewAnalysisDiskCache(directory: folder.appendingPathComponent("cache"))
        let analysis = AudioAnalysis(
            path: dummyAudio.path,
            filename: "sample.wav",
            durationSeconds: 1.5,
            channels: 2,
            sampleRate: 44_100,
            peakDb: -2.0,
            clipped: false,
            waveformPeaks: [0.2, 0.5],
            spectrogram: SpectrogramData(columns: 1, bins: 2, values: [0.2, 0.5])
        )
        await cache.storeAsync(analysis)
        let loaded = await cache.loadAsync(path: dummyAudio.path)
        XCTAssertEqual(loaded, analysis)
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
