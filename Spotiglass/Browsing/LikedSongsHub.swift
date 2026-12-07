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
    private var lookupsInFlight: Set<Key> = []
    private var editsInFlight: [Key: Int] = [:]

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

    /// Whether this service's songs can be liked from here at all.
    func supports(_ service: MusicService) -> Bool {
        provider(for: service) != nil
    }

    /// Whether removing the song also deletes it from the library and every playlist (Apple
    /// Music), so the heart asks first, as the song menu does.
    func removalNeedsConfirmation(_ service: MusicService) -> Bool {
        provider(for: service)?.supportedLibraryEdits.contains(.confirmLibraryRemoval) ?? false
    }

    /// Asks whether the song is liked, unless a click or a lookup for it is on its way.
    func refresh(_ key: Key) async {
        guard editsInFlight[key] == nil, !lookupsInFlight.contains(key) else { return }
        lookupsInFlight.insert(key)
        defer { lookupsInFlight.remove(key) }
        // An edit elsewhere that may touch this song (an album saved, the song under another ID)
        // while the lookup is out makes its answer stale, and the hearts' own ask for that edit
        // found this one on its way: ask again. Bounded, so a burst of edits can't keep it going.
        for _ in 0..<3 {
            guard let provider = provider(for: key.service) else { return }
            let editsBefore = edits[key, default: 0]
            let generationBefore = generation
            // try?: an unanswered lookup leaves the heart as it was; the next song or edit asks again.
            guard let statuses = try? await provider.savedTrackStatuses(ids: [key.id]),
                let isSaved = statuses.first,
                edits[key, default: 0] == editsBefore
            else { return }
            if generation == generationBefore {
                states[key] = isSaved
                return
            }
        }
    }

    /// Likes or unlikes the song. The heart changes at once (#656); the request follows, and a
    /// failed one puts the heart back and says why.
    func toggle(_ key: Key, shown: MusicTrack? = nil, from source: UUID? = nil) async {
        guard let provider = provider(for: key.service), let wasLiked = isLiked(key) else { return }
        let isSaved = !wasLiked
        states[key] = isSaved
        edits[key, default: 0] &+= 1
        editsInFlight[key, default: 0] += 1
        failure = nil
        defer {
            editsInFlight[key, default: 1] -= 1
            if editsInFlight[key] == 0 { editsInFlight[key] = nil }
        }
        let editsAtStart = edits[key, default: 0]
        do {
            if isSaved {
                try await provider.saveTracks(ids: [key.id], shown: shown.map { [$0] } ?? [])
            } else {
                try await provider.removeSavedTracks(ids: [key.id])
            }
            changes.send(LikedSongsChange(service: key.service, ids: [key.id], isSaved: isSaved, origin: nil))
        } catch {
            // A later click already set what the heart shows; this one's failure doesn't undo it.
            guard edits[key, default: 0] == editsAtStart else { return }
            states[key] = wasLiked
            let operation: PlaylistMutationOperation = isSaved ? .addToLikedSongs : .removeFromLikedSongs
            let reason = PlaylistBrowserViewModel.describeFailure(error, operation: operation, service: key.service)
            _ = ErrorReporting.report(
                error, while: "changing Liked Songs from the heart", in: .browsing,
                context: [.public("service", key.service.rawValue)],
                showing: ErrorMessage(message: reason))
            failure = Failure(
                key: key,
                source: source,
                title: SpotiglassL10n.string(isSaved ? "nowPlaying.like.failed.add" : "nowPlaying.like.failed.remove"),
                message: reason
            )
        }
    }

    func dismissFailure() {
        failure = nil
    }

    /// A like or unlike a window made: the hearts follow it, and the other windows hear of it.
    func record(_ change: LikedSongsChange) {
        apply(change)
        changes.send(change)
    }

    private func apply(_ change: LikedSongsChange) {
        for id in change.ids {
            let key = Key(service: change.service, id: id)
            states[key] = change.isSaved
            edits[key, default: 0] &+= 1
        }
        // The same song under another ID (Apple Music) holds an answer that may now be wrong.
        let changed = Set(change.ids)
        for key in states.keys where key.service == change.service && !changed.contains(key.id) {
            states[key] = nil
        }
        generation &+= 1
    }

    /// The account left or changed: its answers go with it.
    func forget(_ service: MusicService) {
        for key in states.keys where key.service == service {
            states[key] = nil
            edits[key, default: 0] &+= 1
        }
        providers[service] = nil
        if failure?.key.service == service { failure = nil }
        generation &+= 1
    }
}
