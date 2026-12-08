import SwiftUI
import ViewInspector
import XCTest

@testable import Spotiglass

@MainActor
final class BrowserChromeViewsTests: XCTestCase {
    override func tearDown() {
        ViewTestHost.tearDownAll()
        super.tearDown()
    }

    /// The title names where you are: Home at the root, the place after. Never the app (#495).
    func testWindowTitleNamesTheCurrentPlace() async throws {
        let liked = PlaylistBrowsingTestFixtures.track(id: "liked-one")
        let api = MockBrowsingAPI(
            playlistResults: [.success([PlaylistBrowsingTestFixtures.playlist(id: "one", name: "One")])],
            trackResults: ["one": [.success([PlaylistBrowsingTestFixtures.track(id: "track-one")])]],
            savedTracksResult: .success(MusicSavedTracksResult(tracks: [liked], totalAvailable: 1))
        )
        let viewModel = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        await viewModel.load()
        await viewModel.selectSidebar(.home)
        XCTAssertEqual(
            BrowserToolbarPresentation.windowTitle(
                for: viewModel.breadcrumbPath, selection: viewModel.sidebarSelection),
            ViewTestHost.localizedString("browser.home")
        )
        XCTAssertFalse(BrowserToolbarPresentation.showsTitleInToolbar(for: viewModel.breadcrumbPath))
        await viewModel.selectSidebar(.likedSongs)
        await viewModel.selectArtist(id: "artist-xyz", origin: .extend, displayName: "Malcolm Todd")
        XCTAssertEqual(
            BrowserToolbarPresentation.windowTitle(
                for: viewModel.breadcrumbPath, selection: viewModel.sidebarSelection),
            "Artist artist-xyz"
        )
        XCTAssertTrue(BrowserToolbarPresentation.showsTitleInToolbar(for: viewModel.breadcrumbPath))
    }

    func testPlayingWaveformIconPausedAndPlaying() throws {
        let playing = PlayingWaveformIcon(isPlaying: true)
            .frame(width: 24, height: 16)
        ViewTestHost.host(playing, size: CGSize(width: 48, height: 32))
        XCTAssertNoThrow(try playing.inspect())

        let paused = PlayingWaveformIcon(isPlaying: false, color: .red)
            .frame(width: 24, height: 16)
        ViewTestHost.host(paused, size: CGSize(width: 48, height: 32))
        XCTAssertNoThrow(try paused.inspect())
    }

    /// The icon sits in every playing row, so it must hold still for someone who
    /// asked the system for less motion (#118). Drives the playback and the
    /// Reduce Motion change on a live host, since both decide the frozen state.
    /// The motion policy is asserted directly, because whether a hosted view
    /// actually animates depends on the machine's Reduce Motion setting, which a
    /// test cannot write and CI does not guarantee (#118).
    func testPlayingWaveformIconMotionPolicy() {
        XCTAssertTrue(PlayingWaveformIcon.shouldAnimate(isPlaying: true, reduceMotion: false))
        XCTAssertFalse(PlayingWaveformIcon.shouldAnimate(isPlaying: true, reduceMotion: true))
        XCTAssertFalse(PlayingWaveformIcon.shouldAnimate(isPlaying: false, reduceMotion: false))
        XCTAssertFalse(PlayingWaveformIcon.shouldAnimate(isPlaying: false, reduceMotion: true))

        // Animating: each bar targets a different extreme, so the wave is staggered.
        let animatedScales = (0..<3).map {
            PlayingWaveformIcon.barScale(index: $0, baseFraction: 0.5, isAnimating: true)
        }
        XCTAssertEqual(Set(animatedScales).count, 3)

        // Frozen: bars hold fixed mid-heights, so a paused row still reads as a waveform.
        let frozen = PlayingWaveformIcon.barScale(index: 0, baseFraction: 0.5, isAnimating: false)
        XCTAssertEqual(frozen, 0.55 / 0.5, accuracy: 0.0001)
        XCTAssertNotEqual(frozen, animatedScales[0])

        let timing = PlayingWaveformIcon.barTiming(isAnimating: true, durationScale: 1, durationOffset: 0.15)
        XCTAssertEqual(timing?.duration ?? 0, 0.45, accuracy: 0.0001)
        XCTAssertEqual(timing?.delay ?? 0, 0.15, accuracy: 0.0001)
        XCTAssertNil(PlayingWaveformIcon.barTiming(isAnimating: false, durationScale: 1, durationOffset: 0))
    }

    /// The bars move through Core Animation, not a SwiftUI animation (#394). A
    /// repeating SwiftUI animation redrew the whole window at the display's
    /// refresh rate while any row played, even one scrolled out of sight. Here
    /// the layers carry the animation, and pausing removes it.
    func testPlayingWaveformIconAnimatesItsLayersOnlyWhilePlaying() throws {
        let bars = WaveformBarsView()
        bars.frame = CGRect(x: 0, y: 0, width: 13, height: 14)
        bars.layout()

        bars.update(color: CGColor(red: 0, green: 0.5, blue: 1, alpha: 1), isAnimating: true)
        let layers = try XCTUnwrap(bars.layer?.sublayers)
        XCTAssertEqual(layers.count, 3)
        for bar in layers {
            let animation = try XCTUnwrap(bar.animation(forKey: WaveformBarsView.animationKey) as? CABasicAnimation)
            XCTAssertEqual(animation.keyPath, "transform.scale.y")
            XCTAssertEqual(animation.repeatCount, .infinity)
            XCTAssertTrue(animation.autoreverses)
        }
        let durations = layers.compactMap { $0.animation(forKey: WaveformBarsView.animationKey)?.duration }
        XCTAssertEqual(Set(durations).count, 3, "each bar keeps its own pace, so the wave stays staggered")

        bars.update(color: CGColor(red: 0, green: 0.5, blue: 1, alpha: 1), isAnimating: false)
        for (index, bar) in layers.enumerated() {
            XCTAssertNil(bar.animation(forKey: WaveformBarsView.animationKey))
            let frozen = pausedScale(index)
            XCTAssertEqual(bar.transform.m22, frozen, accuracy: 0.0001)
        }
    }

    /// Pausing mid-swing eases the bars to their paused heights instead of
    /// snapping there, as the SwiftUI animation did before the bars moved to
    /// Core Animation.
    func testPausingEasesTheBarsToTheirPausedHeights() throws {
        let bars = WaveformBarsView()
        bars.frame = CGRect(x: 0, y: 0, width: 13, height: 14)
        let window = OffscreenTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 40, height: 40),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(bars)
        window.orderFrontRegardless()
        defer { AppKitTestSupport.closeWindowSafely(window) }
        bars.layout()

        let color = CGColor(red: 0, green: 0.5, blue: 1, alpha: 1)
        bars.update(color: color, isAnimating: true)
        let layers = try XCTUnwrap(bars.layer?.sublayers)
        // Pause once a bar has swung away from its paused height, however late a busy machine
        // gets there, instead of after a fixed time (#567).
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: {
                layers.enumerated().contains { index, bar in
                    guard let scale = bar.presentation()?.value(forKeyPath: "transform.scale.y") as? CGFloat else {
                        return false
                    }
                    return abs(scale - pausedScale(index)) > 0.01
                }
            }),
            "the bars never swung"
        )
        bars.update(color: color, isAnimating: false)

        var eased = 0
        for (index, bar) in layers.enumerated() {
            XCTAssertNil(bar.animation(forKey: WaveformBarsView.animationKey))
            let frozen = pausedScale(index)
            XCTAssertEqual(bar.transform.m22, frozen, accuracy: 0.0001, "the bar rests at its paused height")
            guard let settle = bar.animation(forKey: WaveformBarsView.settleKey) as? CABasicAnimation else { continue }
            eased += 1
            XCTAssertEqual(settle.toValue as? CGFloat, frozen)
            XCTAssertNotEqual(settle.fromValue as? CGFloat, frozen)
            XCTAssertEqual(settle.repeatCount, 0)
            XCTAssertLessThanOrEqual(settle.duration, 0.3)
        }
        // Mid-swing at least one bar is away from its paused height.
        XCTAssertGreaterThan(eased, 0, "pausing mid-swing snapped every bar")

        // Playing again drops the ease and swings from the paused heights.
        bars.update(color: color, isAnimating: true)
        for bar in layers {
            XCTAssertNil(bar.animation(forKey: WaveformBarsView.settleKey))
            XCTAssertNotNil(bar.animation(forKey: WaveformBarsView.animationKey))
        }
    }

    func testPlayingWaveformIconFollowsPlaybackChanges() throws {
        let driver = WaveformMotionDriver(isPlaying: false)
        let view = WaveformMotionDriverView(driver: driver)
        ViewTestHost.host(view, size: CGSize(width: 48, height: 32))

        driver.isPlaying = true
        AppKitTestSupport.settle()
        driver.isPlaying = false
        AppKitTestSupport.settle()

        XCTAssertNoThrow(try view.inspect())
    }

    func testNavigationToolbarChromeIsDisabledWhenCannotNavigate() async throws {
        let api = MockBrowsingAPI(
            playlistResults: [.success([PlaylistBrowsingTestFixtures.playlist(id: "one", name: "One")])],
            trackResults: [:]
        )
        let viewModel = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        await viewModel.load()

        let chrome = NavigationToolbarChrome(viewModel: viewModel)
        ViewTestHost.host(chrome, size: CGSize(width: 48, height: 32))
        XCTAssertFalse(viewModel.canNavigateBack)
        XCTAssertTrue(try chrome.inspect().find(ViewType.Button.self).isDisabled())
        XCTAssertNil(viewModel.backDestination)
        XCTAssertEqual(chrome.destinationDescription, "Back")
    }

    /// #443: opening a playlist from Home showed "< Spotiglass" in small text,
    /// as if back went to the app. Back must name Home, and nothing in the
    /// toolbar may print the app name.
    func testBackFromAPlaylistOpenedOnHomeNamesHomeNotTheApp() async throws {
        let api = MockBrowsingAPI(
            playlistResults: [.success([PlaylistBrowsingTestFixtures.playlist(id: "fav", name: "Favourite Songs")])],
            trackResults: ["fav": [.success([PlaylistBrowsingTestFixtures.track(id: "track-one")])]]
        )
        let viewModel = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        await viewModel.load()
        await viewModel.selectSidebar(.home)
        await viewModel.selectSidebar(.playlist("fav"))
        XCTAssertTrue(viewModel.canNavigateBack)

        let chrome = NavigationToolbarChrome(viewModel: viewModel)
        ViewTestHost.host(chrome, size: CGSize(width: 48, height: 32))
        XCTAssertEqual(chrome.destinationDescription, "Go back to Home")
        // VoiceOver reads a toolbar button's title, so the title names the place.
        XCTAssertNoThrow(try chrome.inspect().find(text: "Go back to Home"))
        XCTAssertFalse(try chrome.inspect().find(ViewType.Button.self).isDisabled())
        XCTAssertThrowsError(try chrome.inspect().find(text: AppMetadata.displayName))
    }

    /// The label has to match what a click does: walk Liked Songs, an artist
    /// and an album, then go back step by step and check every step lands on
    /// the place the button named before the click.
    func testBackButtonNamesEveryPlaceItThenOpens() async throws {
        let liked = PlaylistBrowsingTestFixtures.track(id: "liked-one")
        let api = MockBrowsingAPI(
            playlistResults: [.success([PlaylistBrowsingTestFixtures.playlist(id: "one", name: "One")])],
            trackResults: ["one": [.success([PlaylistBrowsingTestFixtures.track(id: "track-one")])]],
            savedTracksResult: .success(MusicSavedTracksResult(tracks: [liked], totalAvailable: 1))
        )
        let viewModel = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        await viewModel.load()
        await viewModel.selectSidebar(.home)
        // The title of every place visited, in order: what back has to name
        // and open again on the way out.
        var visited: [String] = ["Home"]
        await viewModel.selectSidebar(.likedSongs)
        visited.append(
            BrowserToolbarPresentation.windowTitle(for: viewModel.breadcrumbPath, selection: viewModel.sidebarSelection)
        )
        await viewModel.selectArtist(id: "artist-xyz", origin: .extend, displayName: "Malcolm Todd")
        visited.append(
            BrowserToolbarPresentation.windowTitle(for: viewModel.breadcrumbPath, selection: viewModel.sidebarSelection)
        )
        await viewModel.selectAlbum(
            id: "album-1",
            displayTitle: "Sweet Boy",
            displaySubtitle: "Malcolm Todd",
            artworkURL: nil,
            origin: .extend
        )

        var named: [String] = []
        var landed: [String] = []
        while viewModel.canNavigateBack {
            let destination = try XCTUnwrap(viewModel.backDestination)
            named.append(viewModel.displayName(for: destination))
            await viewModel.navigateBack()
            landed.append(
                viewModel.sidebarSelection == .home
                    ? "Home"
                    : BrowserToolbarPresentation.windowTitle(
                        for: viewModel.breadcrumbPath, selection: viewModel.sidebarSelection)
            )
        }

        XCTAssertEqual(named, Array(visited.reversed()))
        XCTAssertEqual(named, landed)
        XCTAssertFalse(named.contains(AppMetadata.displayName))
    }

    /// Leaving an artist before its page loads drops the breadcrumb that knew
    /// the name and caches nothing, yet back still opens that artist. It has
    /// to keep naming them instead of saying "Artist".
    func testBackNamesAnArtistLeftBeforeTheirPageLoaded() async throws {
        let entered = LibraryEditsGate()
        let release = LibraryEditsGate()
        let api = MockBrowsingAPI(
            playlistResults: [.success([PlaylistBrowsingTestFixtures.playlist(id: "one", name: "One")])],
            trackResults: [:],
            artistAlbumsHandler: { _, _, _ in
                entered.open()
                await release.wait()
                return []
            }
        )
        let viewModel = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        await viewModel.load()
        await viewModel.selectSidebar(.search)

        let opening = Task { @MainActor in
            await viewModel.selectArtist(id: "artist-xyz", origin: .extend, displayName: "Malcolm Todd")
        }
        await entered.wait()
        await viewModel.selectSidebar(.home)
        release.open()
        await opening.value

        XCTAssertNil(viewModel.cachedArtistSnapshots["artist-xyz"])
        XCTAssertEqual(viewModel.backDestination, .artist("artist-xyz"))
        let chrome = NavigationToolbarChrome(viewModel: viewModel)
        XCTAssertEqual(chrome.destinationDescription, "Go back to Malcolm Todd")
    }

    /// An artist link in a track row hands over the name that row shows, not
    /// one looked up elsewhere: with the same artist in two rows, one of them
    /// with Spotify's "Unknown artist" placeholder, clicking Bonobo in the other
    /// row must make back say Bonobo, even when the page never loaded.
    func testBackNamesTheArtistAsTheClickedRowShowsThem() async throws {
        func item(_ id: String, artistName: String) -> MusicPlaylistTrackItem {
            MusicPlaylistTrackItem(
                id: id,
                content: .track(
                    MusicTrack(
                        id: id,
                        name: "Track \(id)",
                        artists: [artistName],
                        artistRefs: [MusicArtistRef(id: "artist-bonobo", name: artistName)],
                        albumArtworkURL: nil,
                        durationMilliseconds: 237_000,
                        isExplicit: false,
                        isPlayable: true,
                        linkedFromID: nil,
                        uri: "spotify:track:\(id)"
                    ))
            )
        }
        let items = [item("first", artistName: "Unknown artist"), item("kerala", artistName: "Bonobo")]
        let rows = TrackRowViewModel.numberedPlaylistRows(items)

        var clicked: MusicArtistRef?
        // The row's names are link buttons while the pointer is on it, plain text before (#910).
        let links = TrackArtistLinks(refs: rows[1].artistRefs, areLinks: true, openArtist: { clicked = $0 })
        try links.inspect().find(button: "Bonobo").tap()
        XCTAssertThrowsError(
            try TrackArtistLinks(refs: rows[1].artistRefs, areLinks: false, openArtist: { _ in })
                .inspect().find(button: "Bonobo"),
            "a row nobody points at built a link button")
        let artist = try XCTUnwrap(clicked)
        XCTAssertEqual(artist, MusicArtistRef(id: "artist-bonobo", name: "Bonobo"))

        let entered = LibraryEditsGate()
        let release = LibraryEditsGate()
        let api = MockBrowsingAPI(
            playlistResults: [.success([PlaylistBrowsingTestFixtures.playlist(id: "one", name: "One")])],
            trackResults: ["one": [.success(items)]],
            artistAlbumsHandler: { _, _, _ in
                entered.open()
                await release.wait()
                return []
            }
        )
        let viewModel = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        await viewModel.load()
        await viewModel.selectSidebar(.playlist("one"))

        let opening = Task { @MainActor in
            await viewModel.selectArtist(id: artist.id, origin: .extend, displayName: artist.name)
        }
        await entered.wait()
        XCTAssertEqual(
            BrowserToolbarPresentation.windowTitle(
                for: viewModel.breadcrumbPath, selection: viewModel.sidebarSelection), "Bonobo")
        await viewModel.selectSidebar(.home)
        release.open()
        await opening.value

        XCTAssertNil(viewModel.cachedArtistSnapshots["artist-bonobo"])
        XCTAssertEqual(NavigationToolbarChrome(viewModel: viewModel).destinationDescription, "Go back to Bonobo")
    }

    /// Going back to an artist whose page failed to load replays them without
    /// a name. The title and the next back must still say the name the link
    /// showed, not "Artist".
    func testGoingBackToAnArtistThatFailedToLoadKeepsTheirName() async throws {
        struct Offline: Error {}
        let api = MockBrowsingAPI(
            playlistResults: [.success([PlaylistBrowsingTestFixtures.playlist(id: "one", name: "One")])],
            trackResults: [:],
            artistAlbumsHandler: { _, _, _ in throw Offline() }
        )
        let viewModel = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        await viewModel.load()
        await viewModel.selectSidebar(.search)
        await viewModel.selectArtist(id: "artist-bonobo", origin: .extend, displayName: "Bonobo")
        XCTAssertNil(viewModel.cachedArtistSnapshots["artist-bonobo"])
        await viewModel.selectSidebar(.home)

        XCTAssertEqual(NavigationToolbarChrome(viewModel: viewModel).destinationDescription, "Go back to Bonobo")
        await viewModel.navigateBack()
        XCTAssertEqual(
            BrowserToolbarPresentation.windowTitle(
                for: viewModel.breadcrumbPath, selection: viewModel.sidebarSelection), "Bonobo")

        await viewModel.selectArtist(id: "artist-tycho", origin: .extend, displayName: "Tycho")
        XCTAssertEqual(NavigationToolbarChrome(viewModel: viewModel).destinationDescription, "Go back to Bonobo")
    }

    /// Every app language names the destination, not just English.
    func testBackDestinationIsLocalized() async throws {
        let api = MockBrowsingAPI(
            playlistResults: [.success([PlaylistBrowsingTestFixtures.playlist(id: "fav", name: "Favourite Songs")])],
            trackResults: ["fav": [.success([PlaylistBrowsingTestFixtures.track(id: "track-one")])]]
        )
        let viewModel = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        await viewModel.load()
        await viewModel.selectSidebar(.home)
        await viewModel.selectSidebar(.playlist("fav"))

        let expected = ["en": "Go back to Home", "de": "Zurück zu Start", "es": "Volver a Inicio"]
        for (identifier, text) in expected {
            XCTAssertEqual(
                NavigationToolbarChrome.destinationDescription(for: viewModel, locale: Locale(identifier: identifier)),
                text
            )
        }
    }
}

/// Drives `PlayingWaveformIcon` through playback and Reduce Motion changes on a
/// hosted view, so the icon keeps the same identity and its `onChange` handlers
/// actually run.
private final class WaveformMotionDriver: ObservableObject {
    @Published var isPlaying: Bool

    init(isPlaying: Bool) {
        self.isPlaying = isPlaying
    }
}

private struct WaveformMotionDriverView: View {
    @ObservedObject var driver: WaveformMotionDriver

    var body: some View {
        PlayingWaveformIcon(isPlaying: driver.isPlaying)
            .frame(width: 24, height: 16)
    }
}

/// The bar above Home said "Spotiglass" next to the sidebar button: the app's
/// name, not a place, above a page that already has its own greeting (#495).
/// These host the real browser the way the app's window scene does (title and
/// toolbar bridged into an `NSWindow`) and read what AppKit ends up with.
@MainActor
final class BrowserWindowTitleTests: XCTestCase {
    private var window: NSWindow?

    override func tearDown() {
        if let window { AppKitTestSupport.closeWindowSafely(window) }
        window = nil
        ViewTestHost.tearDownAll()
        super.tearDown()
    }

    /// Where the queue button sits in the bar, in window coordinates.
    private func queueButtonFrame(in window: NSWindow) -> CGRect? {
        toolbarItemFrame(in: window) { $0.label == ViewTestHost.localizedString("browser.queue") }
    }

    private func toolbarItemFrame(in window: NSWindow, where matches: (NSToolbarItem) -> Bool) -> CGRect? {
        guard let view = window.toolbar?.items.first(where: matches)?.view else { return nil }
        return view.convert(view.bounds, to: nil)
    }

    private func hostBrowser(
        _ viewModel: PlaylistBrowserViewModel,
        lyrics: LyricsOverlayController? = nil,
        playbackHost: SpotiglassPlaybackHost? = nil
    ) throws -> NSWindow {
        AppKitTestSupport.activateAppIfNeeded()
        let store = PinnedItemsStore(cache: InMemoryPinnedItemsCache())
        store.bind(userID: "u1")
        let view = PlaylistBrowserView(
            viewModel: viewModel,
            playbackHost: playbackHost ?? SpotiglassPlaybackHost.standIn(),
            catalogProvider: MockBrowsingAPI(playlistResults: [], trackResults: [:]),
            commandPaletteManager: CommandPaletteManager(),
            signOut: {}
        )
        .pinnedItemsStore(store)
        .environmentObject(lyrics ?? LyricsOverlayController())
        .environmentObject(try ViewTestHost.makeSettingsStore())
        .defaultAppStorage(ViewTestHost.appStorageDefaults)
        // RootView gives every screen this flexible space (#515); the real bar has it too.
        .toolbar { ToolbarSpacer(.flexible) }
        let controller = NSHostingController(rootView: view)
        controller.sceneBridgingOptions = [.title, .toolbars]
        let window = OffscreenTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = controller
        // Hosting the controller shrinks the window to the browser's fitting size; give it the
        // size a real window has.
        window.setContentSize(CGSize(width: 1_100, height: 700))
        window.isReleasedWhenClosed = false
        self.window = window
        // The bar's items come over from SwiftUI on a later turn of the run loop, however late.
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: { self.queueButtonFrame(in: window) != nil }),
            "the browser's bar never got its buttons"
        )
        AppKitTestSupport.settle()
        return window
    }

    /// The bar's title as AppKit draws it (the window's title), if the bar shows one.
    private func systemTitleField(in window: NSWindow) -> NSTextField? {
        guard window.titleVisibility == .visible, let frame = window.contentView?.superview else { return nil }
        func find(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, String(describing: type(of: field)).contains("TitleField"),
                !field.isHiddenOrHasHiddenAncestor
            {
                return field
            }
            return view.subviews.lazy.compactMap(find).first
        }
        return find(frame)
    }

    private static func isDark(_ view: NSView) -> Bool {
        view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    /// Whether the bar holds the lyrics' own title (``LyricsToolbarTitle``): an item with a view
    /// and no label in the bar's leading half, where the window's title sits. The buttons there
    /// (sidebar, Back) are labelled; Refresh, which has no label, sits at the trailing edge.
    private static func barShowsLyricsTitle(in window: NSWindow) -> Bool {
        window.toolbar?.items.contains { item in
            guard let view = item.view, item.label.isEmpty, view.window != nil else { return false }
            return view.convert(view.bounds, to: nil).midX < window.frame.width / 2
        } ?? false
    }

    /// #934: with the light appearance the open lyrics' title was the window's title, which AppKit
    /// draws in the light appearance's dark text, over the lyrics' dark backdrop: it barely showed.
    /// Over the lyrics the bar shows their own title instead (drawn light, below), the window keeps
    /// the name "Lyrics", and closing them brings the page's title back in the light appearance.
    func testOpenLyricsReplaceTheDarkWindowTitleInTheLightAppearance() async throws {
        try await assertOpenLyricsShowTheirOwnTitle(in: .aqua)
    }

    /// #934: the dark appearance shows the lyrics' own title over them the same way, and closing
    /// them brings the page's title back as it was.
    func testOpenLyricsShowTheirOwnTitleInTheDarkAppearance() async throws {
        try await assertOpenLyricsShowTheirOwnTitle(in: .darkAqua)
    }

    private func assertOpenLyricsShowTheirOwnTitle(in appearanceName: NSAppearance.Name) async throws {
        let dark = appearanceName == .darkAqua
        let api = MockBrowsingAPI(
            playlistResults: [.success([PlaylistBrowsingTestFixtures.playlist(id: "p1", name: "Focus")])],
            trackResults: ["p1": [.success([PlaylistBrowsingTestFixtures.track(id: "t1")])]]
        )
        let viewModel = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        await viewModel.load()
        await viewModel.selectSidebar(.playlist("p1"))
        // A stand-in player with a paused song: the lyrics open only for one, and a real player
        // would drop it on its fake token and close them (#754).
        let playbackHost = SpotiglassPlaybackHost(
            provider: SpotifyPlaybackProvider(
                playbackAPI: MockPlaybackAPI(), webCommander: MockWebPlaybackCommander()
            ))
        let lyrics = LyricsOverlayController()
        let window = try hostBrowser(viewModel, lyrics: lyrics, playbackHost: playbackHost)
        window.appearance = NSAppearance(named: appearanceName)
        let playback = playbackHost.playbackViewModel
        playback.handle(.ready(deviceID: "device-1"))
        playback.handle(
            .stateChanged(
                PlaybackNowPlaying(
                    name: "Title", artists: ["Artist"], albumName: "Album", albumID: "album-1",
                    albumArtURL: nil, durationMilliseconds: 180_000, positionMilliseconds: 12_000,
                    uri: "spotify:track:lyricsTitleTrack"),
                isPaused: true, nextTracks: []))
        lyrics.attach(
            playback: playback,
            queue: QueueViewModel(
                provider: playbackHost.playbackProvider, playbackSession: playback,
                pollIntervalNanoseconds: 60_000_000_000),
            lyrics: ImmersiveLyricsViewModel { _ in .instrumental },
            navigateToArtist: { _ in },
            navigateToAlbum: { _, _, _ in }
        )
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: {
                guard let field = self.systemTitleField(in: window) else { return false }
                return field.stringValue == "Focus" && Self.isDark(field) == dark
            }),
            "the page's title isn't in the bar in the \(appearanceName.rawValue) appearance"
        )
        let queueBefore = try XCTUnwrap(queueButtonFrame(in: window))

        lyrics.isPresented = true
        let lyricsTitle = ViewTestHost.localizedString("playback.controls.lyrics")
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: {
                window.title == lyricsTitle && Self.barShowsLyricsTitle(in: window)
            }),
            "the lyrics' own title never showed in the bar"
        )
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: { lyrics.toolbarPresentation.isPresented }),
            "the bar's buttons never followed the lyrics")
        await AppKitTestSupport.settle()
        XCTAssertTrue(lyrics.isPresented, "the lyrics closed by themselves")
        XCTAssertEqual(window.title, lyricsTitle, "the window keeps the lyrics' name for the Window menu and VoiceOver")
        if let field = systemTitleField(in: window), !Self.isDark(field) {
            XCTFail(
                "the window's title is drawn in the light appearance's dark text over the lyrics: \(field.stringValue)")
        }
        XCTAssertTrue(Self.barShowsLyricsTitle(in: window))
        let queueOpen = try XCTUnwrap(queueButtonFrame(in: window), "the queue button left the bar")
        XCTAssertGreaterThan(queueOpen.minX, window.frame.width / 2, "the bar's buttons left the trailing edge")

        lyrics.isPresented = false
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: {
                guard let field = self.systemTitleField(in: window) else { return false }
                return field.stringValue == "Focus" && Self.isDark(field) == dark
                    && !Self.barShowsLyricsTitle(in: window)
                    && !lyrics.toolbarPresentation.isPresented
            }),
            "closing the lyrics didn't bring the page's title back in the \(appearanceName.rawValue) appearance: "
                + "\(systemTitleField(in: window).map { "\($0.stringValue) dark \(Self.isDark($0))" } ?? "no title") "
                + "lyrics title \(Self.barShowsLyricsTitle(in: window))"
        )
        await AppKitTestSupport.settle()
        let queueAfter = try XCTUnwrap(queueButtonFrame(in: window))
        XCTAssertEqual(queueAfter.minX, queueBefore.minX, accuracy: 0.5, "the bar's buttons moved")
    }

    /// #934: the lyrics' title in the bar is light in the light appearance too, as their own lines
    /// are on their dark backdrop.
    func testLyricsToolbarTitleIsLightInTheLightAppearance() throws {
        for scheme in [ColorScheme.light, .dark] {
            let renderer = ImageRenderer(
                content: LyricsToolbarTitle().environment(\.colorScheme, scheme).padding(4))
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.cgImage, "the title should render")
            let bitmap = NSBitmapImageRep(cgImage: image)
            var inked = 0
            var darkInk = 0
            for x in 0..<bitmap.pixelsWide {
                for y in 0..<bitmap.pixelsHigh {
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                        color.alphaComponent > 0.6
                    else { continue }
                    inked += 1
                    if color.brightnessComponent < 0.7 { darkInk += 1 }
                }
            }
            XCTAssertGreaterThan(inked, 20, "the title drew nothing in \(scheme)")
            XCTAssertEqual(darkInk, 0, "the title has dark text in \(scheme), which barely shows on the lyrics")
        }
    }

    /// Launch lands on Home, then a playlist, then back to Home: the bar shows no
    /// title on Home and the page's name elsewhere, while the window itself is
    /// always named after the place, never after the app, so the Window menu,
    /// Mission Control and VoiceOver still have a real name (#161).
    func testHomeBarHasNoTitleButTheWindowIsStillNamed() async throws {
        let api = MockBrowsingAPI(
            playlistResults: [.success([PlaylistBrowsingTestFixtures.playlist(id: "p1", name: "Focus")])],
            trackResults: ["p1": [.success([PlaylistBrowsingTestFixtures.track(id: "t1")])]]
        )
        let viewModel = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        await viewModel.load()
        await viewModel.selectSidebar(.home)
        let window = try hostBrowser(viewModel)
        let home = ViewTestHost.localizedString("browser.home")
        let size = window.frame.size

        XCTAssertEqual(window.title, home)
        XCTAssertEqual(window.titleVisibility, .hidden, "Home has its own greeting; the bar stays empty")
        let homeQueue = try XCTUnwrap(queueButtonFrame(in: window))

        await viewModel.selectSidebar(.playlist("p1"))
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: { window.title == "Focus" }),
            "the window never took the playlist's name")
        await AppKitTestSupport.settle()
        XCTAssertEqual(window.title, "Focus")
        XCTAssertEqual(window.titleVisibility, .visible)
        // Without the title the bar's buttons slid over next to the sidebar button on Home and
        // jumped back to the trailing edge on every other page.
        let playlistQueue = try XCTUnwrap(queueButtonFrame(in: window))
        XCTAssertEqual(
            homeQueue.minX, playlistQueue.minX, accuracy: 0.5, "the bar's buttons moved between Home and a page")
        XCTAssertGreaterThan(homeQueue.minX, window.frame.width / 2, "the bar's buttons left the trailing edge on Home")

        await viewModel.navigateBack()
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: { window.title == home }), "the window never went back to Home's name")
        await AppKitTestSupport.settle()
        XCTAssertEqual(viewModel.sidebarSelection, .home)
        XCTAssertEqual(window.title, home)
        XCTAssertEqual(window.titleVisibility, .hidden)
        XCTAssertEqual(window.frame.size, size, "showing or hiding the title must not resize the window")

        XCTAssertNotEqual(window.title, AppMetadata.displayName)
    }

    /// Opening a playlist and then clicking Home in the sidebar leaves Home with somewhere to go
    /// back to. Back stays at the bar's leading edge, and the other buttons at its trailing edge.
    func testHomeWithBackHistoryKeepsBackLeadingAndButtonsTrailing() async throws {
        let api = MockBrowsingAPI(
            playlistResults: [.success([PlaylistBrowsingTestFixtures.playlist(id: "p1", name: "Focus")])],
            trackResults: ["p1": [.success([PlaylistBrowsingTestFixtures.track(id: "t1")])]]
        )
        let viewModel = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        await viewModel.load()
        await viewModel.selectSidebar(.playlist("p1"))
        let window = try hostBrowser(viewModel)
        let playlistQueue = try XCTUnwrap(queueButtonFrame(in: window))

        await viewModel.selectSidebar(.home)
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: { window.titleVisibility == .hidden }),
            "the bar kept the playlist's title on Home"
        )
        await AppKitTestSupport.settle()
        XCTAssertTrue(viewModel.canNavigateBack, "Home should have somewhere to go back to")
        XCTAssertEqual(window.titleVisibility, .hidden)
        let backLabel = NavigationToolbarChrome.destinationDescription(for: viewModel, locale: SpotiglassL10n.locale)
        let back = try XCTUnwrap(toolbarItemFrame(in: window) { $0.label == backLabel }, "no Back in the bar")
        let homeQueue = try XCTUnwrap(queueButtonFrame(in: window))
        XCTAssertLessThan(back.minX, window.frame.width / 2, "Back left the bar's leading edge")
        XCTAssertEqual(
            homeQueue.minX, playlistQueue.minX, accuracy: 0.5, "the bar's buttons moved between a page and Home")
    }

    /// A Command-click on the selected sidebar row clears the selection and leaves an empty
    /// placeholder. That page is not Home, so the window must not be named "Home" there, and
    /// the bar shows no title (it has no name of its own and must not say "Spotiglass"). A pinned
    /// row selected over Home is still Home.
    func testNothingSelectedIsNotNamedHome() async throws {
        let api = MockBrowsingAPI(
            playlistResults: [.success([PlaylistBrowsingTestFixtures.playlist(id: "p1", name: "Focus")])],
            trackResults: ["p1": [.success([PlaylistBrowsingTestFixtures.track(id: "t1")])]]
        )
        let viewModel = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        await viewModel.load()
        await viewModel.selectSidebar(.home)
        let window = try hostBrowser(viewModel)
        XCTAssertEqual(window.title, ViewTestHost.localizedString("browser.home"))

        // A pinned track selects its row while it starts playing, with Home still on screen.
        await viewModel.selectSidebar(.pinnedItem("pinned-track"))
        await AppKitTestSupport.settle()
        XCTAssertEqual(window.title, ViewTestHost.localizedString("browser.home"))
        XCTAssertEqual(window.titleVisibility, .hidden)

        await viewModel.selectSidebar(nil)
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: { window.title != ViewTestHost.localizedString("browser.home") }),
            "the empty page kept Home's name"
        )
        await AppKitTestSupport.settle()
        XCTAssertNil(viewModel.sidebarSelection)
        XCTAssertNotEqual(window.title, ViewTestHost.localizedString("browser.home"))
        XCTAssertFalse(window.title.isEmpty, "the window keeps a real name (#161)")
        XCTAssertEqual(window.titleVisibility, .hidden)
    }

    /// The welcome, sign-in and Apple Music access screens are a card whose heading is the
    /// app's name; the bar above it said "Spotiglass" a second time. The bar shows nothing
    /// there and the window keeps its name. The window starts with the name the main
    /// `WindowGroup` gives it (the app's), and the card must not replace or blank it.
    func testCardScreensShowNoTitleInTheBar() {
        let welcome = MusicServiceWelcomeView(services: MusicService.allCases, choose: { _ in })
        let controller = NSHostingController(rootView: welcome)
        controller.sceneBridgingOptions = [.title, .toolbars]
        let window = OffscreenTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = AppMetadata.displayName
        window.contentViewController = controller
        window.setContentSize(CGSize(width: 900, height: 600))
        window.isReleasedWhenClosed = false
        self.window = window
        AppKitTestSupport.settle()

        XCTAssertEqual(window.titleVisibility, .hidden)
        XCTAssertEqual(window.title, AppMetadata.displayName)
    }
}

/// The height a waveform bar rests at while paused.
private func pausedScale(_ index: Int) -> CGFloat {
    PlayingWaveformIcon.barScale(
        index: index,
        baseFraction: PlayingWaveformIcon.bars[index].baseFraction,
        isAnimating: false
    )
}
