import AppKit
import Combine
import SwiftUI
import XCTest

@testable import Spotiglass

/// A window manager (Hammerspoon's `setFrame`, Rectangle, Magnet) resizes the window from code and
/// waits for every size it sets. Each size change made AppKit save the window frame to the app's
/// defaults, and the queue flag in `@AppStorage` re-ran the whole browser for every such write: its
/// sidebar, its page, its player bar and its toolbar, about 70 ms a step in a Release build where
/// Finder takes 15 (#473). A resize must only lay the window out again.
@MainActor
final class WindowResizeCostTests: XCTestCase {
    override func tearDown() {
        ViewBodyTally.counts = nil
        ViewTestHost.appStorageDefaults.removeObject(forKey: Self.frameKey)
        ViewTestHost.tearDownAll()
        super.tearDown()
    }

    /// Where AppKit saves a window's frame, here in the store the hosted views' `@AppStorage` reads.
    private static let frameKey = "NSWindow Frame SpotiglassTests.resize"

    private enum Page { case home, bigPlaylist }
    /// The hosted browser's model and the lyrics controller it hands its queue to.
    private var hostedBrowser: PlaylistBrowserViewModel?
    private var hostedLyrics: LyricsOverlayController?

    /// Hosts the real browser the way the app shows it: the library loaded once, both playlists
    /// in the sidebar and, for `.bigPlaylist`, a 500-song page with its rows drawn.
    private func hostBrowser(
        on page: Page,
        lyrics: LyricsOverlayController? = nil
    ) async throws -> NSWindow {
        let tracks = (0..<500).map { PlaylistBrowsingTestFixtures.track(id: "t\($0)") }
        let api = MockBrowsingAPI(
            playlistResults: [
                .success([
                    PlaylistBrowsingTestFixtures.playlist(id: "p1", name: "Big"),
                    PlaylistBrowsingTestFixtures.playlist(id: "p2", name: "Daily"),
                ])
            ],
            trackResults: ["p1": [.success(tracks)]]
        )
        // Home as a Spotify account fills it: 20 top tracks and a shelf of recently played
        // albums, most of both off screen. Empty sections hid what a full Home costs (#473).
        api.topTracksHandler = { _, _ in Self.homeTracks(prefix: "top", count: Self.topTrackCount) }
        api.recentlyPlayedHandler = { _ in Self.homeTracks(prefix: "recent", count: Self.recentAlbumCount) }
        let browserVM = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        hostedBrowser = browserVM
        hostedLyrics = lyrics ?? LyricsOverlayController()
        // As the browser's own `.task` loads it, so the hosted view doesn't load it again.
        await browserVM.loadIfNeeded()
        switch page {
        case .home:
            await browserVM.selectSidebar(.home)
            guard case .loaded(let top) = browserVM.homeTopTracks,
                case .loaded(let recent) = browserVM.homeRecentlyPlayed
            else {
                XCTFail("Home's sections didn't load: \(browserVM.homeTopTracks), \(browserVM.homeRecentlyPlayed)")
                throw CancellationError()
            }
            XCTAssertEqual(top.count, Self.topTrackCount)
            XCTAssertEqual(recent.count, Self.recentAlbumCount)
        case .bigPlaylist:
            await browserVM.selectPlaylist(id: "p1")
            XCTAssertEqual(PlaylistBrowsingTestFixtures.playlistTracks(browserVM.detailState).count, tracks.count)
        }

        let store = PinnedItemsStore(cache: InMemoryPinnedItemsCache())
        // The stand-in account's id, so the browser doesn't bind the pins again (and render
        // everything once more) at some moment after it opened.
        store.bind(userID: "u")
        // The live player bar, driven by a stand-in Spotify player: no web page and no network,
        // whose answers would arrive whenever they like in a test that fails on any re-render.
        let playbackHost = SpotiglassPlaybackHost(
            provider: SpotifyPlaybackProvider(playbackAPI: MockPlaybackAPI(), webCommander: MockWebPlaybackCommander())
        )
        let playback = playbackHost.playbackViewModel
        playback.deviceID = "device-1"
        playback.hasTransferredPlaybackToCurrentDevice = true
        playback.setTransportStateKnown(true)
        playback.setConnectionState(
            .paused(
                PlaybackNowPlaying(
                    name: "Midnight City", artists: ["M83"], albumName: "Hurry Up, We're Dreaming", albumID: nil,
                    albumArtURL: nil, durationMilliseconds: 243_000, positionMilliseconds: 60_000,
                    uri: "spotify:track:t1"
                )))
        let view = PlaylistBrowserView(
            viewModel: browserVM,
            playbackHost: playbackHost,
            catalogProvider: api,
            commandPaletteManager: CommandPaletteManager(),
            signOut: {}
        )
        .pinnedItemsStore(store)
        .environmentObject(hostedLyrics ?? LyricsOverlayController())
        .environmentObject(try ViewTestHost.makeSettingsStore())
        ViewBodyTally.counts = [:]
        let controller = ViewTestHost.host(view, size: CGSize(width: 1_400, height: 900))
        let window = try XCTUnwrap(controller.view.window)
        // Each step waits for what it needs to see, not for a time: on a busy Mac the sidebar
        // rows came after a fixed 0.5 s (#533).
        let rendered = { (view: String) in ViewBodyTally.counts?[view] != nil }
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: { rendered("PlaybackControlsView") }), "the browser never rendered")
        // The browser starts at a width of zero and collapses the sidebar; a widening brings it
        // back, as it does when a real window opens.
        window.setContentSize(NSSize(width: 1_450, height: 900))

        // What is on screen before the resize, so the test can't pass on an empty window.
        // Built one statement at a time: as one expression the compiler gives up on it (CI, Xcode 26).
        typealias Expectation = (message: String, matches: (String) -> Bool)
        var onScreen: [Expectation] = [
            ("the live player bar isn't on screen", { $0 == "PlaybackControlsView" }),
            ("the sidebar doesn't list the playlist p1", { $0 == "PlaylistListRow:p1" }),
            ("the sidebar doesn't list the playlist p2", { $0 == "PlaylistListRow:p2" }),
        ]
        if page == .home {
            onScreen.append(("Home isn't on screen", { $0 == "HomeView" }))
            onScreen.append(("no recently played album on screen", { $0 == "HomeMediaCardView:recent-album-0" }))
        } else {
            onScreen.append(("no song rows on screen", { $0.hasPrefix("TrackListRow:") }))
        }
        let missing = { onScreen.filter { _, matches in !(ViewBodyTally.counts ?? [:]).keys.contains(where: matches) } }
        _ = AppKitTestSupport.pumpRunLoop(until: { missing().isEmpty })
        for (message, _) in missing() {
            XCTFail(message)
        }
        return window
    }

    private static let topTrackCount = 20
    private static let recentAlbumCount = 30

    /// Songs from `count` different albums, so each one is its own recently played card.
    nonisolated private static func homeTracks(prefix: String, count: Int) -> [MusicTrack] {
        (0..<count).map { index in
            MusicTrack(
                id: "\(prefix)-\(index)",
                name: "Song \(index)",
                artists: ["Artist \(index)"],
                albumArtworkURL: nil,
                albumName: "Album \(index)",
                albumID: "\(prefix)-album-\(index)",
                durationMilliseconds: 200_000,
                isExplicit: false,
                isPlayable: true,
                linkedFromID: nil,
                uri: "spotify:track:\(prefix)-\(index)"
            )
        }
    }

    /// One step of a window manager's animated resize: the new size, then the frame AppKit saves.
    private func resize(_ window: NSWindow, toWidth width: CGFloat, height: CGFloat) async {
        window.setContentSize(NSSize(width: width, height: height))
        window.layoutIfNeeded()
        ViewTestHost.appStorageDefaults.set(window.frameDescriptor, forKey: Self.frameKey)
        // As in a window manager's animated resize, the run loop turns between steps, so every
        // update this step started lands before the next one, main-actor work included.
        await AppKitTestSupport.settle()
    }

    func testAnAnimatedResizeFromCodeDoesNotReRenderABigPlaylist() async throws {
        let window = try await hostBrowser(on: .bigPlaylist)
        await assertAnAnimatedResizeReRendersNothing(in: window, extraViews: ["PlaylistDetailContent"])
    }

    func testAnAnimatedResizeFromCodeDoesNotReRenderHome() async throws {
        let window = try await hostBrowser(on: .home)
        // Growing back brings shelf cards into view again, which builds them; while the window
        // only shrinks nothing new comes into view, so nothing may run.
        await assertAnAnimatedResizeReRendersNothing(
            in: window, extraViews: ["HomeView"], rowsMayReturnWhileGrowing: true)
    }

    /// Home's top tracks and its recently played shelf were plain stacks, which build and lay out
    /// every row and card on every size the window takes, on screen or not, so a full Home cost
    /// each resize step about twice what its content costs now (#473). A resize may build no far
    /// row or card, and the shelf's far card is never built.
    func testHomeBuildsOnlyTheRowsAndCardsOnScreen() async throws {
        let window = try await hostBrowser(on: .home)
        // Home's sections load after it appears; wait for the first top track as well.
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: { ViewBodyTally.counts?["TrackListRow:top-0"] != nil }),
            "the top tracks never came on screen"
        )
        let offScreen = { () -> [String] in
            (ViewBodyTally.counts ?? [:]).keys.filter {
                $0 == "TrackListRow:top-\(Self.topTrackCount - 1)"
                    || $0 == "HomeMediaCardView:recent-album-\(Self.recentAlbumCount - 1)"
            }.sorted()
        }
        // The top tracks are rows of the native track table now (#173). The table prepares the rows
        // within its look-ahead when Home opens, which on Home's 20 rows is all of them, once; it
        // reuses them after that, so a resize must build none of them. The shelf's far card is
        // never built.
        let farCard = "HomeMediaCardView:recent-album-\(Self.recentAlbumCount - 1)"
        XCTAssertNil(ViewBodyTally.counts?[farCard], "Home built \(farCard) far outside the window")

        ViewBodyTally.counts = [:]
        for step in 0..<12 {
            await resize(window, toWidth: 1_450 - CGFloat(step) * 30, height: 900 - CGFloat(step) * 10)
        }
        await AppKitTestSupport.settle()
        XCTAssertEqual(offScreen(), [], "a resize built a row or card far outside the window")

        // Back to full size: the table already has its rows, so the far row and the far card
        // stay unbuilt while the window grows too.
        for step in (0..<12).reversed() {
            await resize(window, toWidth: 1_450 - CGFloat(step) * 30, height: 900 - CGFloat(step) * 10)
        }
        await AppKitTestSupport.settle()
        XCTAssertEqual(offScreen(), [], "growing the window built a row or card far outside it")
    }

    /// Search's track list and its card rows were plain stacks too, so a page of results built
    /// every row and card on every size the window took (#473).
    func testSearchBuildsOnlyTheTrackRowsOnScreen() async throws {
        try await assertSearchBuildsOnlyWhatIsOnScreen(
            tracks: Self.homeTracks(prefix: "found", count: 10), albums: [],
            farOff: "TrackListRow:found-9"
        )
    }

    /// Back on All after a category pill, a row of cards holds every page that pill fetched.
    func testSearchBuildsOnlyTheAlbumCardsOnScreen() async throws {
        let albums = (0..<30).map { index in
            MusicAlbum(
                id: "found-album-\(index)", name: "Album \(index)", artists: ["Artist \(index)"], imageURL: nil,
                uri: "spotify:album:found-album-\(index)")
        }
        try await assertSearchBuildsOnlyWhatIsOnScreen(
            tracks: [], albums: albums, farOff: "HomeMediaCardView:found-album-29")
    }

    /// Hosts Search on results, lays it out once, and checks `farOff` (a row below the window or
    /// a card past its right edge) is built neither then nor during a resize.
    private func assertSearchBuildsOnlyWhatIsOnScreen(
        tracks: [MusicTrack],
        albums: [MusicAlbum],
        farOff: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let browserVM = PlaylistBrowserViewModel(
            api: MockBrowsingAPI(playlistResults: [.success([])], trackResults: [:]),
            cache: MockBrowsingCache()
        )
        await browserVM.selectSidebar(.search)
        let search = browserVM.catalogSearch
        search.searchProvider = { _, offset, _ in
            offset == 0
                ? MusicSearchResults(tracks: tracks, artists: [], albums: albums, playlists: [])
                : MusicSearchResults(tracks: [], artists: [], albums: [], playlists: [])
        }
        search.query = "found"
        search.queryDidChange()
        await search.waitForSearchCompletion()
        XCTAssertEqual(search.visibleResults.tracks.count, tracks.count, file: file, line: line)
        XCTAssertEqual(search.visibleResults.albums.count, albums.count, file: file, line: line)

        let playback = PlaybackSessionViewModel(
            provider: SpotifyPlaybackProvider(playbackAPI: MockPlaybackAPI(), webCommander: MockWebPlaybackCommander()),
            defaults: makeEphemeralDefaults()
        )
        let view = CatalogSearchView(
            viewModel: browserVM,
            searchViewModel: search,
            playbackViewModel: playback,
            queueViewModel: QueueViewModel(
                provider: SpotifyPlaybackProvider(playbackAPI: MockPlaybackAPI()), playbackSession: playback),
            hasPlaybackDevice: false
        )
        .pinnedItemsStore(PinnedItemsStore(cache: InMemoryPinnedItemsCache()))
        ViewBodyTally.counts = [:]
        let controller = ViewTestHost.host(view, size: CGSize(width: 900, height: 600))
        let window = try XCTUnwrap(controller.view.window, file: file, line: line)
        // The hosted page lays itself out fully once its window takes a size, as a real one does.
        await resize(window, toWidth: 900, height: 600)
        let second = tracks.isEmpty ? "HomeMediaCardView:found-album-1" : "TrackListRow:found-1"
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: { ViewBodyTally.counts?[second] != nil }),
            "the results never came on screen", file: file, line: line
        )
        await AppKitTestSupport.settle()
        XCTAssertNil(
            ViewBodyTally.counts?[farOff], "Search built \(farOff) far outside the window", file: file, line: line)

        for step in 0..<12 {
            await resize(window, toWidth: 900 - CGFloat(step) * 20, height: 600 - CGFloat(step) * 10)
        }
        await AppKitTestSupport.settle()
        XCTAssertNil(
            ViewBodyTally.counts?[farOff], "a resize built \(farOff) far outside the window", file: file, line: line)
    }

    /// ⌥⌘L took about 140 ms to show the lyrics or the page again, where the budget is 50 ms
    /// (#674). The whole browser read whether the lyrics were open, so every toggle ran its body
    /// again: the sidebar, the page under the lyrics with every song row on screen, and the player
    /// bar; closing built the page and its rows from scratch. Only the lyrics layer, the toolbar,
    /// the window's name and the bar's Lyrics buttons change; nothing else may run.
    func testOpeningAndClosingTheLyricsReRendersNothingElse() async throws {
        let lyrics = LyricsOverlayController(buildsLyricsAhead: true)
        let window = try await hostBrowser(on: .bigPlaylist, lyrics: lyrics)
        XCTAssertNotNil(lyrics.lyricsModel, "the browser never attached the lyrics")
        let lyricsTitle = SpotiglassL10n.string("playback.controls.lyrics")
        let closeLyrics = SpotiglassL10n.string("browser.closeLyrics")
        let toolbarLabels = {
            (window.toolbar?.items ?? []).flatMap { item in
                [item.label] + ((item as? NSToolbarItemGroup)?.subitems.map(\.label) ?? [])
            }
        }
        let views = { (typeName: String) -> [NSView] in
            var found: [NSView] = []
            var queue = [window.contentView].compactMap { $0 }
            while let view = queue.popLast() {
                if String(describing: type(of: view)).hasPrefix(typeName) { found.append(view) }
                queue.append(contentsOf: view.subviews)
            }
            return found
        }
        // The lyrics' view in the window: built once, kept, hidden while they are closed.
        let lyricsContainers = { views("LyricsOverlayFocusContainerView") }
        // A view inside the lyrics themselves: the same one on every open means the lyrics were
        // kept, not built again. Building them was most of opening's first frame.
        let lyricsHoldSurfaces = { views("LyricsTimingHoldView") }
        // They are built shortly after the window shows, so even the first open only shows them.
        let builtBeforeOpening = await AppKitTestSupport.settle(
            until: { lyricsContainers().count == 1 && lyricsHoldSurfaces().count == 1 },
            timeout: 10
        )
        XCTAssertTrue(
            builtBeforeOpening,
            "the lyrics were not built before they first opened: \(lyricsContainers().count) containers, \(lyricsHoldSurfaces().count) of their own views"
        )
        var container: NSView?
        var holdSurface: NSView?
        for (round, presented) in [true, false, true, false].enumerated() {
            await waitUntilNothingRenders()
            ViewBodyTally.counts = [:]
            lyrics.isPresented = presented
            let action = (presented ? "opening" : "closing") + " (round \(round))"
            // What does change still changes: the lyrics take over the window's name and trade
            // Refresh for Close Lyrics in the toolbar.
            XCTAssertTrue(
                AppKitTestSupport.pumpRunLoop(until: {
                    (window.title == lyricsTitle) == presented && toolbarLabels().contains(closeLyrics) == presented
                }),
                "\(action) the lyrics left the window named \(window.title) with \(toolbarLabels())"
            )
            await AppKitTestSupport.settle()
            let counts = ViewBodyTally.counts ?? [:]
            for container in [
                "PlaylistBrowserView",
                "BrowserTransportBar",
                "PlaybackControlsView",
                "PlaylistBrowserSidebar",
                "PlaylistsSidebarSectionContent",
                "PlaylistBrowserMainDetailColumn",
                "PlaylistDetailContent",
            ] {
                XCTAssertNil(
                    counts[container],
                    "\(action) the lyrics re-rendered \(container) \(counts[container] ?? 0) times, with \(counts.keys.sorted())"
                )
            }
            let rows = counts.keys.filter { name in
                ["TrackListRow:", "PlaylistListRow:"].contains(where: name.hasPrefix)
            }
            XCTAssertTrue(rows.isEmpty, "\(action) the lyrics re-rendered rows: \(rows.sorted().prefix(5))")

            let containers = lyricsContainers()
            XCTAssertEqual(
                containers.count, 1, "\(action) the lyrics left \(containers.count) lyrics views in the window")
            if let current = containers.first {
                XCTAssertTrue(container == nil || current === container, "\(action) the lyrics built their view again")
                container = current
                XCTAssertTrue(
                    AppKitTestSupport.pumpRunLoop(until: { current.isHidden == !presented }),
                    "\(action) the lyrics left their view \(current.isHidden ? "hidden" : "showing")"
                )
            }
            let surfaces = lyricsHoldSurfaces()
            XCTAssertEqual(
                surfaces.count, 1, "\(action) the lyrics left \(surfaces.count) of their own views in the window")
            if let current = surfaces.first {
                XCTAssertTrue(holdSurface == nil || current === holdSurface, "\(action) the lyrics were built again")
                holdSurface = current
            }
        }
    }

    /// The window's name is in its toolbar: changing it to Lyrics and back, and whether the page
    /// shows one, laid the whole toolbar out again during the fade, about a third of a frame that
    /// took 11-18 ms on closing (#933). It changes with the toolbar's items once the fade has
    /// played; the bar's Lyrics buttons change during it. The window says when its name changes,
    /// and at that moment the toolbar's items must have followed already, however slow the Mac.
    func testTheWindowsNameWaitsForTheLyricsFade() async throws {
        let lyrics = LyricsOverlayController(buildsLyricsAhead: true)
        let window = try await hostBrowser(on: .bigPlaylist, lyrics: lyrics)
        let lyricsTitle = SpotiglassL10n.string("playback.controls.lyrics")
        let pageTitle = window.title
        XCTAssertNotEqual(pageTitle, lyricsTitle)
        var expectedTitle = pageTitle
        var toolbarWhenRenamed: [Bool] = []
        let observation = window.observe(\.title) { window, _ in
            MainActor.assumeIsolated {
                if window.title == expectedTitle { toolbarWhenRenamed.append(lyrics.toolbarPresentation.isPresented) }
            }
        }
        defer { observation.invalidate() }
        for presented in [true, false] {
            await waitUntilNothingRenders()
            let action = presented ? "opening" : "closing"
            expectedTitle = presented ? lyricsTitle : pageTitle
            toolbarWhenRenamed = []
            lyrics.isPresented = presented
            let renamed = await AppKitTestSupport.settle(until: { window.title == expectedTitle })
            XCTAssertTrue(renamed, "\(action) the lyrics left the window named \(window.title)")
            XCTAssertTrue(lyrics.chromePresentation.isPresented == presented)
            XCTAssertFalse(toolbarWhenRenamed.isEmpty, "\(action) the lyrics renamed the window unseen")
            XCTAssertEqual(
                toolbarWhenRenamed, toolbarWhenRenamed.map { _ in presented },
                "\(action) the lyrics changed the window's name during their fade, before the toolbar's items")
            // The next toggle starts from a toolbar that caught up: a toggle before the fade has
            // played calls off its wait (#752).
            let toolbarFollowed = await AppKitTestSupport.settle(until: {
                lyrics.toolbarPresentation.isPresented == presented
                    && lyrics.coverPresentation.isPresented == presented
            })
            XCTAssertTrue(toolbarFollowed, "\(action) the lyrics never changed the toolbar's items")
        }
    }

    private func assertAnAnimatedResizeReRendersNothing(
        in window: NSWindow,
        extraViews: [String],
        rowsMayReturnWhileGrowing: Bool = false,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        // Wide to narrow and back, all of it wider than the narrowest breakpoint, so no panel
        // opens or closes and nothing on screen changes but the layout.
        let comfortable: CGFloat = SpotiglassDesign.dualSidebarComfortableMinWidth(
            sidebarWidth: SpotiglassDesign.sidebarWidth)
        let steps = 12
        let span: CGFloat = 1_400 - (comfortable + 40)
        let widths: [CGFloat] = (1...steps).map { step in 1_400 - span * CGFloat(step) / CGFloat(steps) }
        await waitUntilNothingRenders()
        let content = window.contentView!
        let wideLimit = Self.sidebarMaximumThickness(in: content)
        ViewBodyTally.counts = [:]
        var countsWhileShrinking: [String: Int] = [:]
        for (step, width) in (widths + widths.reversed()).enumerated() {
            await resize(window, toWidth: width, height: 900 - CGFloat(step % steps) * 10)
            if step == steps - 1 {
                // At the narrowest step the browser must have taken the new width: its sidebar
                // limit follows the committed width, so a resize that never reached it can't pass.
                // However late a busy Mac commits it (#535).
                if let wideLimit {
                    let narrowed = await AppKitTestSupport.settle(until: {
                        (Self.sidebarMaximumThickness(in: content) ?? .infinity) < wideLimit - 100
                    })
                    XCTAssertTrue(narrowed, "the resize never reached the browser", file: file, line: line)
                } else {
                    XCTFail("no sidebar split item", file: file, line: line)
                }
                // After the wait, so what the last shrinking step does once it settles counts too.
                countsWhileShrinking = ViewBodyTally.counts ?? [:]
            }
        }
        await AppKitTestSupport.settle()
        let counts = ViewBodyTally.counts ?? [:]

        for container in [
            "PlaylistBrowserView",
            "BrowserTransportBar",
            "PlaybackControlsView",
            "PlaylistBrowserSidebar",
            "PlaylistsSidebarSectionContent",
            "PlaylistBrowserMainDetailColumn",
        ] + extraViews {
            XCTAssertNil(
                counts[container],
                "\(container) re-rendered \(counts[container] ?? 0) times in \(steps * 2) resize steps",
                file: file, line: line
            )
        }
        let rows = (rowsMayReturnWhileGrowing ? countsWhileShrinking : counts).keys.filter { name in
            ["TrackListRow:", "PlaylistListRow:", "HomeMediaCardView:"].contains(where: name.hasPrefix)
        }
        XCTAssertTrue(
            rows.isEmpty, "rows re-rendered while resizing: \(rows.sorted().prefix(5))", file: file, line: line)
        if rowsMayReturnWhileGrowing {
            // How often a row coming into view is built is up to SwiftUI (on CI one card was built
            // twice). The shelf's first card stays on screen the whole time, so a growing half that
            // re-renders rows and cards shows on it: it may not run in either half.
            let alwaysOnScreen = counts.keys.filter { $0 == "HomeMediaCardView:recent-album-0" }
            XCTAssertTrue(
                alwaysOnScreen.isEmpty, "rows on screen the whole time re-rendered: \(alwaysOnScreen.sorted())",
                file: file, line: line)
            // The sidebar's rows never leave the window, so none may run in either half.
            let sidebarRows = counts.keys.filter { $0.hasPrefix("PlaylistListRow:") }
            XCTAssertTrue(
                sidebarRows.isEmpty, "sidebar rows re-rendered while resizing: \(sidebarRows.sorted().prefix(5))",
                file: file, line: line)
        }
    }

    /// Waits until letting every pending update run renders no counted body, so a load or player
    /// update that lands late on a busy Mac can't be taken for a re-render the resize caused. It
    /// ends when the work is done, not after a quiet time (#567). A browser that never stops
    /// re-rendering fails at ``mustHappenTimeout``: a synchronous loop on the main thread would
    /// keep the per-test limit from stopping it (#535). It awaits the async settle, so each pass lets
    /// main-actor work run too, which the synchronous one never does from an async test (#695).
    private func waitUntilNothingRenders() async {
        let deadline = Date().addingTimeInterval(mustHappenTimeout)
        while Date() < deadline {
            ViewBodyTally.counts = [:]
            await AppKitTestSupport.settle()
            if ViewBodyTally.counts?.isEmpty ?? true { return }
        }
        XCTFail("the browser kept re-rendering before the resize: \(ViewBodyTally.counts ?? [:])")
    }

    /// Opening the queue narrows how far the sidebar can be dragged, so a drag can't push the
    /// columns past the window with the queue open (#459). The limit no longer comes from the
    /// browser's body, so check the one AppKit applies.
    func testOpeningTheQueueNarrowsTheSidebarsDragLimit() async throws {
        let window = try await hostBrowser(on: .bigPlaylist)
        let content = try XCTUnwrap(window.contentView)
        let queueShare =
            SpotiglassDesign.playlistSidebarMaxWidth(browserWidth: 2_000, isQueueVisible: false)
            - SpotiglassDesign.playlistSidebarMaxWidth(browserWidth: 2_000, isQueueVisible: true)
        // Waits for the limit AppKit applies to change, however late a busy Mac gets there (#533).
        let limitBecomes = { (expected: CGFloat) in
            AppKitTestSupport.pumpRunLoop(until: {
                abs((Self.sidebarMaximumThickness(in: content) ?? .infinity) - expected) < 0.5
            })
        }

        // The closed limit is the one for the widened window, not one left from before the
        // widening committed: wait for that value instead of for a quiet moment.
        let widenedLimit = SpotiglassDesign.playlistSidebarMaxWidth(
            browserWidth: content.bounds.width, isQueueVisible: false
        )
        XCTAssertTrue(limitBecomes(widenedLimit), "the drag limit never matched the widened window")
        let closedLimit = try XCTUnwrap(Self.sidebarMaximumThickness(in: content), "no sidebar split item")

        StoredFlag.queuePanelVisible.isOn = true
        _ = limitBecomes(closedLimit - queueShare)
        let openLimit = try XCTUnwrap(Self.sidebarMaximumThickness(in: content))
        XCTAssertEqual(closedLimit - openLimit, queueShare, accuracy: 0.5, "closed \(closedLimit), open \(openLimit)")

        StoredFlag.queuePanelVisible.isOn = false
        _ = limitBecomes(closedLimit)
        XCTAssertEqual(try XCTUnwrap(Self.sidebarMaximumThickness(in: content)), closedLimit, accuracy: 0.5)
    }

    /// ⌥⌘Q took 72-85 ms in a Release build (#673): the queue flag was read by the app's scene
    /// and by the browser, so opening or closing the queue re-ran the scene, the menu bar, the
    /// browser and from there the page, the sidebar and the player bar, though only the queue
    /// column and the page's width change. Now the queue panel comes and goes and nothing else
    /// re-renders.
    func testOpeningAndClosingTheQueueReRendersOnlyTheQueueOnABigPlaylist() async throws {
        _ = try await hostBrowser(on: .bigPlaylist)
        await assertTogglingTheQueueReRendersOnlyTheQueue(
            extraViews: ["PlaylistDetailContent"]
        )
    }

    func testOpeningAndClosingTheQueueReRendersOnlyTheQueueOnHome() async throws {
        _ = try await hostBrowser(on: .home)
        await assertTogglingTheQueueReRendersOnlyTheQueue(
            extraViews: ["HomeView"]
        )
    }

    /// What the browser does when the queue opens or closes runs from the flag's change signal
    /// now, not from a redraw of the browser (#673): the queue still starts and stops loading, and
    /// the toolbar's Refresh still knows whether the queue is open.
    func testOpeningAndClosingTheQueueStillStartsAndStopsLoadingIt() async throws {
        _ = try await hostBrowser(on: .home)
        let flag = StoredFlag.queuePanelVisible
        flag.isOn = false
        defer { flag.isOn = false }
        let queue = try XCTUnwrap(hostedLyrics?.queueViewModel, "the browser never handed over its queue")
        let browser = try XCTUnwrap(hostedBrowser)
        for visible in [true, false, true, false] {
            flag.isOn = visible
            let followed = await AppKitTestSupport.settle(until: {
                queue.isPanelVisible == visible && browser.refreshRoutingQueuePanelVisible == visible
            })
            XCTAssertTrue(
                followed,
                "with the queue \(visible ? "open" : "closed"): queue loading \(queue.isPanelVisible), Refresh sees the queue \(browser.refreshRoutingQueuePanelVisible)"
            )
        }
    }

    /// The window's minimum width watches the queue flag on its own (#673), so the app's scene no
    /// longer has to: with the queue open it still keeps room for the page and the panel (#413).
    func testWindowMinimumWidthFollowsTheQueueOpeningAndClosing() async {
        let flag = StoredFlag.queuePanelVisible
        flag.isOn = false
        defer { flag.isOn = false }
        let closed = SpotiglassApp.windowMinWidth
        let open = SpotiglassDesign.detailAndQueueMinWidth
        XCTAssertGreaterThan(open, closed, "opening the queue must widen the minimum for this test to mean anything")
        let controller = ViewTestHost.host(Color.clear.modifier(QueuePanelWindowMinSize()))
        let minimumWidth = { controller.sizeThatFits(in: .zero).width }
        for visible in [false, true, false, true, false] {
            flag.isOn = visible
            let expected = visible ? open : closed
            let followed = await AppKitTestSupport.settle(until: { abs(minimumWidth() - expected) < 0.5 })
            XCTAssertTrue(
                followed,
                "with the queue \(visible ? "open" : "closed") the minimum width is \(minimumWidth()), not \(expected)")
        }
    }

    private func assertTogglingTheQueueReRendersOnlyTheQueue(
        extraViews: [String],
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let flag = StoredFlag.queuePanelVisible
        flag.isOn = false
        defer { flag.isOn = false }
        let panelBodies = { ViewBodyTally.counts?["QueuePanelView"] ?? 0 }
        func toggle(_ visible: Bool) async {
            let before = panelBodies()
            flag.isOn = visible
            if visible {
                // The queue has to show each time, so a toggle that does nothing can't pass.
                let shown = await AppKitTestSupport.settle(until: { panelBodies() > before })
                XCTAssertTrue(shown, "the queue panel never came on screen", file: file, line: line)
            }
            // Every update the toggle started lands before the next press (the test host turns
            // animations off, so the panel is fully in or out by then).
            await AppKitTestSupport.settle()
        }
        // The first time the page takes the narrower width, its list measures its rows at that
        // width once; that is not what each press costs, so it isn't counted.
        await waitUntilNothingRenders()
        ViewBodyTally.counts = [:]
        await toggle(true)
        await toggle(false)
        ViewBodyTally.counts = [:]
        for visible in [true, false, true, false, true, false] {
            await toggle(visible)
        }
        let counts = ViewBodyTally.counts ?? [:]
        // What else drew, and at what size, so a failure on another machine says where to look.
        let others = counts.filter { !$0.key.contains(":") }.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)x" }
        let window = NSApp.windows.first { $0.contentView?.frame.width ?? 0 > 1_000 }
        let context =
            "drew: \(others); window \(window.map { "\($0.frame.size)" } ?? "none"), screen \(NSScreen.main.map { "\($0.frame.size)" } ?? "none"), app active \(NSApp.isActive)"
        for container in [
            "PlaylistBrowserView",
            "BrowserTransportBar",
            "PlaybackControlsView",
            "PlaylistBrowserSidebar",
            "PlaylistsSidebarSectionContent",
            "PlaylistBrowserMainDetailColumn",
            "TrackListView",
        ] + extraViews {
            XCTAssertNil(
                counts[container],
                "\(container) re-rendered \(counts[container] ?? 0) times when the queue opened and closed three times (\(context))",
                file: file, line: line
            )
        }
        // No row may draw: the page's rows stay where they are, only narrower, and the sidebar's
        // never leave the window. On macOS 26 every song row the list held drew with each press,
        // the player controls too, because SwiftUI looked at the list and the controls and the
        // bindings they kept said they had changed (#751).
        let rows = counts.keys.filter { name in
            ["TrackListRow:", "PlaylistListRow:"].contains(where: name.hasPrefix)
        }
        XCTAssertTrue(
            rows.isEmpty,
            "rows re-rendered as the queue opened and closed: \(rows.sorted().prefix(5).map { "\($0) \(counts[$0] ?? 0)x" }) (\(context))",
            file: file, line: line
        )
    }

    /// The playlist sidebar's widest drag as the split view controller has it.
    private static func sidebarMaximumThickness(in view: NSView) -> CGFloat? {
        if let split = view as? NSSplitView, split.arrangedSubviews.count >= 2,
            let controller = split.delegate as? NSSplitViewController,
            let sidebar = controller.splitViewItems.first
        {
            return sidebar.maximumThickness
        }
        for subview in view.subviews {
            if let found = sidebarMaximumThickness(in: subview) { return found }
        }
        return nil
    }

    /// The resize step and the wait before a resize let main-actor work run before they return,
    /// so a check after them that nothing re-rendered counts what that work renders too. They
    /// settled synchronously, which never gives the main actor its turn inside an async test, so
    /// such work only ran after the test had already passed (#695).
    func testTheResizeHelpersLetMainActorWorkRunBeforeTheirChecks() async throws {
        let controller = ViewTestHost.host(Text(verbatim: "Resize"), size: CGSize(width: 400, height: 300))
        let window = try XCTUnwrap(controller.view.window)
        let ran = MainActorWorkFlag()

        Task { @MainActor in ran.isSet = true }
        await resize(window, toWidth: 420, height: 320)
        XCTAssertTrue(ran.isSet, "a resize step returned before main-actor work it was handed ran")

        ran.isSet = false
        Task { @MainActor in ran.isSet = true }
        await waitUntilNothingRenders()
        XCTAssertTrue(ran.isSet, "the wait before a resize returned before main-actor work ran")
    }

    /// The flag behind the queue panel tells its views about its own changes only.
    func testTheQueueFlagPublishesOnlyARealChange() {
        let defaults = makeEphemeralDefaults()
        let flag = StoredFlag(key: "queue.panel.visible", defaultValue: false, defaults: defaults)
        var changes = 0
        let subscription = flag.objectWillChange.sink { changes += 1 }
        defer { subscription.cancel() }

        flag.isOn = false
        XCTAssertEqual(changes, 0, "writing the value it already has is no change")

        flag.isOn = true
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(defaults.object(forKey: "queue.panel.visible") as? Bool, true)
        XCTAssertTrue(
            StoredFlag(key: "queue.panel.visible", defaultValue: false, defaults: defaults).isOn,
            "a new window reads what the last one saved"
        )
    }

    /// Under the test host the app's flags live in memory, shared by every hosted view, so a test
    /// that opens the queue or unpins the lyrics must not leave it that way for the next one.
    func testTheTestHostPutsTheAppsFlagsBack() {
        StoredFlag.queuePanelVisible.isOn = true
        StoredFlag.lyricsPopOutPinned.isOn = !LyricsPopOutWindow.isPinnedByDefault

        ViewTestHost.tearDownAll()

        XCTAssertFalse(StoredFlag.queuePanelVisible.isOn, "the next test would start with the queue open")
        XCTAssertEqual(StoredFlag.lyricsPopOutPinned.isOn, LyricsPopOutWindow.isPinnedByDefault)
    }
}

/// Set by main-actor work a test queues, to see whether a helper let it run.
@MainActor
private final class MainActorWorkFlag {
    var isSet = false
}
