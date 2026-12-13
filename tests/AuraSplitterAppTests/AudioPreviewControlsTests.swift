import AVFoundation
import SwiftUI
import XCTest
@testable import AuraSplitterApp

final class AudioPreviewControlsTests: XCTestCase {
    private func makeSilentTestWav(url: URL, duration: Double = 1.0, sampleRate: Double = 44100, channels: AVAudioChannelCount = 2) throws {
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: channels,
            interleaved: false
        )!
        let frames = AVAudioFrameCount(sampleRate * duration)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }

    func testVolumeClampKeepsPreviewGainBetweenMuteAndTripleGain() {
        XCTAssertEqual(AudioPreviewVolume.clamp(-0.5), 0)
        XCTAssertEqual(AudioPreviewVolume.clamp(1.25), 1.25)
        XCTAssertEqual(AudioPreviewVolume.clamp(4.0), 3)
    }

    func testPreviewHeightFractionStartsAtHalfWindowAndCanShrinkToThirtyFivePercent() {
        XCTAssertEqual(AudioPreviewLayout.minimumBottomFraction, 0.35)
        XCTAssertEqual(AudioPreviewLayout.defaultBottomFraction, 0.50)
        XCTAssertEqual(AudioPreviewLayout.clampedBottomFraction(0.1), 0.35)
        XCTAssertEqual(AudioPreviewLayout.clampedBottomFraction(0.44), 0.44)
        XCTAssertEqual(AudioPreviewLayout.clampedBottomFraction(0.8), 0.5)
    }

    func testLayerSettingsDefaultToFullSpectrumAndWaveformIntensity() {
        let settings = AudioPreviewLayerSettings()

        XCTAssertEqual(settings.spectrumMinDb, -120)
        XCTAssertEqual(settings.spectrumMaxDb, -40)
        XCTAssertEqual(settings.waveformIntensity, 1)
    }

    func testLayerSettingsClampIntensityBetweenHiddenAndDouble() {
        XCTAssertEqual(AudioPreviewLayerSettings.clampIntensity(-0.3), 0)
        XCTAssertEqual(AudioPreviewLayerSettings.clampIntensity(1.4), 1.4)
        XCTAssertEqual(AudioPreviewLayerSettings.clampIntensity(3.0), 2)
    }

    @MainActor
    func testPlayEnabledWhenPathLoadedEvenIfAnalysisNil() {
        let player = AudioPreviewPlayer()
        XCTAssertFalse(AudioPreviewPane.canPlay(player: player, analysis: nil))

        player.playingPath = "/tmp/stem.wav"
        XCTAssertTrue(AudioPreviewPane.canPlay(player: player, analysis: nil))
    }

    @MainActor
    func testSecondAudioPreviewPlayerStopsFirstPlayerAndStopAllSilencesActivePlayers() throws {
        let url1 = FileManager.default.temporaryDirectory
            .appendingPathComponent("preview_excl_1_\(UUID().uuidString).wav")
        let url2 = FileManager.default.temporaryDirectory
            .appendingPathComponent("preview_excl_2_\(UUID().uuidString).wav")
        try makeSilentTestWav(url: url1)
        try makeSilentTestWav(url: url2)
        defer {
            try? FileManager.default.removeItem(at: url1)
            try? FileManager.default.removeItem(at: url2)
        }

        let player1 = AudioPreviewPlayer()
        let player2 = AudioPreviewPlayer()
        player1.setVolume(0)
        player2.setVolume(0)
        defer {
            player1.stop()
            player2.stop()
        }

        player1.toggle(path: url1.path)
        player2.toggle(path: url2.path)

        XCTAssertFalse(player1.isPlaying)

        AudioPreviewPlayer.stopAll()
        XCTAssertFalse(player1.isPlaying)
        XCTAssertFalse(player2.isPlaying)
    }

    @MainActor
    func testAudioPreviewPlayerPauseAndStopClearPlayingStateCleanly() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("preview_state_\(UUID().uuidString).wav")
        try makeSilentTestWav(url: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let player = AudioPreviewPlayer()
        player.setVolume(0)
        player.prepare(path: url.path)
        XCTAssertEqual(player.playingPath, url.path)
        XCTAssertFalse(player.isPlaying)

        player.toggle(path: url.path)
        if player.isPlaying {
            // Calling toggle again pauses and keeps path armed.
            player.toggle(path: url.path)
            XCTAssertFalse(player.isPlaying)
            XCTAssertEqual(player.playingPath, url.path)
        }

        player.stop()
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.playingPath)
        XCTAssertEqual(player.currentTime, 0)
        XCTAssertEqual(player.duration, 0)
    }

    func testAudioPreviewPaneShortcutActiveDefaultsToTrueAndCanBeDisabled() {
        let player = AudioPreviewPlayer()
        let defaultPane = AudioPreviewPane(
            analysis: nil,
            analysisError: nil,
            isAnalyzing: false,
            previewProgress: nil,
            player: player,
            isFullscreen: .constant(false),
            layerSettings: .constant(AudioPreviewLayerSettings())
        )
        XCTAssertTrue(defaultPane.isShortcutActive)

        let gatedPane = AudioPreviewPane(
            analysis: nil,
            analysisError: nil,
            isAnalyzing: false,
            previewProgress: nil,
            player: player,
            isFullscreen: .constant(false),
            layerSettings: .constant(AudioPreviewLayerSettings()),
            isShortcutActive: false
        )
        XCTAssertFalse(gatedPane.isShortcutActive)
    }
}
