import Combine
import XCTest

@testable import Spotiglass

/// Adds to Apple Music's queue wait on MusicKit's own queue change, one after another (#625).
/// The queue replays what MusicKit does on macOS 27 (#389, #613): an added entry first carries a
/// stand-in UUID as its id and gets its own id with a later change to the queue. The clock only
/// moves when a test moves it, so nothing here depends on how fast the machine is.
@MainActor
final class AppleMusicQueueAddsTests: XCTestCase {
    /// MusicKit's queue as the adds see it: entry ids, and the changes it announces.
    @MainActor
    private final class Queue {
        var ids: [String]
        private(set) var number = 0
        private var observers: [UUID: @MainActor () -> Void] = [:]

        init(_ ids: [String]) { self.ids = ids }

        var observerCount: Int { observers.count }

        /// `insert` returning: the new entry is in, under a stand-in id.
        func insertStandIn() -> String {
            let id = UUID().uuidString
            ids.append(id)
            return id
        }

        /// `entries.insert(_:at:)` returning: the entry is in at `index`, under a stand-in id.
        func insertStandIn(at index: Int) -> String {
            let id = UUID().uuidString
            ids.insert(id, at: index)
            return id
        }

        /// MusicKit gives `standIn` its own id and announces the change.
        func takeIn(_ standIn: String, as own: String) {
            ids = ids.map { $0 == standIn ? own : $0 }
            for observer in observers.values { observer() }
        }

        /// A start hands the player a new queue; the old one's entries are gone with it.
        func replace(with ids: [String]) {
            self.ids = ids
            number += 1
            for observer in observers.values { observer() }
        }

        func changes(clock: ManualPlaybackClock) -> AppleMusicQueueChanges {
            AppleMusicQueueChanges(
                entryIDs: { self.ids },
                queueNumber: { self.number },
                observe: { changed in
                    let key = UUID()
                    self.observers[key] = changed
                    return AnyCancellable { [weak self] in
                        MainActor.assumeIsolated { _ = self?.observers.removeValue(forKey: key) }
                    }
                },
                clock: clock
            )
        }
    }

    private let current = "i.current"

    /// Starts `body` and returns once it has run up to where it waits. The test runs on the main
    /// actor like the adds, so it only goes on once the task has stopped running: an add that
    /// isn't held up has gone in by then.
    private func started(_ body: @escaping @MainActor () async throws -> Void) async -> Task<Void, Error> {
        let running = AsyncSignal()
        let task = Task { @MainActor in
            running.signal()
            try await body()
        }
        await running.wait()
        return task
    }

    /// Autoplay's add returns once MusicKit announced it took the song in, without any time
    /// passing: it waited on the change, not on a timer.
    func testAutoplayAddReturnsOnMusicKitsQueueChange() async throws {
        let queue = Queue([current])
        let clock = ManualPlaybackClock()
        let adds = AppleMusicQueueAdds(changes: queue.changes(clock: clock))
        var standIn: String?
        var returned = false
        let add = Task {
            try await adds.add(waitingForIt: true) { standIn = queue.insertStandIn() }
            returned = true
        }
        // Only the limit is armed while it waits: no timer reads the queue over and over.
        let armed = await clock.waitForSleepers(1)
        XCTAssertTrue(armed)
        XCTAssertEqual(clock.sleeperCount, 1)
        XCTAssertFalse(returned)
        XCTAssertEqual(queue.observerCount, 1)

        queue.takeIn(try XCTUnwrap(standIn), as: "i.added")
        try await add.value

        XCTAssertTrue(returned)
        XCTAssertEqual(queue.observerCount, 0)
        XCTAssertEqual(clock.sleeperCount, 0)
    }

    /// The #618 loose end: an Autoplay add right after one made by hand went in while the hand
    /// add's entry still had its stand-in id. Now the hand add returns at once and the Autoplay
    /// add goes in only after MusicKit took the hand add in.
    func testAutoplayAddRightAfterAHandAddWaitsForItToBeTakenIn() async throws {
        let queue = Queue([current])
        let clock = ManualPlaybackClock()
        let adds = AppleMusicQueueAdds(changes: queue.changes(clock: clock))

        var handStandIn: String?
        try await adds.add(waitingForIt: false) { handStandIn = queue.insertStandIn() }
        let handEntry = try XCTUnwrap(handStandIn)

        var queueWhenAutoplayWentIn: [String]?
        var autoplayStandIn: String?
        let wentIn = AsyncSignal()
        let autoplay = await started {
            try await adds.add(waitingForIt: true) {
                queueWhenAutoplayWentIn = queue.ids
                autoplayStandIn = queue.insertStandIn()
                wentIn.signal()
            }
        }
        XCTAssertNil(queueWhenAutoplayWentIn, "went in while the hand add was still being taken in")

        queue.takeIn(handEntry, as: "i.hand")
        await wentIn.wait()
        XCTAssertEqual(queueWhenAutoplayWentIn, [current, "i.hand"])

        queue.takeIn(try XCTUnwrap(autoplayStandIn), as: "i.autoplay")
        try await autoplay.value
        XCTAssertEqual(queue.ids, [current, "i.hand", "i.autoplay"])
    }

    /// Two hand adds back to back: the second goes in once the first was taken in.
    func testHandAddRightAfterAnotherWaitsForTheFirst() async throws {
        let queue = Queue([current])
        let clock = ManualPlaybackClock()
        let adds = AppleMusicQueueAdds(changes: queue.changes(clock: clock))

        var first: String?
        try await adds.add(waitingForIt: false) { first = queue.insertStandIn() }
        var queueWhenSecondWentIn: [String]?
        let second = await started { try await adds.add(waitingForIt: false) { queueWhenSecondWentIn = queue.ids } }
        XCTAssertNil(queueWhenSecondWentIn, "went in while the first was still being taken in")

        queue.takeIn(try XCTUnwrap(first), as: "i.first")
        try await second.value
        XCTAssertEqual(queueWhenSecondWentIn, [current, "i.first"])
    }

    /// An entry that was already waiting for its id before an add doesn't hold that add up.
    func testEntriesWaitingBeforeTheAddDontHoldItUp() async throws {
        let stuck = UUID().uuidString
        let queue = Queue([current, stuck])
        let clock = ManualPlaybackClock()
        let adds = AppleMusicQueueAdds(changes: queue.changes(clock: clock))
        var standIn: String?
        let add = Task { try await adds.add(waitingForIt: true) { standIn = queue.insertStandIn() } }
        let armed = await clock.waitForSleepers(1)
        XCTAssertTrue(armed)

        queue.takeIn(try XCTUnwrap(standIn), as: "i.added")
        try await add.value
        XCTAssertEqual(queue.ids, [current, stuck, "i.added"])
    }

    /// MusicKit never takes the song in: the add gives up at the limit, and the next one goes in.
    func testAnAddMusicKitNeverTakesInGivesUpAtTheLimit() async throws {
        let queue = Queue([current])
        let clock = ManualPlaybackClock()
        let adds = AppleMusicQueueAdds(changes: queue.changes(clock: clock))
        let add = Task { try await adds.add(waitingForIt: true) { _ = queue.insertStandIn() } }
        let armed = await clock.waitForSleepers(1)
        XCTAssertTrue(armed)

        clock.advance(by: AppleMusicQueueAdds.limit)
        try await add.value

        var next = false
        try await adds.add(waitingForIt: false) { next = true }
        XCTAssertTrue(next)
    }

    /// A new start replaced the queue while an add waited: its entry went with the old queue, so
    /// it stops waiting and the add after it goes in at once instead of after the limit.
    func testAnAddWhoseQueueWasReplacedDoesNotHoldUpTheNext() async throws {
        let queue = Queue([current])
        let clock = ManualPlaybackClock()
        let adds = AppleMusicQueueAdds(changes: queue.changes(clock: clock))
        let autoplay = await started { try await adds.add(waitingForIt: true) { _ = queue.insertStandIn() } }
        let armed = await clock.waitForSleepers(1)
        XCTAssertTrue(armed)

        // The new queue's own entries still carry stand-in ids: they aren't the add's to wait for.
        let newQueue = UUID().uuidString
        queue.replace(with: [newQueue])
        // The clock never moves, so only the replaced queue can end the wait; the limit is the
        // way out only for a build that keeps waiting, which then fails here.
        let giveUp = { clock.advance(by: AppleMusicQueueAdds.limit) }
        let ended = await finishes("kept waiting on the queue the start replaced", elseRelease: giveUp) {
            _ = try? await autoplay.value
        }
        XCTAssertTrue(ended)

        var queueWhenNextWentIn: [String]?
        try await adds.add(waitingForIt: false) { queueWhenNextWentIn = queue.ids }
        XCTAssertEqual(queueWhenNextWentIn, [newQueue])
    }

    /// An Autoplay add whose caller is cancelled while it waits returns at once, but its song is in
    /// the queue all the same: the add after it still waits until MusicKit took that song in.
    func testACancelledAutoplayAddStillHoldsUpTheNextUntilItsSongIsTakenIn() async throws {
        let queue = Queue([current])
        let adds = AppleMusicQueueAdds(changes: queue.changes(clock: ManualPlaybackClock()))
        var standIn: String?
        let autoplay = await started { try await adds.add(waitingForIt: true) { standIn = queue.insertStandIn() } }
        autoplay.cancel()
        try await autoplay.value

        var queueWhenNextWentIn: [String]?
        let next = await started { try await adds.add(waitingForIt: false) { queueWhenNextWentIn = queue.ids } }
        XCTAssertNil(queueWhenNextWentIn, "went in while the cancelled add's song still had its stand-in id")

        queue.takeIn(try XCTUnwrap(standIn), as: "i.autoplay")
        try await next.value
        XCTAssertEqual(queueWhenNextWentIn, [current, "i.autoplay"])
    }

    /// Lets the main queue run what was put on it so far: the watch looks at each change on the
    /// main queue's next turn.
    private func mainQueueTurn() async {
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }

    /// Each start hands MusicKit's player a new queue object. A wait that began on the old one
    /// follows it to the new one, and looks at a change only once it has landed: MusicKit
    /// announces a change before it makes it.
    func testTheWatchFollowsTheNewQueueAStartHandsThePlayer() async {
        let first = PassthroughSubject<Void, Never>()
        let second = PassthroughSubject<Void, Never>()
        var current = first
        var filledIn = false
        let clock = ManualPlaybackClock()
        let watch = MusicKitQueueWatch(
            entryIDs: { [] }, currentQueue: { current.eraseToAnyPublisher() }, clock: clock)
        let waiting = await started {
            _ = await watch.changes.wait(until: { filledIn }, limit: .seconds(2))
        }

        current = second
        watch.queueReplaced()
        // The replacement itself is looked at too; nothing has filled in yet.
        await mainQueueTurn()
        // Announced first, made after: like MusicKit's objectWillChange.
        second.send()
        filledIn = true

        let giveUp = { clock.advance(by: .seconds(2)) }
        let ended = await finishes("never heard from the queue the start handed the player", elseRelease: giveUp) {
            _ = try? await waiting.value
        }
        XCTAssertTrue(ended)
    }

    /// An Autoplay add on the player's queue: a start replacing that queue ends its wait.
    func testAStartEndsTheWaitOfAnAddOnTheQueueItReplaced() async throws {
        var ids = [current]
        let clock = ManualPlaybackClock()
        let queue = PassthroughSubject<Void, Never>()
        let watch = MusicKitQueueWatch(
            entryIDs: { ids }, currentQueue: { queue.eraseToAnyPublisher() }, clock: clock)
        let adds = AppleMusicQueueAdds(changes: watch.changes)
        let autoplay = await started {
            try await adds.add(waitingForIt: true) { ids.append(UUID().uuidString) }
        }
        let armed = await clock.waitForSleepers(1)
        XCTAssertTrue(armed)

        ids = [UUID().uuidString]
        watch.queueReplaced()

        let giveUp = { clock.advance(by: AppleMusicQueueAdds.limit) }
        let ended = await finishes("kept waiting on the queue the start replaced", elseRelease: giveUp) {
            _ = try? await autoplay.value
        }
        XCTAssertTrue(ended)
    }

    /// A failed insert doesn't hold up the add after it.
    func testAFailedAddDoesNotHoldUpTheNext() async throws {
        let queue = Queue([current])
        let adds = AppleMusicQueueAdds(changes: queue.changes(clock: ManualPlaybackClock()))
        do {
            try await adds.add(waitingForIt: false) { throw CancellationError() }
            XCTFail("the insert threw")
        } catch is CancellationError {}

        var next = false
        try await adds.add(waitingForIt: false) { next = true }
        XCTAssertTrue(next)
    }

    /// #851: undoing the removal of three songs put them back with three inserts in a row, the
    /// pattern that stopped the playing song in #613. Each one now goes in only once MusicKit
    /// took in the one before it, and an Add to Queue right after the undo waits for the last.
    func testUndoPutsEachSongBackOnlyOnceMusicKitTookInTheOneBefore() async throws {
        let queue = Queue([current, "i.after"])
        let adds = AppleMusicQueueAdds(changes: queue.changes(clock: ManualPlaybackClock()))
        var standIns: [String] = []
        let wentIn = (0..<3).map { _ in AsyncSignal() }
        let undo = await started {
            try await adds.addInTurn(3) { offset in
                standIns.append(queue.insertStandIn(at: 1 + offset))
                wentIn[offset].signal()
            }
        }
        XCTAssertEqual(standIns.count, 1, "the second song went in while the first still had its stand-in id")

        queue.takeIn(standIns[0], as: "i.first")
        await wentIn[1].wait()
        XCTAssertEqual(standIns.count, 2, "the third song went in while the second still had its stand-in id")

        queue.takeIn(standIns[1], as: "i.second")
        await wentIn[2].wait()
        try await undo.value
        XCTAssertEqual(queue.ids, [current, "i.first", "i.second", standIns[2], "i.after"])

        var queueWhenAddWentIn: [String]?
        let add = await started { try await adds.add(waitingForIt: false) { queueWhenAddWentIn = queue.ids } }
        XCTAssertNil(queueWhenAddWentIn, "an add went in while the last restored song still had its stand-in id")
        queue.takeIn(standIns[2], as: "i.third")
        try await add.value
        XCTAssertEqual(queueWhenAddWentIn, [current, "i.first", "i.second", "i.third", "i.after"])
    }

    /// A song of the undo that can't go back in (nothing plays any more) stops the rest, keeps
    /// the ones already back, and doesn't hold up the next add.
    func testAnUndoThatFailsPartwayStopsAndDoesNotHoldUpTheNext() async throws {
        let queue = Queue([current])
        let adds = AppleMusicQueueAdds(changes: queue.changes(clock: ManualPlaybackClock()))
        var tried: [Int] = []
        let undo = await started {
            try await adds.addInTurn(3) { offset in
                tried.append(offset)
                guard offset == 0 else { throw CancellationError() }
                let standIn = queue.insertStandIn(at: 1)
                // MusicKit takes the first song in once the undo has gone on to wait for it.
                Task { @MainActor in queue.takeIn(standIn, as: "i.first") }
            }
        }
        do {
            try await undo.value
            XCTFail("the second song's insert threw")
        } catch is CancellationError {}
        XCTAssertEqual(tried, [0, 1], "the third song was tried after the second failed")
        XCTAssertEqual(queue.ids, [current, "i.first"], "the song already back stays")

        var next = false
        try await adds.add(waitingForIt: false) { next = true }
        XCTAssertTrue(next)
    }

    /// A new album or playlist started while an undo put its songs back: the songs that weren't
    /// back yet belonged to the queue the start replaced, so they stay out of the new one.
    func testAStartDuringAnUndoKeepsTheRestOutOfTheNewQueue() async throws {
        let queue = Queue([current, "i.after"])
        let adds = AppleMusicQueueAdds(changes: queue.changes(clock: ManualPlaybackClock()))
        var standIns: [String] = []
        let undo = await started {
            try await adds.addInTurn(3) { offset in
                standIns.append(queue.insertStandIn(at: 1 + offset))
            }
        }
        XCTAssertEqual(standIns.count, 1, "the second song went in while the first still had its stand-in id")

        queue.replace(with: ["i.new"])
        do {
            try await undo.value
            XCTFail("the undo went on into the new queue")
        } catch is CancellationError {}
        XCTAssertEqual(standIns.count, 1, "a song of the old queue went into the new one")
        XCTAssertEqual(queue.ids, ["i.new"])

        var next = false
        try await adds.add(waitingForIt: false) { next = true }
        XCTAssertTrue(next, "the stopped undo held up the next add")
    }
}
