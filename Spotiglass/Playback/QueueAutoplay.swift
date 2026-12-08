import Combine
import Foundation

/// A song in the recent queue that steers Autoplay (#613).
struct QueueAutoplaySeed: Equatable {
    let uri: String?
    let title: String
    let artists: [String]
    /// The service's artist IDs when known; a source may look the artists up by name otherwise.
    let artistIDs: [String]
    /// How much this song steers: songs the listener picked count fully, songs Autoplay
    /// added itself less, so a few songs added by hand turn the queue towards them.
    let weight: Double

    init(uri: String?, title: String, artists: [String], artistIDs: [String] = [], weight: Double = 1) {
        self.uri = uri
        self.title = title
        self.artists = artists
        self.artistIDs = artistIDs
        self.weight = weight
    }

    init(track: MusicTrack, weight: Double = 1) {
        self.init(
            uri: track.uri,
            title: track.name,
            artists: track.artists,
            artistIDs: track.artistRefs.map(\.id),
            weight: weight
        )
    }

    func weighted(_ weight: Double) -> QueueAutoplaySeed {
        QueueAutoplaySeed(uri: uri, title: title, artists: artists, artistIDs: artistIDs, weight: weight)
    }

    var identityKeys: Set<String> {
        QueueAutoplayIdentity.keys(uri: uri, title: title, artists: artists)
    }
}

/// A song a source suggests, with how strongly the recent queue points at it.
struct QueueAutoplayCandidate: Equatable {
    let track: MusicTrack
    let score: Double
}

/// Finds new songs in the style of the seeds. One per service; `nil` where a service offers
/// nothing to build it from.
protocol QueueAutoplaySource: AnyObject {
    func candidates(for seeds: [QueueAutoplaySeed]) async throws -> [QueueAutoplayCandidate]
}

/// What Autoplay needs from the player: what is queued after the current song, and a way to put
/// a song at the very end, after everything already queued.
@MainActor
protocol QueueAutoplayPlayer: AnyObject {
    func autoplayUpcoming() async throws -> QueueAutoplayUpcoming
    /// `isWanted` is asked right before the queue changes, so an add still waiting when
    /// Autoplay is turned off leaves the queue alone.
    func autoplayAppend(_ track: MusicTrack, isWanted: @escaping @MainActor () -> Bool) async throws
}

/// What is queued after the current song. Spotify's queue also holds podcast episodes: they
/// steer nothing, but they are still ahead, so a song added then would play before them.
struct QueueAutoplayUpcoming: Equatable {
    /// Every item ahead, songs and episodes, in the order they play.
    var items: [MusicPlaybackItem]
    /// Where the answer comes from, and for a server's what it says plays (#777).
    var origin: MusicPlaybackQueue.Origin

    init(items: [MusicPlaybackItem], origin: MusicPlaybackQueue.Origin = .player) {
        self.items = items
        self.origin = origin
    }

    init(_ queue: MusicPlaybackQueue) {
        self.init(items: queue.queue, origin: queue.origin)
    }

    var tracks: [MusicTrack] {
        items.compactMap { item in
            if case .track(let track) = item { return track }
            return nil
        }
    }

    /// Right after a song change Spotify can still answer with the queue from before it, which
    /// lists the song that just started first. That song is playing, not ahead. Such an answer
    /// still says the song before it plays; one that already says this song plays is current,
    /// so the same song first is one queued again on purpose and stays ahead (#777). A read from
    /// the player itself can't lag.
    ///
    /// `copiesBeforeRestart`: the song started again from a copy of it queued next, and this
    /// many copies were ahead before. The answer says this song plays either way, so it is told
    /// by the copies: a current one lists one fewer, a lagging one still lists the copy that
    /// started.
    func withoutPlaying(_ playingKeys: Set<String>, copiesBeforeRestart: Int? = nil) -> QueueAutoplayUpcoming {
        guard case .server = origin,
            case .track(let first) = items.first,
            !QueueAutoplayIdentity.keys(first).isDisjoint(with: playingKeys)
        else { return self }
        if let copiesBeforeRestart {
            guard leadingCopies(of: playingKeys) >= copiesBeforeRestart else { return self }
        } else if says(playingKeys) {
            return self
        }
        return QueueAutoplayUpcoming(items: Array(items.dropFirst()), origin: origin)
    }

    /// How many copies of the song playing come first ahead, one after the other.
    func leadingCopies(of playingKeys: Set<String>) -> Int {
        items.prefix { item in
            guard case .track(let track) = item else { return false }
            return !QueueAutoplayIdentity.keys(track).isDisjoint(with: playingKeys)
        }.count
    }

    /// Whether this answer already says the song playing plays, so it is from this play of it.
    func says(_ playingKeys: Set<String>) -> Bool {
        guard case .server(.track(let playing)) = origin else { return false }
        return !QueueAutoplayIdentity.keys(playing).isDisjoint(with: playingKeys)
    }
}

/// The same song under different IDs (a library copy and its catalog song, or another edition)
/// must count as heard, so a song is known by its URI and by its title and first artist.
enum QueueAutoplayIdentity {
    static func keys(uri: String?, title: String, artists: [String]) -> Set<String> {
        var keys: Set<String> = []
        if let uri = MusicPlayableURI.canonical(uri) { keys.insert("uri:\(uri)") }
        let normalizedTitle = normalizedTitle(title)
        if !normalizedTitle.isEmpty {
            keys.insert("song:\(normalizedTitle)|\(artists.first.map(normalized) ?? "")")
        }
        return keys
    }

    static func keys(_ track: MusicTrack) -> Set<String> {
        keys(uri: track.uri, title: track.name, artists: track.artists)
    }

    static func artistKey(_ track: MusicTrack) -> String {
        track.artists.first.map(normalized) ?? ""
    }

    static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    /// Drops what editions add to a title ("(Remastered 2011)", "[Live]", "- Radio Edit").
    static func normalizedTitle(_ title: String) -> String {
        var base = title
        for (open, close) in [("(", ")"), ("[", "]")] {
            while let start = base.range(of: open),
                let end = base.range(of: close, range: start.upperBound..<base.endIndex)
            {
                base.removeSubrange(start.lowerBound..<end.upperBound)
            }
        }
        if let dash = base.range(of: " - ") {
            base = String(base[..<dash.lowerBound])
        }
        return normalized(base)
    }
}

/// The recent queue's artists, as every service's source weighs them.
enum QueueAutoplayArtistWeights {
    struct WeightedArtist: Equatable {
        let name: String
        /// The service's artist ID when the source can use it.
        var idHint: String?
        var weight: Double
    }

    /// The recent queue's artists, most weighted first; each song's weight goes to its first
    /// artist, who leads the song. `idHint` keeps the seed's first artist ID when it is one the
    /// source can use.
    static func weights(
        _ seeds: [QueueAutoplaySeed],
        idHint: (String) -> Bool = { _ in false }
    ) -> [WeightedArtist] {
        var artists: [WeightedArtist] = []
        for seed in seeds {
            guard let name = seed.artists.first?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
                continue
            }
            let key = QueueAutoplayIdentity.normalized(name)
            let hint = seed.artistIDs.first.flatMap { idHint($0) ? $0 : nil }
            if let index = artists.firstIndex(where: { QueueAutoplayIdentity.normalized($0.name) == key }) {
                artists[index].weight += seed.weight
                if artists[index].idHint == nil { artists[index].idHint = hint }
            } else {
                artists.append(WeightedArtist(name: name, idHint: hint, weight: seed.weight))
            }
        }
        return artists.enumerated()
            .sorted {
                $0.element.weight != $1.element.weight ? $0.element.weight > $1.element.weight : $0.offset < $1.offset
            }
            .map(\.element)
    }
}

/// Orders the suggested songs Autoplay adds. Pure: the same input always gives the same order.
enum QueueAutoplayRanking {
    /// Playable suggestions, highest score first, without `excluded` songs and without the same
    /// song twice.
    static func ordered(_ candidates: [QueueAutoplayCandidate], excluded: Set<String>) -> [MusicTrack] {
        let ordered = candidates.enumerated()
            .filter { $0.element.track.isPlayable != false && MusicPlayableURI.canonical($0.element.track.uri) != nil }
            .sorted { lhs, rhs in
                lhs.element.score != rhs.element.score
                    ? lhs.element.score > rhs.element.score
                    : lhs.offset < rhs.offset
            }
            .map(\.element.track)

        var taken: Set<String> = excluded
        var remaining: [MusicTrack] = []
        for track in ordered {
            let keys = QueueAutoplayIdentity.keys(track)
            guard taken.isDisjoint(with: keys) else { continue }
            taken.formUnion(keys)
            remaining.append(track)
        }
        return remaining
    }

    /// Spreads artists over the songs queued one after another: the best song by an artist not
    /// just queued and not queued yet in this batch; then one only not just queued; then the
    /// best left. Moves on only for songs that really went in, so a refused song doesn't
    /// count.
    struct ArtistSpread {
        private var lastArtist: String?
        private var batchArtists: Set<String> = []

        init(lastArtistKey: String?) {
            lastArtist = lastArtistKey
        }

        func nextIndex(in remaining: [MusicTrack]) -> Int? {
            guard !remaining.isEmpty else { return nil }
            return remaining.firstIndex { track in
                let artist = QueueAutoplayIdentity.artistKey(track)
                return artist != lastArtist && !batchArtists.contains(artist)
            } ?? remaining.firstIndex { QueueAutoplayIdentity.artistKey($0) != lastArtist } ?? 0
        }

        mutating func queued(_ track: MusicTrack) {
            let artist = QueueAutoplayIdentity.artistKey(track)
            batchArtists.insert(artist)
            lastArtist = artist
        }
    }
}

/// Autoplay for the queue (#613), like Autoplay in the Music app: while it is on, the queue
/// never runs out. It keeps ``fillTarget`` songs queued after the current one, from the recent
/// queue's style: each new song that leaves fewer than that ahead adds one at the end. While a
/// long list is still ahead it leaves the queue alone (#735: on macOS 27 each add to a long
/// library playlist was followed by the player jumping to the next song). If the player still
/// moves on right after its adds, it stops adding until it is turned off and on again or
/// something new is played. Songs
/// only ever go at the end, so what the listener queued stays where it was, and turning it off
/// leaves the queue as it is. Each service's playback host owns one
/// (``forService(_:session:provider:)``).
@MainActor
final class QueueAutoplay: ObservableObject {
    enum Status: Equatable {
        case off
        /// On, nothing to do right now.
        case on
        /// Looking for songs or adding them.
        case finding
        /// The source had nothing new left in this style.
        case noMatches
        /// Reading the queue or adding failed; the next song tries again.
        case failed
        /// The player moved to the next song right after Autoplay's adds again and again (#735),
        /// so it stopped adding until it is turned off and on or something new is played.
        case heldAfterJumps
    }

    @Published private(set) var status: Status

    /// A command Wax sent that moves the player to another song (#735).
    enum SongCommand: Equatable {
        /// Next, previous or stop: the same queue goes on.
        case skip
        /// A new play: the listener started something new.
        case newQueue

        /// From the name ``PlaybackTrace`` logs the command under.
        init?(named name: String?) {
            switch name {
            case nil: return nil
            case "setQueue", "play": self = .newQueue
            default: self = .skip
            }
        }
    }

    /// `nil` when the service has nothing to build Autoplay from; the control is then hidden.
    private let source: (any QueueAutoplaySource)?
    /// The queue it reads and adds to. Holds the provider, never this object, so no cycle.
    var player: (any QueueAutoplayPlayer)?
    private var sessionChanges: AnyCancellable?
    private var progressChanges: AnyCancellable?
    private var playerNextChanges: AnyCancellable?
    private var flagChanges: AnyCancellable?
    private let flag: StoredFlag
    /// Songs kept queued after the current one while Autoplay is on.
    let fillTarget: Int
    /// How many of the most recent songs (played, playing and queued) steer the suggestions.
    let windowSize: Int
    /// The weight of a song Autoplay added itself, against 1 for one the listener picked.
    let addedSongWeight: Double
    /// The service whose queue this fills, so the app can say what its songs come from.
    let service: MusicService?
    /// Sends after songs were added, so every window's queue panel shows them.
    let queueChanged = PassthroughSubject<Void, Never>()

    /// Songs that started playing this session, oldest first, at most ``historyLimit``.
    private var played: [QueueAutoplaySeed] = []
    /// Every song heard this session, by identity key; Autoplay never adds one of them again.
    private var heardKeys: Set<String> = []
    /// Songs Autoplay added this session.
    private var addedKeys: Set<String> = []
    /// Songs that could not be added (not in the storefront, blocked as explicit).
    private var failedKeys: Set<String> = []
    /// How often each song failed to add with a plain failure while the next song went in, by
    /// identity key (#626). Such a failure may be the song or a passing hiccup, so the song is
    /// ruled out only once it fails like that ``plainFailureLimit`` times; otherwise it would
    /// rank first and stop every round.
    private var plainFailures: [String: Int] = [:]
    /// Plain failures of one song after which Autoplay skips it for the session (#626).
    static let plainFailureLimit = 2
    /// Songs the listener took out of the queue this session (#628): Autoplay doesn't bring
    /// them back.
    private(set) var removedKeys: Set<String> = []
    private var currentKeys: Set<String> = []
    private var currentSeed: QueueAutoplaySeed?
    /// The player's last position report, to tell the song starting again from the top. The
    /// session doesn't publish a report of the same song that only moves the position, so
    /// that comes from ``positionReported(_:)`` (#777).
    private var lastPosition: PlaybackProgressAnchor?
    /// When ``lastPosition`` came, by ``now``: the time since then is how long a copy that a
    /// read finds playing can have played at most (#1015).
    private var lastPositionAt: ContinuousClock.Instant?
    /// How many copies of the song playing the last queue read had next, queued on purpose
    /// (#777). Such a copy starting is no new song by identity, so it is told by the song
    /// starting again.
    private var copiesOfCurrentAhead = 0
    /// The song just started again from one of those copies, with this many ahead before: the
    /// next read tells by them whether it lags.
    private var copiesBeforeRestart: Int?
    /// What plays next as Wax's own player listed it in the report that brought the latest
    /// position (Spotify's Web Playback SDK `next_tracks`), or `nil` when that position came
    /// from elsewhere (a read of the queue's device). From the report of the song starting
    /// again, it already has copies queued from another app and other editions, which the last
    /// queue read may not (#930).
    private var nextFromPlayer: [PlaybackNowPlaying]?
    /// Whether Wax's own player plays and reports what plays next with every state.
    private var ownPlayerListsNext: @MainActor () -> Bool = { false }
    /// Whether the last queue read came from a server, whose answers can lag a song change.
    private var queueReadCanLag = false
    /// A read of the queue near the end of a song with a copy of it next, while another device
    /// plays: copies queued meanwhile from another app, or other editions, then count when the
    /// copy starts (#930).
    private(set) var recount: Task<Void, Never>?
    /// Each song and each start of it again gets a new number, so a recount from an earlier
    /// one is dropped.
    private var playNumber: UInt64 = 0
    private var recountedThisPlay = false
    /// How close to its end a song with a copy next has the queue read again (#930). A song
    /// shorter than twice this isn't, so the read can't be one right after it started.
    static let recountWindow = 20000
    /// A song that goes back by more than this to within ``restartWindow`` of its start started
    /// again.
    static let restartWindow = 3000
    /// How far into a song a player that is read can first be seen after it started again: up
    /// to one read later, and in the background another device is read every 5 s (#980). A read
    /// that comes later than that (slow, or backed off after a 429 or an error) widens it to the
    /// real time since the read before, up to ``readRestartWindowLimit`` (#1015).
    static let readRestartWindow =
        Int(TransportPollScheduling.backgroundReadInterval.components.seconds) * 1000 + 1000
    /// The widest a read's start window gets: reads back off to at most 16 s after errors, and
    /// a longer gap must not turn a seek back far into the song into the song starting again.
    static let readRestartWindowLimit = 17000

    /// How far into the song a read at `now` can first see it started again: one read gap and a
    /// second, never less than at the background pace and never more than the limit.
    static func readRestartWindow(sinceLastRead gap: Duration?) -> Int {
        guard let gap else { return readRestartWindow }
        let gapMs = Int(gap / .milliseconds(1))
        return min(max(readRestartWindow, gapMs + 1000), readRestartWindowLimit)
    }
    /// The tracks the last queue read returned and the ones added since, by URI, so a song that
    /// starts keeps its artist IDs.
    private var knownTracks: [String: MusicTrack] = [:]
    private let historyLimit = 200

    /// New songs that started since the last look at the queue.
    private var owed = 0
    /// When Autoplay's last add finished, to tell a song the player jumped to right after it
    /// (#735) from one that started because the song before ended or was skipped.
    private var lastAddAt: ContinuousClock.Instant?
    /// New songs in a row that started within ``jumpWindow`` of an add.
    private var jumpsAfterAdds = 0
    private let now: () -> ContinuousClock.Instant
    /// What Wax itself just sent that moves the player to another song, if anything: a new song
    /// then is no jump, and a new play lets Autoplay try again after it stopped.
    private let songCommandSent: @MainActor () -> SongCommand?
    /// A new song this soon after an add is one the add made the player jump to: Autoplay adds
    /// right after a song starts, and a song this short doesn't end on its own that soon.
    static let jumpWindow: Duration = .milliseconds(1500)
    /// After this many such jumps in a row Autoplay stops adding (#735).
    static let jumpLimit = 2
    /// Set when Autoplay is turned on: fill up to ``fillTarget`` even if no song started yet.
    private var needsFill = false
    /// The running fill, if any; tests wait for it.
    private(set) var worker: Task<Void, Never>?
    private var workerGeneration: UInt64 = 0

    init(
        source: (any QueueAutoplaySource)?,
        flag: StoredFlag = .queueAutoplay,
        fillTarget: Int = 8,
        windowSize: Int = 20,
        addedSongWeight: Double = 0.5,
        service: MusicService? = nil,
        now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now },
        songCommandSent: @escaping @MainActor () -> SongCommand? = {
            SongCommand(named: PlaybackTrace.shared.songCommand(within: AppleMusicSongChange.commandWindow))
        }
    ) {
        self.source = source
        self.now = now
        self.songCommandSent = songCommandSent
        self.flag = flag
        self.fillTarget = fillTarget
        self.windowSize = windowSize
        self.addedSongWeight = addedSongWeight
        self.service = service
        status = source != nil && flag.isOn ? .on : .off
        needsFill = source != nil && flag.isOn
    }

    /// The service's one Autoplay follows its player for the whole app, with or without a
    /// window open: every window's queue panel shows this same object, so two windows never
    /// add a song each for the same new song.
    /// `spotifyCatalog` is what Spotify's Autoplay reads; without one (previews) Spotify has
    /// no Autoplay.
    static func forService(
        _ service: MusicService,
        session: PlaybackSessionViewModel,
        provider: any MusicPlaybackProvider,
        spotifyCatalog: (any SpotifyAutoplayCatalog)? = nil
    ) -> QueueAutoplay {
        let autoplay = QueueAutoplay(
            source: source(for: service, spotifyCatalog: spotifyCatalog),
            fillTarget: fillTarget(for: service),
            service: service
        )
        autoplay.follow(session, provider: provider)
        return autoplay
    }

    /// Where each service's Autoplay songs come from. Spotify closed its recommendation and
    /// related-artist endpoints to apps like this one, so its songs come from search and the
    /// listener's own playlists (#617).
    static func source(
        for service: MusicService,
        spotifyCatalog: (any SpotifyAutoplayCatalog)?
    ) -> (any QueueAutoplaySource)? {
        switch service {
        // Screenshot mode's stand-in has no Autoplay: its songs would come from Apple's catalog,
        // which needs an account (#805).
        case .appleMusic: ScreenshotAppleMusic.isActive ? nil : AppleMusicAutoplaySource()
        case .spotify: spotifyCatalog.map { SpotifyAutoplaySource(catalog: $0) }
        }
    }

    /// How many songs Autoplay keeps queued after the current one. Spotify's queue has one
    /// place to add to: after the songs queued by hand but before the rest of the album or
    /// playlist that plays. So on Spotify Autoplay adds only once nothing else is left to
    /// play, one song at a time, and its songs never land ahead of the album's or between
    /// songs the listener queued (#617).
    static func fillTarget(for service: MusicService) -> Int {
        switch service {
        case .appleMusic: 8
        case .spotify: 1
        }
    }

    /// Tells Autoplay about every song the session plays, so each new one adds a song and
    /// steers the next ones.
    func follow(_ session: PlaybackSessionViewModel, provider: any MusicPlaybackProvider) {
        guard isAvailable else { return }
        player = ProviderQueueAutoplayPlayer(provider: provider) { [weak session] in
            session?.commandDeviceID
        }
        sessionChanges = session.connectionStatePublisher
            .sink { [weak self] state in self?.connectionChanged(state) }
        progressChanges = session.progress.$anchor
            .sink { [weak self] anchor in self?.positionReported(anchor) }
        // Wax's own player lists what plays next in each state it reports, before the position
        // of that same report; a player that is read (another device, Apple Music) doesn't.
        playerNextChanges = session.sdkReportedNextTracks
            .sink { [weak self] next in self?.nextFromPlayer = next }
        ownPlayerListsNext = { [weak session] in session.map { !$0.isPlayerStateRead } ?? false }
        // Another device's songs reach Autoplay only through reads, which the session otherwise
        // stops while the app is in the background (#980).
        session.followsOtherDeviceInBackground = { [weak self] in self?.isEnabled ?? false }
        flagChanges = flag.didChange
            .sink { [weak session] _ in
                // In front the session reads anyway; only the background loop depends on this.
                guard let session, !session.isAppActive else { return }
                session.backgroundReadsMayHaveChanged()
            }
    }

    private func connectionChanged(_ state: PlaybackConnectionState) {
        switch state {
        // Only a song that plays counts: a paused one (restored at launch, or skipped to while
        // paused) counts once it plays.
        case .playing(let item):
            nowPlayingChanged(QueueAutoplaySeed(uri: item.uri, title: item.name, artists: item.artists))
        case .disconnected, .unavailable:
            sessionEnded()
        case .connecting, .ready, .transferring, .paused, .error:
            break
        }
    }

    var isAvailable: Bool { source != nil }
    var isEnabled: Bool { isAvailable && flag.isOn }

    func setEnabled(_ enabled: Bool) {
        guard isAvailable, enabled != flag.isOn else { return }
        objectWillChange.send()
        flag.isOn = enabled
        jumpsAfterAdds = 0
        lastAddAt = nil
        if enabled {
            status = .on
            needsFill = true
            kick()
        } else {
            stopWorker()
            owed = 0
            needsFill = false
            status = .off
        }
    }

    /// The player moved to another song (it finished or was skipped) or to none.
    func nowPlayingChanged(_ seed: QueueAutoplaySeed?) {
        guard let seed else { return }
        let keys = seed.identityKeys
        guard keys.isDisjoint(with: currentKeys) else { return }
        currentKeys = keys
        copiesOfCurrentAhead = 0
        copiesBeforeRestart = nil
        newPlay()
        let enriched = seed.uri.flatMap { knownTracks[$0] }.map { QueueAutoplaySeed(track: $0) } ?? seed
        let command = songCommandSent()
        if status == .heldAfterJumps, command == .newQueue {
            // Starting something new tries again (#735).
            SpotiglassLog.info(.playback, "Autoplay adds again: a new play started")
            jumpsAfterAdds = 0
            lastAddAt = nil
            needsFill = true
            status = .on
        }
        let wasAdded = !keys.isDisjoint(with: addedKeys)
        currentSeed = enriched.weighted(wasAdded ? addedSongWeight : 1)
        // Going back to a song heard before adds nothing: only new songs move the queue on.
        guard keys.isDisjoint(with: heardKeys) else { return }
        heardKeys.formUnion(keys)
        if let currentSeed { played.append(currentSeed) }
        if played.count > historyLimit { played.removeFirst(played.count - historyLimit) }
        guard isEnabled, status != .heldAfterJumps else { return }
        if let lastAddAt, lastAddAt.duration(to: now()) < Self.jumpWindow, command == nil {
            jumpsAfterAdds += 1
            SpotiglassLog.info(
                .playback,
                "Autoplay: a new song started \(lastAddAt.duration(to: now())) after my last add (\(jumpsAfterAdds) in a row)"
            )
            if jumpsAfterAdds >= Self.jumpLimit {
                SpotiglassLog.error(
                    .playback,
                    "Autoplay stopped adding: the player moved to the next song right after each of my last \(jumpsAfterAdds) adds"
                )
                stopWorker()
                owed = 0
                needsFill = false
                status = .heldAfterJumps
                return
            }
        } else {
            jumpsAfterAdds = 0
        }
        owed += 1
        kick()
    }

    /// The player reported where the song is. A jump back to its start from further in than
    /// ``restartWindow`` is the song starting again: a copy of it queued next that started is
    /// the same song by identity, so ``nowPlayingChanged(_:)`` doesn't hear of it (#777). A new
    /// song starts from the top too, but the session reports that song first, and it clears
    /// the copy ahead.
    func positionReported(_ anchor: PlaybackProgressAnchor?) {
        let reportedAt = now()
        let sinceLastReport = lastPositionAt.map { reportedAt - $0 }
        defer {
            lastPosition = anchor
            lastPositionAt = anchor == nil ? nil : reportedAt
            nextFromPlayer = nil
        }
        guard let anchor, let lastPosition else { return }
        let expected = lastPosition.interpolatedPositionMs(at: anchor.anchorDate)
        // Wax's own player reports the copy as it starts; another one is seen at its next read,
        // as far into it as the time since the read before (#1015).
        let startWindow =
            ownPlayerListsNext()
            ? Self.restartWindow : Self.readRestartWindow(sinceLastRead: sinceLastReport)
        if anchor.positionMilliseconds < startWindow,
            expected - anchor.positionMilliseconds > Self.restartWindow
        {
            songStartedAgain()
        } else if anchor.durationMilliseconds - anchor.positionMilliseconds <= Self.recountWindow,
            anchor.positionMilliseconds >= Self.recountWindow
        {
            nearTheEnd()
        }
    }

    private func newPlay() {
        playNumber &+= 1
        recountedThisPlay = false
        recount?.cancel()
        recount = nil
    }

    /// The song playing is near its end with a copy of it next. Wax's own player reports what
    /// plays next when the copy starts; another device doesn't, so the queue is read once now
    /// (#930).
    private func nearTheEnd() {
        guard copiesOfCurrentAhead > 0, queueReadCanLag, !recountedThisPlay, !ownPlayerListsNext(), isEnabled,
            let player
        else { return }
        recountedThisPlay = true
        let play = playNumber
        let keys = currentKeys
        recount = Task { @MainActor [weak self] in
            // try?: a failed recount leaves the last read's count, as before it.
            let answer = try? await player.autoplayUpcoming()
            guard let self, self.playNumber == play, !Task.isCancelled else { return }
            self.recount = nil
            // Only an answer that says this song plays: one from before it started would count
            // the copy that is playing now.
            guard let answer, answer.says(keys) else { return }
            // Never fewer: a slow answer can come after the next copy started, before Wax heard
            // it start, and then lists that copy no longer. Lowering the count to it would let
            // that start pass as no copy starting, and the last song would get nothing after it.
            self.copiesOfCurrentAhead = max(self.copiesOfCurrentAhead, answer.leadingCopies(of: keys))
        }
    }

    /// The song playing started again from the top. When a copy of it was queued next, that copy
    /// is playing now and is no longer ahead, so Autoplay looks again (#777).
    private func songStartedAgain() {
        guard copiesOfCurrentAhead > 0 else { return }
        newPlay()
        copiesBeforeRestart = copiesBeforeStartingAgain()
        copiesOfCurrentAhead = 0
        guard isEnabled, status != .heldAfterJumps else { return }
        owed += 1
        kick()
    }

    /// How many copies of the song were ahead before it started again. Wax's own player lists
    /// what plays next in the same report as the copy starting, so that is the copies ahead
    /// now and one more before. Its list is short: when every song on it is a copy, more may
    /// follow, so it is at least one more than those. Without it, the last queue read's count.
    private func copiesBeforeStartingAgain() -> Int {
        guard let next = nextFromPlayer else { return copiesOfCurrentAhead }
        let copiesNow = next.prefix { song in
            !QueueAutoplayIdentity.keys(uri: song.uri, title: song.name, artists: song.artists)
                .isDisjoint(with: currentKeys)
        }.count
        guard copiesNow < next.count else { return max(copiesOfCurrentAhead, copiesNow + 1) }
        return copiesNow + 1
    }

    /// The listener queued a song in the app. A copy of the song playing counts as ahead at
    /// once: the queue is read again only when another song starts, and the copy before it
    /// starting must leave this one ahead (#777). While a look is running, its read may already
    /// list the copy, so it looks again instead of counting it twice. Copies queued from other
    /// apps, and other editions, count from the player's own list or a read near the song's
    /// end (#930).
    func listenerQueued(uri: String) {
        guard !currentKeys.isDisjoint(with: QueueAutoplayIdentity.keys(uri: uri, title: "", artists: [])) else {
            return
        }
        guard worker != nil else {
            copiesOfCurrentAhead += 1
            return
        }
        owed += 1
    }

    /// The listener took these songs out of the queue.
    func listenerRemoved(_ tracks: [MusicTrack]) {
        for track in tracks { removedKeys.formUnion(QueueAutoplayIdentity.keys(track)) }
    }

    /// The listener's Undo put these songs back, so they count as queued again, not removed.
    func listenerRestored(_ tracks: [MusicTrack]) {
        for track in tracks { removedKeys.subtract(QueueAutoplayIdentity.keys(track)) }
    }

    /// Playback disconnected or the service changed: the next session starts fresh.
    func sessionEnded() {
        stopWorker()
        played = []
        heardKeys = []
        addedKeys = []
        failedKeys = []
        plainFailures = [:]
        removedKeys = []
        currentKeys = []
        currentSeed = nil
        lastPosition = nil
        lastPositionAt = nil
        copiesOfCurrentAhead = 0
        copiesBeforeRestart = nil
        newPlay()
        knownTracks = [:]
        owed = 0
        lastAddAt = nil
        jumpsAfterAdds = 0
        needsFill = isEnabled
        if isEnabled { status = .on }
    }

    private func kick() {
        guard worker == nil, isEnabled, status != .heldAfterJumps, player != nil else { return }
        workerGeneration &+= 1
        let generation = workerGeneration
        worker = Task { @MainActor [weak self] in
            await self?.work(generation: generation)
            guard let self, self.workerGeneration == generation else { return }
            self.worker = nil
        }
    }

    private func stopWorker() {
        worker?.cancel()
        worker = nil
        workerGeneration &+= 1
    }

    private func work(generation: UInt64) async {
        let isWanted: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.isEnabled && self.workerGeneration == generation
        }
        while isEnabled, !Task.isCancelled, owed > 0 || needsFill {
            guard let player, let source else { return }
            // Nothing plays yet: the fill waits for the first song, which also gives it a seed.
            guard currentSeed != nil else { return }
            status = .finding
            let owedNow = owed
            needsFill = false
            let upcoming: [MusicTrack]
            let itemsAhead: Int
            do {
                let restartedFrom = copiesBeforeRestart
                copiesBeforeRestart = nil
                let queued = try await player.autoplayUpcoming().withoutPlaying(
                    currentKeys, copiesBeforeRestart: restartedFrom)
                copiesOfCurrentAhead = queued.leadingCopies(of: currentKeys)
                if case .server = queued.origin { queueReadCanLag = true } else { queueReadCanLag = false }
                upcoming = queued.tracks
                itemsAhead = queued.items.count
            } catch {
                guard !Task.isCancelled else { return }
                status = .failed
                owed = 0
                return
            }
            guard isEnabled, !Task.isCancelled else { return }
            // Only queued songs can start next, so the table holds no more than the queue.
            knownTracks = Dictionary(upcoming.map { ($0.uri, $0) }, uniquingKeysWith: { first, _ in first })
            // Only what keeps ``fillTarget`` songs ahead: a long list still ahead gets nothing
            // added, so the player's queue isn't touched while it plays (#735).
            let want = fillTarget - itemsAhead
            guard want > 0 else {
                owed = max(0, owed - owedNow)
                continue
            }

            let seeds = recentSeeds(upcoming: upcoming)
            let candidates: [QueueAutoplayCandidate]
            do {
                candidates = try await source.candidates(for: seeds)
            } catch {
                guard !Task.isCancelled else { return }
                // The catalog read's own line in the call log already has MusicKit's status and code;
                // this one says what Autoplay did about it (#631).
                SpotiglassLog.error(
                    .playback, "Autoplay added nothing: its suggestions didn't load; the next song tries again")
                status = .failed
                owed = 0
                return
            }
            guard isEnabled, !Task.isCancelled else { return }
            var excluded = heardKeys.union(addedKeys).union(failedKeys).union(currentKeys).union(removedKeys)
            for track in upcoming { excluded.formUnion(QueueAutoplayIdentity.keys(track)) }
            let lastArtist =
                upcoming.last.map(QueueAutoplayIdentity.artistKey)
                ?? currentSeed.flatMap { $0.artists.first }.map(QueueAutoplayIdentity.normalized)
            // Every suggestion in order: the next one stands in for a song the player refuses,
            // chosen against the artist that really went in last.
            var remaining = QueueAutoplayRanking.ordered(candidates, excluded: excluded)
            guard !remaining.isEmpty else {
                status = .noMatches
                owed = 0
                return
            }

            var added = 0
            var spread = QueueAutoplayRanking.ArtistSpread(lastArtistKey: lastArtist)
            var stalled = false
            // A song that just failed plainly (#626). It counts against the song only once the
            // next one goes in: then the connection works and it was that song. A second plain
            // failure in a row is likely the connection (MusicKit doesn't always say it is
            // offline), so the round stops and nothing counts.
            var plainlyFailed: MusicTrack?
            while added < want, let index = spread.nextIndex(in: remaining) {
                let track = remaining.remove(at: index)
                guard isEnabled, !Task.isCancelled else { return }
                // The queue may have changed while the suggestions loaded: a song added by hand
                // meanwhile, or a new song playing, isn't added again.
                // try?: if this second read fails, the queue read at the start of the look stands.
                if let queuedNow = try? await player.autoplayUpcoming().tracks {
                    guard isEnabled, !Task.isCancelled else { return }
                    let taken = queuedNow.reduce(into: heardKeys.union(currentKeys).union(removedKeys)) {
                        $0.formUnion(QueueAutoplayIdentity.keys($1))
                    }
                    if !taken.isDisjoint(with: QueueAutoplayIdentity.keys(track)) { continue }
                }
                do {
                    try await player.autoplayAppend(track, isWanted: isWanted)
                    lastAddAt = now()
                    addedKeys.formUnion(QueueAutoplayIdentity.keys(track))
                    knownTracks[track.uri] = track
                    spread.queued(track)
                    added += 1
                    if let failed = plainlyFailed {
                        plainlyFailed = nil
                        countPlainFailure(of: failed)
                    }
                } catch {
                    guard !Task.isCancelled, !(error is CancellationError) else { return }
                    // A refusal of this song rules it out. A plain failure tries the next
                    // suggestion (#626). Anything else (no network, a server error), or a second
                    // plain failure in a row, stops here and the next song tries again, the same
                    // songs included, instead of running through every suggestion.
                    if Self.refusesSong(error) {
                        failedKeys.formUnion(QueueAutoplayIdentity.keys(track))
                        continue
                    }
                    guard Self.isPlainFailure(error), plainlyFailed == nil else {
                        stalled = true
                        break
                    }
                    SpotiglassLog.error(
                        .playback,
                        "Autoplay couldn't add \(track.uri), trying the next suggestion: \(SpotiglassLog.describe(error))"
                    )
                    plainlyFailed = track
                }
            }
            if added > 0 { queueChanged.send() }
            guard isEnabled, !Task.isCancelled else { return }
            owed = max(0, owed - owedNow)
            if added == 0 || stalled {
                status = .failed
                owed = 0
                return
            }
            status = added < want ? .noMatches : .on
            if added < want { owed = 0 }
        }
        if isEnabled, status == .finding { status = .on }
    }

    /// Whether the player turned down this one song (not in the storefront, blocked as explicit,
    /// queued meanwhile), so the next suggestion takes its place.
    static func refusesSong(_ error: Error) -> Bool {
        if error is QueueAppendSkipped { return true }
        guard let error = error as? MusicPlaybackError else { return false }
        switch error.reason {
        case .notFound, .explicitContentRestricted: return true
        default: return false
        }
    }

    /// A failure that names no cause (#626): it may be this song, so it counts against it. No
    /// network, a server error, rate limits, sign-in and permissions are about the connection or
    /// the account, never the song, so they rule nothing out.
    static func isPlainFailure(_ error: Error) -> Bool {
        (error as? MusicPlaybackError)?.reason == .failed
    }

    /// Counts a plain failure against `track`. At its ``plainFailureLimit``th the song is
    /// skipped for the rest of the session.
    private func countPlainFailure(of track: MusicTrack) {
        let keys = QueueAutoplayIdentity.keys(track)
        let count = (keys.compactMap { plainFailures[$0] }.max() ?? 0) + 1
        for key in keys { plainFailures[key] = count }
        guard count >= Self.plainFailureLimit else { return }
        failedKeys.formUnion(keys)
        SpotiglassLog.error(.playback, "Autoplay skips \(track.uri) for this session: adding it failed \(count) times")
    }

    /// The last ``windowSize`` songs of played, playing and queued, in order. A song the
    /// listener picked steers more than one Autoplay added, and newer songs more than older.
    private func recentSeeds(upcoming: [MusicTrack]) -> [QueueAutoplaySeed] {
        var seeds = played
        if let currentSeed, seeds.last?.identityKeys != currentSeed.identityKeys {
            seeds.append(currentSeed)
        }
        for track in upcoming {
            let wasAdded = !QueueAutoplayIdentity.keys(track).isDisjoint(with: addedKeys)
            seeds.append(QueueAutoplaySeed(track: track, weight: wasAdded ? addedSongWeight : 1))
        }
        let window = seeds.suffix(windowSize)
        let count = window.count
        return window.enumerated().map { index, seed in
            // From 0.5 for the oldest song in the window to 1 for the newest.
            let recency = count > 1 ? 0.5 + 0.5 * Double(index) / Double(count - 1) : 1
            return seed.weighted(seed.weight * recency)
        }
    }
}

/// Autoplay's view of a ``MusicPlaybackProvider``: the queue it reads and the end it adds to.
@MainActor
final class ProviderQueueAutoplayPlayer: QueueAutoplayPlayer {
    private let provider: any MusicPlaybackProvider
    private let deviceID: () -> String?

    init(provider: any MusicPlaybackProvider, deviceID: @escaping () -> String?) {
        self.provider = provider
        self.deviceID = deviceID
    }

    func autoplayUpcoming() async throws -> QueueAutoplayUpcoming {
        QueueAutoplayUpcoming(try await provider.fetchQueue())
    }

    func autoplayAppend(_ track: MusicTrack, isWanted: @escaping @MainActor () -> Bool) async throws {
        // No player is no fault of the song, so it doesn't count against it (#626).
        guard let deviceID = deviceID() else { throw QueueAutoplayNoPlayer() }
        try await provider.appendToQueueEnd(track, deviceID: deviceID, isWanted: isWanted)
    }
}

/// Autoplay had no player to add to; tries again on the next song like no network.
struct QueueAutoplayNoPlayer: Error {}

extension StoredFlag {
    /// Whether Autoplay is on. Off until the listener turns it on.
    static let queueAutoplay = StoredFlag.app(key: "queue.autoplay.enabled", defaultValue: false)
}
