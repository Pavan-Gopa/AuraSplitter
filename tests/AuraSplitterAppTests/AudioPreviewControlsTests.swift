import XCTest
@testable import AuraSplitterApp

final class AudioPreviewControlsTests: XCTestCase {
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
}
