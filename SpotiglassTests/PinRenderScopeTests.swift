import AppKit
import Combine
import SwiftUI
import XCTest

@testable import Spotiglass

/// ⌘↩ in the palette pins its highlighted result within 40 ms (#797). It took 67-79 ms in a
/// Release build: the app's scene, the window's root and the browser all observed the pins, so
/// one pin rendered the menu bar, the whole browser twice (the second time for the sidebar's row
/// order), the open page three times and every visible song row before the pin could show. These
/// replay one ⌘↩ on the real browser window with a playlist open and count what ran.
@MainActor
final class PinRenderScopeTests: XCTestCase {
    /// The account the mock library answers with: the browser binds the pins to it on appear.
    private let userID = "u"

    /// The browser stores the Library's row order where the app does; start from none, so the
    /// order it stores is the one this pin made.
    override func setUp() {
        super.setUp()
        LibraryRowOrderStore.save([], userID: userID)
    }

    override func tearDown() {
        ViewBodyTally.counts = nil
        ViewTestHost.tearDownAll()
        LibraryRowOrderStore.save([], userID: userID)
        super.tearDown()
    }

    private static let trackIDs = (1...20).map { "t\($0)" }
    private static let playlists = [
        PlaylistBrowsingTestFixtures.playlist(id: "p1", name: "Focus"),
        PlaylistBrowsingTestFixtures.playlist(id: "p2", name: "Daily"),
        PlaylistBrowsingTestFixtures.playlist(id: "p3", name: "Gym"),
    ]

    /// The real browser window with playlist p1 open and p2 already pinned.
    private func hostBrowser() async throws -> (CommandPaletteManager, PinnedItemsStore) {
        let api = MockBrowsingAPI(
            playlistResults: [.success(Self.playlists)],
            trackResults: ["p1": [.success(Self.trackIDs.map(PlaylistBrowsingTestFixtures.track(id:)))]]
        )
        let browserVM = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        // As the browser's own `.task` loads it, so the hosted view doesn't load it again.
        await browserVM.loadIfNeeded()
        await browserVM.selectPlaylist(id: "p1")
        let playbackHost = SpotiglassPlaybackHost(
            provider: SpotifyPlaybackProvider(playbackAPI: MockPlaybackAPI(), webCommander: MockWebPlaybackCommander())
        )
        let palette = CommandPaletteManager()
        let store = PinnedItemsStore(cache: InMemoryPinnedItemsCache())
        store.bind(userID: userID)
        store.pin(.playlist(Self.playlists[1]))
        ViewBodyTally.counts = [:]
        let controller = ViewTestHost.host(
            PlaylistBrowserView(
                viewModel: browserVM,
                playbackHost: playbackHost,
                catalogProvider: api,
                commandPaletteManager: palette,
                signOut: {}
            )
            .pinnedItemsStore(store)
            .environmentObject(LyricsOverlayController()),
            size: CGSize(width: 1_600, height: 1_000)
        )
        await AppKitTestSupport.settle()
        controller.view.window?.setContentSize(NSSize(width: 1_700, height: 1_000))
        await AppKitTestSupport.settle()
        XCTAssertTrue(browserVM.isSidebarShown)
        // The sidebar's playlist rows come a little after the rest, however late on a busy Mac
        // (#533): wait for them, so the pin is counted against rows that are on screen.
        let rowsShown = await AppKitTestSupport.settle(until: {
            Self.playlists.allSatisfy { ViewBodyTally.counts?["PlaylistListRow:\($0.id)"] != nil }
        })
        XCTAssertTrue(rowsShown, "the sidebar never listed the playlists")
        await AppKitTestSupport.settle()
        return (palette, store)
    }

    /// Pins the palette's highlighted result the way ⌘↩ does (`palette.pin`) and returns which
    /// counted bodies ran because of it, including what it leaves for after its frame.
    private func bodiesAfterPinning(
        _ playlist: MusicPlaylistSummary,
        palette: CommandPaletteManager,
        store: PinnedItemsStore
    ) async -> [String: Int] {
        let item = CommandPaletteItem(
            id: "playlist-\(playlist.id)",
            title: playlist.name,
            subtitle: nil,
            iconSystemName: "music.note.list",
            section: .playlists,
            keywords: [],
            pinAction: { store.pin(.playlist(playlist)) },
            action: {}
        )
        palette.viewModel.testingReplaceSections([(.playlists, [item])])
        palette.viewModel.selectedIndex = 0
        let pinID = PinnedItem.playlist(playlist).id
        ViewBodyTally.counts = [:]
        palette.execute(commandID: CommandPaletteCommandID.pinSelected)
        let pinned = await AppKitTestSupport.settle(until: { store.isPinned(id: pinID) })
        XCTAssertTrue(pinned, "⌘↩ pinned nothing")
        let shown = await AppKitTestSupport.settle(until: {
            (ViewBodyTally.counts?["PinnedSidebarLibraryRow:\(pinID)"] ?? 0) > 0
        })
        XCTAssertTrue(shown, "the sidebar never showed the new pin")
        await AppKitTestSupport.settle()
        defer { ViewBodyTally.counts = nil }
        return ViewBodyTally.counts ?? [:]
    }

    func testPinningFromThePaletteRendersTheNewPinAndNotTheBrowserThePageOrTheOtherRows() async throws {
        let (palette, store) = try await hostBrowser()

        let counts = await bodiesAfterPinning(Self.playlists[2], palette: palette, store: store)

        XCTAssertEqual(counts["PlaylistListRow:p3"], 1, "the pinned playlist's sidebar row shows its badge, once")
        let p2Pin = PinnedItem.playlist(Self.playlists[1]).id
        XCTAssertEqual(
            counts["PinnedSidebarLibraryRow:\(p2Pin)"] ?? 0, 0, "the pin that was already there rendered again")
        for view in [
            "PlaylistBrowserView", "PlaylistBrowserSidebar", "PlaylistsSidebarSectionContent", "PlaylistListRow:p1",
            "PlaylistListRow:p2", "PlaylistBrowserMainDetailColumn", "PlaylistDetailContent", "TrackListView",
            "BrowserTransportBar",
        ] {
            XCTAssertEqual(counts[view] ?? 0, 0, "\(view) rendered \(counts[view] ?? 0) times for a pin")
        }
        for id in Self.trackIDs {
            let runs = counts["TrackListRow:\(id)"] ?? 0
            XCTAssertEqual(runs, 0, "track row \(id) rendered \(runs) times for a playlist pin")
        }
    }

    /// The sidebar shows a new pin where storing the row order puts it (after the pins, above
    /// Home), and the order is stored with it after that frame, so a relaunch keeps it there.
    func testANewPinShowsAtTheEndOfThePinsAndItsPlaceIsStored() async throws {
        let (palette, store) = try await hostBrowser()

        _ = await bodiesAfterPinning(Self.playlists[2], palette: palette, store: store)

        let p2 = LibrarySidebarOrder.pinnedToken(for: PinnedItem.playlist(Self.playlists[1]).id)
        let p3 = LibrarySidebarOrder.pinnedToken(for: PinnedItem.playlist(Self.playlists[2]).id)
        let stored = await AppKitTestSupport.settle(until: {
            LibraryRowOrderStore.load(userID: self.userID) == [p2, p3, LibrarySidebarOrder.homeToken]
        })
        XCTAssertTrue(
            stored, "stored order: \(LibraryRowOrderStore.load(userID: userID) ?? [])")
        XCTAssertEqual(
            PlaylistBrowserLibraryActions.libraryRows(
                order: [p2, LibrarySidebarOrder.homeToken], pinnedItems: store.items
            )
            .map(\.id),
            [p2, p3, LibrarySidebarOrder.homeToken],
            "an order from before the pin already shows it in its place"
        )
    }

    /// An item unpinned and pinned again goes after the other pins, as a new pin does, not back to
    /// the place the order loaded at launch had for it.
    func testAnItemPinnedAgainGoesAfterTheOtherPinsNotBackToItsOldPlace() async throws {
        let p2 = LibrarySidebarOrder.pinnedToken(for: PinnedItem.playlist(Self.playlists[1]).id)
        let p3 = LibrarySidebarOrder.pinnedToken(for: PinnedItem.playlist(Self.playlists[2]).id)
        // As a relaunch finds it: p2 stored first.
        LibraryRowOrderStore.save([p2, LibrarySidebarOrder.homeToken], userID: userID)
        let (palette, store) = try await hostBrowser()
        let p2ID = PinnedItem.playlist(Self.playlists[1]).id

        store.unpin(id: p2ID)
        let dropped = await AppKitTestSupport.settle(until: {
            LibraryRowOrderStore.load(userID: self.userID) == [LibrarySidebarOrder.homeToken]
        })
        XCTAssertTrue(dropped, "stored order after the unpin: \(LibraryRowOrderStore.load(userID: userID) ?? [])")
        _ = await bodiesAfterPinning(Self.playlists[2], palette: palette, store: store)
        _ = await bodiesAfterPinning(Self.playlists[1], palette: palette, store: store)

        let stored = await AppKitTestSupport.settle(until: {
            LibraryRowOrderStore.load(userID: self.userID) == [p3, p2, LibrarySidebarOrder.homeToken]
        })
        XCTAssertTrue(stored, "stored order: \(LibraryRowOrderStore.load(userID: userID) ?? [])")
    }

    /// The artist page observed every pin for its header badge and its release cards' badges, so
    /// a pin made with it open (⌘↩ in the palette, a card's menu, a drag to the sidebar) rendered
    /// the whole page, every card and every card's menu again (#852). A pin now renders only the
    /// card or the badge it changed, and they still follow the pins both ways.
    func testAPinWithAnArtistPageOpenRendersOnlyWhatItChanged() async throws {
        let artist = MusicArtistDetail(
            id: "artist-852", name: "Artist", imageURL: nil, followersTotal: nil, genres: [],
            uri: "spotify:artist:artist-852")
        let releases = (1...6).map { index in
            MusicArtistAlbum(
                id: "alb\(index)", name: "Album \(index)", imageURL: nil, releaseYear: "2020",
                totalTracks: 10, group: index <= 3 ? .album : .single, uri: "spotify:album:alb\(index)")
        }
        let detail = ArtistDetailViewModel(
            artist: artist,
            tracks: (1...5).map {
                PlaylistBrowsingTestFixtures.fallbackTrack(id: "top\($0)", name: "Top \($0)", artistId: artist.id)
            },
            albums: releases
        )
        let store = PinnedItemsStore(cache: InMemoryPinnedItemsCache())
        store.bind(userID: userID)
        let cardIDs = detail.albums.map(\.id) + detail.singles.map(\.id)
        XCTAssertEqual(cardIDs.count, 6, "the page shows six release cards")
        let pinned = PinnedItem.album(releases[1])
        let artistPin = PinnedItem.artist(artist)
        ViewBodyTally.counts = [:]
        ViewTestHost.host(
            ArtistDetailContent(
                detail: detail,
                browserViewModel: PlaylistBrowserViewModel(
                    api: MockBrowsingAPI(playlistResults: [], trackResults: [:]), cache: MockBrowsingCache()),
                playTrack: { _ in },
                openAlbum: { _ in },
                playAlbumContext: { _ in },
                playback: .nothingPlaying,
                togglePlayPause: {},
                hasPlaybackDevice: true,
                addToQueue: { _ in },
                openArtist: { _ in },
                loadMoreAlbums: {}
            )
            .pinnedItemsStore(store),
            // The page's own size, not its ideal one, so the list lays out the release shelves.
            size: CGSize(width: 1_200, height: 1_400), measuresLayout: true
        )
        let shown = await AppKitTestSupport.settle(until: {
            cardIDs.allSatisfy { (ViewBodyTally.counts?["ArtistAlbumCard:\($0):not pinned"] ?? 0) > 0 }
        })
        XCTAssertTrue(shown, "the page never showed its release cards: \(ViewBodyTally.counts ?? [:])")
        XCTAssertGreaterThan(ViewBodyTally.counts?["ArtistDetailContent"] ?? 0, 0, "the page never rendered")
        await AppKitTestSupport.settle()

        func bodies(after change: () -> Void, until done: @escaping () -> Bool) async -> [String: Int] {
            ViewBodyTally.counts = [:]
            change()
            let happened = await AppKitTestSupport.settle(until: done)
            XCTAssertTrue(happened, "the page never showed the change: \(ViewBodyTally.counts ?? [:])")
            await AppKitTestSupport.settle()
            return ViewBodyTally.counts ?? [:]
        }
        /// Only the card `changed` (an album id) and the menu of `changedPin` may have rendered.
        func assertOnly(_ counts: [String: Int], changed: String?, changedPin: String?, _ what: String) {
            XCTAssertEqual(counts["ArtistDetailContent"] ?? 0, 0, "the artist page rendered again for \(what)")
            XCTAssertEqual(counts["TrackListView"] ?? 0, 0, "the top songs list rendered again for \(what)")
            for id in cardIDs where id != changed {
                let runs =
                    (counts["ArtistAlbumCard:\(id):pinned"] ?? 0) + (counts["ArtistAlbumCard:\(id):not pinned"] ?? 0)
                XCTAssertEqual(runs, 0, "card \(id) rendered \(runs) times for \(what)")
            }
            for (name, runs) in counts
            where name.hasPrefix("CollectionContextMenu:") && name != changedPin.map({ "CollectionContextMenu:\($0)" })
            {
                XCTFail("\(name) rendered \(runs) times for \(what)")
            }
            for id in (1...5).map({ "top\($0)" }) {
                XCTAssertEqual(counts["TrackListRow:\(id)"] ?? 0, 0, "song row \(id) rendered again for \(what)")
            }
        }

        // Pinning a release: only its card shows the badge, and its menu turns to Unpin.
        var counts = await bodies(
            after: { store.pin(pinned) },
            until: { (ViewBodyTally.counts?["ArtistAlbumCard:alb2:pinned"] ?? 0) > 0 })
        XCTAssertEqual(counts["ArtistAlbumCard:alb2:pinned"], 1, "the pinned card shows its badge, once")
        XCTAssertGreaterThan(counts["CollectionContextMenu:\(pinned.id)"] ?? 0, 0, "the card's menu still says Pin")
        assertOnly(counts, changed: "alb2", changedPin: pinned.id, "a release pin")

        // Pinning the artist: only the header's badge.
        counts = await bodies(
            after: { store.pin(artistPin) },
            until: { (ViewBodyTally.counts?["HeaderPinnedBadge:\(artistPin.id):pinned"] ?? 0) > 0 })
        XCTAssertGreaterThan(
            counts["CollectionContextMenu:\(artistPin.id)"] ?? 0, 0, "the header's menu still says Pin")
        assertOnly(counts, changed: nil, changedPin: artistPin.id, "an artist pin")

        // Unpinning the release takes its badge away again.
        counts = await bodies(
            after: { store.unpin(id: pinned.id) },
            until: { (ViewBodyTally.counts?["ArtistAlbumCard:alb2:not pinned"] ?? 0) > 0 })
        assertOnly(counts, changed: "alb2", changedPin: pinned.id, "an unpin")

        // A pin of something not on the page renders nothing of it.
        let elsewhere = PinnedItem.playlist(Self.playlists[0])
        counts = await bodies(after: { store.pin(elsewhere) }, until: { store.isPinned(id: elsewhere.id) })
        assertOnly(counts, changed: nil, changedPin: nil, "a pin of another page's playlist")
        XCTAssertNil(
            counts.keys.first { $0.hasPrefix("CollectionContextMenu:") || $0.hasPrefix("HeaderPinnedBadge:") },
            "a pin elsewhere rendered \(counts)")
    }

    /// A pin badge kept on screen from one page to the next (the page header's) shows a pin made
    /// on the second page, though the first page's item was pinned when the badge was built.
    func testAPinBadgeKeptAcrossPagesShowsAPinOnTheNextPage() async throws {
        let store = PinnedItemsStore(cache: InMemoryPinnedItemsCache())
        store.bind(userID: userID)
        let first = PinnedItem.playlist(Self.playlists[0])
        let second = PinnedItem.playlist(Self.playlists[1])
        store.pin(first)
        let page = PinBadgeTestPage(itemID: first.id)
        let drawn = PinBadgeTestDrawn()
        ViewTestHost.host(
            PinBadgeTestView(page: page, drawn: drawn).pinnedItemsStore(store),
            size: CGSize(width: 200, height: 100)
        )
        await AppKitTestSupport.settle()
        XCTAssertEqual(drawn.isPinned, true, "the first page's item is pinned")

        page.itemID = second.id
        await AppKitTestSupport.settle()
        XCTAssertEqual(drawn.isPinned, false, "the next page's item is not pinned yet")

        store.pin(second)
        let shown = await AppKitTestSupport.settle(until: { drawn.isPinned == true })
        XCTAssertTrue(shown, "the badge never showed the pin made on the next page")

        store.unpin(id: second.id)
        let cleared = await AppKitTestSupport.settle(until: { drawn.isPinned == false })
        XCTAssertTrue(cleared, "the badge kept showing a pin that was removed")
    }
}

@MainActor
private final class PinBadgeTestPage: ObservableObject {
    @Published var itemID: String
    init(itemID: String) { self.itemID = itemID }
}

@MainActor
private final class PinBadgeTestDrawn {
    private(set) var isPinned: Bool?

    func note(_ isPinned: Bool) {
        self.isPinned = isPinned
    }
}

/// Like the page header: one reader whose item changes with the page, never rebuilt.
private struct PinBadgeTestView: View {
    @ObservedObject var page: PinBadgeTestPage
    let drawn: PinBadgeTestDrawn

    var body: some View {
        PinnedValueReader(
            fallback: false,
            value: { [itemID = page.itemID] in $0.isPinned(id: itemID) },
            content: { isPinned in
                let _ = drawn.note(isPinned)
                Text(isPinned ? "pinned" : "not pinned")
            }
        )
    }
}
