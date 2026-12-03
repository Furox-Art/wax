import XCTest

@testable import Spotiglass

/// Screenshot mode's Apple Music stand-in (#805). Before it, screenshot mode had Spotify's
/// stand-in only: the switcher listed one service, so ⌃1 / ⌃2 had nowhere to go, and Spotify's
/// queue has no Remove (#628), so the latency probe could time neither.
@MainActor
final class ScreenshotAppleMusicTests: XCTestCase {
    private let deviceID = AppleMusicPlaybackProvider.deviceID

    // MARK: - The switcher

    func testScreenshotModeListsBothServicesAndSwitchesWithoutAnAccount() {
        let store = MusicServiceStore.screenshotMode(
            storage: InMemoryMusicServiceSelectionStorage(), appleMusicStandIn: true)

        XCTAssertEqual(store.orderedServices, [.appleMusic, .spotify], "⌃1 is Apple Music, ⌃2 Spotify")
        XCTAssertEqual(store.active, .spotify, "a run starts on Spotify, as before")
        XCTAssertTrue(store.activate(.appleMusic))
        XCTAssertEqual(store.active, .appleMusic)
        XCTAssertTrue(store.activate(.spotify))
        XCTAssertEqual(store.active, .spotify)
    }

    /// `--with-apple-music` runs the real Apple Music: it is added through "Add a service…", as
    /// before, so no capture starts on a MusicKit permission prompt.
    func testTheRealAppleMusicIsLeftToAddAServiceAsBefore() {
        let store = MusicServiceStore.screenshotMode(
            storage: InMemoryMusicServiceSelectionStorage(), appleMusicStandIn: false)

        XCTAssertEqual(store.orderedServices, [.spotify])
        XCTAssertEqual(store.addableServices, [.appleMusic])
    }

    func testTheStandInIsAuthorizedAndCanPlayWithoutAnAccount() async {
        let session = AppleMusicSession(authorization: ScreenshotAppleMusicAuthorization())

        await session.refresh()

        XCTAssertEqual(session.state, .authorized)
        XCTAssertEqual(session.canPlayCatalogContent, true)
    }

    // MARK: - The library and the player

    func testTheLibraryListsThePlaylistsThePlayerPlays() async throws {
        let library = ScreenshotAppleMusicLibrary()
        let playlists = try await library.currentUserPlaylists(limit: 50)
        XCTAssertEqual(playlists.map(\.id), ScreenshotAppleMusic.playlists.map(\.id))
        let profile = try await library.currentUserProfile()
        XCTAssertEqual(profile.id, ScreenshotAppleMusic.userID)

        let h = try await playing(radio: library)
        let listed = try await library.playlistTracks(
            playlistID: ScreenshotAppleMusic.radioPlaylistID, limit: 100, maxPages: 1)
        let listedURIs = listed.compactMap { item -> String? in
            guard case .track(let track) = item.content else { return nil }
            return track.uri
        }
        XCTAssertEqual(
            [h.player.readState().current?.uri].compactMap { $0 } + h.player.readUpcoming().map(\.uri),
            listedURIs,
            "the queue is the playlist the sidebar lists, in its order"
        )
        XCTAssertEqual(h.player.readState().current?.name, listed.first.flatMap(Self.title))
    }

    /// What the probe's `queue.remove` step does, try by try: the queue offers Remove, and each
    /// removal leaves the panel one row shorter. The panel lists at most 20 songs, so the radio
    /// playlist has to fit in it, or a removal brings the 21st song up and no row leaves; and
    /// it needs a song left for each of the probe's 8 tries.
    func testEveryRemovalLeavesThePanelOneRowShorterForAllOfTheProbesTries() async throws {
        let h = try await playing(radio: ScreenshotAppleMusicLibrary())
        XCTAssertTrue(h.queue.canEditQueue, "the queue offers Remove")
        XCTAssertLessThan(h.queue.upcomingItems.count, h.queue.maxUpcomingItems)

        var receipts: [QueueRemovalReceipt] = []
        for attempt in 1...8 {
            let before = h.queue.upcomingItems
            let first = try XCTUnwrap(before.first, "a song left to remove on try \(attempt)")
            let receipt = await h.queue.removeItems(withIDs: [first.id])
            receipts.append(try XCTUnwrap(receipt))
            XCTAssertEqual(h.queue.upcomingItems.count, before.count - 1, "try \(attempt)")
            XCTAssertEqual(h.queue.upcomingItems.map(\.uri), before.dropFirst().map(\.uri), "try \(attempt)")
            XCTAssertEqual(h.player.readUpcoming().map(\.uri), before.dropFirst().map(\.uri), "try \(attempt)")
        }

        let removedLast = try XCTUnwrap(receipts.last)
        await h.queue.undoRemoval(removedLast)
        XCTAssertEqual(h.queue.upcomingItems.first?.uri, removedLast.tracks.first?.uri, "Undo puts it back")
    }

    /// The stand-in plays nothing, but its clock runs: a song that has played to its end gives way
    /// to the next, as Apple's player does, instead of the bar running on past the song's length;
    /// and resuming a song that plays already doesn't put its clock back.
    func testASongThatPlayedToItsEndGivesWayToTheNext() async throws {
        var clock = Date(timeIntervalSince1970: 0)
        let player = ScreenshotAppleMusicPlayer(now: { clock })
        try await player.play(.playlist(id: ScreenshotAppleMusic.radioPlaylistID), isCurrent: { true })
        let songs = try XCTUnwrap(ScreenshotAppleMusic.playlists.first?.tracks)
        let first = songs[0].durationMilliseconds

        clock += 10
        try await player.resume()
        XCTAssertEqual(player.readState().positionMilliseconds, 10_000, "resuming while playing keeps the clock")

        clock += Double(first) / 1000 - 10 + 5
        let state = player.readState()
        XCTAssertEqual(state.current?.uri, songs[1].uri, "the next song is on")
        XCTAssertEqual(state.positionMilliseconds, 5_000, "5 s into it")
        XCTAssertEqual(player.readUpcoming().first?.uri, songs[2].uri)

        let rest = songs.dropFirst().reduce(0) { $0 + $1.durationMilliseconds }
        clock += Double(rest) / 1000
        let end = player.readState()
        XCTAssertEqual(end.current?.uri, songs.last?.uri, "the last song stays on")
        XCTAssertEqual(end.status, AppleMusicPlayerState.Status.paused, "and stops at its end")
        XCTAssertEqual(end.positionMilliseconds, songs.last?.durationMilliseconds)
    }

    /// A pause after a song's end that no read has seen yet pauses the next song, not the ended one
    /// past its length.
    func testAPauseAfterASongsEndPausesTheNextSong() async throws {
        var clock = Date(timeIntervalSince1970: 0)
        let player = ScreenshotAppleMusicPlayer(now: { clock })
        try await player.play(.playlist(id: ScreenshotAppleMusic.radioPlaylistID), isCurrent: { true })
        let songs = try XCTUnwrap(ScreenshotAppleMusic.playlists.first?.tracks)

        clock += Double(songs[0].durationMilliseconds) / 1000 + 7
        player.pause()
        clock += 60

        let state = player.readState()
        XCTAssertEqual(state.current?.uri, songs[1].uri)
        XCTAssertEqual(state.status, AppleMusicPlayerState.Status.paused)
        XCTAssertEqual(state.positionMilliseconds, 7_000, "paused 7 s into it, however long the pause")
    }

    /// The rest of the library a capture can open: Liked Songs, recently played and search read
    /// from the sample; artist and album pages, which the stand-in has no data for, come back
    /// empty or as an unsupported page instead of reaching Apple.
    func testTheRestOfTheLibraryAnswersFromTheSample() async throws {
        let library = ScreenshotAppleMusicLibrary()
        let all = ScreenshotAppleMusic.tracks

        let saved = try await library.currentUserSavedTracks(limit: 5, maxPages: nil)
        XCTAssertEqual(saved.tracks.count, 5)
        XCTAssertEqual(saved.totalAvailable, all.count)
        let recent = try await library.recentlyPlayedTracks(limit: 3, cacheMode: .freshOnly)
        XCTAssertEqual(recent.map(\.uri), all.prefix(3).map(\.uri))

        let byArtist = try await library.search(query: "beach", limit: 10)
        XCTAssertEqual(byArtist.tracks.map(\.name), ["Space Song"])
        let byTitle = try await library.search(query: "DREAMS", limit: 10)
        XCTAssertEqual(byTitle.tracks.map(\.artists), [["Fleetwood Mac"]])

        let unknown = try await library.playlistTracks(playlistID: "p.nope", limit: 10, maxPages: 1)
        XCTAssertTrue(unknown.isEmpty)
        do {
            _ = try await library.artistCached(id: "a.1", cacheMode: .freshOnly)
            XCTFail("the stand-in has no artist pages")
        } catch {}
        let albums = try await library.artistAlbumsCached(
            id: "a.1", includeGroups: [.album], limit: 5, cacheMode: .freshOnly)
        XCTAssertTrue(albums.value.isEmpty)
        let page = try await library.artistAlbumsPage(
            id: "a.1", includeGroups: [.album], limit: 5, offset: 0, nextURL: nil, cacheMode: .freshOnly)
        XCTAssertTrue(page.items.isEmpty)
        let albumTracks = try await library.albumTracks(albumID: "l.1", market: nil, limit: 5)
        XCTAssertTrue(albumTracks.isEmpty)

        let access = ScreenshotAppleMusicAuthorization()
        let requested = await access.requestAuthorization()
        XCTAssertEqual(requested, .authorized)
        let signedIn = await access.isSignedInToMusic()
        XCTAssertEqual(signedIn, true)
    }

    /// The player's commands, as the session sends them: the stand-in follows them at once.
    func testThePlayerFollowsEveryCommand() async throws {
        var clock = Date(timeIntervalSince1970: 0)
        let player = ScreenshotAppleMusicPlayer(now: { clock })
        let songs = ScreenshotAppleMusic.tracks
        XCTAssertTrue(player.isAuthorized())
        XCTAssertEqual(player.readState().status, AppleMusicPlayerState.Status.stopped, "nothing played yet")
        XCTAssertTrue(player.readUpcoming().isEmpty)
        XCTAssertTrue(player.removeUpcoming(at: [0]).positions.isEmpty)

        try await player.play(.items(uris: songs.prefix(4).map(\.uri), startURI: songs[1].uri), isCurrent: { true })
        XCTAssertEqual(player.readState().current?.uri, songs[1].uri, "starts at the song asked for")

        try await player.skipToNext()
        XCTAssertEqual(player.readState().current?.uri, songs[2].uri)
        clock += 10
        try await player.skipToPrevious()
        XCTAssertEqual(player.readState().current?.uri, songs[2].uri, "10 s in, Previous starts the song again")
        XCTAssertEqual(player.readState().positionMilliseconds, 0)
        try await player.skipToPrevious()
        XCTAssertEqual(player.readState().current?.uri, songs[1].uri, "at its start, Previous goes back a song")

        player.seek(toMilliseconds: 42_000)
        clock += 1
        XCTAssertEqual(player.readState().positionMilliseconds, 43_000)
        player.stop()
        clock += 30
        XCTAssertEqual(player.readState().status, AppleMusicPlayerState.Status.paused)
        XCTAssertEqual(player.readState().positionMilliseconds, 43_000)

        player.setShuffle(true)
        player.setRepeat(.track)
        XCTAssertTrue(player.readState().shuffle)
        XCTAssertEqual(player.readState().repeatMode, .track)

        try await player.enqueue(uri: songs[10].uri, isCurrent: { true })
        try await player.append(uri: "applemusic:song:i.elsewhere", isCurrent: { true })
        XCTAssertEqual(player.readUpcoming().first?.uri, songs[10].uri, "Play Next goes right after the song on now")
        XCTAssertEqual(player.readUpcoming().last?.name, "applemusic:song:i.elsewhere", "a song not in the sample")
        let ended = { false }
        do {
            try await player.enqueue(uri: songs[11].uri, isCurrent: ended)
            XCTFail("an add from a session that ended leaves the queue alone")
        } catch {}
        do {
            try await player.append(uri: songs[11].uri, isCurrent: ended)
            XCTFail("an add from a session that ended leaves the queue alone")
        } catch {}
        do {
            try await player.play(.album(id: "l.1"), isCurrent: { true })
            XCTFail("the sample has no albums to play")
        } catch {}
        do {
            try await player.play(.playlist(id: ScreenshotAppleMusic.radioPlaylistID), isCurrent: ended)
            XCTFail("a play from a session that ended doesn't start")
        } catch {}
        XCTAssertEqual(player.readState().current?.uri, songs[1].uri, "and none of them changed the queue")
    }

    /// Undo puts the songs back one at a time; once the session ended, the rest stay out, and a
    /// receipt it doesn't know is refused.
    func testUndoStopsOnceTheSessionEnded() async throws {
        let player = ScreenshotAppleMusicPlayer()
        try await player.play(.playlist(id: ScreenshotAppleMusic.radioPlaylistID), isCurrent: { true })
        let before = player.readUpcoming().map(\.uri)
        let receipt = player.removeUpcoming(at: [0, 1])

        var asked = 0
        try await player.restoreUpcoming(
            receipt,
            isCurrent: {
                asked += 1
                return asked == 1
            })
        XCTAssertEqual(player.readUpcoming().count, before.count - 1, "the first went back, the second stayed out")
        XCTAssertEqual(player.readUpcoming().first?.uri, before[0])

        do {
            try await player.restoreUpcoming(receipt, isCurrent: { true })
            XCTFail("a receipt is used once")
        } catch {}
    }

    /// The stand-in tells the app when the song on now has played to its end, as MusicKit's
    /// player does, so the bar moves on without waiting for its next read.
    func testTheEndOfASongIsAnnounced() async throws {
        // Only the wait for a song that is at its end returns; the one for a song with minutes
        // left holds until a seek replaces it.
        let player = ScreenshotAppleMusicPlayer(sleep: { wait in
            if wait > .seconds(1) { try await Task.sleep(for: .seconds(3600)) }
        })
        let announced = expectation(description: "the song's end is announced")
        announced.assertForOverFulfill = false
        player.onPlayerChange = { announced.fulfill() }
        try await player.play(.playlist(id: ScreenshotAppleMusic.radioPlaylistID), isCurrent: { true })
        let first = try XCTUnwrap(player.readState().current)

        player.seek(toMilliseconds: first.durationMilliseconds)

        await fulfillment(of: [announced], timeout: 5)
        XCTAssertNotEqual(player.readState().current?.uri, first.uri)
    }

    // MARK: - Helpers

    private struct Harness {
        let player: ScreenshotAppleMusicPlayer
        let queue: QueueViewModel
    }

    /// The stand-in playing the radio playlist, as the probe starts it, with the queue open.
    private func playing(radio library: ScreenshotAppleMusicLibrary) async throws -> Harness {
        let player = ScreenshotAppleMusicPlayer()
        let provider = AppleMusicPlaybackProvider(player: player)
        let session = PlaybackSessionViewModel(provider: provider)
        session.deviceID = deviceID
        session.setActivePlaybackDeviceID(deviceID)
        let queue = QueueViewModel(provider: provider, playbackSession: session)
        let uri = "\(AppleMusicItemMapping.uriScheme):playlist:\(ScreenshotAppleMusic.radioPlaylistID)"
        try await provider.play(.context(uri: uri), deviceID: deviceID)
        await session.syncTransportFromSpotify()
        queue.isPanelVisible = true
        await queue.requestQueueRefresh(trigger: .event, allowsHiddenPanel: false)
        return Harness(player: player, queue: queue)
    }

    private static func title(_ item: MusicPlaylistTrackItem) -> String? {
        guard case .track(let track) = item.content else { return nil }
        return track.name
    }
}
