import XCTest

@testable import Spotiglass

/// Autoplay (#613) on the Apple Music provider, with the scripted MusicKit player and sample
/// songs: the sessions from the issue (a 4-song seed, a long session, skipping, adding songs by
/// hand while it is on, turning it off), then the ranking and the catalog scoring on their own.
@MainActor
final class QueueAutoplayTests: XCTestCase {
    private let deviceID = AppleMusicPlaybackProvider.deviceID
    private let seeds = (1...4).map { "applemusic:song:seed-\($0)" }

    private struct Harness {
        let player: ScriptedAppleMusicPlayer
        let provider: AppleMusicPlaybackProvider
        let source: SampleAutoplaySource
        let autoplay: QueueAutoplay
        let adapter: ProviderQueueAutoplayPlayer
    }

    private func makeHarness(
        fillTarget: Int = 8,
        now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now },
        autoplaySource: (any QueueAutoplaySource)? = nil
    ) -> Harness {
        let player = ScriptedAppleMusicPlayer()
        let provider = AppleMusicPlaybackProvider(player: player)
        let source = SampleAutoplaySource()
        let autoplay = QueueAutoplay(
            source: autoplaySource ?? source,
            flag: StoredFlag(key: "test.autoplay", defaultValue: false, defaults: nil),
            fillTarget: fillTarget,
            now: now,
            // What Wax sent the player last: a skip or a new play moves it to another song.
            songCommandSent: { [player] in
                switch player.commands.last {
                case "next", "previous": .skip
                case "queue", "play": .newQueue
                default: nil
                }
            }
        )
        let adapter = ProviderQueueAutoplayPlayer(provider: provider) { AppleMusicPlaybackProvider.deviceID }
        autoplay.player = adapter
        return Harness(player: player, provider: provider, source: source, autoplay: autoplay, adapter: adapter)
    }

    /// What the session does on each new song: read the player and tell Autoplay.
    private func notePlaying(_ h: Harness) async throws {
        let state = h.player.readState()
        h.autoplay.nowPlayingChanged(state.current.map { QueueAutoplaySeed(track: $0) })
        await h.autoplay.settle()
    }

    private func next(_ h: Harness) async throws {
        try await h.provider.skipToNext(deviceID: deviceID)
        h.player.advance(by: 1)
        try await notePlaying(h)
    }

    private func upcoming(_ h: Harness) async throws -> [String] {
        try await upcomingURIs(h.provider)
    }

    private func current(_ h: Harness) -> String? {
        h.player.readState().current?.uri
    }

    // MARK: - Sessions

    /// Four seeded songs, Autoplay on: the queue fills up after them with new songs, never one
    /// of the seeds, and the seeds keep their order.
    func testFourSongSeedFillsTheQueueAfterTheSeededSongs() async throws {
        let h = makeHarness()
        try await h.provider.play(.items(uris: seeds, startURI: nil), deviceID: deviceID)
        try await notePlaying(h)

        h.autoplay.setEnabled(true)
        await h.autoplay.settle()

        let queue = try await upcoming(h)
        XCTAssertEqual(queue.count, 8)
        XCTAssertEqual(Array(queue.prefix(3)), Array(seeds.dropFirst()), "the seeded songs stay first, in order")
        XCTAssertTrue(queue.dropFirst(3).allSatisfy { $0.hasPrefix("applemusic:song:new-") })
        XCTAssertEqual(h.autoplay.status, .on)
        // The suggestions were asked from the seeded songs.
        let asked = try XCTUnwrap(h.source.requests.last)
        XCTAssertEqual(Set(asked.compactMap(\.uri)), Set(seeds))
    }

    /// I queued the song playing again right after it (#777). Apple Music's queue is read from
    /// the player, so that copy counts as one of the songs ahead and Autoplay fills up to eight
    /// with it, not to nine. Once the copy plays, Autoplay tops the queue up again.
    func testASongQueuedAgainCountsAsAheadOnAppleMusic() async throws {
        let h = makeHarness()
        try await h.provider.play(.items(uris: [seeds[0], seeds[0], seeds[1]], startURI: nil), deviceID: deviceID)
        try await notePlaying(h)

        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        let queue = try await upcoming(h)
        XCTAssertEqual(queue.count, 8, "my repeat is one of the eight songs ahead")
        XCTAssertEqual(Array(queue.prefix(2)), [seeds[0], seeds[1]], "my repeat stays next")

        try await h.provider.skipToNext(deviceID: deviceID)
        h.player.advance(by: 1)
        h.autoplay.positionReported(
            PlaybackProgressAnchor(
                positionMilliseconds: 150_000, anchorDate: Date(), durationMilliseconds: 200_000, isAdvancing: true))
        h.autoplay.positionReported(
            PlaybackProgressAnchor(
                positionMilliseconds: 0, anchorDate: Date(), durationMilliseconds: 200_000, isAdvancing: true))
        await h.autoplay.settle()
        let afterCopy = try await upcoming(h)
        XCTAssertEqual(afterCopy.count, 8, "the copy started: one song goes in after the rest")
    }

    /// A long session: 40 songs finish one after another. The queue never runs dry, each new
    /// song adds exactly one, and no song is ever added twice or after it was heard.
    func testLongSessionNeverRunsDryAndNeverRepeats() async throws {
        let h = makeHarness()
        try await h.provider.play(.items(uris: seeds, startURI: nil), deviceID: deviceID)
        try await notePlaying(h)
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()

        var heard: [String] = [try XCTUnwrap(current(h))]
        for _ in 0..<40 {
            let before = try await upcoming(h).count
            try await next(h)
            let now = try XCTUnwrap(current(h))
            XCTAssertFalse(heard.contains(now), "\(now) played twice")
            heard.append(now)
            let after = try await upcoming(h)
            XCTAssertEqual(after.count, max(before, 8), "one song finished, one was added")
            XCTAssertTrue(Set(after).isDisjoint(with: heard), "a heard song came back")
            XCTAssertEqual(Set(after).count, after.count, "a song is queued twice")
        }
        let appended = h.player.commands.filter { $0.hasPrefix("append ") }.map {
            String($0.dropFirst("append ".count))
        }
        XCTAssertEqual(Set(appended).count, appended.count)
        XCTAssertEqual(appended.count, 5 + 40)
    }

    /// Skipping five songs in a row adds one song per new song, and none that was skipped.
    func testSkippingAddsOnePerNewSongWithoutRepeats() async throws {
        let h = makeHarness()
        try await h.provider.play(.items(uris: seeds, startURI: nil), deviceID: deviceID)
        try await notePlaying(h)
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        let appendsBefore = h.player.commands.filter { $0.hasPrefix("append ") }.count

        var skipped: [String] = []
        for _ in 0..<5 {
            skipped.append(try XCTUnwrap(current(h)))
            try await next(h)
        }
        let appendsAfter = h.player.commands.filter { $0.hasPrefix("append ") }.count
        XCTAssertEqual(appendsAfter - appendsBefore, 5)
        let queue1 = try await upcoming(h)
        XCTAssertTrue(Set(queue1).isDisjoint(with: skipped))
        let queue2 = try await upcoming(h)
        XCTAssertEqual(queue2.count, 8)
    }

    /// Going back to a song heard before adds nothing: only new songs move the queue on.
    func testGoingBackAddsNothing() async throws {
        let h = makeHarness()
        try await h.provider.play(.items(uris: seeds, startURI: nil), deviceID: deviceID)
        try await notePlaying(h)
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        try await next(h)
        let appends = h.player.commands.filter { $0.hasPrefix("append ") }.count

        try await h.provider.skipToPrevious(deviceID: deviceID)
        h.player.advance(by: 1)
        try await notePlaying(h)

        XCTAssertEqual(current(h), seeds[0])
        XCTAssertEqual(h.player.commands.filter { $0.hasPrefix("append ") }.count, appends)
    }

    /// Songs added by hand while Autoplay is on play where Add to Queue put them, before the
    /// Autoplay songs, and steer what comes next.
    func testSongsAddedByHandStayWhereTheyWentAndSteer() async throws {
        let h = makeHarness()
        try await h.provider.play(.items(uris: seeds, startURI: nil), deviceID: deviceID)
        try await notePlaying(h)
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        let autoplaySongs = try await upcoming(h).filter { $0.hasPrefix("applemusic:song:new-") }

        let mine = ["applemusic:song:mine-1", "applemusic:song:mine-2"]
        for uri in mine {
            try await h.provider.enqueue(uri: uri, deviceID: deviceID)
        }
        let queue = try await upcoming(h)
        XCTAssertEqual(Array(queue.prefix(2)), mine, "Add to Queue puts them right after the current song")
        XCTAssertEqual(Array(queue.suffix(autoplaySongs.count)), autoplaySongs, "Autoplay's songs stay after them")

        try await next(h)
        XCTAssertEqual(current(h), mine[0])
        let queue3 = try await upcoming(h)
        XCTAssertEqual(queue3.first, mine[1], "a hand-added song isn't moved")
        XCTAssertEqual(queue3.count, 9, "nine still ahead: nothing added (#735)")

        // Two more songs: the second leaves seven ahead, and one new song goes at the end.
        try await next(h)
        try await next(h)
        let queue4 = try await upcoming(h)
        XCTAssertEqual(queue4.count, 8)
        XCTAssertTrue(queue4.last?.hasPrefix("applemusic:song:new-") == true, "the new song went at the end")
        XCTAssertFalse(autoplaySongs.contains(queue4.last ?? ""))

        // The hand-added songs count fully in the seeds; Autoplay's own songs count half.
        let seedsAsked = try XCTUnwrap(h.source.requests.last)
        let weightByURI = Dictionary(
            seedsAsked.compactMap { seed in seed.uri.map { ($0, seed.weight) } }, uniquingKeysWith: max)
        let mineWeight = try XCTUnwrap(weightByURI[mine[1]])
        let autoplayWeight = try XCTUnwrap(weightByURI[autoplaySongs[0]])
        XCTAssertGreaterThan(mineWeight, autoplayWeight)
    }

    /// Turning Autoplay off stops adding; what is queued stays.
    func testTurningOffStopsAddingAndKeepsTheQueue() async throws {
        let h = makeHarness()
        try await h.provider.play(.items(uris: seeds, startURI: nil), deviceID: deviceID)
        try await notePlaying(h)
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        let queued = try await upcoming(h)

        h.autoplay.setEnabled(false)
        XCTAssertEqual(h.autoplay.status, .off)
        try await next(h)
        try await next(h)

        let queue5 = try await upcoming(h)
        XCTAssertEqual(queue5, Array(queued.dropFirst(2)))
    }

    /// Turned on before anything plays, Autoplay waits for the first song instead of starting a
    /// queue of its own.
    func testOnBeforeAnythingPlaysWaitsForTheFirstSong() async throws {
        let h = makeHarness()
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        XCTAssertTrue(h.player.commands.filter { $0.hasPrefix("append ") }.isEmpty)
        XCTAssertTrue(h.source.requests.isEmpty)

        try await h.provider.play(.items(uris: seeds, startURI: nil), deviceID: deviceID)
        try await notePlaying(h)
        let queue6 = try await upcoming(h)
        XCTAssertEqual(queue6.count, 8)
    }

    /// A song the player refuses (not in the storefront) is skipped for the next suggestion.
    func testARefusedSongIsReplacedByTheNextSuggestion() async throws {
        let h = makeHarness()
        h.player.refusedURIs = ["applemusic:song:new-1"]
        try await h.provider.play(.items(uris: seeds, startURI: nil), deviceID: deviceID)
        try await notePlaying(h)
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()

        let queue = try await upcoming(h)
        XCTAssertEqual(queue.count, 8)
        XCTAssertFalse(queue.contains("applemusic:song:new-1"))
    }

    /// More refusals than spare picks: Autoplay keeps going down the suggestions until it has
    /// added what it wanted, instead of giving up with good songs left.
    func testManyRefusedSongsDontStopTheFill() async throws {
        let h = makeHarness()
        h.player.refusedURIs = Set((1...11).map { "applemusic:song:new-\($0)" })
        try await h.provider.play(.items(uris: seeds, startURI: nil), deviceID: deviceID)
        try await notePlaying(h)
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()

        let queue = try await upcoming(h)
        XCTAssertEqual(queue.count, 8)
        XCTAssertTrue(queue.allSatisfy { !h.player.refusedURIs.contains($0) })
        XCTAssertEqual(h.autoplay.status, .on)
    }

    /// Turning Autoplay off while one of its songs is still being looked up leaves the queue
    /// alone: that song doesn't land after Off.
    func testTurningOffWhileASongIsBeingAddedLeavesTheQueueAlone() async throws {
        let h = makeHarness()
        try await h.provider.play(.items(uris: seeds, startURI: nil), deviceID: deviceID)
        try await notePlaying(h)
        h.player.holdLookups = true
        h.autoplay.setEnabled(true)
        await waitUntil("Autoplay's first add looking up its song", changes: h.player.changes) {
            h.player.waitingLookups.contains { $0.hasPrefix("append ") }
        }

        h.autoplay.setEnabled(false)
        h.player.holdLookups = false
        h.player.releaseLookups()
        // Queued behind the held add, so it finishes after it.
        try await h.provider.enqueue(uri: "applemusic:song:mine", deviceID: deviceID)

        let queue = try await upcoming(h)
        XCTAssertEqual(queue, ["applemusic:song:mine"] + Array(seeds.dropFirst()))
        XCTAssertFalse(h.player.commands.contains { $0.hasPrefix("append ") })
    }

    /// A suggested song added by hand while the suggestions load isn't added a second time.
    func testASongAddedByHandWhileSuggestionsLoadIsntAddedTwice() async throws {
        let h = makeHarness()
        try await h.provider.play(.items(uris: seeds, startURI: nil), deviceID: deviceID)
        try await notePlaying(h)
        h.source.duringRequest = { [provider = h.provider, deviceID = self.deviceID] in
            try? await provider.enqueue(uri: "applemusic:song:new-1", deviceID: deviceID)
        }
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()

        let queue = try await upcoming(h)
        XCTAssertEqual(queue.filter { $0 == "applemusic:song:new-1" }.count, 1)
        XCTAssertEqual(queue.first, "applemusic:song:new-1", "it stays where Add to Queue put it")
    }

    /// A failure that isn't about the song (no network) stops the round after one try and
    /// rules nothing out: once the network is back, the next song adds those same songs.
    func testANetworkFailureRetriesOnTheNextSongWithoutRulingSongsOut() async throws {
        let h = makeHarness()
        try await h.provider.play(.items(uris: seeds, startURI: nil), deviceID: deviceID)
        try await notePlaying(h)
        h.player.appendError = MusicPlaybackError(service: .appleMusic, reason: .network("offline"), detail: "offline")
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        XCTAssertEqual(h.player.appendAttempts, 1, "it doesn't run through every suggestion")
        XCTAssertEqual(h.autoplay.status, .failed)

        h.player.appendError = nil
        try await next(h)

        let queue = try await upcoming(h)
        XCTAssertEqual(queue.count, 8)
        XCTAssertTrue(queue.contains("applemusic:song:new-1"), "the song that failed offline is still a candidate")
        XCTAssertEqual(h.autoplay.status, .on)
    }

    /// #626: the best suggestion fails to add with a plain failure every time. Each time the
    /// next suggestions take its place right away; once it failed like that twice it is skipped
    /// for the session, so it no longer comes first and stops a round.
    func testASongThatFailsTheSameWayTwiceIsSkippedForTheSession() async throws {
        let h = makeHarness()
        let failing = "applemusic:song:new-1"
        h.player.failingURIs = [failing]
        try await h.provider.play(.items(uris: seeds, startURI: nil), deviceID: deviceID)
        try await notePlaying(h)
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        let first = try await upcoming(h)
        XCTAssertEqual(first.count, 8, "the next suggestions filled the queue")
        XCTAssertFalse(first.contains(failing))
        XCTAssertEqual(h.autoplay.status, .on)
        XCTAssertEqual(h.player.appendAttempts, 6, "the failing song, then the 5 that filled the queue")

        // The next song tries it once more (it still ranks first), it fails again and is out.
        try await next(h)
        XCTAssertEqual(h.player.appendAttempts, 8)
        let second = try await upcoming(h)
        XCTAssertEqual(second.count, 8)
        XCTAssertFalse(second.contains(failing))
        XCTAssertEqual(h.autoplay.status, .on)

        // Later songs don't try it again.
        try await next(h)
        XCTAssertEqual(h.player.appendAttempts, 9)
        let later = try await upcoming(h)
        XCTAssertFalse(later.contains(failing))
    }

    /// An outage MusicKit doesn't name as one (#626): every add fails plainly. Two in a row stop
    /// the round and count against no song, so once it works again the best song still goes in.
    func testPlainFailuresOverSeveralSongsRuleNothingOut() async throws {
        let h = makeHarness()
        try await h.provider.play(.items(uris: seeds, startURI: nil), deviceID: deviceID)
        try await notePlaying(h)
        h.player.appendError = MusicPlaybackError(service: .appleMusic, reason: .failed, detail: "add failed")
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        XCTAssertEqual(h.player.appendAttempts, 2, "a second plain failure in a row stops the round")
        XCTAssertEqual(h.autoplay.status, .failed)
        try await next(h)
        try await next(h)
        XCTAssertEqual(h.player.appendAttempts, 6)
        XCTAssertEqual(h.autoplay.status, .failed)

        h.player.appendError = nil
        try await next(h)
        let queue = try await upcoming(h)
        XCTAssertEqual(queue.count, 8)
        XCTAssertTrue(queue.contains("applemusic:song:new-1"), "the song that failed is still a candidate")
        XCTAssertEqual(h.autoplay.status, .on)
    }

    /// A song that fails to go in plainly, with an error carrying a MusicKit request that printed
    /// its headers (#778): Autoplay's "couldn't add" line says what failed, without the user
    /// token or the developer token.
    func testAPlainAddFailureIsLoggedWithoutTheTokens() async throws {
        let userToken = "AmUserTok778\(UUID().uuidString.prefix(8))"
        let developerToken = "devTok778\(UUID().uuidString.prefix(8))"
        let h = makeHarness()
        try await h.provider.play(.items(uris: seeds, startURI: nil), deviceID: deviceID)
        try await notePlaying(h)
        // How MusicKitApplicationPlayer wraps a MusicKit failure: its print as the detail.
        h.player.appendError = MusicPlaybackError(
            service: .appleMusic, reason: .failed,
            detail:
                #"request failed: GET https://api.music.apple.com/v1/me/library ["Music-User-Token": "\#(userToken)", "Authorization": "Bearer \#(developerToken)", "Accept": "application/json"]"#
        )
        let before = try SpotiglassLogReader.lines(containing: "Autoplay couldn't add")
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()

        let added = try SpotiglassLogReader.lines(containing: "Autoplay couldn't add").filter { !before.contains($0) }
        let line = try XCTUnwrap(added.first, "the plain failure is logged")
        XCTAssertTrue(line.contains("request failed"), line)
        XCTAssertTrue(line.contains("Accept"), line)
        XCTAssertTrue(try SpotiglassLogReader.lines(containing: userToken).isEmpty, line)
        XCTAssertTrue(try SpotiglassLogReader.lines(containing: developerToken).isEmpty, line)
    }

    /// A network outage over several songs still rules nothing out (#626): every round stops on
    /// the best suggestion, and once the network is back that song goes in.
    func testANetworkOutageOverSeveralSongsRulesNothingOut() async throws {
        let h = makeHarness()
        try await h.provider.play(.items(uris: seeds, startURI: nil), deviceID: deviceID)
        try await notePlaying(h)
        h.player.appendError = MusicPlaybackError(service: .appleMusic, reason: .network("offline"), detail: "offline")
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        try await next(h)
        try await next(h)
        XCTAssertEqual(h.player.appendAttempts, 3, "one try per song, the same song each time")
        XCTAssertEqual(h.autoplay.status, .failed)

        h.player.appendError = nil
        try await next(h)
        let queue = try await upcoming(h)
        XCTAssertEqual(queue.count, 8)
        XCTAssertTrue(queue.contains("applemusic:song:new-1"), "the song that failed offline is still a candidate")
        XCTAssertEqual(h.autoplay.status, .on)
    }

    /// Only a failure without a cause counts against a song.
    func testOnlyAPlainFailureCountsAgainstASong() {
        let plain = MusicPlaybackError(service: .appleMusic, reason: .failed, detail: "")
        XCTAssertTrue(QueueAutoplay.isPlainFailure(plain))
        for reason: MusicPlaybackError.Reason in [
            .network("offline"), .server, .rateLimited(retryAfter: nil), .signInExpired, .missingPermission,
        ] {
            XCTAssertFalse(
                QueueAutoplay.isPlainFailure(MusicPlaybackError(service: .appleMusic, reason: reason)), "\(reason)")
        }
        XCTAssertFalse(QueueAutoplay.isPlainFailure(QueueAutoplayNoPlayer()))
        XCTAssertFalse(QueueAutoplay.isPlainFailure(URLError(.notConnectedToInternet)))
    }

    /// Offline, Autoplay's catalog search fails with an error that prints its whole request: the
    /// URL with the searched artist and the headers with the user token (#631). The catalog read's
    /// own line has the error's domain and code; Autoplay's line says what it did, without the
    /// raw error, and no line holds the token.
    func testAFailedCatalogReadIsLoggedOnceAndAutoplaySaysWhatItDid() async throws {
        let artist = "Offline Artist \(UUID().uuidString)"
        let h = makeHarness(autoplaySource: AppleMusicAutoplaySource(catalog: OfflineAutoplayCatalog()))
        let before = try SpotiglassLogReader.lines(containing: "Autoplay added nothing").count
        // One song and nothing after it, so the artist searched for is this song's.
        try await h.provider.play(.items(uris: [seeds[0]], startURI: nil), deviceID: deviceID)
        h.autoplay.nowPlayingChanged(QueueAutoplaySeed(uri: seeds[0], title: "Song", artists: [artist]))
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        XCTAssertEqual(h.autoplay.status, .failed)

        let lines = try SpotiglassLogReader.lines(containing: artist)
        let failed = try XCTUnwrap(lines.first { $0.contains("[ERROR] [calls] ← #") }, "\(lines)")
        XCTAssertTrue(failed.contains("MusicKit autoplay artist search"), failed)
        XCTAssertTrue(failed.contains("NSURLErrorDomain -1009"), failed)
        XCTAssertEqual(lines.filter { $0.contains("[ERROR]") }.count, 1, "the failure is logged once: \(lines)")
        XCTAssertFalse(lines.contains { $0.contains("[playback]") }, "Autoplay's line has no raw error: \(lines)")
        XCTAssertEqual(
            try SpotiglassLogReader.lines(
                containing: "Autoplay added nothing: its suggestions didn't load; the next song tries again"
            ).count,
            before + 1
        )
        XCTAssertTrue(try SpotiglassLogReader.lines(containing: OfflineAutoplayCatalog.userToken).isEmpty)
    }

    /// When the player refuses a song, the next one is chosen against the artist that really
    /// went in last, so the same artist doesn't play twice in a row while another is left.
    func testARefusedSongDoesntPutTheSameArtistTwiceInARow() async throws {
        let h = makeHarness(fillTarget: 4)
        h.source.fixed = [
            QueueAutoplayCandidate(track: Self.track("b1", title: "B One", artist: "Band B"), score: 3),
            QueueAutoplayCandidate(track: Self.track("a1", title: "A One", artist: "Artist"), score: 2),
            QueueAutoplayCandidate(track: Self.track("b2", title: "B Two", artist: "Band B"), score: 1),
        ]
        h.player.refusedURIs = ["applemusic:song:b1"]
        try await h.provider.play(.items(uris: seeds, startURI: nil), deviceID: deviceID)
        try await notePlaying(h)
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()

        let queue = try await upcoming(h)
        XCTAssertEqual(queue.last, "applemusic:song:b2", "the queue ends with Artist; B Two goes in, not A One")
    }

    /// An add at the end that waited its turn behind the same song added by hand finds it
    /// queued and leaves it out: the very same song, and another copy of it (the library copy
    /// of a catalog song has another address but the same title and artist).
    func testAnAddWaitingBehindTheSameSongAddedByHandIsLeftOut() async throws {
        // The scripted player names each song after its address, by "Artist".
        let byHandURI = "applemusic:song:new-1"
        for suggested in [
            Self.track("new-1", title: byHandURI, artist: "Artist"),
            Self.track("999", title: byHandURI, artist: "Artist"),
        ] {
            let h = makeHarness()
            try await h.provider.play(.items(uris: seeds, startURI: nil), deviceID: deviceID)
            h.player.holdLookups = true
            let byHand = Task { try await h.provider.enqueue(uri: byHandURI, deviceID: deviceID) }
            await waitUntil("the hand-added song looking up", changes: h.player.changes) {
                h.player.waitingLookups.contains("enqueue \(byHandURI)")
            }
            h.player.holdLookups = false
            let autoplayAdd = Task {
                try await h.provider.appendToQueueEnd(suggested, deviceID: deviceID, isWanted: { true })
            }
            h.player.releaseLookups()
            try await byHand.value

            do {
                try await autoplayAdd.value
                XCTFail("\(suggested.uri): the song is queued already")
            } catch let error as QueueAppendSkipped {
                XCTAssertEqual(error, .alreadyQueued)
                XCTAssertTrue(QueueAutoplay.refusesSong(error), "Autoplay moves on to the next suggestion")
            }
            let queue = try await upcoming(h)
            XCTAssertEqual(queue, [byHandURI] + Array(seeds.dropFirst()), "\(suggested.uri) left out")
        }
    }

    /// With nothing new left in this style, Autoplay says so instead of repeating songs.
    func testRunningOutOfSuggestionsSaysSo() async throws {
        let h = makeHarness()
        h.source.poolSize = 2
        try await h.provider.play(.items(uris: seeds, startURI: nil), deviceID: deviceID)
        try await notePlaying(h)
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        let queue7 = try await upcoming(h)
        XCTAssertEqual(queue7.count, 5)
        XCTAssertEqual(h.autoplay.status, .noMatches)

        try await next(h)
        XCTAssertEqual(h.autoplay.status, .noMatches)
        let queue8 = try await upcoming(h)
        XCTAssertEqual(queue8.count, 4, "nothing is added twice")
    }

    /// Autoplay belongs to the service's player, not to a window: two windows show the same
    /// switch, and each new song the session plays adds one song, not one per window. The session
    /// drives it, so it also runs with every queue panel closed.
    func testOneAutoplayForTheAppAddsOneSongPerNewSongWithTwoWindowsOpen() async throws {
        let player = ScriptedAppleMusicPlayer()
        let provider = AppleMusicPlaybackProvider(player: player)
        let session = PlaybackSessionViewModel(provider: provider)
        session.setActivePlaybackDeviceID(deviceID)
        let source = SampleAutoplaySource()
        let autoplay = QueueAutoplay(
            source: source,
            flag: StoredFlag(key: "test.autoplay", defaultValue: false, defaults: nil),
            songCommandSent: { [player] in player.commands.last == "next" ? .skip : nil }
        )
        autoplay.follow(session, provider: provider)
        let windows = (0..<2).map { _ in
            QueueViewModel(provider: provider, playbackSession: session, autoplay: autoplay)
        }
        XCTAssertTrue(windows.allSatisfy { $0.autoplay === autoplay })

        func sessionPlays() async {
            let track = player.readState().current
            session.connectionState = .playing(
                PlaybackNowPlaying(
                    name: track?.name ?? "",
                    artists: track?.artists ?? [],
                    albumName: nil,
                    albumID: nil,
                    albumArtURL: nil,
                    durationMilliseconds: 200_000,
                    positionMilliseconds: 0,
                    uri: track?.uri
                ))
            await autoplay.settle()
        }

        try await provider.play(.items(uris: seeds, startURI: nil), deviceID: deviceID)
        await sessionPlays()
        autoplay.setEnabled(true)
        await autoplay.settle()
        let filled = try await upcomingURIs(provider)
        XCTAssertEqual(filled.count, 8)

        for _ in 0..<3 {
            try await provider.skipToNext(deviceID: deviceID)
            player.advance(by: 1)
            await sessionPlays()
            let queue = try await upcomingURIs(provider)
            XCTAssertEqual(queue.count, 8, "one song added for the new song, however many windows are open")
            XCTAssertEqual(Set(queue).count, queue.count, "no song queued twice")
        }
        XCTAssertEqual(source.requests.count, 4, "one request for the fill, one per new song")
    }

    /// Following the session: a paused song doesn't count as a new song, so a song restored
    /// paused at launch adds nothing until it plays. A disconnect starts a fresh session, so the
    /// same song played again counts again.
    func testOnlyAPlayingSongCountsAndADisconnectStartsAFreshSession() async throws {
        let player = ScriptedAppleMusicPlayer()
        let provider = AppleMusicPlaybackProvider(player: player)
        let session = PlaybackSessionViewModel(provider: provider)
        session.setActivePlaybackDeviceID(deviceID)
        let source = SampleAutoplaySource()
        let autoplay = QueueAutoplay(
            source: source,
            flag: StoredFlag(key: "test.autoplay", defaultValue: false, defaults: nil)
        )
        autoplay.follow(session, provider: provider)
        autoplay.setEnabled(true)
        try await provider.play(.items(uris: seeds, startURI: nil), deviceID: deviceID)
        let first = PlaybackNowPlaying(
            name: "Seed 1", artists: ["Artist"], albumName: nil, albumID: nil, albumArtURL: nil,
            durationMilliseconds: 200_000, positionMilliseconds: 0, uri: seeds[0]
        )

        session.connectionState = .paused(first)
        await autoplay.settle()
        XCTAssertTrue(source.requests.isEmpty, "a paused song adds nothing")

        session.connectionState = .playing(first)
        await autoplay.settle()
        XCTAssertEqual(source.requests.count, 1)
        let filled = try await upcomingURIs(provider)
        XCTAssertEqual(filled.count, 8)

        session.connectionState = .disconnected
        try await provider.play(.items(uris: seeds, startURI: nil), deviceID: deviceID)
        session.connectionState = .playing(first)
        await autoplay.settle()
        XCTAssertEqual(source.requests.count, 2, "after a disconnect the same song counts as new")
    }

    private func upcomingURIs(_ provider: AppleMusicPlaybackProvider) async throws -> [String] {
        try await provider.fetchQueue().queue.compactMap { item in
            if case .track(let track) = item { return track.uri }
            return nil
        }
    }

    // MARK: - Queue book

    /// Undo puts a removal's songs back one at a time (#851): song by song, the book ends up as it
    /// was before the removal, with the songs I added back in their run.
    func testABookPutBackSongBySongIsTheBookBeforeTheRemoval() {
        var book = AppleMusicQueueBook()
        book.replace(with: ["now", "a", "b", "c", "d"].map { AppleMusicQueueBook.Row(uri: $0, title: $0) })
        for uri in ["mine1", "mine2"] {
            let plan = book.planAdd(.init(uri: uri, title: uri), currentIndex: 0, entryCount: book.rows.count)
            book.finishAdd(plan)
        }
        let before = book
        XCTAssertEqual(before.rows.map(\.uri), ["now", "mine1", "mine2", "a", "b", "c", "d"])

        let indices = [2, 3, 5]
        let removal = book.remove(at: indices, entryCount: 7)
        for (offset, index) in indices.enumerated() {
            book.restore(removal.song(offset), at: [index], entryCount: book.rows.count)
        }

        XCTAssertEqual(book.rows, before.rows)
        XCTAssertEqual(book.added, before.added)
    }

    /// Autoplay appends after everything; a later Add to Queue still goes right after the
    /// songs added before it, ahead of Autoplay's.
    func testAppendGoesToTheEndAndAddToQueueStaysAheadOfIt() {
        var book = AppleMusicQueueBook()
        book.replace(with: ["a", "b", "c"].map { AppleMusicQueueBook.Row(uri: $0, title: $0) })
        let added = book.planAdd(.init(uri: "mine", title: "mine"), currentIndex: 0, entryCount: 3)
        XCTAssertEqual(added.index, 1)
        book.finishAdd(added)
        let appended = book.planAppend(.init(uri: "auto", title: "auto"), currentIndex: 0, entryCount: 4)
        XCTAssertEqual(appended.index, 4)
        book.finishAdd(appended)
        let second = book.planAdd(.init(uri: "mine2", title: "mine2"), currentIndex: 0, entryCount: 5)
        XCTAssertEqual(second.index, 2)
        book.finishAdd(second)
        XCTAssertEqual(book.rows.map(\.uri), ["a", "mine", "mine2", "b", "c", "auto"])
    }

    // MARK: - Ranking

    func testRankingSkipsHeardSongsUnderAnotherIDAndSpreadsArtists() {
        let heard = Self.track("i.LIBRARY", title: "Midnight City", artist: "M83")
        let candidates = [
            QueueAutoplayCandidate(
                track: Self.track("1001", title: "Midnight City (Remastered)", artist: "M83"), score: 9),
            QueueAutoplayCandidate(track: Self.track("1002", title: "Wait", artist: "M83"), score: 8),
            QueueAutoplayCandidate(track: Self.track("1003", title: "Outro", artist: "M83"), score: 7),
            QueueAutoplayCandidate(track: Self.track("2001", title: "Kids", artist: "MGMT"), score: 6),
            QueueAutoplayCandidate(track: Self.track("2001", title: "Kids", artist: "MGMT"), score: 5),
        ]
        let picks = QueueAutoplayRanking.pick(
            candidates,
            count: 3,
            excluded: QueueAutoplayIdentity.keys(heard),
            lastArtistKey: "m83"
        )
        XCTAssertEqual(picks.map(\.id), ["2001", "1002", "1003"])
    }

    func testCatalogScoringPrefersSimilarArtistsOverTheSameArtistsHits() {
        let profiles: [String: AppleMusicAutoplaySource.ArtistProfile] = [
            "1": .init(similarArtistIDs: ["2", "3"], topSongs: [Self.track("own", title: "Own Hit", artist: "One")])
        ]
        let top = [
            "2": [Self.track("sim2", title: "Similar Two", artist: "Two")],
            "3": [Self.track("sim3", title: "Similar Three", artist: "Three")],
        ]
        let scored = AppleMusicAutoplaySource.score(
            seedArtists: [("1", 1)], profiles: profiles, topSongsByArtistID: top)
        let ranked = QueueAutoplayRanking.pick(scored, count: 3, excluded: [], lastArtistKey: nil)
        XCTAssertEqual(ranked.map(\.id), ["sim2", "sim3", "own"])
    }

    func testArtistWeightsLeanOnTheRecentArtists() {
        let weights = AppleMusicAutoplaySource.artistWeights([
            QueueAutoplaySeed(uri: "a", title: "A", artists: ["Björk"], artistIDs: ["r.lib"], weight: 0.5),
            QueueAutoplaySeed(uri: "b", title: "B", artists: ["Bjork"], artistIDs: ["123"], weight: 0.5),
            QueueAutoplaySeed(uri: "c", title: "C", artists: ["Air"], weight: 0.8),
        ])
        XCTAssertEqual(weights.map(\.name), ["Björk", "Air"])
        XCTAssertEqual(weights.first?.weight, 1)
        XCTAssertEqual(weights.first?.idHint, "123", "a library ID isn't a catalog ID; the catalog one is used")
    }

    // MARK: - Apple Music catalog reads

    /// A seed from the library has no catalog artist ID: its artist is found by name (the exact
    /// name over the catalog's first hit), then the artist's similar artists' top songs come in
    /// a second request, and those lead the suggestions. Asking again reads nothing new.
    func testCatalogSourceFindsArtistsByNameAndCachesWhatItRead() async throws {
        let catalog = SampleAutoplayCatalog()
        catalog.matches["Daft Punk"] = [
            AppleMusicAutoplayArtistMatch(id: "9", name: "Daft Punk Tribute Band"),
            AppleMusicAutoplayArtistMatch(id: "1", name: "Daft Punk"),
        ]
        catalog.artists["1"] = .init(
            id: "1", similarArtistIDs: ["2", "3"], topSongs: [Self.track("own", title: "Own Hit", artist: "Daft Punk")])
        catalog.artists["2"] = .init(
            id: "2", similarArtistIDs: [], topSongs: [Self.track("j1", title: "Genesis", artist: "Justice")])
        catalog.artists["3"] = .init(
            id: "3", similarArtistIDs: [], topSongs: [Self.track("c1", title: "Kids", artist: "MGMT")])
        let source = AppleMusicAutoplaySource(catalog: catalog)
        let seeds = [
            QueueAutoplaySeed(
                uri: "applemusic:song:i.lib", title: "Get Lucky", artists: ["Daft Punk"], artistIDs: ["r.lib"])
        ]

        let first = try await source.candidates(for: seeds)
        let ranked = QueueAutoplayRanking.pick(first, count: 3, excluded: [], lastArtistKey: nil).map(\.id)
        XCTAssertEqual(ranked, ["j1", "c1", "own"], "similar artists first, the seed artist's own hit last")
        XCTAssertEqual(catalog.searches, ["Daft Punk"])
        XCTAssertEqual(
            catalog.reads, [.init(ids: ["1"], includeSimilar: true), .init(ids: ["2", "3"], includeSimilar: false)])

        let again = try await source.candidates(for: seeds)
        XCTAssertEqual(again, first)
        XCTAssertEqual(catalog.searches.count, 1, "the name lookup is kept for the session")
        XCTAssertEqual(catalog.reads.count, 2, "artists already read aren't asked for again")
    }

    /// A seed that carries a catalog artist ID skips the search; a name the catalog doesn't
    /// know adds nothing and isn't searched twice; with no exact name the catalog's first hit
    /// is used.
    func testCatalogSourceUsesCatalogIDsAndRemembersUnknownNames() async throws {
        let catalog = SampleAutoplayCatalog()
        catalog.matches["Nobody Known"] = []
        catalog.matches["Air & Friends"] = [AppleMusicAutoplayArtistMatch(id: "5", name: "Air")]
        catalog.artists["4"] = .init(
            id: "4", similarArtistIDs: [], topSongs: [Self.track("b1", title: "Hyperballad", artist: "Björk")])
        catalog.artists["5"] = .init(
            id: "5", similarArtistIDs: [], topSongs: [Self.track("a1", title: "Playground Love", artist: "Air")])
        let source = AppleMusicAutoplaySource(catalog: catalog)
        let seeds = [
            QueueAutoplaySeed(uri: "applemusic:song:b", title: "Joga", artists: ["Björk"], artistIDs: ["4"]),
            QueueAutoplaySeed(uri: "applemusic:song:n", title: "Unknown", artists: ["Nobody Known"]),
            QueueAutoplaySeed(uri: "applemusic:song:a", title: "La Femme", artists: ["Air & Friends"]),
        ]

        let found = try await source.candidates(for: seeds).map(\.track.id)
        _ = try await source.candidates(for: seeds)

        XCTAssertEqual(Set(found), ["b1", "a1"])
        XCTAssertEqual(
            catalog.searches, ["Nobody Known", "Air & Friends"],
            "a catalog ID needs no search, and each name is searched once")
    }

    /// More than 25 similar artists go to the catalog in batches of 25, and an artist the
    /// catalog doesn't return is asked for once.
    func testCatalogSourceReadsSimilarArtistsInBatchesOf25() async throws {
        let catalog = SampleAutoplayCatalog()
        let seedArtists = (101...104).map(String.init)
        for (index, id) in seedArtists.enumerated() {
            let similar = (0..<AppleMusicAutoplaySource.similarArtistLimit).map { "sim\(index)-\($0)" }
            catalog.artists[id] = .init(id: id, similarArtistIDs: similar, topSongs: [])
            for similarID in similar where similarID != "sim0-0" {
                catalog.artists[similarID] = .init(
                    id: similarID, similarArtistIDs: [],
                    topSongs: [Self.track("song-\(similarID)", title: "Song \(similarID)", artist: similarID)]
                )
            }
        }
        let source = AppleMusicAutoplaySource(catalog: catalog)
        let seeds = seedArtists.map {
            QueueAutoplaySeed(uri: "applemusic:song:\($0)", title: $0, artists: [$0], artistIDs: [$0])
        }

        let found = try await source.candidates(for: seeds)
        _ = try await source.candidates(for: seeds)

        let topSongReads = catalog.reads.filter { !$0.includeSimilar }
        XCTAssertEqual(topSongReads.map(\.ids.count), [25, 7], "32 similar artists in batches of 25")
        XCTAssertEqual(found.count, 31, "the artist the catalog didn't return adds nothing")
        XCTAssertEqual(catalog.reads.count, 3, "nothing is read twice, not even the missing artist")
    }

    static func track(_ id: String, title: String, artist: String) -> MusicTrack {
        MusicTrack(
            id: id,
            name: title,
            artists: [artist],
            albumArtworkURL: nil,
            durationMilliseconds: 200_000,
            isExplicit: false,
            isPlayable: true,
            linkedFromID: nil,
            uri: "applemusic:song:\(id)"
        )
    }
}

extension QueueAutoplay {
    /// Waits until Autoplay has nothing left to do.
    func settle() async {
        await recount?.value
        while let worker {
            await worker.value
            if self.worker == worker { break }
        }
    }
}

/// Suggests sample songs `new-1`, `new-2`, … best first, spread over five artists, plus the
/// seeds themselves (which Autoplay must never add again). Records every request.
@MainActor
final class SampleAutoplaySource: QueueAutoplaySource {
    var poolSize = 200
    /// Suggestions to give instead of the sample pool.
    var fixed: [QueueAutoplayCandidate]?
    /// Runs while a request is out, as if the listener did something meanwhile.
    var duringRequest: (@MainActor () async -> Void)?
    private(set) var requests: [[QueueAutoplaySeed]] = []

    func candidates(for seeds: [QueueAutoplaySeed]) async throws -> [QueueAutoplayCandidate] {
        requests.append(seeds)
        if let duringRequest {
            self.duringRequest = nil
            await duringRequest()
        }
        if let fixed { return fixed }
        let fresh = (1...max(1, poolSize)).prefix(poolSize).map { index in
            QueueAutoplayCandidate(
                track: MusicTrack(
                    id: "new-\(index)",
                    name: "New \(index)",
                    artists: ["Sample Artist \(index % 5)"],
                    albumArtworkURL: nil,
                    durationMilliseconds: 200_000,
                    isExplicit: false,
                    isPlayable: true,
                    linkedFromID: nil,
                    uri: "applemusic:song:new-\(index)"
                ),
                score: Double(1000 - index)
            )
        }
        let echoes = seeds.compactMap(\.uri).map { uri in
            QueueAutoplayCandidate(
                track: MusicTrack(
                    id: uri, name: uri, artists: ["Artist"], albumArtworkURL: nil, durationMilliseconds: 200_000,
                    isExplicit: false, isPlayable: true, linkedFromID: nil, uri: uri
                ),
                score: 5000
            )
        }
        return echoes + fresh
    }
}

/// Answers Autoplay's catalog reads from sample artists and records them.
final class SampleAutoplayCatalog: AppleMusicAutoplayCatalog, @unchecked Sendable {
    struct Read: Equatable {
        let ids: [String]
        let includeSimilar: Bool
    }

    var matches: [String: [AppleMusicAutoplayArtistMatch]] = [:]
    var artists: [String: AppleMusicAutoplayCatalogArtist] = [:]
    private(set) var searches: [String] = []
    private(set) var reads: [Read] = []

    func autoplayArtistMatches(named name: String, limit: Int) async throws -> [AppleMusicAutoplayArtistMatch] {
        searches.append(name)
        return Array((matches[name] ?? []).prefix(limit))
    }

    func autoplayArtists(ids: [String], includeSimilar: Bool) async throws -> [AppleMusicAutoplayCatalogArtist] {
        reads.append(Read(ids: ids, includeSimilar: includeSimilar))
        return ids.compactMap { id in
            artists[id].map {
                AppleMusicAutoplayCatalogArtist(
                    id: $0.id, similarArtistIDs: includeSimilar ? $0.similarArtistIDs : [], topSongs: $0.topSongs)
            }
        }
    }
}

/// Autoplay's catalog reads offline, through the same logged read as the real ones: the error
/// prints its request like `MusicDataRequest.Error` does, URL, searched name and headers.
final class OfflineAutoplayCatalog: AppleMusicAutoplayCatalog, @unchecked Sendable {
    static let userToken = "AmUserTok631"

    /// Offline, and printing itself with its whole request as `MusicDataRequest.Error` does.
    private struct RequestFailed: Error, CustomNSError, CustomStringConvertible {
        static let errorDomain = NSURLErrorDomain
        let url: String
        var errorCode: Int { NSURLErrorNotConnectedToInternet }
        var description: String {
            #"request failed: GET \#(url) ["Music-User-Token": "\#(OfflineAutoplayCatalog.userToken)"]"#
        }
    }

    private func offline(_ url: String) -> Error { RequestFailed(url: url) }

    func autoplayArtistMatches(named name: String, limit: Int) async throws -> [AppleMusicAutoplayArtistMatch] {
        let url = "https://api.music.apple.com/v1/catalog/ch/search?term=\(name)&types=artists&limit=\(limit)"
        return try await MusicKitContentSource.logged("autoplay artist search (\(SpotiglassLog.personal(name)))") {
            () async throws -> [AppleMusicAutoplayArtistMatch] in throw self.offline(url)
        }
    }

    func autoplayArtists(ids: [String], includeSimilar: Bool) async throws -> [AppleMusicAutoplayCatalogArtist] {
        let url = "https://api.music.apple.com/v1/catalog/ch/artists?ids=\(ids.joined(separator: ","))"
        return try await MusicKitContentSource.logged("autoplay artists read (\(ids.count) ids)") {
            () async throws -> [AppleMusicAutoplayCatalogArtist] in throw self.offline(url)
        }
    }
}

extension QueueAutoplayRanking {
    /// The songs Autoplay would add in a row when the player takes every one: the order of
    /// ``ordered(_:excluded:)`` spread over artists by ``ArtistSpread``, as the add loop does.
    static func pick(
        _ candidates: [QueueAutoplayCandidate],
        count: Int,
        excluded: Set<String>,
        lastArtistKey: String?
    ) -> [MusicTrack] {
        var remaining = ordered(candidates, excluded: excluded)
        var picks: [MusicTrack] = []
        var spread = ArtistSpread(lastArtistKey: lastArtistKey)
        while picks.count < count, let index = spread.nextIndex(in: remaining) {
            let track = remaining.remove(at: index)
            spread.queued(track)
            picks.append(track)
        }
        return picks
    }
}

// MARK: - Removing from the queue (#628)

extension QueueAutoplayTests {
    /// A song the listener takes out of the queue while Autoplay is on, then the next song
    /// starts: Autoplay fills the queue up again, but never with the removed song, even when
    /// the suggestions rank it first.
    func testARemovedSongIsNotAddedBack() async throws {
        let h = makeHarness()
        let removed = seeds[2]
        h.source.fixed =
            [Self.candidate(removed, score: 9_000)]
            + (1...30).map { Self.candidate("applemusic:song:new-\($0)", score: Double(1_000 - $0)) }
        try await h.provider.play(.items(uris: seeds, startURI: nil), deviceID: deviceID)
        try await notePlaying(h)
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        let before = try await upcoming(h)
        XCTAssertEqual(before.filter { $0 == removed }.count, 1)

        // What the queue panel sends for the row the listener removed.
        let removal = QueueRemoval(position: try XCTUnwrap(before.firstIndex(of: removed)), uri: removed)
        let receipt = try await h.provider.removeFromQueue(
            [removal], seen: QueueSnapshot(current: h.player.readState().current?.uri, upcoming: before))
        h.autoplay.listenerRemoved(receipt.tracks)
        let rightAfter = try await upcoming(h)
        XCTAssertFalse(rightAfter.contains(removed))

        for _ in 0..<3 { try await next(h) }

        let after = try await upcoming(h)
        XCTAssertFalse(after.contains(removed), "Autoplay brought back the removed song: \(after)")
        XCTAssertNotEqual(current(h), removed)
        XCTAssertEqual(after.count, 8, "the queue is filled up again")
    }

    private static func candidate(_ uri: String, score: Double) -> QueueAutoplayCandidate {
        QueueAutoplayCandidate(
            track: MusicTrack(
                id: uri, name: uri, artists: ["Artist \(uri.suffix(1))"], albumArtworkURL: nil,
                durationMilliseconds: 200_000,
                isExplicit: false, isPlayable: true, linkedFromID: nil, uri: uri
            ),
            score: score
        )
    }
}

// MARK: - The player jumping after Autoplay's adds (#735)

extension QueueAutoplayTests {
    /// #735 as it happened: a song started in a 435-song library playlist with Autoplay on. On
    /// macOS 27 each add at the end was followed by the player moving to the next song, which
    /// made Autoplay add again: 15 songs in 18 s, no skip sent. With a long list still ahead,
    /// Autoplay adds nothing, so the song plays on and the next one is the playlist's next.
    func testALongPlaylistPlaysOnWhenThePlayerJumpsAfterEachAdd() async throws {
        let clock = ManualClock()
        let h = makeHarness(now: clock.now)
        h.player.jumpsAfterAppend = true
        let playlist = (1...435).map { "applemusic:song:i.\($0)" }
        h.autoplay.setEnabled(true)
        try await h.provider.play(.items(uris: playlist, startURI: playlist[8]), deviceID: deviceID)

        // What the session does: every new song the player reports goes to Autoplay.
        for _ in 0..<15 {
            try await notePlaying(h)
            clock.advance(by: .milliseconds(600))
        }

        XCTAssertEqual(current(h), playlist[8], "the started song still plays")
        let next = try await upcoming(h).first
        XCTAssertEqual(next, playlist[9], "the next song is the playlist's next")
        XCTAssertFalse(h.player.commands.contains { $0.hasPrefix("append ") }, "nothing added with 426 songs ahead")
    }

    /// Near the end of the queue Autoplay must add, and if the player then moves on right after
    /// each add, Autoplay stops after two such jumps instead of feeding the loop, and says so.
    /// Turning it off and on tries again.
    func testAutoplayStopsAddingWhenThePlayerJumpsAfterEachAdd() async throws {
        let clock = ManualClock()
        let h = makeHarness(fillTarget: 4, now: clock.now)
        try await h.provider.play(.items(uris: seeds, startURI: nil), deviceID: deviceID)
        h.autoplay.setEnabled(true)
        try await notePlaying(h)
        let appendsAfterFill = h.player.commands.filter { $0.hasPrefix("append ") }.count
        XCTAssertGreaterThan(appendsAfterFill, 0, "the short queue was filled")

        h.player.jumpsAfterAppend = true
        // A song ends normally and starts the loop: add, jump, add, jump.
        clock.advance(by: .seconds(200))
        try await next(h)
        for _ in 0..<10 {
            clock.advance(by: .milliseconds(200))
            try await notePlaying(h)
        }

        XCTAssertEqual(h.autoplay.status, .heldAfterJumps)
        let appendsInLoop = h.player.commands.filter { $0.hasPrefix("append ") }.count - appendsAfterFill
        XCTAssertLessThanOrEqual(appendsInLoop, QueueAutoplay.jumpLimit + 1, "Autoplay kept feeding the loop")
        let settled = h.player.commands.count
        clock.advance(by: .milliseconds(200))
        try await notePlaying(h)
        XCTAssertEqual(h.player.commands.count, settled, "held: a new song adds nothing")

        h.player.jumpsAfterAppend = false
        h.autoplay.setEnabled(false)
        h.autoplay.setEnabled(true)
        await h.autoplay.settle()
        XCTAssertNotEqual(h.autoplay.status, .heldAfterJumps)
    }

    /// After Autoplay stopped adding, a skip keeps it stopped, and starting something new lets it
    /// try again without turning it off and on (#735).
    func testStartingSomethingNewAfterAutoplayStoppedTriesAgain() async throws {
        let clock = ManualClock()
        let h = makeHarness(fillTarget: 4, now: clock.now)
        try await h.provider.play(.items(uris: seeds, startURI: nil), deviceID: deviceID)
        h.autoplay.setEnabled(true)
        try await notePlaying(h)
        h.player.jumpsAfterAppend = true
        clock.advance(by: .seconds(200))
        try await next(h)
        for _ in 0..<10 {
            clock.advance(by: .milliseconds(200))
            try await notePlaying(h)
        }
        XCTAssertEqual(h.autoplay.status, .heldAfterJumps)

        h.player.jumpsAfterAppend = false
        clock.advance(by: .seconds(5))
        try await next(h)
        XCTAssertEqual(h.autoplay.status, .heldAfterJumps, "a skip doesn't start Autoplay again")

        let other = (1...3).map { "applemusic:song:other-\($0)" }
        clock.advance(by: .seconds(5))
        try await h.provider.play(.items(uris: other, startURI: nil), deviceID: deviceID)
        try await notePlaying(h)
        XCTAssertEqual(h.autoplay.status, .on, "a new play lets Autoplay add again")
        let ahead = try await upcoming(h).count
        XCTAssertEqual(ahead, 4, "the new short queue was filled")
    }

    /// The names the playback log gives Wax's commands: a new queue or its play is something new,
    /// the skips and stop keep the queue, and no command is none.
    func testTheLoggedCommandNamesMapToANewPlayOrASkip() {
        XCTAssertEqual(QueueAutoplay.SongCommand(named: "setQueue"), .newQueue)
        XCTAssertEqual(QueueAutoplay.SongCommand(named: "play"), .newQueue)
        XCTAssertEqual(QueueAutoplay.SongCommand(named: "skipToNext"), .skip)
        XCTAssertEqual(QueueAutoplay.SongCommand(named: "skipToPrevious"), .skip)
        XCTAssertEqual(QueueAutoplay.SongCommand(named: "stop"), .skip)
        XCTAssertNil(QueueAutoplay.SongCommand(named: nil))
        // Each name PlaybackTrace counts as moving to another song maps to one of the two.
        for name in PlaybackTrace.songChangingCommands {
            XCTAssertNotNil(QueueAutoplay.SongCommand(named: name), name)
        }
    }

    /// Skipping right after Autoplay added songs is the listener's own move, never a jump.
    func testSkippingRightAfterAnAddDoesntStopAutoplay() async throws {
        let clock = ManualClock()
        let h = makeHarness(fillTarget: 4, now: clock.now)
        try await h.provider.play(.items(uris: seeds, startURI: nil), deviceID: deviceID)
        h.autoplay.setEnabled(true)
        try await notePlaying(h)
        for _ in 0..<6 {
            clock.advance(by: .milliseconds(100))
            try await next(h)
        }
        XCTAssertEqual(h.autoplay.status, .on)
        let ahead = try await upcoming(h).count
        XCTAssertEqual(ahead, 4)
    }

    /// The log line for a song change says why, as far as the log can tell (#735).
    func testSongChangeReasonTellsAnEndFromMusicKitMovingOn() {
        typealias Change = AppleMusicSongChange
        XCTAssertEqual(
            Change.reason(before: .init(positionMilliseconds: 400, durationMilliseconds: 215_000), command: nil),
            "MusicKit moved on by itself, no song command sent: the song before stopped at 0:00.4 of 3:35.0"
        )
        XCTAssertEqual(
            Change.reason(before: .init(positionMilliseconds: 213_500, durationMilliseconds: 215_000), command: nil),
            "the song before ended (3:33.5 of 3:35.0)"
        )
        XCTAssertEqual(
            Change.reason(
                before: .init(positionMilliseconds: 400, durationMilliseconds: 215_000), command: "skipToNext"),
            "after skipToNext"
        )
        XCTAssertNil(Change.reason(before: nil, command: nil))
    }
}

/// A clock a test moves by hand; only the main actor's tests touch it.
final class ManualClock: @unchecked Sendable {
    private var instant = ContinuousClock.now

    func advance(by duration: Duration) { instant = instant.advanced(by: duration) }

    var now: () -> ContinuousClock.Instant { { self.instant } }
}
