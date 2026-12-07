import AppKit
import Combine
import SwiftUI
import XCTest

@testable import Spotiglass

/// A page change must not re-announce what didn't change (#675). The browser binds the command
/// palette again on each page change, and every value it set announced a change, also the same
/// value again: going from Home to Search announced 19 changes, to a playlist 28. Each one
/// re-renders the window from its root (the scene observes the palette) and rebuilds the menus,
/// which took ⌘F to Search 94 ms and a sidebar click 82 ms in a Release build. The player bar was
/// built again on each of them too.
@MainActor
final class PageChangeRenderScopeTests: XCTestCase {
    override func tearDown() {
        ViewBodyTally.counts = nil
        ViewTestHost.tearDownAll()
        super.tearDown()
    }

    /// The real browser window at Home, with three playlists in the sidebar.
    private func hostBrowserAtHome() async throws -> (
        PlaylistBrowserViewModel, CommandPaletteManager, LyricsOverlayController
    ) {
        let (browser, palette, lyrics, _, _) = try await hostBrowserAtHomeWithAPI()
        return (browser, palette, lyrics)
    }

    private func hostBrowserAtHomeWithAPI() async throws -> (
        PlaylistBrowserViewModel, CommandPaletteManager, LyricsOverlayController, MockBrowsingAPI, NSWindow
    ) {
        let api = MockBrowsingAPI(
            playlistResults: [
                .success([
                    PlaylistBrowsingTestFixtures.playlist(id: "p1", name: "Focus"),
                    PlaylistBrowsingTestFixtures.playlist(id: "p2", name: "Daily"),
                    PlaylistBrowsingTestFixtures.playlist(id: "p3", name: "Gym"),
                ])
            ],
            trackResults: ["p2": [.success((1...20).map { PlaylistBrowsingTestFixtures.track(id: "t\($0)") })]]
        )
        let browserVM = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        await browserVM.loadIfNeeded()
        await browserVM.selectSidebar(.home)
        let playbackHost = SpotiglassPlaybackHost(
            provider: SpotifyPlaybackProvider(playbackAPI: MockPlaybackAPI(), webCommander: MockWebPlaybackCommander())
        )
        let palette = CommandPaletteManager()
        let store = PinnedItemsStore(cache: InMemoryPinnedItemsCache())
        store.bind(userID: "u1")
        let lyrics = LyricsOverlayController()
        let controller = ViewTestHost.host(
            PlaylistBrowserView(
                viewModel: browserVM,
                playbackHost: playbackHost,
                catalogProvider: api,
                commandPaletteManager: palette,
                signOut: {}
            )
            .pinnedItemsStore(store)
            .environmentObject(lyrics),
            size: CGSize(width: 1_600, height: 1_000)
        )
        await AppKitTestSupport.settle()
        let window = try XCTUnwrap(controller.view.window)
        window.setContentSize(NSSize(width: 1_700, height: 1_000))
        await AppKitTestSupport.settle()
        return (browserVM, palette, lyrics, api, window)
    }

    /// Records every value each of the palette's published properties announces, starting with
    /// the one it holds now, and returns those that announced a value they already had.
    private func repeatedAnnouncements(
        of palette: CommandPaletteManager,
        lyrics: LyricsOverlayController,
        during change: () async -> Void
    ) async -> [String] {
        var repeated: [String] = []
        var subscriptions: [AnyCancellable] = []
        func watch<Value: Equatable>(_ name: String, _ publisher: Published<Value>.Publisher) {
            var last: Value?
            publisher.sink { value in
                if let last, last == value { repeated.append("\(name) = \(value)") }
                last = value
            }
            .store(in: &subscriptions)
        }
        watch("canEnqueueTrackSelection", palette.$canEnqueueTrackSelection)
        watch("trackSelectionPinState", palette.$trackSelectionPinState)
        watch("canNavigateBack", palette.$canNavigateBack)
        watch("isSidebarVisible", palette.$isSidebarVisible)
        watch("canTogglePlayback", palette.$canTogglePlayback)
        watch("canToggleLyrics", palette.$canToggleLyrics)
        watch("canSkipTrack", palette.$canSkipTrack)
        watch("canConnectPlayback", palette.$canConnectPlayback)
        watch("shuffleEnabled", palette.$shuffleEnabled)
        watch("repeatMode", palette.$repeatMode)
        watch("canMutatePlaybackTransport", palette.$canMutatePlaybackTransport)
        watch("canMutateRepeat", palette.$canMutateRepeat)
        watch("isPrefetchRunning", palette.$isPrefetchRunning)
        watch("availableSearchCategories", palette.viewModel.$availableSearchCategories)
        // The lyrics as well: every page change closes them. The lyrics' layer observes the
        // first, the frame around them, the page, the toolbar and the menus the others (#674, #752).
        watch("lyrics.presentation", lyrics.presentation.$isPresented)
        watch("lyrics.chromePresentation", lyrics.chromePresentation.$isPresented)
        watch("lyrics.coverPresentation", lyrics.coverPresentation.$isPresented)
        watch("lyrics.toolbarPresentation", lyrics.toolbarPresentation.$isPresented)
        watch("lyrics.menuPresentation", lyrics.menuPresentation.$isPresented)
        ViewBodyTally.counts = [:]
        await change()
        await AppKitTestSupport.settle()
        subscriptions.removeAll()
        // The player bar shows nothing of the page: building it again measured its whole layout
        // before the new page could show.
        for bar in ["BrowserTransportBar", "PlaybackControlsView"] {
            XCTAssertNil(ViewBodyTally.counts?[bar], "\(bar) was built again for a page change")
        }
        ViewBodyTally.counts = nil
        return repeated
    }

    func testOpeningSearchAnnouncesOnlyWhatChanged() async throws {
        let (browser, palette, lyrics) = try await hostBrowserAtHome()
        let repeated = await repeatedAnnouncements(of: palette, lyrics: lyrics) {
            // What ⌘F, the View menu and the palette's Search run.
            palette.execute(commandID: CommandPaletteCommandID.openSearch)
            let opened = await AppKitTestSupport.settle(until: { browser.sidebarSelection == .search })
            XCTAssertTrue(opened, "Search never opened")
        }
        XCTAssertEqual(browser.sidebarSelection, .search)
        XCTAssertEqual(repeated, [], "announced again without a change")
    }

    func testOpeningAPlaylistAnnouncesOnlyWhatChanged() async throws {
        let (browser, palette, lyrics) = try await hostBrowserAtHome()
        let repeated = await repeatedAnnouncements(of: palette, lyrics: lyrics) {
            // What a click on its sidebar row does: the list sets its selection.
            browser.sidebarSelection = .playlist("p2")
            let opened = await AppKitTestSupport.settle(until: {
                PlaylistBrowsingTestFixtures.playlistTracks(browser.detailState).count == 20
            })
            XCTAssertTrue(opened, "the playlist never opened")
        }
        XCTAssertEqual(repeated, [], "announced again without a change")
    }

    /// Return on a playlist in the palette (#799), and a click on its sidebar row (#675), show the
    /// new place in the sidebar, the title and Back before the page has anything to show. That
    /// first frame ran every view that observes the browser (the window's body, Home under it,
    /// the queue column), which took a pick 48-60 ms and a click 56-62 ms in a Release build. Now
    /// it runs only the views that show where the browser is.
    func testOpeningAPlaylistFromThePaletteShowsItWithoutRunningTheWholeBrowser() async throws {
        let (browser, palette, _, api, window) = try await hostBrowserAtHomeWithAPI()
        // The page waits on its last read, after the sidebar, the trail and Back have changed
        // and before the page's own state does: the frame the latency probe times.
        let hold = MockBrowsingAPI.LastReadHold()
        api.lastReadHolds["p2"] = hold
        defer { hold.release.signal() }
        XCTAssertNotEqual(window.title, "Daily")

        ViewBodyTally.counts = [:]
        // What Return on the palette's "Daily" result runs.
        palette.execute(commandID: "navigation.playlist.open", args: ["playlistID": .string("p2")])
        let reading = await hold.entered.wait(timeout: .seconds(mustHappenTimeout))
        XCTAssertTrue(reading, "the playlist never started loading")
        await AppKitTestSupport.settle()

        XCTAssertEqual(browser.sidebarSelection, .playlist("p2"))
        XCTAssertTrue(browser.canNavigateBack)
        XCTAssertNotNil(ViewBodyTally.counts?["PlaylistBrowserSidebar"], "the sidebar didn't show the playlist")
        XCTAssertEqual(window.title, "Daily", "the window wasn't named after the playlist")
        for view in ["PlaylistBrowserView", "HomeView", "PlaylistBrowserMainDetailColumn", "BrowserTransportBar"] {
            XCTAssertNil(ViewBodyTally.counts?[view], "\(view) ran before the page had anything new to show")
        }
        ViewBodyTally.counts = nil

        hold.release.signal()
        let opened = await AppKitTestSupport.settle(until: {
            PlaylistBrowsingTestFixtures.playlistTracks(browser.detailState).count == 20
        })
        XCTAssertTrue(opened, "the playlist never opened")
    }
}
