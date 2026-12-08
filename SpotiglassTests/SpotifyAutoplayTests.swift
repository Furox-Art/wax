import XCTest

@testable import Spotiglass

/// Autoplay on Spotify (#617): a queue that behaves like Spotify's (songs added go after the
/// songs queued by hand but before the rest of the album or playlist), sessions through it, and
/// the source built from search and the listener's own playlists.
@MainActor
final class SpotifyAutoplayTests: XCTestCase {
    // MARK: - Sessions on Spotify's queue

    /// An album plays, I queue two songs by hand partway through, Autoplay is on. Nothing is
    /// added while the album or my songs are still ahead, so the album plays to its end in
    /// order with my songs where Spotify put them. After that every song is new, never one
    /// heard before, and the queue never runs dry over a long session.
    func testAnAlbumPlaysToItsEndThenAutoplayKeepsGoingWithNewSongs() async throws {
        let h = makeHarness()
        let album = (1...6).map { Self.track("album-\($0)", artist: "Seed Artist") }
        h.queue.play(album)
        try await h.notePlaying()
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        XCTAssertEqual(h.queue.appended, [], "the rest of the album is ahead: nothing is added")

        try await h.next()
        h.queue.queueByHand([Self.track("mine-1", artist: "Own Pick"), Self.track("mine-2", artist: "Own Pick")])
        var played = ["spotify:track:album-1", "spotify:track:album-2"]
        for _ in 0..<40 {
            try await h.next()
            let now = try XCTUnwrap(h.queue.current?.uri)
            XCTAssertFalse(played.contains(now), "\(now) played twice")
            played.append(now)
        }

        XCTAssertEqual(
            Array(played.prefix(8)),
            ["album-1", "album-2", "mine-1", "mine-2", "album-3", "album-4", "album-5", "album-6"].map {
                "spotify:track:\($0)"
            },
            "my songs and the album play as Spotify queued them, with nothing of Autoplay's in between"
        )
        XCTAssertTrue(played.dropFirst(8).allSatisfy { $0.contains(":new-") }, "only new songs after the album")
        XCTAssertEqual(h.queue.appended.count, 35, "one song added per new song from the album's last one on")
        XCTAssertEqual(h.queue.addsAheadOfOtherSongs, 0, "no add landed ahead of a song already queued")
        XCTAssertEqual(h.autoplay.status, .on)
    }

    /// A playlist whose last items are podcast episodes: while they are ahead nothing is added,
    /// or Spotify would play the song before them.
    func testEpisodesLeftInThePlaylistCountAsAhead() async throws {
        let h = makeHarness()
        h.queue.play(
            [Self.track("song-1", artist: "Seed Artist"), Self.track("song-2", artist: "Seed Artist")], episodesAfter: 2
        )
        try await h.notePlaying()
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        try await h.next()

        XCTAssertEqual(h.queue.current?.uri, "spotify:track:song-2")
        XCTAssertEqual(h.queue.appended, [], "two episodes are still ahead: nothing is added")
        XCTAssertEqual(h.queue.addsAheadOfOtherSongs, 0)
    }

    /// Spotify's own Autoplay (#781), an account setting that is on by default, lists its own
    /// suggestions in the queue the Web API reports, with nothing that tells them apart from
    /// songs the listener queued. At the end of an album something is always ahead, so Wax's
    /// Autoplay adds nothing and Spotify's songs play. The help text says so in every language.
    func testWhileSpotifysOwnAutoplayIsOnItsSongsComeAfterTheQueue() async throws {
        let h = makeHarness()
        h.queue.spotifyOwnAutoplay = (1...10).map { Self.track("radio-\($0)", artist: "Spotify Pick") }
        h.queue.play((1...3).map { Self.track("album-\($0)", artist: "Seed Artist") })
        try await h.notePlaying()
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        for _ in 0..<5 { try await h.next() }

        XCTAssertEqual(h.queue.current?.uri, "spotify:track:radio-3", "Spotify's own suggestions play after the album")
        XCTAssertEqual(h.queue.appended, [], "Spotify's songs are always ahead, so Wax adds none")
        XCTAssertEqual(h.autoplay.status, .on)

        let settingsWords = [
            "en": "Spotify’s own settings", "de": "Einstellungen von Spotify", "es": "ajustes de Spotify",
        ]
        for key in ["queue.autoplay.help.off.spotify", "queue.autoplay.help.on.spotify"] {
            for (language, words) in settingsWords {
                let text = SpotiglassL10n.string(key, locale: Locale(identifier: language))
                XCTAssertTrue(text.contains(words), "\(key) [\(language)] says Spotify's Autoplay takes over: \(text)")
            }
        }
    }

    /// Spotify's queue read lags the song change: on the album's last song it still lists that
    /// song ahead. It is the one playing, so a song is still added and playback goes on.
    func testAQueueReadFromBeforeTheSongChangeStillAddsOnTheLastSong() async throws {
        let h = makeHarness()
        h.queue.play([Self.track("album-1", artist: "Seed Artist"), Self.track("album-2", artist: "Seed Artist")])
        try await h.notePlaying()
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        XCTAssertEqual(h.queue.appended, [])

        h.queue.staleReads = 1
        try await h.next()

        XCTAssertEqual(h.queue.current?.uri, "spotify:track:album-2")
        XCTAssertEqual(h.queue.appended.count, 1, "the last song plays: one song is added after it")
        XCTAssertEqual(h.queue.addsAheadOfOtherSongs, 0)
    }

    /// I queue the album's last song again by hand to hear it twice (#777). The copy I queued is
    /// ahead, also when Spotify's answer right after the change still lists it first, so nothing
    /// is added before the album's copy. Once that copy starts, the next song goes in after it.
    func testASongIQueuedAgainOnPurposeStillCountsAsAhead() async throws {
        let h = makeHarness()
        let last = Self.track("album-2", artist: "Seed Artist")
        h.queue.play([Self.track("album-1", artist: "Seed Artist"), last])
        try await h.notePlaying()
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        h.queue.queueByHand([last])

        h.queue.staleReads = 1
        try await h.next()
        XCTAssertEqual(h.queue.current?.uri, "spotify:track:album-2")
        XCTAssertEqual(h.queue.appended, [], "the album's copy of the song is still ahead: a lagging read adds nothing")

        h.queue.staleReads = 1
        try await h.next()
        XCTAssertEqual(h.queue.current?.uri, "spotify:track:album-2", "my repeat plays")
        XCTAssertEqual(h.queue.appended.count, 1, "the repeat is the last song: one song is added after it")
        XCTAssertEqual(h.queue.addsAheadOfOtherSongs, 0, "nothing played before my repeat")

        try await h.next()
        XCTAssertTrue(h.queue.current?.uri.contains(":new-") ?? false, "Autoplay's song follows the repeat")
    }

    /// A song I queued again counts as ahead with a current queue answer: Autoplay doesn't add,
    /// and seeking within the song changes nothing.
    func testACurrentAnswerCountsTheSameSongQueuedAgainAsAhead() async throws {
        let h = makeHarness()
        let song = Self.track("only", artist: "Seed Artist")
        h.queue.play([song])
        h.queue.queueByHand([song])
        try await h.notePlaying()
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        XCTAssertEqual(h.queue.appended, [], "my second play of the song is ahead")

        try await h.notePlaying(at: 120_000)
        try await h.notePlaying(at: 90_000)
        XCTAssertEqual(h.queue.appended, [], "a seek back is no new song")
    }

    /// I queue the album's last song twice by hand, so it plays three times in a row. Each copy
    /// that starts leaves the ones after it ahead, so nothing goes in before the album's copy,
    /// and one song goes in after it.
    func testSongsQueuedAgainTwiceInARowAllCountAsAhead() async throws {
        let h = makeHarness()
        let last = Self.track("album-2", artist: "Seed Artist")
        h.queue.play([Self.track("album-1", artist: "Seed Artist"), last])
        try await h.notePlaying()
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        h.queue.queueByHand([last, last])

        try await h.next()
        try await h.next()
        XCTAssertEqual(h.queue.current?.uri, "spotify:track:album-2")
        XCTAssertEqual(h.queue.appended, [], "the album's copy is still ahead after my second one starts")

        try await h.next()
        XCTAssertEqual(h.queue.appended.count, 1, "the album's copy is the last song: one song goes in after it")
        XCTAssertEqual(h.queue.addsAheadOfOtherSongs, 0, "nothing played before any of my repeats")
    }

    /// I queue the album's last song again while my first repeat of it plays. Autoplay heard the
    /// add, so when the album's copy is all that's left after my second repeat starts, it still
    /// counts as ahead and nothing goes in before it.
    func testACopyIQueueWhileAnEarlierCopyPlaysCountsAsAhead() async throws {
        let h = makeHarness()
        let last = Self.track("album-2", artist: "Seed Artist")
        h.queue.play([Self.track("album-1", artist: "Seed Artist"), last])
        try await h.notePlaying()
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        try await h.queueByHand(last)

        try await h.next()
        try await h.queueByHand(last)
        try await h.next()
        XCTAssertEqual(h.queue.appended, [], "the album's copy is still ahead after my second repeat starts")

        try await h.next()
        XCTAssertEqual(h.queue.appended.count, 1, "the album's copy is the last song: one song goes in after it")
        XCTAssertEqual(h.queue.addsAheadOfOtherSongs, 0, "nothing played before any of my repeats")
    }

    /// The album's last song, queued again in the app, plays as my repeat; then I queue it once
    /// more from my phone while Wax plays (#930). The app never heard of that add, but Wax's
    /// player lists it next when the copy before it starts, so with a current queue answer
    /// nothing goes in before the album's copy.
    func testACopyIQueueFromMyPhoneWhileWaxPlaysCountsAsAhead() async throws {
        let h = makeHarness()
        let last = Self.track("album-2", artist: "Seed Artist")
        h.queue.play([Self.track("album-1", artist: "Seed Artist"), last])
        try await h.notePlaying()
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        try await h.queueByHand(last)

        try await h.next()
        h.queue.queueByHand([last])
        try await h.next()
        XCTAssertEqual(h.queue.current?.uri, "spotify:track:album-2", "the copy from my phone plays")
        XCTAssertEqual(h.queue.appended, [], "the album's copy is still ahead: nothing goes in before it")

        try await h.next()
        XCTAssertEqual(h.queue.appended.count, 1, "the album's copy is the last song: one song goes in after it")
        XCTAssertEqual(h.queue.addsAheadOfOtherSongs, 0, "nothing played before any of my repeats")
    }

    /// The same, with Spotify's answers lagging right after each copy starts: the read still
    /// lists the copy that just started. Nothing goes in before the album's copy, and once that
    /// copy is the last song a lagging read doesn't stop Autoplay (#930).
    func testALaggingAnswerAfterACopyFromMyPhoneStartsStillAddsOnTheLastSong() async throws {
        let h = makeHarness()
        let last = Self.track("album-2", artist: "Seed Artist")
        h.queue.play([Self.track("album-1", artist: "Seed Artist"), last])
        try await h.notePlaying()
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        try await h.queueByHand(last)

        try await h.next()
        h.queue.queueByHand([last])
        h.queue.staleReads = 1
        try await h.next()
        XCTAssertEqual(h.queue.appended, [], "the album's copy is still ahead: a lagging read adds nothing")

        h.queue.staleReads = 1
        try await h.next()
        XCTAssertEqual(h.queue.appended.count, 1, "the album's copy is the last song: one song goes in after it")
        XCTAssertEqual(h.queue.addsAheadOfOtherSongs, 0, "nothing played before any of my repeats")
    }

    /// While my repeat of the album's last song plays, I queue a live edition of it in the app
    /// (#930). The app only knows the link I added, but Wax's player lists the edition by title
    /// and artist, so it counts as a copy and nothing goes in before the album's copy.
    func testAnotherEditionIQueueInWaxCountsAsAhead() async throws {
        let h = makeHarness()
        let last = Self.track("album-2", artist: "Seed Artist")
        let live = MusicTrack(
            id: "album-2-live", name: "album-2 (Live)", artists: ["Seed Artist"], albumArtworkURL: nil,
            durationMilliseconds: 240_000, isExplicit: false, isPlayable: true, linkedFromID: nil,
            uri: "spotify:track:album-2-live")
        h.queue.play([Self.track("album-1", artist: "Seed Artist"), last])
        try await h.notePlaying()
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        try await h.queueByHand(last)

        try await h.next()
        try await h.queueByHand(live)
        try await h.next()
        XCTAssertEqual(h.queue.current?.uri, "spotify:track:album-2-live", "the live edition plays")
        XCTAssertEqual(h.queue.appended, [], "the album's copy is still ahead: nothing goes in before it")

        try await h.next()
        XCTAssertEqual(h.queue.appended.count, 1, "the album's copy is the last song: one song goes in after it")
        XCTAssertEqual(h.queue.addsAheadOfOtherSongs, 0, "nothing played before the album's copy")
    }

    /// My phone plays and Wax follows it (#930). I queue the album's last song again in Wax, and
    /// while that repeat plays I queue it once more on my phone, then a live edition in Wax.
    /// Wax reads the queue near the end of each copy, so the copies count when the next one
    /// starts: nothing goes in before the album's copy, also with lagging answers, and one song
    /// goes in after it.
    func testCopiesQueuedWhileMyPhonePlaysCountWhenTheNextOneStarts() async throws {
        let h = makeHarness()
        let last = Self.track("album-2", artist: "Seed Artist")
        let live = MusicTrack(
            id: "album-2-live", name: "album-2 (Live)", artists: ["Seed Artist"], albumArtworkURL: nil,
            durationMilliseconds: 200_000, isExplicit: false, isPlayable: true, linkedFromID: nil,
            uri: "spotify:track:album-2-live")
        h.queue.play([Self.track("album-1", artist: "Seed Artist"), last])
        try await h.notePlayingOnMyPhone()
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        try await h.queueByHand(last)

        try await h.nextOnMyPhone()
        h.queue.queueByHand([last])
        try await h.nextOnMyPhone(lagging: true)
        XCTAssertEqual(h.queue.current?.uri, "spotify:track:album-2", "the copy from my phone plays")
        XCTAssertEqual(h.queue.appended, [], "the album's copy is still ahead: nothing goes in before it")

        try await h.queueByHand(live)
        try await h.nextOnMyPhone()
        XCTAssertEqual(h.queue.current?.uri, "spotify:track:album-2-live", "the live edition plays")
        XCTAssertEqual(h.queue.appended, [], "the album's copy is still ahead: nothing goes in before it")

        try await h.nextOnMyPhone(lagging: true)
        XCTAssertEqual(h.queue.appended.count, 1, "the album's copy is the last song: one song goes in after it")
        XCTAssertEqual(h.queue.addsAheadOfOtherSongs, 0, "nothing played before the album's copy")
    }

    /// I queue the copy on my phone in the last seconds of my repeat, after Wax's player last
    /// reported, so the list it reports when that copy starts is the same as before (#930).
    /// The report still counts: nothing goes in before the album's copy.
    func testACopyFromMyPhoneCountsWhenNoReportCameBetween() async throws {
        let h = makeHarness()
        let last = Self.track("album-2", artist: "Seed Artist")
        h.queue.play([Self.track("album-1", artist: "Seed Artist"), last])
        try await h.notePlaying()
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        try await h.queueByHand(last)

        try await h.next()
        h.clock.now = h.clock.now.advanced(by: .seconds(200))
        try await h.notePlaying(at: last.durationMilliseconds - 5000)
        h.queue.queueByHand([last])
        h.queue.advance()
        try await h.notePlaying()
        XCTAssertEqual(h.queue.appended, [], "the album's copy is still ahead: nothing goes in before it")

        try await h.next()
        XCTAssertEqual(h.queue.appended.count, 1, "the album's copy is the last song: one song goes in after it")
        XCTAssertEqual(h.queue.addsAheadOfOtherSongs, 0, "nothing played before any of my repeats")
    }

    /// My phone plays, and the read near the end of my repeat is slow: Spotify answers it after
    /// the album's copy started, before Wax read that it started (#930). That answer lists the
    /// copy no longer, and Autoplay still adds a song after the album's copy.
    func testASlowReadNearTheEndStillAddsAfterTheLastCopy() async throws {
        let h = makeHarness()
        let last = Self.track("album-2", artist: "Seed Artist")
        h.queue.play([Self.track("album-1", artist: "Seed Artist"), last])
        try await h.notePlayingOnMyPhone()
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        try await h.queueByHand(last)
        try await h.nextOnMyPhone()

        h.clock.now = h.clock.now.advanced(by: .seconds(200))
        h.queue.holdsNextRead = true
        await h.readOnMyPhone(at: last.durationMilliseconds - 10000)
        let recount = try XCTUnwrap(h.autoplay.recount, "the queue is read near the end of my repeat")
        h.queue.advance()
        h.queue.answerHeldRead()
        await recount.value
        try await h.notePlayingOnMyPhone()
        XCTAssertEqual(h.queue.appended.count, 1, "the album's copy is the last song: one song goes in after it")
        XCTAssertEqual(h.queue.addsAheadOfOtherSongs, 0, "nothing played before the album's copy")
    }

    /// Spotify's player may not report anything while a song just plays. The copy I queued
    /// starting a song's length after the last report is still the song starting again, so a
    /// song goes in after my repeat.
    func testMyRepeatStartingCountsWithoutAReportWhileTheSongPlayed() async throws {
        let h = makeHarness()
        let song = Self.track("only", artist: "Seed Artist")
        h.queue.play([song])
        h.queue.queueByHand([song])
        try await h.notePlaying()
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        XCTAssertEqual(h.queue.appended, [])
        let lastReport = try XCTUnwrap(h.session.progressAnchor)

        h.queue.advance()
        h.autoplay.positionReported(
            PlaybackProgressAnchor(
                positionMilliseconds: 0, anchorDate: lastReport.anchorDate.addingTimeInterval(200),
                durationMilliseconds: song.durationMilliseconds, isAdvancing: true))
        await h.autoplay.settle()
        XCTAssertEqual(h.queue.appended.count, 1, "my repeat is the last song: one song goes in after it")
    }

    /// Turning Autoplay off stops the adds and leaves what it queued.
    func testTurningOffStopsAddingOnSpotify() async throws {
        let h = makeHarness()
        h.queue.play([Self.track("only", artist: "Seed Artist")])
        try await h.notePlaying()
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        XCTAssertEqual(h.queue.appended.count, 1)

        h.autoplay.setEnabled(false)
        try await h.next()
        try await h.next()
        XCTAssertEqual(h.queue.appended.count, 1)
    }

    // MARK: - The source

    /// Artists that share my playlists with the artist playing are suggested, the one sharing
    /// the most first, ahead of the same artist's own songs; songs a search finds where the
    /// artist only features are left out.
    func testPlaylistNeighboursLeadAndSearchKeepsOnlySongsTheArtistLeads() async throws {
        let catalog = SampleSpotifyAutoplayCatalog()
        catalog.playlists = [
            [Self.track("p1-a", artist: "Seed Artist"), Self.track("p1-b", artist: "Close Friend")],
            [
                Self.track("p2-a", artist: "Seed Artist"), Self.track("p2-b", artist: "Close Friend"),
                Self.track("p2-c", artist: "Distant"),
            ],
            [Self.track("p3-a", artist: "Unrelated")],
        ]
        catalog.searchResults["Close Friend"] = [
            Self.track("cf-hit", artist: "Close Friend"),
            Self.track("cf-feature", artists: ["Someone Else", "Close Friend"]),
        ]
        let source = SpotifyAutoplaySource(catalog: catalog)

        let candidates = try await source.candidates(for: [
            QueueAutoplaySeed(track: Self.track("seed", artist: "Seed Artist"))
        ])
        let ordered = QueueAutoplayRanking.ordered(candidates, excluded: []).map(\.id)

        XCTAssertFalse(ordered.contains("cf-feature"), "the artist only features on it")
        XCTAssertFalse(ordered.contains("p3-a"), "an artist in none of the seed artist's playlists")
        XCTAssertEqual(Array(ordered.prefix(2)), ["cf-hit", "p1-b"], "the artist sharing most playlists leads")
        XCTAssertLessThan(
            try XCTUnwrap(ordered.firstIndex(of: "p2-b")),
            try XCTUnwrap(ordered.firstIndex(of: "p1-a")),
            "a neighbour's songs come before the same artist's own"
        )
    }

    /// A long session stays inside Spotify's rate limits: each artist is searched once, at
    /// most three new searches per look, and the playlists are read from disk once.
    func testEachArtistIsSearchedOnceAndAtMostThreePerLook() async throws {
        let catalog = SampleSpotifyAutoplayCatalog()
        let artists = (1...8).map { "Artist \($0)" }
        catalog.playlists = [artists.enumerated().map { Self.track("p-\($0.offset)", artist: $0.element) }]
        let source = SpotifyAutoplaySource(catalog: catalog)
        let seeds = [QueueAutoplaySeed(track: Self.track("seed", artist: "Artist 1"))]

        _ = try await source.candidates(for: seeds)
        XCTAssertEqual(catalog.searches.count, 3)
        for _ in 0..<20 { _ = try await source.candidates(for: seeds) }
        XCTAssertEqual(catalog.searches.count, Set(catalog.searches).count, "an artist was searched twice")
        XCTAssertEqual(catalog.searches.count, 7, "the seed artist and its six playlist neighbours")
        XCTAssertEqual(catalog.playlistReads, 1)
    }

    /// Spotify answers 429: searches pause, the songs from my playlists still come, and
    /// searches resume once the pause is over.
    func testARateLimitPausesSearchesButKeepsSuggestingFromPlaylists() async throws {
        let catalog = SampleSpotifyAutoplayCatalog()
        catalog.playlists = [[Self.track("p-seed", artist: "Seed Artist"), Self.track("p-friend", artist: "Friend")]]
        catalog.searchErrors = [SpotifyAPIError.rateLimited(retryAfter: 120)]
        var clock = ContinuousClock.now
        let source = SpotifyAutoplaySource(catalog: catalog, now: { clock })
        let seeds = [QueueAutoplaySeed(track: Self.track("seed", artist: "Seed Artist"))]

        let first = try await source.candidates(for: seeds)
        XCTAssertEqual(Set(first.map(\.track.id)), ["p-seed", "p-friend"])
        XCTAssertEqual(catalog.searches.count, 1)

        clock = clock.advanced(by: .seconds(60))
        _ = try await source.candidates(for: seeds)
        XCTAssertEqual(catalog.searches.count, 1, "still inside the Retry-After")

        clock = clock.advanced(by: .seconds(61))
        _ = try await source.candidates(for: seeds)
        XCTAssertEqual(catalog.searches.count, 3)
    }

    /// The control says what Spotify's Autoplay is built from and where its songs go.
    func testSpotifyTextSaysWhatAutoplayUsesAndWhereSongsGo() {
        XCTAssertEqual(QueueAutoplayStatusLine.key(for: .on, service: .spotify), "queue.autoplay.status.on.spotify")
        XCTAssertEqual(QueueAutoplayStatusLine.key(for: .on, service: .appleMusic), "queue.autoplay.status.on")
        XCTAssertEqual(
            QueueAutoplayButton.helpKey(isEnabled: false, service: .spotify), "queue.autoplay.help.off.spotify")
        XCTAssertEqual(QueueAutoplayButton.helpKey(isEnabled: true, service: .appleMusic), "queue.autoplay.help.on")
        for key in [
            "queue.autoplay.status.on.spotify", "queue.autoplay.help.off.spotify", "queue.autoplay.help.on.spotify",
        ] {
            XCTAssertNotEqual(SpotiglassL10n.string(key), key, "\(key) has no text")
        }
        XCTAssertNotEqual(
            SpotiglassL10n.string("queue.autoplay.help.off.spotify"), SpotiglassL10n.string("queue.autoplay.help.off"))
        XCTAssertEqual(QueueAutoplay.fillTarget(for: .spotify), 1)
    }

    // MARK: - The live reads

    /// The search asks for songs led by the artist, in my market, with any quote in the name
    /// taken out so it can't end the `artist:` filter early.
    func testLiveSearchAsksForTheArtistInMyMarket() async throws {
        let http = QueueHTTPClient([.json(#"{"tracks":{"items":[]}}"#)])
        let reads = SpotifyAutoplayReads(
            api: SpotifyAPIClient(tokenProvider: StaticSpotifyAccessTokenProvider(token: "token"), httpClient: http),
            cache: nil
        )

        let found = try await reads.autoplayTracks(byArtistNamed: #"The "Quoted" Band"#)

        XCTAssertEqual(found, [])
        XCTAssertEqual(
            http.requests.first?.url?.absoluteString,
            "https://api.spotify.com/v1/search?q=artist:%22The%20Quoted%20Band%22&type=track&limit=10&market=from_token"
        )
        let noPlaylists = await reads.autoplayLibraryPlaylists()
        XCTAssertEqual(noPlaylists, [], "without a cache folder there are no playlists, only search")
    }

    /// The playlists come from what the app keeps on disk; episodes and unreadable playlists
    /// are left out.
    func testLivePlaylistsAreTheOnesKeptOnDisk() async throws {
        let cache = try SpotifyLocalCache(rootDirectory: spotiglassTestsTemporaryDirectory())
        let song = Self.track("kept", artist: "Seed Artist")
        let episode = MusicEpisode(
            id: "ep", name: "Episode", showName: "Show", artworkURL: nil,
            durationMilliseconds: 1000, isPlayable: true, uri: "spotify:episode:ep"
        )
        try cache.savePlaylists([
            Self.summary("p.1", snapshot: "s1"),
            Self.summary("p.missing", snapshot: "s2"),
        ])
        try cache.saveTracks(
            [
                MusicPlaylistTrackItem(id: "0", content: .track(song)),
                MusicPlaylistTrackItem(id: "1", content: .episode(episode)),
            ],
            playlistID: "p.1",
            snapshotID: "s1"
        )
        let reads = SpotifyAutoplayReads(
            api: SpotifyAPIClient(
                tokenProvider: StaticSpotifyAccessTokenProvider(token: "token"), httpClient: QueueHTTPClient([])),
            cache: cache
        )

        let playlists = await reads.autoplayLibraryPlaylists()

        XCTAssertEqual(playlists, [[song]])
    }

    /// Without the playlist list on disk, the playlists "More from your library" collected stand in.
    func testLivePlaylistsFallBackToTheLibraryContinuation() async throws {
        let cache = try SpotifyLocalCache(rootDirectory: spotiglassTestsTemporaryDirectory())
        let song = Self.track("collected", artist: "Close Friend")
        try cache.saveLibraryContinuationIndex(
            LibraryContinuationLibrary(playlists: [LibraryContinuationPlaylist(id: "p.9", tracks: [song])])
        )
        let reads = SpotifyAutoplayReads(
            api: SpotifyAPIClient(
                tokenProvider: StaticSpotifyAccessTokenProvider(token: "token"), httpClient: QueueHTTPClient([])),
            cache: cache
        )

        let playlists = await reads.autoplayLibraryPlaylists()

        XCTAssertEqual(playlists, [[song]])
    }

    // MARK: - Wax in the background (#980)

    /// My phone plays an album and Wax only follows it, in the background. The session's own
    /// reads keep going, so Wax hears the phone reach the album's last song and Autoplay adds
    /// one after it.
    func testAutoplayAddsWhileMyPhonePlaysAndWaxIsInTheBackground() async throws {
        let h = makeHarness()
        h.queue.play((1...3).map { Self.track("album-\($0)", artist: "Seed Artist") })
        try await h.notePlayingOnMyPhone()
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        h.resignActive()

        try await h.nextOnMyPhoneReadInTheBackground()
        XCTAssertEqual(h.session.currentNowPlayingURI, "spotify:track:album-2")
        XCTAssertEqual(h.queue.appended, [], "the album's last song is still ahead")

        try await h.nextOnMyPhoneReadInTheBackground()
        XCTAssertEqual(h.session.currentNowPlayingURI, "spotify:track:album-3")
        XCTAssertEqual(h.queue.appended.count, 1, "the album's last song plays: one song goes in after it")
    }

    /// With Autoplay off nothing follows my phone from the background, so the reads stop there;
    /// turning Autoplay on in the background starts them again.
    func testReadsInTheBackgroundOnlyWhileAutoplayIsOn() async throws {
        let h = makeHarness()
        h.queue.play((1...3).map { Self.track("album-\($0)", artist: "Seed Artist") })
        try await h.notePlayingOnMyPhone()
        h.resignActive()
        XCTAssertNil(h.session.transportPollTask, "nothing follows my phone: no reads in the background")

        h.autoplay.setEnabled(true)
        XCTAssertNotNil(h.session.transportPollTask, "Autoplay follows my phone: reads start")
        try await h.nextOnMyPhoneReadInTheBackground()
        XCTAssertEqual(h.session.currentNowPlayingURI, "spotify:track:album-2")

        h.autoplay.setEnabled(false)
        XCTAssertNil(h.session.transportPollTask, "Autoplay off: the reads stop again")
    }

    /// I queued my song again on my phone, and Wax is in the background. Its reads come every
    /// 5 s there, so the first read of the copy can be 4 s into it, later than Wax's own player
    /// reports a copy starting. That is still my song starting again: the copy is the last song,
    /// so Autoplay adds one after it.
    func testMyRepeatStartingCountsWhenTheFirstBackgroundReadIsSecondsIntoIt() async throws {
        let h = makeHarness()
        let song = Self.track("only", artist: "Seed Artist")
        h.queue.play([song])
        h.queue.queueByHand([song])
        try await h.notePlayingOnMyPhone()
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        h.resignActive()
        XCTAssertEqual(h.queue.appended, [], "my repeat is still ahead")

        try await h.readMyPhoneInTheBackground(at: song.durationMilliseconds - 2000)
        h.queue.advance()
        try await h.readMyPhoneInTheBackground(at: 4000)
        XCTAssertEqual(h.queue.appended.count, 1, "my repeat is the last song: one song goes in after it")
    }

    /// The same with the reads backed off: two reads of my phone failed, so the first read of
    /// my repeat comes 11 s after the read before and finds it 10 s in, past the 6 s a read at
    /// the background pace can be late. That is still my song starting again (#1015).
    func testMyRepeatStartingCountsWhenTheReadsBackedOffAfterErrors() async throws {
        let h = makeHarness()
        let song = Self.track("only", artist: "Seed Artist")
        h.queue.play([song])
        h.queue.queueByHand([song])
        try await h.notePlayingOnMyPhone()
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        h.resignActive()

        try await h.readMyPhoneInTheBackground(at: song.durationMilliseconds - 2000)
        await h.failReadsOfMyPhoneInTheBackground(2)
        XCTAssertEqual(h.queue.appended, [], "my repeat is still ahead")
        h.queue.advance()
        try await h.readMyPhoneInTheBackground(at: 10000)
        XCTAssertEqual(h.queue.appended.count, 1, "my repeat is the last song: one song goes in after it")
    }

    /// With the reads at their normal pace, I seek back on my phone to 7 s into my song while a
    /// copy of it is still queued: no read gap makes that the song starting again, so Autoplay
    /// doesn't take my repeat as the last song (#1015).
    func testASeekBackSecondsInAtTheNormalPaceIsNoRestart() async throws {
        let h = makeHarness()
        let song = Self.track("only", artist: "Seed Artist")
        h.queue.play([song])
        h.queue.queueByHand([song])
        try await h.notePlayingOnMyPhone()
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        h.resignActive()

        try await h.readMyPhoneInTheBackground(at: 60000)
        try await h.readMyPhoneInTheBackground(at: 7000)
        XCTAssertEqual(h.queue.appended, [], "a seek back isn't my repeat starting: it is still ahead")
    }

    /// Wax is in the background and Spotify then plays nothing on my phone any more: once a read
    /// finds no device playing, the read loop stops when it wakes instead of reading for hours.
    func testReadsInTheBackgroundStopOnceNothingPlays() async throws {
        let h = makeHarness()
        h.queue.play((1...3).map { Self.track("album-\($0)", artist: "Seed Artist") })
        try await h.notePlayingOnMyPhone()
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        h.resignActive()
        let loop = try XCTUnwrap(h.session.transportPollTask, "Autoplay follows my phone: reads in the background")

        let armed = await h.playbackClock.waitForSleepers(1)
        XCTAssertTrue(armed, "the loop waits for its next read")
        h.api.snapshotResponses = Array(repeating: nil, count: 5)
        await h.session.syncTransportFromSpotify()
        XCTAssertFalse(h.session.shouldRunTransportPolling(), "nothing plays: no more reads in the background")

        h.playbackClock.advance(by: .seconds(30))
        await loop.value
    }

    /// With Wax in the background, the loop's read finds Wax's own player playing again, so the
    /// reads stop. A read asked for while that read was on its way still happens afterwards: the
    /// loop isn't cancelled in the middle of its own read.
    func testAReadAskedForDuringTheLastBackgroundReadStillHappens() async throws {
        let h = makeHarness()
        h.queue.play((1...3).map { Self.track("album-\($0)", artist: "Seed Artist") })
        try await h.notePlayingOnMyPhone()
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        h.resignActive()
        XCTAssertNotNil(h.session.transportPollTask, "Autoplay follows my phone: reads in the background")

        let wax = MusicPlaybackDevice(
            deviceID: "device-1", isActive: true, isRestricted: false, name: "Wax", type: "computer")
        let waxPlays = MusicPlaybackSnapshot(
            transport: MusicPlaybackTransport(shuffle: false, repeatMode: .off), activeDevice: wax,
            isPlaying: true, item: h.queue.current.map { .track($0) }, progressMilliseconds: 0)
        h.api.snapshotResponses = [waxPlays, waxPlays]
        let hold = MockCallHold()
        h.api.fetchPlayerSnapshotHold = hold
        let readsBefore = h.playerReads

        let armed = await h.playbackClock.waitForSleepers(1)
        XCTAssertTrue(armed, "the loop waits for its next read")
        h.playbackClock.advance(by: TransportPollScheduling.backgroundReadInterval)
        await hold.entered.wait()
        // Something else asks for a read while the loop's read is on its way: it queues behind it,
        // and the sync returns once that queued read has run (#1013). The task runs on the main
        // actor without suspending until the sync waits, so `asked` resumes the test only then.
        let asked = AsyncSignal()
        let queuedSync = Task {
            asked.signal()
            await h.session.syncTransportFromSpotify()
        }
        await asked.wait()
        hold.release()
        await queuedSync.value

        XCTAssertGreaterThanOrEqual(h.playerReads, readsBefore + 2, "the read queued behind the loop's read ran")
        XCTAssertFalse(h.session.isRemotePlaybackActive, "the read found Wax's own player playing")
        XCTAssertFalse(h.session.shouldRunTransportPolling(), "Wax's own player plays: no reads in the background")
    }

    /// Wax plays a song itself and is in the background, and I move playback to my phone from
    /// Spotify there. Wax's player only reports that it stopped, without saying where playback
    /// went: Wax reads once, finds my phone, and from there follows it in the background, so
    /// Autoplay adds after the album's last song on my phone (#1011).
    func testWaxFindsMyPhoneTakingOverFromItsOwnPlayerInTheBackground() async throws {
        let h = makeHarness()
        h.queue.play((1...3).map { Self.track("album-\($0)", artist: "Seed Artist") })
        try await h.notePlaying()
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        h.resignActive()
        XCTAssertNil(h.session.transportPollTask, "Wax's own player reports its state: no reads")
        // The read Wax's player starting asked for is done before the hand-over.
        await h.session.transportSyncSchedulerTask?.value
        let readsBefore = h.playerReads

        h.phoneTakesOverFromWax()
        let read = try XCTUnwrap(h.session.transportSyncSchedulerTask, "Wax's player stopped: a read is on its way")
        await read.value
        XCTAssertEqual(h.playerReads, readsBefore + 1, "one read")
        XCTAssertTrue(h.session.isRemotePlaybackActive, "the read found my phone playing")
        XCTAssertNotNil(h.session.transportPollTask, "Autoplay follows my phone: reads in the background")

        try await h.nextOnMyPhoneReadInTheBackground()
        XCTAssertEqual(h.queue.appended, [], "the album's last song is still ahead")
        try await h.nextOnMyPhoneReadInTheBackground()
        XCTAssertEqual(h.session.currentNowPlayingURI, "spotify:track:album-3")
        XCTAssertEqual(h.queue.appended.count, 1, "the album's last song plays on my phone: one song goes in after it")
    }

    /// The same hand-over, but Spotify doesn't name my phone yet when Wax's first read lands: Wax
    /// reads once more a moment later, finds my phone there and follows it (#1011).
    func testWaxReadsOnceMoreWhenSpotifyDoesNotNameMyPhoneYet() async throws {
        let h = makeHarness()
        h.queue.play((1...3).map { Self.track("album-\($0)", artist: "Seed Artist") })
        try await h.notePlaying()
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        h.resignActive()
        await h.session.transportSyncSchedulerTask?.value
        let readsBefore = h.playerReads

        h.phoneTakesOverFromWax(namedAfter: 1)
        await h.session.transportSyncSchedulerTask?.value
        XCTAssertEqual(h.playerReads, readsBefore + 1, "the first read")
        XCTAssertFalse(h.session.isRemotePlaybackActive, "Spotify doesn't name my phone yet")

        let followUp = try XCTUnwrap(h.session.handOverFollowUpReadTask)
        let armed = await h.playbackClock.waitForSleepers(1)
        XCTAssertTrue(armed, "Wax waits a moment before it reads again")
        h.playbackClock.advance(by: PlaybackSessionViewModel.handOverFollowUpReadDelay)
        await followUp.value
        XCTAssertEqual(h.playerReads, readsBefore + 2, "one more read")
        XCTAssertTrue(h.session.isRemotePlaybackActive, "the second read found my phone playing")
        XCTAssertNotNil(h.session.transportPollTask, "Autoplay follows my phone: reads in the background")
    }

    /// When the second read finds nothing playing either, Wax stops there: no third read.
    func testWaxReadsAtMostTwiceWhenNothingPlaysAfterItsPlayerStopped() async throws {
        let h = makeHarness()
        h.queue.play((1...3).map { Self.track("album-\($0)", artist: "Seed Artist") })
        try await h.notePlaying()
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        h.resignActive()
        await h.session.transportSyncSchedulerTask?.value
        let readsBefore = h.playerReads

        h.phoneTakesOverFromWax(namedAfter: 5)
        await h.session.transportSyncSchedulerTask?.value
        let followUp = try XCTUnwrap(h.session.handOverFollowUpReadTask)
        let armed = await h.playbackClock.waitForSleepers(1)
        XCTAssertTrue(armed, "Wax waits a moment before it reads again")
        h.playbackClock.advance(by: PlaybackSessionViewModel.handOverFollowUpReadDelay)
        await followUp.value
        XCTAssertEqual(h.playerReads, readsBefore + 2, "one more read")
        XCTAssertFalse(h.session.isRemotePlaybackActive)
        XCTAssertNil(h.session.transportPollTask, "nothing plays: no reads in the background")

        h.playbackClock.advance(by: .seconds(60))
        await Task.yield()
        XCTAssertEqual(h.playerReads, readsBefore + 2, "no third read")
    }

    /// The same hand-over with Autoplay off: nothing follows my phone from the background, so Wax
    /// doesn't read where playback went.
    func testWithAutoplayOffWaxDoesNotReadWhenMyPhoneTakesOverInTheBackground() async throws {
        let h = makeHarness()
        h.queue.play((1...3).map { Self.track("album-\($0)", artist: "Seed Artist") })
        try await h.notePlaying()
        h.resignActive()
        // The read Wax's player starting asked for is done before the hand-over.
        await h.session.transportSyncSchedulerTask?.value
        let readsBefore = h.playerReads

        h.phoneTakesOverFromWax()
        XCTAssertNil(h.session.transportSyncSchedulerTask, "nothing follows my phone: no read is on its way")
        XCTAssertNil(h.session.handOverFollowUpReadTask, "and none a moment later")
        XCTAssertNil(h.session.transportPollTask, "no reads in the background")
        XCTAssertEqual(h.playerReads, readsBefore)
    }

    /// Wax's own player plays: it reports each song itself, so with Wax in the background there
    /// are no reads, Autoplay on or not.
    func testNoReadsInTheBackgroundWhileWaxsOwnPlayerPlays() async throws {
        let h = makeHarness()
        h.queue.play((1...3).map { Self.track("album-\($0)", artist: "Seed Artist") })
        try await h.notePlaying()
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        h.resignActive()
        XCTAssertNil(h.session.transportPollTask, "Wax's own player reports its state: no reads")
    }

    // MARK: - Harness

    @MainActor
    private struct Harness {
        let queue: SpotifyLikeQueue
        let autoplay: QueueAutoplay
        let clock: TestClock
        /// The real session Autoplay follows: it hears only what the session publishes (#777).
        let session: PlaybackSessionViewModel
        /// The app's queue, which tells Autoplay what I add.
        let queuePanel: QueueViewModel
        /// Spotify's Web API, which answers the session's reads while my phone plays.
        let api: MockPlaybackAPI
        /// The session's clock, which paces its transport reads.
        let playbackClock: ManualPlaybackClock

        /// Wax goes to the background, as AppKit tells the session.
        func resignActive() {
            session.isAppActive = false
            session.restartTransportPollingIfNeeded()
        }

        /// My phone moves on to the next song while Wax is in the background, and the session's
        /// own read loop reads it.
        func nextOnMyPhoneReadInTheBackground() async throws {
            queue.advance()
            try await readMyPhoneInTheBackground()
            XCTAssertEqual(
                session.currentNowPlayingURI, queue.current?.uri, "a read in the background brought the new song")
        }

        /// With Wax in the background, the session's own read loop, not the test, reads my phone
        /// at `position` in the song playing there: the test only moves the session's clock on, a
        /// second at a time, until a read came and the loop waits for its next one at the
        /// background pace.
        func readMyPhoneInTheBackground(at position: Int = 0) async throws {
            let phone = MusicPlaybackDevice(
                deviceID: "phone", isActive: true, isRestricted: false, name: "Phone", type: "smartphone")
            let snapshot = MusicPlaybackSnapshot(
                transport: MusicPlaybackTransport(shuffle: false, repeatMode: .off), activeDevice: phone,
                isPlaying: true, item: queue.current.map { .track($0) }, progressMilliseconds: position)
            api.snapshotResponses = Array(repeating: snapshot, count: 20)
            let readsBefore = playerReads
            for _ in 0..<15 {
                let armed = await playbackClock.waitForSleepers(1)
                XCTAssertTrue(armed, "the session keeps reading my phone with Wax in the background")
                guard armed else { return }
                if playerReads > readsBefore,
                    session.currentTransportPollDelay() == TransportPollScheduling.backgroundReadInterval
                {
                    break
                }
                passTime(.seconds(1))
            }
            XCTAssertGreaterThan(playerReads, readsBefore, "the session read my phone in the background")
            XCTAssertEqual(
                session.currentTransportPollDelay(), TransportPollScheduling.backgroundReadInterval,
                "in the background my phone is read every 5 s, not every 2 s as with Wax in front")
            await autoplay.settle()
        }

        /// Time passes for the session's reads and for Autoplay alike.
        func passTime(_ duration: Duration) {
            clock.now = clock.now.advanced(by: duration)
            playbackClock.advance(by: duration)
        }

        /// With Wax in the background, the session's next `count` reads of my phone fail with a
        /// network error, so the reads back off (2 s, then 4 s, ...) as they do in the app.
        func failReadsOfMyPhoneInTheBackground(_ count: Int) async {
            api.fetchPlayerSnapshotError = MusicPlaybackError(service: .spotify, reason: .network("offline"))
            let readsBefore = playerReads
            for _ in 0..<30 where playerReads < readsBefore + count {
                let armed = await playbackClock.waitForSleepers(1)
                XCTAssertTrue(armed, "the session keeps reading my phone after a failed read")
                guard armed else { break }
                if playerReads >= readsBefore + count { break }
                passTime(.seconds(1))
            }
            api.fetchPlayerSnapshotError = nil
            XCTAssertEqual(playerReads, readsBefore + count, "the reads failed")
            XCTAssertEqual(
                session.currentTransportPollDelay(), .seconds(1 << count),
                "after failed reads the next read backs off")
        }

        /// I move playback from Wax to my phone in Spotify on the phone: Spotify now reports my
        /// phone playing, and Wax's own player, like the Web Playback SDK, only reports a state
        /// without a song.
        /// `emptyReads`: how many reads Spotify still answers with nothing playing before it names
        /// my phone.
        func phoneTakesOverFromWax(namedAfter emptyReads: Int = 0) {
            let phone = MusicPlaybackDevice(
                deviceID: "phone", isActive: true, isRestricted: false, name: "Phone", type: "smartphone")
            api.snapshotResponses =
                Array(repeating: nil, count: emptyReads) + [
                    MusicPlaybackSnapshot(
                        transport: MusicPlaybackTransport(shuffle: false, repeatMode: .off), activeDevice: phone,
                        isPlaying: true, item: queue.current.map { .track($0) }, progressMilliseconds: 0)
                ]
            session.handle(.stateChanged(nil, isPaused: true, nextTracks: []))
        }

        /// How often the session read where Spotify plays.
        var playerReads: Int { api.actions.filter { $0 == "fetchPlayerSnapshot" }.count }

        /// I add a song to the queue in the app; Spotify puts it after my other queued songs.
        func queueByHand(_ track: MusicTrack) async throws {
            await queuePanel.addToQueue(uri: track.uri)
            queue.queueByHand([track])
        }

        /// Spotify's player reports the song playing, at `position` milliseconds into it, as the
        /// Web Playback SDK does, through the session.
        func notePlaying(at position: Int = 0) async throws {
            let song = queue.current.map { track in
                PlaybackNowPlaying(
                    name: track.name, artists: track.artists, albumName: nil, albumID: nil, albumArtURL: nil,
                    durationMilliseconds: track.durationMilliseconds, positionMilliseconds: position, uri: track.uri)
            }
            // Like the Web Playback SDK, the report lists what plays next: up to two songs.
            session.handle(.stateChanged(song, isPaused: false, nextTracks: Array(queue.nextTracks.prefix(2))))
            await autoplay.settle()
        }

        /// My phone plays: Wax reads where it is from Spotify's Web API, as its transport
        /// polling does, and hears no report from its own player.
        func notePlayingOnMyPhone(at position: Int = 0) async throws {
            await readOnMyPhone(at: position)
            await autoplay.settle()
        }

        /// Wax reads where my phone is, without waiting for what Autoplay does about it.
        func readOnMyPhone(at position: Int) async {
            let phone = MusicPlaybackDevice(
                deviceID: "phone", isActive: true, isRestricted: false, name: "Phone", type: "smartphone")
            api.snapshotResponses = [
                MusicPlaybackSnapshot(
                    transport: MusicPlaybackTransport(shuffle: false, repeatMode: .off), activeDevice: phone,
                    isPlaying: true, item: queue.current.map { .track($0) }, progressMilliseconds: position)
            ]
            await session.syncTransportFromSpotify()
        }

        /// A song plays on my phone: Wax reads it 10 s before its end, then the next one
        /// starting. `lagging`: the queue read right after the change still answers with the
        /// queue from before it.
        func nextOnMyPhone(lagging: Bool = false) async throws {
            clock.now = clock.now.advanced(by: .seconds(200))
            if let current = queue.current { try await notePlayingOnMyPhone(at: current.durationMilliseconds - 10000) }
            queue.advance()
            if lagging { queue.staleReads = 1 }
            try await notePlayingOnMyPhone()
        }

        /// The song plays to its end a few minutes later and the next one starts.
        func next() async throws {
            clock.now = clock.now.advanced(by: .seconds(200))
            if let current = queue.current { try await notePlaying(at: current.durationMilliseconds - 1000) }
            queue.advance()
            try await notePlaying()
        }
    }

    final class TestClock {
        var now = ContinuousClock.now
    }

    private func makeHarness() -> Harness {
        let queue = SpotifyLikeQueue()
        let clock = TestClock()
        let autoplay = QueueAutoplay(
            source: SampleAutoplaySource(),
            flag: StoredFlag(key: "test.spotify.autoplay", defaultValue: false, defaults: nil),
            fillTarget: QueueAutoplay.fillTarget(for: .spotify),
            service: .spotify,
            now: { clock.now },
            songCommandSent: { nil }
        )
        let api = MockPlaybackAPI()
        let provider = SpotifyPlaybackProvider(playbackAPI: api, webCommander: MockWebPlaybackCommander())
        let playbackClock = ManualPlaybackClock()
        let session = PlaybackSessionViewModel(provider: provider, clock: playbackClock)
        session.isAppActive = true
        session.handle(.ready(deviceID: "device-1"))
        autoplay.follow(session, provider: provider)
        autoplay.player = queue
        // No cooldown between adds of the same song: in the tests my second copy follows the first
        // within milliseconds, not a song later.
        let queuePanel = QueueViewModel(
            provider: provider, playbackSession: session, enqueueSuccessCooldown: .zero, autoplay: autoplay)
        return Harness(
            queue: queue, autoplay: autoplay, clock: clock, session: session, queuePanel: queuePanel, api: api,
            playbackClock: playbackClock)
    }

    static func summary(_ id: String, snapshot: String) -> MusicPlaylistSummary {
        MusicPlaylistSummary(
            id: id, name: id, ownerID: "me", ownerName: "Me", imageURL: nil, trackCount: 2, snapshotID: snapshot)
    }

    static func track(_ id: String, artist: String) -> MusicTrack {
        track(id, artists: [artist])
    }

    static func track(_ id: String, artists: [String]) -> MusicTrack {
        MusicTrack(
            id: id, name: id, artists: artists, albumArtworkURL: nil, durationMilliseconds: 200_000,
            isExplicit: false, isPlayable: true, linkedFromID: nil, uri: "spotify:track:\(id)"
        )
    }
}

/// Spotify's queue as the Web API exposes it: what plays after the current song is the songs
/// queued by hand, then the rest of the context. Adding puts a song at the end of the queued
/// ones, ahead of the context.
@MainActor
final class SpotifyLikeQueue: QueueAutoplayPlayer {
    private(set) var current: MusicTrack?
    private var userQueue: [MusicTrack] = []
    private var context: [MusicTrack] = []
    /// Podcast episodes left in the context after its songs.
    private var contextEpisodes = 0
    /// Reads that still answer with the queue from before the last song change, as Spotify's
    /// Web API can right after one: the song now playing is listed first.
    var staleReads = 0
    private var previousRead: [MusicPlaybackItem] = []
    private var previousCurrent: MusicTrack?
    private(set) var appended: [String] = []
    /// Adds that went in while the context still had songs ahead: they cut ahead of them.
    private(set) var addsAheadOfOtherSongs = 0
    /// Spotify's own Autoplay (#781): when set, the queue lists these after the context and
    /// plays them once nothing else is left, as Spotify does while its account setting is on.
    var spotifyOwnAutoplay: [MusicTrack] = []

    func play(_ tracks: [MusicTrack], episodesAfter: Int = 0) {
        current = tracks.first
        context = Array(tracks.dropFirst())
        contextEpisodes = episodesAfter
        userQueue = []
    }

    func queueByHand(_ tracks: [MusicTrack]) {
        userQueue += tracks
    }

    func advance() {
        previousRead = aheadNow
        previousCurrent = current
        if !userQueue.isEmpty {
            current = userQueue.removeFirst()
        } else if !context.isEmpty {
            current = context.removeFirst()
        } else if !spotifyOwnAutoplay.isEmpty {
            current = spotifyOwnAutoplay.removeFirst()
        } else {
            current = nil
        }
    }

    /// Set, the next read waits for ``answerHeldRead()`` and answers with the queue then, as a
    /// slow read Spotify answers after the next song started.
    var holdsNextRead = false
    private var heldRead: CheckedContinuation<Void, Never>?

    func answerHeldRead() {
        holdsNextRead = false
        heldRead?.resume()
        heldRead = nil
    }

    func autoplayUpcoming() async throws -> QueueAutoplayUpcoming {
        if holdsNextRead {
            holdsNextRead = false
            await withCheckedContinuation { heldRead = $0 }
        }
        if staleReads > 0 {
            staleReads -= 1
            return QueueAutoplayUpcoming(
                items: previousRead, origin: .server(playing: previousCurrent.map { .track($0) }))
        }
        return QueueAutoplayUpcoming(items: aheadNow, origin: .server(playing: current.map { .track($0) }))
    }

    /// What plays next, as Spotify's own player lists it.
    var nextTracks: [PlaybackNowPlaying] {
        aheadNow.compactMap { item in
            guard case .track(let track) = item else { return nil }
            return PlaybackNowPlaying(
                name: track.name, artists: track.artists, albumName: nil, albumID: nil, albumArtURL: nil,
                durationMilliseconds: track.durationMilliseconds, positionMilliseconds: 0, uri: track.uri)
        }
    }

    private var aheadNow: [MusicPlaybackItem] {
        let episodes = (0..<contextEpisodes).map { index in
            MusicPlaybackItem.episode(
                MusicEpisode(
                    id: "ep-\(index)", name: "Episode \(index)", showName: "Show", artworkURL: nil,
                    durationMilliseconds: 1_000_000, isPlayable: true, uri: "spotify:episode:ep-\(index)"
                ))
        }
        return (userQueue + context).map { .track($0) } + episodes + spotifyOwnAutoplay.prefix(2).map { .track($0) }
    }

    func autoplayAppend(_ track: MusicTrack, isWanted: @escaping @MainActor () -> Bool) async throws {
        guard isWanted() else { throw CancellationError() }
        if !context.isEmpty || contextEpisodes > 0 { addsAheadOfOtherSongs += 1 }
        userQueue.append(track)
        appended.append(track.uri)
    }
}

/// Answers Spotify Autoplay's reads from sample songs and records them.
final class SampleSpotifyAutoplayCatalog: SpotifyAutoplayCatalog, @unchecked Sendable {
    var playlists: [[MusicTrack]] = []
    var searchResults: [String: [MusicTrack]] = [:]
    var searchErrors: [Error] = []
    private(set) var searches: [String] = []
    private(set) var playlistReads = 0

    func autoplayTracks(byArtistNamed name: String) async throws -> [MusicTrack] {
        searches.append(name)
        if !searchErrors.isEmpty { throw searchErrors.removeFirst() }
        return searchResults[name] ?? []
    }

    func autoplayLibraryPlaylists() async -> [[MusicTrack]] {
        playlistReads += 1
        return playlists
    }
}
