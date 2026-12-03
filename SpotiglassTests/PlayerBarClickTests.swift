import AppKit
import SwiftUI
import XCTest

@testable import Spotiglass

/// Clicks in the player bar do less before their first frame (#798). Every new volume (a click,
/// each step of a drag) re-rendered the whole bar, and every other view that watches the player,
/// though only the slider shows it.
@MainActor
final class PlayerBarClickTests: XCTestCase {
    private var hostedWindow: NSWindow?
    private var hostedBrowser: PlaylistBrowserViewModel?

    override func tearDown() {
        ViewBodyTally.counts = nil
        ViewTestHost.tearDownAll()
        hostedWindow = nil
        hostedBrowser = nil
        super.tearDown()
    }

    private static let nowPlaying = PlaybackNowPlaying(
        name: "Track",
        artists: ["Artist"],
        artistRefs: [MusicArtistRef(id: "artist-1", name: "Artist")],
        albumName: "Album",
        albumID: nil,
        albumArtURL: nil,
        durationMilliseconds: 200_000,
        positionMilliseconds: 10_000,
        uri: "spotify:track:t1"
    )

    /// The real browser window, its player bar playing `nowPlaying`.
    private func hostBrowserPlaying() async throws -> PlaybackSessionViewModel {
        let playlists = [PlaylistBrowsingTestFixtures.playlist(id: "p1", name: "Focus")]
        let api = MockBrowsingAPI(
            playlistResults: [],
            trackResults: ["p1": [.success([PlaylistBrowsingTestFixtures.track(id: "t1")])]],
            playlistsHandler: { playlists }
        )
        let browserVM = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        hostedBrowser = browserVM
        await browserVM.load()

        let store = PinnedItemsStore(cache: InMemoryPinnedItemsCache())
        store.bind(userID: "u1")
        let playbackHost = SpotiglassPlaybackHost.standIn()
        let playback = playbackHost.playbackViewModel
        let view = PlaylistBrowserView(
            viewModel: browserVM,
            playbackHost: playbackHost,
            catalogProvider: MockBrowsingAPI(playlistResults: [], trackResults: [:]),
            commandPaletteManager: CommandPaletteManager(),
            signOut: {}
        )
        .pinnedItemsStore(store)
        .environmentObject(LyricsOverlayController())
        .environmentObject(try ViewTestHost.makeSettingsStore())
        let controller = ViewTestHost.host(view, size: CGSize(width: 1_600, height: 1_000))
        let window = try XCTUnwrap(controller.view.window)
        hostedWindow = window
        await AppKitTestSupport.settle()
        window.setContentSize(NSSize(width: 1_700, height: 1_000))
        await AppKitTestSupport.settle()

        playback.setConnectionState(.playing(Self.nowPlaying))
        await AppKitTestSupport.settle()
        return playback
    }

    func testANewVolumeReRendersTheSliderAlone() async throws {
        let playback = try await hostBrowserPlaying()
        XCTAssertTrue(playback.supportsPlayerVolume)

        ViewBodyTally.counts = [:]
        playback.setPlaybackVolume(playback.playbackVolume < 0.5 ? 0.9 : 0.2)
        let rendered = await AppKitTestSupport.settle(until: { !(ViewBodyTally.counts ?? [:]).isEmpty })
        // Whatever else the change queued has had its chance to render too.
        await AppKitTestSupport.settle()
        let counts = ViewBodyTally.counts ?? [:]
        ViewBodyTally.counts = nil

        XCTAssertTrue(rendered, "the new volume rendered nothing")
        // The bar's layout runs again when one of its parts changes, once per width (#726): that
        // is layout, not a view running again.
        let views = Set(counts.keys.filter { !$0.hasPrefix("PlaybackTransportArrangementLayout.") })
        XCTAssertEqual(
            views, ["PlaybackVolumeReader", "PlaybackVolumeControl"],
            "a new volume re-rendered more than the volume control")
    }
}
