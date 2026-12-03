import Combine
import XCTest

@testable import Spotiglass

/// The menu bar's Add to Queue and Pin items act on the track table's
/// selection rather than a right-clicked row (#132). The part worth testing is
/// the rule that decides whether the item says Pin or Unpin, and whether it is
/// available at all.
@MainActor
final class TrackSelectionMenuStateTests: XCTestCase {

    private func makeTrack(id: String) -> MusicTrack {
        MusicTrack(
            id: id, name: "Song \(id)",
            artists: ["A"], albumArtworkURL: nil,
            durationMilliseconds: 1000, isExplicit: false, isPlayable: true,
            linkedFromID: nil, uri: "spotify:track:\(id)"
        )
    }

    private func makeItems(_ ids: [String]) -> [PinnedItem] {
        ids.map { PinnedItem.track(makeTrack(id: $0)) }
    }

    /// An empty selection has nothing to act on, so the item dims rather than
    /// running against nothing.
    func testEmptySelectionIsUnavailable() {
        XCTAssertEqual(
            PlaylistBrowserView.trackSelectionPinState(for: [], isPinned: { _ in true }),
            .unavailable
        )
    }

    func testUnpinnedSelectionOffersPin() {
        let items = makeItems(["t1", "t2"])
        XCTAssertEqual(
            PlaylistBrowserView.trackSelectionPinState(for: items, isPinned: { _ in false }),
            .pin
        )
    }

    func testFullyPinnedSelectionOffersUnpin() {
        let items = makeItems(["t1", "t2"])
        XCTAssertEqual(
            PlaylistBrowserView.trackSelectionPinState(for: items, isPinned: { _ in true }),
            .unpin
        )
    }

    /// The case that decides the design: with one row pinned and one not, the
    /// item must not be able to pin and unpin in the same press. It offers Pin,
    /// which is the direction that leaves every selected row pinned.
    func testMixedSelectionOffersPinRatherThanBoth() {
        let items = makeItems(["t1", "t2"])
        let pinnedIDs: Set<String> = ["track:t1"]
        XCTAssertEqual(
            PlaylistBrowserView.trackSelectionPinState(
                for: items,
                isPinned: { pinnedIDs.contains($0) }
            ),
            .pin
        )
    }

    /// Rows with no pinnable identity, such as local files, contribute no items,
    /// so a selection made only of those stays unavailable.
    func testSelectionWithNoPinnableRowsIsUnavailable() {
        XCTAssertEqual(
            PlaylistBrowserView.trackSelectionPinState(for: [], isPinned: { _ in false }),
            .unavailable
        )
    }

    // MARK: - Liked Songs state

    func testFullySavedSelectionOffersRemove() {
        let rows = [makeRow(id: "t1", playable: true), makeRow(id: "t2", playable: true)]
        XCTAssertEqual(
            PlaylistBrowserView.trackSelectionLikedState(
                for: rows,
                savedState: { _ in true }
            ),
            .remove
        )
    }

    func testUnsavedSelectionOffersAdd() {
        let rows = [makeRow(id: "t1", playable: true), makeRow(id: "t2", playable: true)]
        XCTAssertEqual(
            PlaylistBrowserView.trackSelectionLikedState(
                for: rows,
                savedState: { _ in false }
            ),
            .add
        )
    }

    func testMixedSavedSelectionOffersAddRatherThanBoth() {
        let rows = [makeRow(id: "t1", playable: true), makeRow(id: "t2", playable: true)]
        XCTAssertEqual(
            PlaylistBrowserView.trackSelectionLikedState(
                for: rows,
                savedState: { $0 == "t1" }
            ),
            .add
        )
    }

    func testSelectionWithNoCatalogURIIsUnavailable() {
        XCTAssertEqual(
            PlaylistBrowserView.trackSelectionLikedState(
                for: [makeRow(id: "episode", playable: false)],
                savedState: { _ in true }
            ),
            .unavailable
        )
    }

    /// A song whose answer hasn't come in yet doesn't hold the item back when another selected
    /// song is known to be unsaved: that alone makes it Add (#784).
    func testAKnownUnsavedSongMakesItAddWhileOthersAreUnknown() {
        let rows = [makeRow(id: "t1", playable: true), makeRow(id: "t2", playable: true)]
        XCTAssertEqual(
            PlaylistBrowserView.trackSelectionLikedState(for: rows, savedState: { $0 == "t1" ? false : nil }),
            .add)
    }

    /// One song with its answer on its way stays unavailable: Add could be the wrong item.
    func testASingleUnknownSongStaysUnavailable() {
        XCTAssertEqual(
            PlaylistBrowserView.trackSelectionLikedState(
                for: [makeRow(id: "t1", playable: true)], savedState: { _ in nil }),
            .unavailable)
    }

    /// The failure in #784: a long playlist, ⌘A, right-click. Only the rows that came on screen
    /// were looked up, all of them liked; the songs further down never came on screen. The
    /// first menu greyed out "Add to Liked Songs (2,000 tracks)" until the rest was answered.
    /// It offers a usable Add now, and the lookup the menu starts for the rest goes to the
    /// provider as one request, which it pages through one batch after another.
    func testASelectionReachingPastTheScreenOffersAUsableItemTheFirstTime() async {
        let api = MockBrowsingAPI(
            playlistResults: [], trackResults: [:], savedTrackStatusesHandler: { ids in ids.map { _ in true } })
        let viewModel = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        let playlist = (1...2_000).map { makeRow(id: "t\($0)", playable: true) }
        let onScreen = Array(playlist.prefix(20))
        await viewModel.loadSavedTrackStates(for: onScreen)

        XCTAssertEqual(viewModel.likedSongsMenuState(for: playlist, sourcePlaylistID: "p1"), .add)

        await viewModel.loadSavedTrackStates(for: playlist)
        XCTAssertEqual(api.savedTrackStatusesCalls.count, 2, "one lookup for the screen, one for the rest")
        XCTAssertEqual(api.savedTrackStatusesCalls.last?.count, 1_980, "the songs already answered aren't asked again")
        XCTAssertEqual(viewModel.likedSongsMenuState(for: playlist, sourcePlaylistID: "p1"), .remove)
    }

    /// A single row that's on screen but not answered yet keeps the item greyed out rather
    /// than guess, and Liked Songs itself knows every song is saved without asking.
    func testTheMenuStateForASingleRowAndForLikedSongsItself() {
        let api = MockBrowsingAPI(
            playlistResults: [], trackResults: [:], savedTrackStatusesHandler: { ids in ids.map { _ in true } })
        let viewModel = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        let row = makeRow(id: "t1", playable: true)
        XCTAssertEqual(viewModel.likedSongsMenuState(for: [row], sourcePlaylistID: "p1"), .unavailable)
        XCTAssertEqual(
            viewModel.likedSongsMenuState(
                for: [row], sourcePlaylistID: SpotiglassSidebarLibrary.likedSongsVirtualPlaylistID),
            .remove)
        XCTAssertTrue(api.savedTrackStatusesCalls.isEmpty)
    }

    func testSavedTrackStatusesAreStoredPerCatalogRow() async {
        let api = MockBrowsingAPI(
            playlistResults: [],
            trackResults: [:],
            savedTrackStatusesHandler: { ids in
                ids.map { $0 == "saved" }
            }
        )
        let viewModel = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        let rows = [makeRow(id: "saved", playable: true), makeRow(id: "new", playable: true)]

        await viewModel.loadSavedTrackStates(for: rows)

        XCTAssertEqual(viewModel.savedTrackStates, ["saved": true, "new": false])
        XCTAssertEqual(api.savedTrackStatusesCalls, [["saved", "new"]])
    }

    /// A lookup still on its way when the account signs out doesn't write the old account's
    /// answer into the emptied cache: the next account's menus would offer the wrong Liked
    /// Songs item (#689).
    func testALookupOnItsWayAtSignOutLeavesTheCacheEmpty() async {
        let asked = AsyncSignal()
        let answer = AsyncSignal()
        let api = MockBrowsingAPI(
            playlistResults: [], trackResults: [:],
            savedTrackStatusesHandler: { ids in
                asked.signal()
                await answer.wait()
                return ids.map { _ in true }
            })
        let viewModel = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        let lookup = Task { await viewModel.loadSavedTrackStates(for: [makeRow(id: "saved", playable: true)]) }
        await asked.wait()

        viewModel.clearForSignOut()
        answer.signal()
        await lookup.value

        XCTAssertEqual(viewModel.savedTrackStates, [:], "the old account's answer came back after the sign-out")
        XCTAssertTrue(viewModel.savedTrackLookupsInFlight.isEmpty)
    }

    /// The menu offers Add while the lookup for the rows on screen is still on its way (#784).
    /// Pressing it saves them; when that older lookup comes back with "not liked", it doesn't
    /// overwrite the save, or every menu after it would keep offering Add for liked songs.
    func testALookupOnItsWayDoesNotOverwriteALikeMadeMeanwhile() async {
        let asked = AsyncSignal()
        let answer = AsyncSignal()
        let api = MockBrowsingAPI(
            playlistResults: [], trackResults: [:],
            savedTrackStatusesHandler: { ids in
                asked.signal()
                await answer.wait()
                return ids.map { _ in false }
            })
        let viewModel = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        let rows = [makeRow(id: "t1", playable: true), makeRow(id: "t2", playable: true)]
        let lookup = Task { await viewModel.loadSavedTrackStates(for: rows) }
        await asked.wait()
        XCTAssertEqual(viewModel.likedSongsMenuState(for: rows, sourcePlaylistID: "p1"), .add)

        await viewModel.favoriteRows(rows)
        answer.signal()
        await lookup.value

        XCTAssertEqual(api.saveTracksCalls, [["t1", "t2"]])
        XCTAssertEqual(viewModel.savedTrackStates, ["t1": true, "t2": true], "the older lookup overwrote the like")
        XCTAssertEqual(viewModel.likedSongsMenuState(for: rows, sourcePlaylistID: "p1"), .remove)
        XCTAssertTrue(viewModel.savedTrackLookupsInFlight.isEmpty)
    }

    /// The answers come in on their own time, for the rows on screen, at moments like a
    /// play/pause. Only a song menu reads them, when it opens, so they don't draw the browser
    /// again: published, each one drew the sidebar and the detail column (#689).
    func testALikedSongsAnswerDoesNotDrawTheBrowserAgain() async {
        let api = MockBrowsingAPI(
            playlistResults: [], trackResults: [:], savedTrackStatusesHandler: { ids in ids.map { _ in true } })
        let viewModel = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        var browserChanges = 0
        let browser = viewModel.objectWillChange.sink { browserChanges += 1 }
        defer { browser.cancel() }

        await viewModel.loadSavedTrackStates(for: [makeRow(id: "saved", playable: true)])

        XCTAssertEqual(viewModel.savedTrackStates, ["saved": true])
        XCTAssertEqual(browserChanges, 0, "a Liked Songs answer drew the browser again")
    }

    // MARK: - Add to Queue availability

    private func makeRow(id: String, playable: Bool) -> TrackRowViewModel {
        TrackRowViewModel(
            topTrack: MusicTrack(
                id: id, name: "Song \(id)",
                artists: ["A"], albumArtworkURL: nil,
                durationMilliseconds: 1000, isExplicit: false, isPlayable: playable,
                linkedFromID: nil, uri: "spotify:track:\(id)"
            ),
            listPosition: 1
        )
    }

    /// With no device there is nowhere to queue onto, which is the check the row
    /// context menu has always made and the menu bar item now makes too.
    func testEnqueueNeedsAPlaybackDevice() {
        let rows = [makeRow(id: "t1", playable: true)]
        XCTAssertFalse(
            PlaylistBrowserView.canEnqueueTrackSelection(rows: rows, hasPlaybackDevice: false)
        )
        XCTAssertTrue(
            PlaylistBrowserView.canEnqueueTrackSelection(rows: rows, hasPlaybackDevice: true)
        )
    }

    /// An unavailable row has no playable URI, so a selection made only of those
    /// offers nothing to queue even with a device connected.
    func testEnqueueNeedsAtLeastOnePlayableRow() {
        XCTAssertFalse(
            PlaylistBrowserView.canEnqueueTrackSelection(rows: [], hasPlaybackDevice: true)
        )
        XCTAssertFalse(
            PlaylistBrowserView.canEnqueueTrackSelection(
                rows: [makeRow(id: "t1", playable: false)],
                hasPlaybackDevice: true
            )
        )
        XCTAssertTrue(
            PlaylistBrowserView.canEnqueueTrackSelection(
                rows: [makeRow(id: "t1", playable: false), makeRow(id: "t2", playable: true)],
                hasPlaybackDevice: true
            ),
            "one playable row in a mixed selection is enough to offer the action"
        )
    }

}
