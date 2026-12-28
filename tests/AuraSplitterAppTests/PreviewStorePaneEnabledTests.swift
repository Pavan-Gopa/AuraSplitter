import XCTest
@testable import AuraSplitterApp

@MainActor
final class PreviewStorePaneEnabledTests: XCTestCase {
    private func makeStore() -> (PreviewStore, AudioPreviewPlayer, UserDefaults, String) {
        let suite = "PreviewStorePaneEnabledTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let player = AudioPreviewPlayer()
        let store = PreviewStore(
            backend: BackendClient(),
            player: player,
            defaults: defaults
        )
        return (store, player, defaults, suite)
    }

    // MARK: - Default = off (spectrogram scanning is opt-in)

    func testPaneDisabledByDefault() {
        let (store, _, _, _) = makeStore()
        XCTAssertFalse(store.isPaneEnabled)
    }

    // MARK: - Toggle

    func testToggleRoundTrip() {
        let (store, _, _, _) = makeStore()
        store.setPaneEnabled(true)
        XCTAssertTrue(store.isPaneEnabled)
        store.setPaneEnabled(false)
        XCTAssertFalse(store.isPaneEnabled)
    }

    // MARK: - Persistence

    func testPaneStatePersistsAcrossInstances() {
        let (store, _, defaults, suite) = makeStore()
        store.setPaneEnabled(true)

        let reloaded = PreviewStore(
            backend: BackendClient(),
            player: AudioPreviewPlayer(),
            defaults: defaults
        )
        XCTAssertTrue(reloaded.isPaneEnabled)

        defaults.removePersistentDomain(forName: suite)
    }

    // MARK: - Closing side effects

    func testDisablingStopsPlaybackAndDropsFullscreen() {
        let (store, player, defaults, suite) = makeStore()
        store.setPaneEnabled(true)
        store.isFullscreen = true

        player.playingPath = "/tmp/vox.wav"
        player.isPlaying = true

        store.setPaneEnabled(false)

        XCTAssertFalse(store.isPaneEnabled)
        XCTAssertFalse(store.isFullscreen)
        XCTAssertNil(player.playingPath)
        XCTAssertFalse(player.isPlaying)

        defaults.removePersistentDomain(forName: suite)
    }
}
