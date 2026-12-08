import Combine
import XCTest

@testable import Spotiglass

/// The heart beside the playing song (#982): it lives with the app, not with a window's browser,
/// so it works with every main window closed, and a like made anywhere reaches every window.
@MainActor
final class LikedSongsHubTests: XCTestCase {
    private let key = LikedSongsHub.Key(service: .spotify, id: "t1")

    private func makeAPI(
        saved: Bool = false,
        save: (([String]) async throws -> Void)? = nil,
        remove: (([String]) async throws -> Void)? = nil
    ) -> MockBrowsingAPI {
        MockBrowsingAPI(
            playlistResults: [],
            trackResults: [:],
            saveTracksHandler: save,
            removeSavedTracksHandler: remove,
            savedTrackStatusesHandler: { ids in ids.map { _ in saved } }
        )
    }

    private func makeHub(_ api: MockBrowsingAPI) -> LikedSongsHub {
        LikedSongsHub { $0 == .spotify ? api : nil }
    }

    private func row(_ id: String) -> TrackRowViewModel {
        TrackRowViewModel(
            topTrack: MusicTrack(
                id: id, name: "Song \(id)", artists: ["A"], albumArtworkURL: nil,
                durationMilliseconds: 1000, isExplicit: false, isPlayable: true,
                linkedFromID: nil, uri: "spotify:track:\(id)"),
            listPosition: 1)
    }

    /// A window's browser as RootView makes it: sharing its likes through the hub.
    private func makeWindow(_ api: MockBrowsingAPI, hub: LikedSongsHub) -> PlaylistBrowserViewModel {
        let browser = PlaylistBrowserViewModel(api: api, cache: DisabledBrowsingCache())
        browser.followLikedSongs(hub, service: .spotify)
        return browser
    }

    /// Waits for the main actor to run what a change scheduled (a window takes it in on a task).
    private func settle(until condition: () -> Bool) async {
        for _ in 0..<200 where !condition() {
            await Task.yield()
        }
    }

    func testOnlySongsCanBeLiked() {
        XCTAssertNil(LikedSongsHub.Key(service: .spotify, uri: "spotify:episode:e1"))
        XCTAssertNil(LikedSongsHub.Key(service: .spotify, uri: "spotify:local:a:b:c:1"))
        XCTAssertNil(LikedSongsHub.Key(service: .spotify, uri: nil))
        XCTAssertEqual(LikedSongsHub.Key(service: .appleMusic, uri: "applemusic:song:123")?.id, "123")
    }

    /// The pop-out with every main window closed: no browser exists, the heart still reads and
    /// changes Liked Songs through the app's own provider.
    func testTheHeartLikesTheSongWithNoWindowOpen() async {
        let api = makeAPI(saved: false)
        let hub = makeHub(api)

        await hub.refresh(key)
        XCTAssertEqual(hub.isLiked(key), false)

        await hub.toggle(key)

        XCTAssertEqual(api.saveTracksCalls, [["t1"]])
        XCTAssertEqual(hub.isLiked(key), true)
        XCTAssertNil(hub.failure)
    }

    /// The heart fills on the click, while the request is still on its way (#656).
    func testTheHeartChangesBeforeTheRequestIsAnswered() async {
        let gate = AsyncSignal()
        let api = makeAPI(saved: false, save: { _ in await gate.wait() })
        let hub = makeHub(api)
        await hub.refresh(key)

        let liking = Task { await hub.toggle(key) }
        await settle { hub.isLiked(key) == true }

        XCTAssertEqual(hub.isLiked(key), true, "filled before the save came back")
        // A lookup now would answer from before the save: it must not empty the heart again.
        await hub.refresh(key)
        XCTAssertEqual(hub.isLiked(key), true)

        gate.signal()
        await liking.value
        XCTAssertEqual(hub.isLiked(key), true)
    }

    /// A failed like puts the heart back and says why, at the heart.
    func testAFailedLikePutsTheHeartBackAndSaysWhy() async throws {
        let api = makeAPI(saved: false, save: { _ in throw URLError(.notConnectedToInternet) })
        let hub = makeHub(api)
        await hub.refresh(key)

        let clicked = UUID()
        await hub.toggle(key, from: clicked)

        XCTAssertEqual(hub.isLiked(key), false)
        let failure = try XCTUnwrap(hub.failure)
        XCTAssertEqual(failure.key, key)
        XCTAssertEqual(failure.source, clicked, "the note shows at the heart that was clicked")
        XCTAssertEqual(failure.title, SpotiglassL10n.string("nowPlaying.like.failed.add"))
        XCTAssertFalse(failure.message.isEmpty)
    }

    /// A like from the heart reaches every open window: their song menus offer Remove, and
    /// their Liked Songs is read again.
    func testALikeFromTheHeartReachesEveryWindow() async {
        let api = makeAPI(saved: false)
        let hub = makeHub(api)
        let first = makeWindow(api, hub: hub)
        let second = makeWindow(api, hub: hub)
        let likedSongsBefore = (first.likedSongsMutationGeneration, second.likedSongsMutationGeneration)
        await hub.refresh(key)

        await hub.toggle(key)
        await settle { first.savedTrackState(for: "t1") == true && second.savedTrackState(for: "t1") == true }

        XCTAssertEqual(first.savedTrackState(for: "t1"), true)
        XCTAssertEqual(second.savedTrackState(for: "t1"), true)
        XCTAssertGreaterThan(first.likedSongsMutationGeneration, likedSongsBefore.0)
        XCTAssertGreaterThan(second.likedSongsMutationGeneration, likedSongsBefore.1)

        await hub.toggle(key)
        await settle { first.savedTrackState(for: "t1") == false && second.savedTrackState(for: "t1") == false }
        XCTAssertEqual(api.removeSavedTracksCalls, [["t1"]])
        XCTAssertEqual(first.savedTrackState(for: "t1"), false)
        XCTAssertEqual(second.savedTrackState(for: "t1"), false)
    }

    /// A like from one window's song menu fills the heart and reaches the other window.
    func testALikeFromASongMenuReachesTheHeartAndTheOtherWindow() async {
        let api = makeAPI(saved: false)
        let hub = makeHub(api)
        let first = makeWindow(api, hub: hub)
        let second = makeWindow(api, hub: hub)
        await hub.refresh(key)
        XCTAssertEqual(hub.isLiked(key), false)

        await first.favoriteRows([row("t1")])
        await settle { second.savedTrackState(for: "t1") == true }

        XCTAssertEqual(api.saveTracksCalls, [["t1"]], "saved once, not again by the hub or the other window")
        XCTAssertEqual(hub.isLiked(key), true)
        XCTAssertEqual(second.savedTrackState(for: "t1"), true)
    }

    /// An album saved in a window while the heart's lookup is out: the lookup answers from before
    /// the save, and the hearts' own ask for the save found it on its way. The heart asks again
    /// instead of keeping the stale answer until the next song.
    func testAnAlbumSavedDuringALookupIsAskedAgain() async {
        let gate = AsyncSignal()
        let answers = LookupAnswers()
        let api = MockBrowsingAPI(
            playlistResults: [], trackResults: [:],
            savedTrackStatusesHandler: { ids in
                let answer = answers.next()
                if answer.waits { await gate.wait() }
                return ids.map { _ in answer.isSaved }
            })
        let hub = makeHub(api)
        let window = makeWindow(api, hub: hub)

        let lookup = Task { await hub.refresh(key) }
        await settle { api.savedTrackStatusesCalls.count == 1 }
        // The album's songs, this one among them, are now in the library; which, the window doesn't say.
        window.shareLikedSongsEdit(ids: [], isSaved: nil)
        // The heart's ask for that edit: the first lookup is still out, so it waits for that one.
        let ask = Task { await hub.refresh(key) }
        gate.signal()
        await lookup.value
        await ask.value

        XCTAssertEqual(api.savedTrackStatusesCalls.count, 2)
        XCTAssertEqual(hub.isLiked(key), true)
    }

    /// The same with an answer already there: the album save clears it while the lookup is out,
    /// and the heart asks again instead of staying blank and disabled.
    func testAnAlbumSavedDuringALookupOfAKnownSongIsAskedAgain() async {
        let gate = AsyncSignal()
        let answers = LookupAnswers([(false, false), (false, true)])
        let api = MockBrowsingAPI(
            playlistResults: [], trackResults: [:],
            savedTrackStatusesHandler: { ids in
                let answer = answers.next()
                if answer.waits { await gate.wait() }
                return ids.map { _ in answer.isSaved }
            })
        let hub = makeHub(api)
        let window = makeWindow(api, hub: hub)
        await hub.refresh(key)
        XCTAssertEqual(hub.isLiked(key), false)

        let lookup = Task { await hub.refresh(key) }
        await settle { api.savedTrackStatusesCalls.count == 2 }
        window.shareLikedSongsEdit(ids: [], isSaved: nil)
        XCTAssertNil(hub.isLiked(key))
        // The heart's ask for that edit: the lookup is still out, so it waits for that one.
        let ask = Task { await hub.refresh(key) }
        gate.signal()
        await lookup.value
        await ask.value

        XCTAssertEqual(api.savedTrackStatusesCalls.count, 3)
        XCTAssertEqual(hub.isLiked(key), true)
    }

    /// A song menu's edit of several songs stopped part way, before the playing song: its heart
    /// goes blank and asks again instead of staying blank.
    func testAnEditThatStoppedPartWayAsksAgain() async {
        let api = makeAPI(saved: true)
        let hub = makeHub(api)
        await hub.refresh(key)
        let generation = hub.generation

        hub.record(LikedSongsChange(service: .spotify, ids: ["t1"], isSaved: nil, origin: nil))

        XCTAssertNil(hub.isLiked(key))
        XCTAssertNotEqual(hub.generation, generation, "the hearts ask again")
    }

    /// An album saved while the heart's click is out, and then the click fails: what the library
    /// has is unknown now, so the heart asks again instead of going back to before the album.
    func testAClickThatFailsAfterAnAlbumSaveAsksAgain() async {
        let gate = AsyncSignal()
        let api = makeAPI(
            saved: false,
            save: { _ in
                await gate.wait()
                throw URLError(.notConnectedToInternet)
            })
        let hub = makeHub(api)
        let window = makeWindow(api, hub: hub)
        await hub.refresh(key)

        let liking = Task { await hub.toggle(key) }
        await settle { api.saveTracksCalls.count == 1 }
        window.shareLikedSongsEdit(ids: [], isSaved: nil)
        let generation = hub.generation
        gate.signal()
        await liking.value

        XCTAssertNil(hub.isLiked(key))
        XCTAssertNotEqual(hub.generation, generation, "the heart asks again")
        XCTAssertNotNil(hub.failure)
    }

    /// An album edit restarts the heart's task, which cancels the one that asked: the lookup it
    /// started still answers, asks again for the edit, and the new task waits for it instead of
    /// finding it on its way and giving up. Before, the heart stayed blank and disabled.
    func testACancelledAskLeavesTheLookupRunning() async {
        let gate = AsyncSignal()
        let answers = LookupAnswers([(false, true)])
        let api = MockBrowsingAPI(
            playlistResults: [], trackResults: [:],
            savedTrackStatusesHandler: { ids in
                let answer = answers.next()
                if answer.waits { await gate.wait() }
                // As a real request does: one whose task was cancelled ends without an answer.
                try Task.checkCancellation()
                return ids.map { _ in answer.isSaved }
            })
        let hub = makeHub(api)
        let window = makeWindow(api, hub: hub)

        let firstAsk = Task { await hub.refresh(key) }
        await settle { api.savedTrackStatusesCalls.count == 1 }
        window.shareLikedSongsEdit(ids: [], isSaved: nil)
        firstAsk.cancel()  // what SwiftUI does to the heart's task when generation changes
        let secondAsk = Task { await hub.refresh(key) }
        gate.signal()
        await firstAsk.value
        await secondAsk.value

        XCTAssertEqual(api.savedTrackStatusesCalls.count, 2, "asked again for the album edit")
        XCTAssertEqual(hub.isLiked(key), true)
    }

    /// A song-menu like that finishes after the account switched was the old account's: it
    /// doesn't set the new account's heart, and the new account's windows don't hear of it.
    func testAMenuLikeFromTheOldAccountChangesNothingAfterASwitch() async {
        let gate = AsyncSignal()
        let api = makeAPI(saved: false, save: { _ in await gate.wait() })
        let hub = makeHub(api)
        let oldWindow = makeWindow(api, hub: hub)
        var heard: [LikedSongsChange] = []
        let listening = hub.changes.sink { heard.append($0) }
        defer { listening.cancel() }

        let liking = Task { await oldWindow.favoriteRows([row("t1")]) }
        await settle { api.saveTracksCalls.count == 1 }
        hub.forget(.spotify)
        let newWindow = makeWindow(api, hub: hub)
        gate.signal()
        await liking.value
        await settle { false }

        XCTAssertEqual(heard, [])
        XCTAssertNil(hub.isLiked(key))
        XCTAssertNotEqual(newWindow.savedTrackState(for: "t1"), true)
    }

    /// Like, then unlike before the like came back: the unlike goes out only after the like, so
    /// the last write is the last click, and the last change the windows hear says "not liked",
    /// as the heart does.
    func testQuickClicksGoOutInClickOrder() async {
        let gate = AsyncSignal()
        let api = makeAPI(saved: false, save: { _ in await gate.wait() })
        let hub = makeHub(api)
        let window = makeWindow(api, hub: hub)
        await hub.refresh(key)

        let liking = Task { await hub.toggle(key) }
        await settle { api.saveTracksCalls.count == 1 }
        let unliking = Task { await hub.toggle(key) }
        await settle { hub.isLiked(key) == false }
        XCTAssertEqual(api.removeSavedTracksCalls, [], "the unlike waits for the like")

        gate.signal()
        await liking.value
        await unliking.value
        await settle { window.savedTrackState(for: "t1") == false }

        XCTAssertEqual(api.saveTracksCalls, [["t1"]])
        XCTAssertEqual(api.removeSavedTracksCalls, [["t1"]])
        XCTAssertEqual(hub.isLiked(key), false)
        XCTAssertEqual(window.savedTrackState(for: "t1"), false)
    }

    /// The heart likes the song, and a song menu unlikes it before the like came back (#989): the
    /// unlike goes out after the like, and the heart, both windows' song menus and the library
    /// all end on "not liked", the last thing done.
    func testAHeartClickThenASongMenuUnlikeGoOutInTheOrderMade() async {
        let gate = AsyncSignal()
        let writes = WriteLog()
        let api = makeAPI(
            saved: false,
            save: { _ in
                writes.append("save")
                await gate.wait()
            },
            remove: { _ in writes.append("remove") })
        let hub = makeHub(api)
        let menuWindow = makeWindow(api, hub: hub)
        let otherWindow = makeWindow(api, hub: hub)
        await hub.refresh(key)

        let liking = Task { await hub.toggle(key) }
        await settle { writes.entries == ["save"] }
        let unliking = Task { await menuWindow.unfavoriteRows([row("t1")], confirmed: true) }
        await settle { hub.isLiked(key) == false }
        XCTAssertEqual(hub.isLiked(key), false, "the heart shows the menu's unlike at once")
        XCTAssertEqual(writes.entries, ["save"], "the menu's unlike waits for the heart's like")

        gate.signal()
        await liking.value
        await unliking.value
        await settle { otherWindow.savedTrackState(for: "t1") == false }

        XCTAssertEqual(writes.entries, ["save", "remove"])
        XCTAssertEqual(hub.isLiked(key), false)
        XCTAssertEqual(menuWindow.savedTrackState(for: "t1"), false)
        XCTAssertEqual(otherWindow.savedTrackState(for: "t1"), false)
    }

    /// The other way round: a song menu likes the song, and the heart, already filled by it,
    /// unlikes it before the like came back. The heart's unlike goes out after the like, and
    /// everything ends on "not liked".
    func testASongMenuLikeThenAHeartClickGoOutInTheOrderMade() async {
        let gate = AsyncSignal()
        let writes = WriteLog()
        let api = makeAPI(
            saved: false,
            save: { _ in
                writes.append("save")
                await gate.wait()
            },
            remove: { _ in writes.append("remove") })
        let hub = makeHub(api)
        let menuWindow = makeWindow(api, hub: hub)
        let otherWindow = makeWindow(api, hub: hub)
        await hub.refresh(key)

        let liking = Task { await menuWindow.favoriteRows([row("t1")]) }
        await settle { writes.entries == ["save"] }
        XCTAssertEqual(hub.isLiked(key), true, "the heart shows the menu's like at once")
        let unliking = Task { await hub.toggle(key) }
        await settle { hub.isLiked(key) == false }
        XCTAssertEqual(writes.entries, ["save"], "the heart's unlike waits for the menu's like")

        gate.signal()
        await liking.value
        await unliking.value
        await settle {
            menuWindow.savedTrackState(for: "t1") == false && otherWindow.savedTrackState(for: "t1") == false
        }

        XCTAssertEqual(writes.entries, ["save", "remove"])
        XCTAssertEqual(hub.isLiked(key), false)
        XCTAssertEqual(menuWindow.savedTrackState(for: "t1"), false)
        XCTAssertEqual(otherWindow.savedTrackState(for: "t1"), false)
    }

    /// A song menu's like that fails puts the heart, which showed it at once, back.
    func testAFailedSongMenuLikePutsTheHeartBack() async {
        let api = makeAPI(saved: false, save: { _ in throw URLError(.notConnectedToInternet) })
        let hub = makeHub(api)
        let window = makeWindow(api, hub: hub)
        await hub.refresh(key)

        await window.favoriteRows([row("t1")])

        XCTAssertEqual(hub.isLiked(key), false)
        XCTAssertNil(hub.failure, "the menu says why, not the heart")
    }

    /// A song menu likes the song and the heart unlikes it before the like came back; the like
    /// fails. The heart's unlike still goes out and is the last word.
    func testAFailedSongMenuLikeKeepsTheLaterHeartClick() async {
        let gate = AsyncSignal()
        let api = makeAPI(
            saved: false,
            save: { _ in
                await gate.wait()
                throw URLError(.notConnectedToInternet)
            })
        let hub = makeHub(api)
        let window = makeWindow(api, hub: hub)
        await hub.refresh(key)

        let liking = Task { await window.favoriteRows([row("t1")]) }
        await settle { api.saveTracksCalls.count == 1 }
        let unliking = Task { await hub.toggle(key) }
        await settle { hub.isLiked(key) == false }
        gate.signal()
        await liking.value
        await unliking.value

        XCTAssertEqual(api.removeSavedTracksCalls, [["t1"]])
        XCTAssertEqual(hub.isLiked(key), false)
    }

    /// The heart likes the playing song under its catalog ID, and a song menu in my library
    /// unlikes the same song under its library ID before the like came back (#989, Apple Music):
    /// it's one song, so the unlike waits for the like and is the last word at the heart.
    func testAHeartClickThenASongMenuUnlikeOfTheSameSongUnderItsOtherIDGoOutInOrder() async {
        let gate = AsyncSignal()
        let writes = WriteLog()
        let api = makeAPI(
            saved: false,
            save: { ids in
                writes.append("save \(ids.joined())")
                await gate.wait()
            },
            remove: { ids in writes.append("remove \(ids.joined())") })
        api.otherSavedTrackIDs = ["l1": ["t1"], "t1": ["l1"]]
        let hub = makeHub(api)
        let window = makeWindow(api, hub: hub)
        await hub.refresh(key)

        let liking = Task { await hub.toggle(key) }
        await settle { writes.entries == ["save t1"] }
        let unliking = Task { await window.unfavoriteRows([row("l1")], confirmed: true) }
        await settle { hub.isLiked(key) == false }
        XCTAssertEqual(hub.isLiked(key), false, "the heart shows the menu's unlike at once")
        XCTAssertEqual(writes.entries, ["save t1"], "the menu's unlike waits for the heart's like")

        gate.signal()
        await liking.value
        await unliking.value

        XCTAssertEqual(writes.entries, ["save t1", "remove l1"])
        XCTAssertEqual(hub.isLiked(key), false)
    }

    /// The other way round: a song menu likes the song under its library ID, the heart for its
    /// catalog ID fills at once, and a click on it unlikes the song before the like came back.
    /// The heart's unlike goes out after the like, and the song ends up not liked.
    func testASongMenuLikeThenAHeartClickOfTheSameSongUnderItsOtherIDGoOutInOrder() async {
        let gate = AsyncSignal()
        let writes = WriteLog()
        let api = makeAPI(
            saved: false,
            save: { ids in
                writes.append("save \(ids.joined())")
                await gate.wait()
            },
            remove: { ids in writes.append("remove \(ids.joined())") })
        api.otherSavedTrackIDs = ["l1": ["t1"], "t1": ["l1"]]
        let hub = makeHub(api)
        let window = makeWindow(api, hub: hub)
        await hub.refresh(key)

        let liking = Task { await window.favoriteRows([row("l1")]) }
        await settle { writes.entries == ["save l1"] }
        XCTAssertEqual(hub.isLiked(key), true, "the heart shows the menu's like at once")
        let unliking = Task { await hub.toggle(key) }
        await settle { hub.isLiked(key) == false }
        XCTAssertEqual(writes.entries, ["save l1"], "the heart's unlike waits for the menu's like")

        gate.signal()
        await liking.value
        await unliking.value

        XCTAssertEqual(writes.entries, ["save l1", "remove t1"])
        XCTAssertEqual(hub.isLiked(key), false)
    }

    /// A song menu's like waits for the heart's unlike of the same song, and the account switches
    /// meanwhile: the like was the old account's, so it never goes out to the new one.
    func testASongMenuLikeWaitingForTheHeartDoesNotGoOutAfterASwitch() async {
        let gate = AsyncSignal()
        let api = makeAPI(saved: true, remove: { _ in await gate.wait() })
        let hub = makeHub(api)
        let window = makeWindow(api, hub: hub)
        await hub.refresh(key)

        let unliking = Task { await hub.toggle(key) }
        await settle { api.removeSavedTracksCalls.count == 1 }
        let liking = Task { await window.favoriteRows([row("t1")]) }
        await settle { hub.isLiked(key) == true }
        hub.forget(.spotify)
        gate.signal()
        await unliking.value
        await liking.value

        XCTAssertEqual(api.saveTracksCalls.count, 0, "the old account's like doesn't reach the new account")
        XCTAssertNil(hub.isLiked(key))
    }

    /// Like, then unlike before the like came back, and both fail: the heart goes back to what
    /// the library has (not liked), not to what the second click started from.
    func testTwoQuickClicksThatBothFailGoBackToTheLibrary() async {
        let gate = AsyncSignal()
        let api = makeAPI(
            saved: false,
            save: { _ in
                await gate.wait()
                throw URLError(.notConnectedToInternet)
            },
            remove: { _ in throw URLError(.notConnectedToInternet) })
        let hub = makeHub(api)
        await hub.refresh(key)

        let liking = Task { await hub.toggle(key) }
        await settle { api.saveTracksCalls.count == 1 }
        let unliking = Task { await hub.toggle(key) }
        await settle { hub.isLiked(key) == false }
        gate.signal()
        await liking.value
        await unliking.value

        XCTAssertEqual(api.removeSavedTracksCalls, [["t1"]])
        XCTAssertEqual(hub.isLiked(key), false)
        XCTAssertNotNil(hub.failure)
    }

    /// A Spotify like of another song from a menu leaves the playing song's heart as it is: it
    /// doesn't go blank and disabled while it asks again.
    func testALikeOfAnotherSongKeepsTheHeart() async {
        let api = makeAPI(saved: true)
        let hub = makeHub(api)
        let window = makeWindow(api, hub: hub)
        await hub.refresh(key)

        let lookups = api.savedTrackStatusesCalls.count
        let generation = hub.generation

        await window.favoriteRows([row("t2")])

        XCTAssertEqual(hub.isLiked(key), true)
        XCTAssertEqual(hub.generation, generation, "the hearts don't ask again")
        XCTAssertEqual(api.savedTrackStatusesCalls.count, lookups)
    }

    /// An album saved in a window while the heart's own click is still out: the heart keeps what
    /// the click set instead of going blank until something else makes it ask.
    func testAnAlbumSavedDuringAClickKeepsTheClick() async {
        let gate = AsyncSignal()
        let api = makeAPI(saved: false, save: { _ in await gate.wait() })
        let hub = makeHub(api)
        let window = makeWindow(api, hub: hub)
        await hub.refresh(key)

        let liking = Task { await hub.toggle(key) }
        await settle { api.saveTracksCalls.count == 1 }
        window.shareLikedSongsEdit(ids: [], isSaved: nil)

        XCTAssertEqual(hub.isLiked(key), true)
        gate.signal()
        await liking.value
        XCTAssertEqual(hub.isLiked(key), true)
    }

    /// A like that comes back after the account switched belongs to no one now: the new
    /// account's windows don't hear of it, and its heart isn't set by it.
    func testALikeFromTheOldAccountChangesNothingAfterASwitch() async {
        let gate = AsyncSignal()
        let api = makeAPI(saved: false, save: { _ in await gate.wait() })
        let hub = makeHub(api)
        var heard: [LikedSongsChange] = []
        let listening = hub.changes.sink { heard.append($0) }
        defer { listening.cancel() }
        await hub.refresh(key)

        let liking = Task { await hub.toggle(key) }
        await settle { api.saveTracksCalls.count == 1 }
        hub.forget(.spotify)
        gate.signal()
        await liking.value

        XCTAssertEqual(heard, [])
        XCTAssertNil(hub.failure)
        XCTAssertNotEqual(hub.isLiked(key), true)
    }

    /// Signing out of Spotify, switching its account or removing Apple Music forgets their
    /// answers also with every main window closed: the app itself tells the hub.
    func testTheAppsAccountChangesReachTheHubWithNoWindowOpen() async {
        let api = makeAPI(saved: true)
        let hub = LikedSongsHub { _ in api }
        let session = CurrentValueSubject<Bool, Never>(true)
        let switches = CurrentValueSubject<Int, Never>(0)
        let appleMusic = CurrentValueSubject<Bool, Never>(true)
        hub.followAccounts(spotifySession: session, spotifyAccountSwitches: switches, appleMusicAdded: appleMusic)

        await hub.refresh(key)
        switches.send(1)
        XCTAssertNil(hub.isLiked(key), "another account")

        await hub.refresh(key)
        session.send(false)
        XCTAssertNil(hub.isLiked(key), "signed out")

        let appleMusicKey = LikedSongsHub.Key(service: .appleMusic, id: "1440")
        await hub.refresh(appleMusicKey)
        XCTAssertEqual(hub.isLiked(appleMusicKey), true)
        appleMusic.send(false)
        XCTAssertNil(hub.isLiked(appleMusicKey), "Apple Music removed")
    }

    /// Another account's songs aren't this one's: its answers go with a sign-out or switch.
    func testForgettingAServiceDropsItsAnswers() async {
        let api = makeAPI(saved: true)
        let hub = makeHub(api)
        await hub.refresh(key)
        XCTAssertEqual(hub.isLiked(key), true)

        hub.forget(.spotify)

        XCTAssertNil(hub.isLiked(key))
    }
}

/// Lookup answers in order: each says whether the song is liked and whether it waits to be let
/// go. After the list, "liked" at once.
private final class LookupAnswers: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [(isSaved: Bool, waits: Bool)]

    init(_ answers: [(isSaved: Bool, waits: Bool)] = [(false, true)]) {
        self.answers = answers
    }

    func next() -> (isSaved: Bool, waits: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return answers.isEmpty ? (true, false) : answers.removeFirst()
    }
}

/// The order a test's likes and unlikes reached the service.
private final class WriteLog: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []

    var entries: [String] {
        lock.lock()
        defer { lock.unlock() }
        return log
    }

    func append(_ entry: String) {
        lock.lock()
        log.append(entry)
        lock.unlock()
    }
}
