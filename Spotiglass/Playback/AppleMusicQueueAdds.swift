import Combine
import Foundation
import MusicKit

/// Waits for MusicKit's queue to change instead of reading it on a timer (#625).
///
/// MusicKit announces each change to its queue before it makes it, so a change is looked at on
/// the next turn of the main queue, once it has landed.
@MainActor
struct AppleMusicQueueChanges {
    /// The ids of the entries the queue holds now.
    let entryIDs: @MainActor () -> [String]
    /// Counts the queues the player has been handed, so a wait can tell its queue was replaced.
    let queueNumber: @MainActor () -> Int
    /// Calls `changed` after every change MusicKit makes to the queue, and when a start replaces
    /// the queue, until the token is dropped.
    let observe: @MainActor (_ changed: @escaping @MainActor () -> Void) -> AnyCancellable
    let clock: any PlaybackClock

    init(
        entryIDs: @escaping @MainActor () -> [String],
        queueNumber: @escaping @MainActor () -> Int,
        observe: @escaping @MainActor (_ changed: @escaping @MainActor () -> Void) -> AnyCancellable,
        clock: any PlaybackClock = ContinuousClock()
    ) {
        self.entryIDs = entryIDs
        self.queueNumber = queueNumber
        self.observe = observe
        self.clock = clock
    }

    /// Returns once `done` holds, checked now and after every change MusicKit makes to the queue,
    /// or once `limit` has passed. Returns whether `done` held.
    @discardableResult
    func wait(until done: @escaping @MainActor () -> Bool, limit: Duration) async -> Bool {
        guard !done() else { return true }
        let deadline = clock.now.advanced(by: limit)
        let (ended, end) = AsyncStream<Void>.makeStream()
        let token = observe { if done() { end.finish() } }
        let timer = Task { [clock] in
            // try?: cancelled once the wait ended some other way.
            try? await clock.sleep(until: deadline, tolerance: nil)
            end.finish()
        }
        await withTaskCancellationHandler {
            for await _ in ended {}
        } onCancel: {
            end.finish()
        }
        timer.cancel()
        token.cancel()
        return done()
    }
}

/// MusicKit's queue changes, followed onto the new queue object each start hands the player.
@MainActor
final class MusicKitQueueWatch {
    private let entryIDs: @MainActor () -> [String]
    /// The changes the queue the player holds now announces.
    private let currentQueue: @MainActor () -> AnyPublisher<Void, Never>
    private let clock: any PlaybackClock
    private var queueNumber = 0
    private let replaced = PassthroughSubject<Void, Never>()

    init(
        entryIDs: @escaping @MainActor () -> [String],
        currentQueue: @escaping @MainActor () -> AnyPublisher<Void, Never>,
        clock: any PlaybackClock = ContinuousClock()
    ) {
        self.entryIDs = entryIDs
        self.currentQueue = currentQueue
        self.clock = clock
    }

    convenience init(player: ApplicationMusicPlayer) {
        self.init(
            entryIDs: { player.queue.entries.map(\.id) },
            currentQueue: { player.queue.objectWillChange.map { _ in () }.eraseToAnyPublisher() }
        )
    }

    /// Called right after the player was handed a new queue: waits on the old one would
    /// otherwise never hear from it again.
    func queueReplaced() {
        queueNumber += 1
        replaced.send()
    }

    var changes: AppleMusicQueueChanges {
        AppleMusicQueueChanges(
            entryIDs: entryIDs,
            queueNumber: { [weak self] in self?.queueNumber ?? 0 },
            observe: { [weak self] changed in self?.observe(changed) ?? AnyCancellable {} },
            clock: clock
        )
    }

    private final class Subscription {
        var queue: AnyCancellable?
    }

    private func observe(_ changed: @escaping @MainActor () -> Void) -> AnyCancellable {
        let subscription = Subscription()
        let watchQueue = { [currentQueue] in
            // MusicKit announces a change before it makes it: look on the next turn of the
            // main queue, once it has landed.
            subscription.queue = currentQueue().sink { _ in
                DispatchQueue.main.async { MainActor.assumeIsolated { changed() } }
            }
        }
        watchQueue()
        // Sent right after the player took the new queue; looked at once the start that set
        // it has noted it too.
        let replacedToken = replaced.sink { _ in
            MainActor.assumeIsolated { watchQueue() }
            DispatchQueue.main.async { MainActor.assumeIsolated { changed() } }
        }
        return AnyCancellable {
            replacedToken.cancel()
            subscription.queue?.cancel()
        }
    }
}

/// Lets each add to MusicKit's queue in only once MusicKit has taken in the one before it.
///
/// MusicKit takes an added entry in after `insert` returns: the entry keeps a stand-in UUID as
/// its id until MusicKit gives it its own (measured in #389). Five adds within 3 ms stopped the
/// playing song (#613, macOS 27), so an add waits for the add before it, whether that was
/// Autoplay's or one made by hand (#625). Entries already waiting before an add don't hold it
/// up, an add whose queue a start replaced has nothing left to wait for, and no wait runs longer
/// than ``limit``.
@MainActor
final class AppleMusicQueueAdds {
    static let limit: Duration = .seconds(2)

    private let changes: AppleMusicQueueChanges
    /// Ends once the last add has been taken in (or gave up waiting).
    private var lastAdd: Task<Void, Never>?

    init(changes: AppleMusicQueueChanges) {
        self.changes = changes
    }

    /// Runs `insert` once the add before it has been taken in. `waitingForIt`: returns only once
    /// this add has been taken in too (Autoplay, whose next add follows right away).
    func add(waitingForIt: Bool, _ insert: @MainActor () async throws -> Void) async throws {
        let previous = lastAdd
        let (taken, takenIn) = AsyncStream<Void>.makeStream()
        lastAdd = Task { for await _ in taken {} }
        await previous?.value
        let waitingBefore = Set(changes.entryIDs().filter(Self.isStandIn))
        let queue = changes.queueNumber()
        do {
            try await insert()
        } catch {
            takenIn.finish()
            throw error
        }
        // Ends with the wait, or once a waiting caller is cancelled.
        let (returned, returnNow) = AsyncStream<Void>.makeStream()
        Task { [changes] in
            let start = changes.clock.now
            let done = await changes.wait(
                until: {
                    changes.queueNumber() != queue
                        || !changes.entryIDs().contains { Self.isStandIn($0) && !waitingBefore.contains($0) }
                },
                limit: Self.limit
            )
            PlaybackTrace.shared.command(
                "queue add taken in", "after \(start.duration(to: changes.clock.now))\(done ? "" : " (limit reached)")")
            takenIn.finish()
            returnNow.finish()
        }
        if waitingForIt {
            // A cancelled caller stops waiting, but its song is in the queue all the same: the
            // wait goes on, so the add after it still waits until MusicKit took this one in.
            await withTaskCancellationHandler {
                for await _ in returned {}
            } onCancel: {
                returnNow.finish()
            }
        }
    }

    /// Runs `insert` once for each of `count` songs, each once MusicKit has taken in the song
    /// before it, like separate adds: undo of a removal put its songs back in a row without a
    /// wait, the pattern that stopped the playing song in #613 (#851). Returns once the last
    /// one went in; the add after it waits until MusicKit took that one in.
    ///
    /// The songs belong to the queue that held them when this began: once a start replaced it,
    /// the rest stay out (CancellationError) instead of landing in the new album or playlist.
    func addInTurn(_ count: Int, _ insert: @MainActor (_ offset: Int) async throws -> Void) async throws {
        let queue = changes.queueNumber()
        for offset in 0..<count {
            try await add(waitingForIt: false) {
                guard changes.queueNumber() == queue else { throw CancellationError() }
                try await insert(offset)
            }
        }
    }

    /// An entry MusicKit hasn't given its own id yet.
    private static func isStandIn(_ id: String) -> Bool { UUID(uuidString: id) != nil }
}
