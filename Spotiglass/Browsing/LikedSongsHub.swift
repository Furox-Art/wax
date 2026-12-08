import Combine
import Foundation

/// One like or unlike that went through, for every other place that shows Liked Songs.
struct LikedSongsChange: Equatable {
    let service: MusicService
    /// Catalog IDs as ``LibraryEditableTrackURI/trackID(_:)`` reads them.
    let ids: [String]
    /// `nil`: the edit stopped part way for these songs, so whoever shows them asks again.
    let isSaved: Bool?
    /// Who made it, so it doesn't apply its own edit a second time. `nil`: the hub (a heart).
    let origin: ObjectIdentifier?
}

/// Whether the playing song is in Liked Songs, app-wide (#982). Lives with the app rather than
/// with a window's browser, so the heart in the pop-out works with every main window closed, and
/// a like made anywhere (a heart, a song menu in any window) reaches every other window's Liked
/// Songs and song menus through ``changes``.
@MainActor
final class LikedSongsHub: ObservableObject {
    struct Key: Hashable {
        let service: MusicService
        let id: String

        init(service: MusicService, id: String) {
            self.service = service
            self.id = id
        }

        /// The key for a song's URI, `nil` for anything that can't be liked (an episode, a local
        /// file, an ad).
        init?(service: MusicService, uri: String?) {
            guard let id = LibraryEditableTrackURI.trackID(uri) else { return nil }
            self.service = service
            self.id = id
        }
    }

    /// Why a like or unlike didn't go through, shown at the heart that asked for it.
    struct Failure: Equatable, Identifiable {
        let id = UUID()
        let key: Key
        /// The heart that was clicked: only it shows the note, not the same song's heart in
        /// another window.
        let source: UUID?
        let title: String
        let message: String
    }

    /// Answers so far, and what a click set before its request came back.
    @Published private(set) var states: [Key: Bool] = [:]
    @Published private(set) var failure: Failure?
    /// Bumped when an edit somewhere else may have changed songs this hub holds answers for under
    /// another ID (Apple Music knows one song by several), so the hearts ask again.
    @Published private(set) var generation = 0

    let changes = PassthroughSubject<LikedSongsChange, Never>()

    private let makeProvider: (MusicService) -> (any MusicBrowsingProvider)?
    private var providers: [MusicService: any MusicBrowsingProvider] = [:]
    /// Per song, how many clicks so far: a lookup that left before a click doesn't overwrite it.
    private var edits: [Key: Int] = [:]
    /// Each song's lookup on its way. The hub owns it rather than the heart that asked, so a
    /// heart whose task SwiftUI cancels and starts again (an album edit changes ``generation``)
    /// doesn't cut the lookup short: the new ask waits for the same one.
    private var lookups: [Key: Task<Void, Never>] = [:]
    private var editsInFlight: [Key: Int] = [:]
    /// Each song's latest like or unlike, from a heart or a song menu (``inOrder(_:_:)``), which
    /// the next one waits for.
    private var writes: [Key: Task<Void, Never>] = [:]
    /// What the library has for a song with clicks on their way: what the heart showed before
    /// them, then each one that went through. A failed click goes back to it.
    private var confirmed: [Key: Bool] = [:]
    /// Per service, how many times its account left or changed (``forget(_:)``).
    private var accounts: [MusicService: Int] = [:]
    private var accountObservations: [AnyCancellable] = []

    init(makeProvider: @escaping (MusicService) -> (any MusicBrowsingProvider)?) {
        self.makeProvider = makeProvider
    }

    private func provider(for service: MusicService) -> (any MusicBrowsingProvider)? {
        if let provider = providers[service] { return provider }
        let provider = makeProvider(service)
        providers[service] = provider
        return provider
    }

    /// What the heart shows: the last answer or click, else what the provider knows without a
    /// request. `nil` until a lookup answers.
    func isLiked(_ key: Key) -> Bool? {
        states[key] ?? provider(for: key.service)?.knownSavedTrackStatus(id: key.id)
    }

    /// Whether a click for the song is still on its way to the service.
    func isEditing(_ key: Key) -> Bool {
        editsInFlight[key] != nil
    }

    /// Whether this service's songs can be liked from here at all.
    func supports(_ service: MusicService) -> Bool {
        provider(for: service) != nil
    }

    /// Whether removing the song also deletes it from the library and every playlist (Apple
    /// Music), so the heart asks first, as the song menu does.
    func removalNeedsConfirmation(_ service: MusicService) -> Bool {
        provider(for: service)?.supportedLibraryEdits.contains(.confirmLibraryRemoval) ?? false
    }

    /// Asks whether the song is liked, unless a click for it is on its way; joins the lookup
    /// already on its way, if there is one.
    func refresh(_ key: Key) async {
        guard editsInFlight[key] == nil else { return }
        if let lookup = lookups[key] {
            await lookup.value
            return
        }
        let lookup = Task { [weak self] in
            await self?.lookUp(key)
            self?.lookups[key] = nil
        }
        lookups[key] = lookup
        await lookup.value
    }

    private func lookUp(_ key: Key) async {
        // An edit elsewhere that may touch this song (an album saved, the song under another ID,
        // the account changing) while the lookup is out makes its answer stale, and the hearts'
        // own ask for that edit found this one on its way: ask again. A click, or a change that
        // says what this song is now, set the heart meanwhile: that stays. Bounded, so a burst of
        // edits can't keep it going.
        for _ in 0..<3 {
            guard let provider = provider(for: key.service) else { return }
            let editsBefore = edits[key, default: 0]
            let generationBefore = generation
            // try?: an unanswered lookup leaves the heart as it was; the next song or edit asks again.
            guard let statuses = try? await provider.savedTrackStatuses(ids: [key.id]),
                let isSaved = statuses.first
            else { return }
            if edits[key, default: 0] == editsBefore, generation == generationBefore {
                states[key] = isSaved
                return
            }
            if states[key] != nil { return }
        }
    }

    /// Likes or unlikes the song. The heart changes at once (#656); the request follows, and a
    /// failed one puts the heart back and says why.
    func toggle(_ key: Key, shown: MusicTrack? = nil, from source: UUID? = nil) async {
        guard let wasLiked = isLiked(key) else { return }
        await set(key, isSaved: !wasLiked, shown: shown, from: source)
    }

    /// Likes or unlikes the song, or does nothing when it already is what was asked: a Remove
    /// confirmed in one window after the song left Liked Songs from another doesn't like it again.
    func set(_ key: Key, isSaved: Bool, shown: MusicTrack? = nil, from source: UUID? = nil) async {
        guard provider(for: key.service) != nil, let wasLiked = isLiked(key), wasLiked != isSaved else { return }
        let song = songs([key])
        let account = accounts[key.service, default: 0]
        let started = begin(song, isSaved: isSaved)
        failure = nil
        let click = Click(
            key: key, isSaved: isSaved, shown: shown, source: source, edit: started[key, default: 0],
            account: account)
        // One song's requests go out one after another, in click order, with the song menus'
        // (#989): the last click is the last write, and the last change every window hears.
        await inOrder(song) { [weak self] in
            guard let self else { return }
            let sent = await send(click)
            end(song, started: started, failed: !sent, isSaved: isSaved, account: account)
        }
    }

    /// `keys` (one service's) and the same songs under every other ID the service knows them by
    /// (Apple Music lists one song under its catalog ID and its library ID): an edit of one is an
    /// edit of each, for its turn and for what the hearts show (#989).
    private func songs(_ keys: [Key]) -> [Key] {
        guard let service = keys.first?.service else { return [] }
        let others = provider(for: service)?.otherSavedTrackIDs(ids: keys.map(\.id)) ?? [:]
        var seen: Set<Key> = []
        return keys.flatMap { key in
            [key] + (others[key.id] ?? []).sorted().map { Key(service: service, id: $0) }
        }
        .filter { seen.insert($0).inserted }
    }

    /// The hearts show a like or unlike at once, before its request goes out. Returns ``edits``
    /// for each song right after it.
    private func begin(_ keys: [Key], isSaved: Bool) -> [Key: Int] {
        var started: [Key: Int] = [:]
        for key in keys {
            // With nothing on its way, what the heart shows is what the library has: a failure
            // of this edit, or of the last of several, goes back to that.
            if editsInFlight[key] == nil { confirmed[key] = isLiked(key) }
            states[key] = isSaved
            edits[key, default: 0] &+= 1
            editsInFlight[key, default: 0] += 1
            started[key] = edits[key, default: 0]
        }
        return started
    }

    /// An edit begun with ``begin(_:isSaved:)`` is answered, before the next edit of these songs
    /// goes out, so one made after it finds nothing of this one left on its way. One that went
    /// through is what the library has now; a failed one puts each heart back to that, unless a
    /// later edit of the song set it already (its own request answers for it). An account that
    /// left meanwhile took its answers with it.
    private func end(_ keys: [Key], started: [Key: Int], failed: Bool, isSaved: Bool, account: Int) {
        for key in keys {
            if accounts[key.service, default: 0] == account {
                if !failed {
                    confirmed[key] = isSaved
                } else if edits[key, default: 0] == started[key] {
                    states[key] = confirmed[key]
                }
            }
            finish(key)
        }
    }

    /// A song menu's like or unlike of `keys` (#989): the hearts show it at once, as they do a
    /// click, and its request goes out in turn with the hearts' clicks for the same songs
    /// (``inOrder(_:_:)``). `request` sends it and says what it did (``record(_:account:)``);
    /// when it fails, the hearts go back to what the library has. A menu of an account that has
    /// since left isn't shown here: its change is no one's now.
    func edit(
        _ keys: [Key], isSaved: Bool, account: Int,
        _ request: @escaping @MainActor () async -> Result<Void, any Error>
    ) async -> Result<Void, any Error> {
        guard let service = keys.first?.service, account == accounts[service, default: 0] else {
            return await request()
        }
        let songs = songs(keys)
        let started = begin(songs, isSaved: isSaved)
        return await inOrder(songs) { [weak self] in
            let result = await request()
            let failed = if case .failure = result { true } else { false }
            self?.end(songs, started: started, failed: failed, isSaved: isSaved, account: account)
            return result
        }
    }

    /// Runs `edit`, a like or unlike of `keys` from a heart or a song menu, after every one of
    /// them already on its way, and before any made after it (#989): the requests reach the
    /// service in the order they were made. `edit` says what it did (``record(_:account:)``)
    /// before it returns, so the windows hear the changes in that order too.
    private func inOrder<T: Sendable>(_ keys: [Key], _ edit: @escaping @MainActor () async -> T) async -> T {
        var previous: [Task<Void, Never>] = []
        for key in Set(keys) {
            if let write = writes[key], !previous.contains(write) { previous.append(write) }
        }
        let work = Task { @MainActor in
            for write in previous { await write.value }
            return await edit()
        }
        let write = Task { _ = await work.value }
        for key in keys { writes[key] = write }
        let result = await work.value
        for key in keys where writes[key] == write { writes[key] = nil }
        return result
    }

    private func finish(_ key: Key) {
        editsInFlight[key, default: 1] -= 1
        if editsInFlight[key] == 0 { editsInFlight[key] = nil }
        // Nothing left to show (the account changed while the request was out, or a failed click
        // found the library unknown after an album edit): the hearts ask again, now that no click
        // is in the way of their lookup.
        if editsInFlight[key] == nil, states[key] == nil { generation &+= 1 }
    }

    private struct Click {
        let key: Key
        let isSaved: Bool
        let shown: MusicTrack?
        let source: UUID?
        /// ``edits`` for the song right after this click.
        let edit: Int
        /// ``accounts`` for the service when the click was made.
        let account: Int
    }

    /// Sends the click's request; whether it went through for the account it was made for.
    private func send(_ click: Click) async -> Bool {
        let key = click.key
        // An account that left before or while the request was out: its answer is no one's now.
        guard accounts[key.service, default: 0] == click.account, let provider = provider(for: key.service) else {
            return false
        }
        do {
            if click.isSaved {
                try await provider.saveTracks(ids: [key.id], shown: click.shown.map { [$0] } ?? [])
            } else {
                try await provider.removeSavedTracks(ids: [key.id])
            }
            guard accounts[key.service, default: 0] == click.account else { return false }
            confirmed[key] = click.isSaved
            changes.send(LikedSongsChange(service: key.service, ids: [key.id], isSaved: click.isSaved, origin: nil))
            return true
        } catch {
            // A later click already set what the heart shows; this one's failure doesn't undo it.
            // Otherwise ``end(_:started:failed:isSaved:account:)`` puts the heart back to what the
            // library has after every click before this one, which may have failed too (unknown
            // when an edit elsewhere, an album, touched the song meanwhile: the hearts ask again).
            guard accounts[key.service, default: 0] == click.account, edits[key, default: 0] == click.edit else {
                return false
            }
            let operation: PlaylistMutationOperation = click.isSaved ? .addToLikedSongs : .removeFromLikedSongs
            let reason = PlaylistBrowserViewModel.describeFailure(error, operation: operation, service: key.service)
            _ = ErrorReporting.report(
                error, while: "changing Liked Songs from the heart", in: .browsing,
                context: [.public("service", key.service.rawValue)],
                showing: ErrorMessage(message: reason))
            failure = Failure(
                key: key,
                source: click.source,
                title: SpotiglassL10n.string(
                    click.isSaved ? "nowPlaying.like.failed.add" : "nowPlaying.like.failed.remove"),
                message: reason
            )
            return false
        }
    }

    func dismissFailure() {
        failure = nil
    }

    /// Which of the service's accounts is signed in now, as ``forget(_:)`` counts them. A window
    /// keeps the one it was made for, so an edit it finishes after a switch changes nothing.
    func account(_ service: MusicService) -> Int {
        accounts[service, default: 0]
    }

    /// A like or unlike a window made: the hearts follow it, and the other windows hear of it.
    /// One from an account that has since left (`account`) is no one's now.
    func record(_ change: LikedSongsChange, account: Int? = nil) {
        if let account, account != accounts[change.service, default: 0] { return }
        apply(change)
        changes.send(change)
    }

    private func apply(_ change: LikedSongsChange) {
        let changed = Set(change.ids)
        // `nil`: the edit stopped part way for these songs, so their hearts ask again.
        var cleared = change.ids.isEmpty || change.isSaved == nil
        for id in change.ids {
            let key = Key(service: change.service, id: id)
            confirmed[key] = change.isSaved
            // An edit still on its way here is this one, from a song menu (``edit(_:isSaved:account:_:)``
            // settles the heart once it returns), or one made after it (``inOrder(_:_:)`` ran the
            // ones before it first) that goes out after it: the heart keeps what that edit set,
            // and should it fail, goes back to this.
            guard editsInFlight[key] == nil else { continue }
            states[key] = change.isSaved
            edits[key, default: 0] &+= 1
        }
        // Other songs this change may have touched ask again: every one of the service's when it
        // doesn't say which (an album), else the same song under another ID (Apple Music), which
        // its provider now answers for differently. A Spotify like of one song leaves the others
        // as they are, and a song whose click is still on its way keeps what the click set.
        let provider = providers[change.service]
        for (key, cached) in states where key.service == change.service && !changed.contains(key.id) {
            let known = provider?.knownSavedTrackStatus(id: key.id)
            guard change.ids.isEmpty || (known != nil && known != cached) else { continue }
            // The click's request answers for it; should it fail, the library is unknown now.
            guard editsInFlight[key] == nil else {
                confirmed[key] = nil
                continue
            }
            states[key] = nil
            edits[key, default: 0] &+= 1
            cleared = true
        }
        // Only then do the hearts ask again: a Spotify like of one song costs the others nothing.
        if cleared { generation &+= 1 }
    }

    /// The account left or changed: its answers go with it, and a request it still has out
    /// changes nothing when it comes back.
    func forget(_ service: MusicService) {
        accounts[service, default: 0] &+= 1
        for key in confirmed.keys where key.service == service { confirmed[key] = nil }
        for key in states.keys where key.service == service {
            states[key] = nil
            edits[key, default: 0] &+= 1
        }
        providers[service] = nil
        if failure?.key.service == service { failure = nil }
        generation &+= 1
    }

    /// Forgets an account when it signs out, switches or is removed, wherever that happens: in a
    /// main window, or in Settings with every main window closed and only the pop-out open.
    func followAccounts<Session: Publisher, Switches: Publisher, AppleMusic: Publisher>(
        spotifySession: Session, spotifyAccountSwitches: Switches, appleMusicAdded: AppleMusic
    )
    where
        Session.Output == Bool, Session.Failure == Never, Switches.Output == Int, Switches.Failure == Never,
        AppleMusic.Output == Bool, AppleMusic.Failure == Never
    {
        accountObservations = [
            spotifySession.removeDuplicates().dropFirst().filter { !$0 }
                .sink { [weak self] _ in self?.forget(.spotify) },
            spotifyAccountSwitches.removeDuplicates().dropFirst()
                .sink { [weak self] _ in self?.forget(.spotify) },
            appleMusicAdded.removeDuplicates().dropFirst().filter { !$0 }
                .sink { [weak self] _ in self?.forget(.appleMusic) },
        ]
    }
}
