import Combine
import Foundation

extension LrcLibClient.Failure {
    var userFacingMessage: String {
        switch self {
        case .noLyrics:
            return SpotiglassL10n.string("lyrics.error.noLyrics")
        case .rateLimited(let retryAfter):
            if let retryAfter {
                return String(
                    format: SpotiglassL10n.string("lyrics.error.rateLimitedSeconds"),
                    Int(retryAfter.rounded())
                )
            }
            return SpotiglassL10n.string("lyrics.error.rateLimitedShortly")
        // The status code is a developer fact and `LrcLibClient` logs it; the
        // reader only needs to know lyrics did not arrive (#157).
        case .http:
            return SpotiglassL10n.string("lyrics.error.http")
        case .decoding:
            return SpotiglassL10n.string("lyrics.error.decode")
        case .invalidURL:
            return SpotiglassL10n.string("lyrics.error.invalidRequest")
        }
    }
}

@MainActor
final class ImmersiveLyricsViewModel: ObservableObject {
    private static let noLyricsCooldownDuration: TimeInterval = 10 * 60
    private static let decodingCooldownDuration: TimeInterval = 5 * 60
    private static let permanentCooldownDuration: TimeInterval = 15 * 60
    private static let transientBaseCooldownDuration: TimeInterval = 30
    private static let transientMaxCooldownDuration: TimeInterval = 10 * 60
    private static let rateLimitedFallbackCooldownDuration: TimeInterval = 60
    /// A dropped connection is the most common failure and the quickest to pass: a short wait,
    /// kept in memory only and ended as soon as the network comes back (#599).
    private static let networkBaseCooldownDuration: TimeInterval = 5
    private static let networkMaxCooldownDuration: TimeInterval = 60
    /// Try again fetches at once, but a hammered button fetches at most this often (#599).
    static let manualRetryInterval: TimeInterval = 3

    enum Phase: Equatable {
        case idle
        case loading
        case ready(FetchedLyrics)
        /// Reported when it failed; looked up when shown, so an open lyrics view follows a
        /// language switch (#548, #608).
        case failed(DisplayError)
    }

    @Published private(set) var phase: Phase = .idle

    private let fetch: (PlaybackNowPlaying) async throws -> FetchedLyrics
    private let diskCache: LyricsDiskCache?
    private let now: () -> Date
    private let sleep: (TimeInterval) async throws -> Void
    private let connectionWait: (TimeInterval) async throws -> Void
    private var loadGeneration = 0
    /// The song whose lyrics failed for want of a connection, loaded again when it is back.
    private var trackWaitingForNetwork: PlaybackNowPlaying?
    private var lastManualFetch: (trackId: String, at: Date)?
    private var networkRecoveryTask: Task<Void, Never>?
    /// Tries the song on screen again once its connection wait ends: a timeout, DNS failure or
    /// firewall block leaves the network path up, so no network-back signal ever comes (#599).
    private var connectionRetryTask: Task<Void, Never>?

    /// Lyrics kept in memory this session; older ones load from the disk cache again (#381).
    static let maxMemoryEntries = 200

    /// In-memory only; class is `@MainActor` so no lock is required.
    private static var cache = LRUDictionary<String, FetchedLyrics>(capacity: maxMemoryEntries)
    private static var inFlight: [String: InFlightFetch] = [:]

    /// One LRCLIB request and everyone waiting on it: a prefetch and a load of the same song
    /// share it, and its failure counts once (#747).
    private final class InFlightFetch {
        let task: Task<FetchedLyrics, Error>
        var failureRecorded = false
        init(_ task: Task<FetchedLyrics, Error>) { self.task = task }
    }
    private static var noLyricsCooldownUntil: [String: Date] = [:]
    private static var backoffMetadata: [String: LyricsDiskCache.TrackBackoffMetadata] = [:]

    /// - Parameters:
    ///   - networkRecovered: yields when the network comes back (or the Mac wakes);
    ///     connection waits end and lyrics that failed for want of a connection load again.
    ///   - connectionWait: waits out a connection wait before the song on screen is tried again.
    init(
        fetchLyrics: @escaping (PlaybackNowPlaying) async throws -> FetchedLyrics,
        diskCache: LyricsDiskCache? = nil,
        networkRecovered: AsyncStream<Void>? = nil,
        now: @escaping () -> Date = Date.init,
        sleep: @escaping (TimeInterval) async throws -> Void = {
            try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
        },
        connectionWait: @escaping (TimeInterval) async throws -> Void = {
            try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
        }
    ) {
        self.fetch = fetchLyrics
        self.diskCache = diskCache
        self.now = now
        self.sleep = sleep
        self.connectionWait = connectionWait
        if let networkRecovered {
            networkRecoveryTask = Task { [weak self] in
                for await _ in networkRecovered {
                    guard let self else { return }
                    await self.networkCameBack()
                }
            }
        }
    }

    /// The app's lyrics: LRCLIB, with the disk cache. In the unit-test host, where view tests
    /// play songs in a real browser window, ``unitTestHostLyrics`` stands in, so no test sends a
    /// request to LRCLIB or writes to the real lyrics cache (#747).
    convenience init() {
        if AppMetadata.isRunningUnitTests {
            self.init(fetchLyrics: Self.unitTestHostLyrics)
            return
        }
        let client = LrcLibClient()
        let disk = try? LyricsDiskCache()
        self.init(
            fetchLyrics: { try await client.fetchLyrics(for: $0) },
            diskCache: disk,
            networkRecovered: AuthRecoverySignals.live()
        )
    }

    /// The lyrics source of every view model the unit-test host makes itself: no song has lyrics.
    static let unitTestHostLyrics: @Sendable (PlaybackNowPlaying) async throws -> FetchedLyrics = { _ in
        throw LrcLibClient.Failure.noLyrics
    }

    deinit {
        networkRecoveryTask?.cancel()
        connectionRetryTask?.cancel()
    }

    /// Fetches lyrics in the background without changing `phase` (for prefetch while the overlay is closed).
    func preload(track: PlaybackNowPlaying) async {
        guard let tid = track.lyricsTrackKey else { return }
        guard Self.cache.value(forKey: tid) == nil else { return }
        guard !isWithinBackoffCooldown(trackId: tid) else { return }
        do {
            _ = try await fetchWithDedup(trackId: tid, track: track)
        } catch is CancellationError {
            return
        } catch let failure as LrcLibClient.Failure {
            // LRCLIB answered: no lyrics, a rate limit or an error. The fetch recorded the song's
            // wait, so resuming it doesn't ask LRCLIB the same question again (#747), and opening
            // lyrics shows what it answered.
            SpotiglassLog.debug(.api, "Lyrics prefetch failed (\(Self.logKind(of: failure))); nothing shown")
        } catch {
            // Prefetch is best-effort; failures surface when the user opens lyrics and `load` runs.
            // `LrcLibClient` logged what failed; this says it was a prefetch.
            SpotiglassLog.info(.api, "Lyrics prefetch failed; nothing shown, opening lyrics fetches again")
        }
    }

    func load(track: PlaybackNowPlaying) async {
        let generation = beginLoad()
        guard isCurrentLoad(generation) else { return }
        await load(track: track, generation: generation, honoursBackoff: true)
    }

    /// Try again, pressed: fetches right away, past the wait an earlier failure set, at most
    /// once every ``manualRetryInterval`` per song. Only a rate limit still waits, since the
    /// server asked for it (#599). Loading shows at once, also while a quick second press waits.
    func retry(track: PlaybackNowPlaying) async {
        let generation = beginLoad()
        guard isCurrentLoad(generation) else { return }
        guard let tid = track.lyricsTrackKey else {
            await load(track: track, generation: generation, honoursBackoff: true)
            return
        }
        phase = .loading
        if let last = lastManualFetch, last.trackId == tid {
            let wait = last.at.addingTimeInterval(Self.manualRetryInterval).timeIntervalSince(now())
            if wait > 0 {
                // try?: the wait only throws when cancelled, and `isCurrentLoad` ends the load then.
                try? await sleep(wait)
                guard isCurrentLoad(generation) else { return }
            }
        }
        lastManualFetch = (tid, now())
        let rateLimited = Self.backoffMetadata[tid]?.failureClass == .rateLimited
        await load(track: track, generation: generation, honoursBackoff: rateLimited)
    }

    private func load(track: PlaybackNowPlaying, generation: Int, honoursBackoff: Bool) async {
        guard let tid = track.lyricsTrackKey else {
            phase = .failed(
                Self.report(
                    nil,
                    while: "loading lyrics for something that isn't a song",
                    level: .info,
                    action: nil,
                    SpotiglassL10n.string("lyrics.error.musicOnly")
                ))
            return
        }

        if let cached = Self.cache.value(forKey: tid) {
            diskCache?.markUsed(trackKey: tid)
            show(cached)
            return
        }
        if let disk = diskCache?.load(trackKey: tid) {
            Self.cache.setValue(disk, forKey: tid)
            show(disk)
            return
        }
        if honoursBackoff, isWithinBackoffCooldown(trackId: tid) {
            let cooldown = cooldownMessage(trackId: tid)
            phase = .failed(
                Self.report(
                    nil,
                    while:
                        "loading lyrics for a song that failed before (waits \(remainingCooldownDescription(trackId: tid)))",
                    level: .info,
                    cooldown.string
                ))
            // Lyrics reopened during a connection wait: the song still loads once it ends or the network is back.
            if let metadata = Self.backoffMetadata[tid], metadata.failureClass == .network {
                waitForConnection(track: track, generation: generation, until: metadata.nextEligibleFetchAt)
            }
            return
        }

        phase = .loading
        do {
            let lyrics = try await fetchWithDedup(trackId: tid, track: track)
            guard isCurrentLoad(generation) else { return }
            phase = .ready(lyrics)
        } catch is CancellationError {
            return
        } catch let failure as LrcLibClient.Failure {
            guard isCurrentLoad(generation) else { return }
            // The fetch recorded the song's wait. `LrcLibClient` logged the request and its status; no lyrics is no failure.
            phase = .failed(Self.report(failure, while: "loading lyrics", level: .info, failure.userFacingMessage))
        } catch let error where Self.isConnectionFailure(error) {
            guard isCurrentLoad(generation) else { return }
            // `LrcLibClient` logged the request; this is what the app does about it.
            let (count, wait) = registerNetworkBackoff(trackId: tid)
            phase = .failed(
                Self.report(
                    error,
                    while:
                        "loading lyrics (network, \(count) time(s) for this song; no new fetch for \(Int(wait.rounded())) s or until the network is back)",
                    level: .info,
                    SpotiglassL10n.string("lyrics.error.network")
                ))
            waitForConnection(track: track, generation: generation, until: now().addingTimeInterval(wait))
        } catch {
            guard isCurrentLoad(generation) else { return }
            // localizedDescription here is a system error dump, which is not a sentence
            // for a reader waiting on lyrics (#157). `LrcLibClient` logged it; the
            // backoff logs what the app does about it.
            registerFailureBackoff(trackId: tid, failure: nil)
            phase = .failed(Self.report(error, while: "loading lyrics", SpotiglassL10n.string("lyrics.error.http")))
        }
    }

    /// Logs a lyrics failure once and returns what the lyrics column shows (#608).
    private static func report(
        _ error: Error?,
        while operation: String,
        level: ErrorReporting.Level = .error,
        action: ErrorMessage.Action? = .retry,
        _ message: @autoclosure @escaping () -> String
    ) -> DisplayError {
        ErrorReporting.report(
            error,
            while: operation,
            in: .api,
            level: level,
            showing: ErrorMessage(message: message(), action: action)
        )
    }

    /// The request never reached the lyrics service: offline, timed out, DNS, connection lost,
    /// or the connection refused on this Mac (a firewall or sandbox fails the socket with a
    /// POSIX error, not a `URLError`). The connection, not the song (#599).
    static func isConnectionFailure(_ error: Error) -> Bool {
        if let urlError = error as? URLError { return urlError.code != .cancelled }
        let domain = (error as NSError).domain
        return domain == NSPOSIXErrorDomain || domain == (kCFErrorDomainCFNetwork as String)
    }

    /// The network came back: connection waits end, and lyrics on screen that failed for
    /// want of a connection load again without a press (#599). Internal so a test can send it
    /// without waiting for the signal to arrive.
    func networkCameBack() async {
        let hadWaits = Self.backoffMetadata.values.contains { $0.failureClass == .network }
        Self.backoffMetadata = Self.backoffMetadata.filter { $0.value.failureClass != .network }
        guard let track = trackWaitingForNetwork else {
            if hadWaits { SpotiglassLog.info(.api, "Network is back; lyrics connection waits ended") }
            return
        }
        SpotiglassLog.info(.api, "Network is back; loading the lyrics that failed for want of a connection")
        await load(track: track)
    }

    /// The song on screen failed for want of a connection: it loads again when the network is
    /// back, or by itself once its wait ends, unless anything else loaded or lyrics closed first.
    private func waitForConnection(track: PlaybackNowPlaying, generation: Int, until: Date) {
        trackWaitingForNetwork = track
        connectionRetryTask?.cancel()
        let wait = max(0, until.timeIntervalSince(now()))
        let connectionWait = connectionWait
        connectionRetryTask = Task { [weak self] in
            // try?: the wait only throws when cancelled, and the generation check ends it then.
            try? await connectionWait(wait)
            guard let self, !Task.isCancelled, generation == self.loadGeneration,
                let waiting = self.trackWaitingForNetwork
            else { return }
            SpotiglassLog.info(.api, "Lyrics connection wait ended; trying the song on screen again")
            // Past the wait check: this is its end, and a timer that wakes a moment early must
            // fetch, not find the wait still running and start another one at once.
            await self.load(track: waiting, generation: self.beginLoad(), honoursBackoff: false)
        }
    }

    /// Lyrics closed: nothing on screen waits for the connection any more, so neither the
    /// network coming back nor a wait ending fetches anything (#599).
    func stopWaitingForConnection() {
        _ = beginLoad()
        connectionRetryTask?.cancel()
        connectionRetryTask = nil
    }

    /// Loading, for a song that is on its way: a play just started and the player has no song
    /// yet. Whatever was loading for the previous song no longer shows.
    func waitForTrack() {
        _ = beginLoad()
        phase = .loading
    }

    /// Opening the lyrics loads the song's again, mostly the ones already showing: setting them
    /// once more rendered every view that follows this model in the fade's first frame (#987).
    private func show(_ lyrics: FetchedLyrics) {
        guard phase != .ready(lyrics) else { return }
        phase = .ready(lyrics)
    }

    private func beginLoad() -> Int {
        // Whatever loads next replaces the song that waited for the network (also a new song on its way).
        trackWaitingForNetwork = nil
        loadGeneration += 1
        return loadGeneration
    }

    private func isCurrentLoad(_ generation: Int) -> Bool {
        !Task.isCancelled && generation == loadGeneration
    }

    private func fetchWithDedup(trackId: String, track: PlaybackNowPlaying) async throws -> FetchedLyrics {
        if let cached = Self.cache.value(forKey: trackId) {
            return cached
        }
        if let disk = diskCache?.load(trackKey: trackId) {
            Self.cache.setValue(disk, forKey: trackId)
            return disk
        }
        if let existing = Self.inFlight[trackId] {
            do {
                return try await existing.task.value
            } catch {
                recordFailure(error, of: existing, trackId: trackId)
                throw error
            }
        }
        let request = InFlightFetch(Task { try await fetch(track) })
        Self.inFlight[trackId] = request
        do {
            let value = try await request.task.value
            Self.cache.setValue(value, forKey: trackId)
            Self.noLyricsCooldownUntil[trackId] = nil
            Self.backoffMetadata[trackId] = nil
            Self.inFlight[trackId] = nil
            // Separate, so a failed save still clears the song's old wait on disk.
            do {
                try diskCache?.save(trackKey: trackId, lyrics: value)
            } catch {
                SpotiglassLog.error(
                    .persistence,
                    "Saving lyrics to the disk cache failed: \(SpotiglassLog.describe(error)); they are fetched again next launch"
                )
            }
            do {
                try diskCache?.clearTrackBackoffMetadata(trackKey: trackId)
            } catch {
                SpotiglassLog.error(
                    .persistence,
                    "Clearing the lyrics wait in the disk cache failed: \(SpotiglassLog.describe(error)); after a relaunch the song may wait once more"
                )
            }
            return value
        } catch {
            Self.inFlight[trackId] = nil
            recordFailure(error, of: request, trackId: trackId)
            throw error
        }
    }

    /// What LRCLIB answered sets the song's wait, once per request: a prefetch and a load that
    /// waited on the same request would otherwise count one failure twice and double the wait
    /// (#747). A caller that was cancelled (another song took over) records nothing; the next
    /// caller still waiting does.
    private func recordFailure(_ error: Error, of request: InFlightFetch, trackId: String) {
        guard let failure = error as? LrcLibClient.Failure, !Task.isCancelled, !request.failureRecorded else { return }
        request.failureRecorded = true
        registerFailureBackoff(trackId: trackId, failure: failure)
    }

    /// Clears shared in-memory state (`SpotiglassTests` only).
    // periphery:ignore
    internal static func resetSharedStateForTesting() {
        for request in inFlight.values {
            request.task.cancel()
        }
        cache = LRUDictionary(capacity: maxMemoryEntries)
        inFlight.removeAll()
        noLyricsCooldownUntil.removeAll()
        backoffMetadata.removeAll()
    }

    private func isWithinBackoffCooldown(trackId: String) -> Bool {
        let now = now()
        if let metadata = Self.backoffMetadata[trackId], metadata.nextEligibleFetchAt > now {
            return true
        }
        if let persistedMetadata = diskCache?.loadTrackBackoffMetadata(trackKey: trackId),
            persistedMetadata.nextEligibleFetchAt > now
        {
            Self.backoffMetadata[trackId] = persistedMetadata
            return true
        }
        if let expiry = Self.noLyricsCooldownUntil[trackId], expiry > now {
            return true
        }
        if let persisted = diskCache?.loadMissCooldownExpiry(trackKey: trackId), persisted > now {
            Self.noLyricsCooldownUntil[trackId] = persisted
            return true
        }
        return false
    }

    private func registerNoLyricsCooldown(trackId: String) {
        let now = now()
        let expiry = now.addingTimeInterval(Self.noLyricsCooldownDuration)
        // Ended cooldowns go, the same way the disk copy drops them.
        Self.noLyricsCooldownUntil = Self.noLyricsCooldownUntil.filter { $0.value > now }
        Self.noLyricsCooldownUntil[trackId] = expiry
        do {
            try diskCache?.saveMissCooldownExpiry(trackKey: trackId, expiresAt: expiry)
        } catch {
            SpotiglassLog.error(
                .persistence,
                "Saving a lyrics miss to the disk cache failed: \(SpotiglassLog.describe(error)); it is retried after a relaunch"
            )
        }
    }

    /// The wait is taken now; the sentence around it is looked up when shown.
    private func cooldownMessage(trackId: String) -> LocalizedText {
        if let metadata = Self.backoffMetadata[trackId] {
            switch metadata.failureClass {
            case .noLyrics:
                return LocalizedText(LrcLibClient.Failure.noLyrics.userFacingMessage)
            case .decoding:
                return LocalizedText(LrcLibClient.Failure.decoding.userFacingMessage)
            case .rateLimited:
                let failure = LrcLibClient.Failure.rateLimited(
                    retryAfter: max(0, metadata.nextEligibleFetchAt.timeIntervalSince(now()))
                )
                return LocalizedText(failure.userFacingMessage)
            case .network:
                return LocalizedText(SpotiglassL10n.string("lyrics.error.network"))
            // The server failed, not the song: the same sentence as the failure itself.
            case .transient:
                return LocalizedText(SpotiglassL10n.string("lyrics.error.http"))
            case .permanent:
                return LocalizedText(SpotiglassL10n.string("lyrics.error.unavailable"))
            }
        }
        return LocalizedText(LrcLibClient.Failure.noLyrics.userFacingMessage)
    }

    /// How long the song's lyrics wait before the next fetch, for the log.
    private func remainingCooldownDescription(trackId: String) -> String {
        let until = [Self.backoffMetadata[trackId]?.nextEligibleFetchAt, Self.noLyricsCooldownUntil[trackId]]
            .compactMap { $0 }
            .max()
        guard let until else { return "a while" }
        return "\(Int(max(0, until.timeIntervalSince(now())).rounded())) s more"
    }

    /// Kept in memory only: a dropped connection says nothing about the song, so it must
    /// not outlive a relaunch (#599).
    private func registerNetworkBackoff(trackId: String) -> (count: Int, wait: TimeInterval) {
        let now = now()
        let previous = Self.backoffMetadata[trackId]
        let nextCount = previous?.failureClass == .network ? (previous?.failureCount ?? 0) + 1 : 1
        let wait = min(
            Self.networkMaxCooldownDuration,
            Self.networkBaseCooldownDuration * pow(2, Double(min(nextCount - 1, 4)))
        )
        Self.backoffMetadata[trackId] = LyricsDiskCache.TrackBackoffMetadata(
            failureClass: .network,
            failureCount: nextCount,
            nextEligibleFetchAt: now.addingTimeInterval(wait)
        )
        return (nextCount, wait)
    }

    private func registerFailureBackoff(trackId: String, failure: LrcLibClient.Failure?) {
        let now = now()
        let previous = Self.backoffMetadata[trackId]
        // A connection wait before this one says nothing about how this failure should grow.
        let currentCount = previous?.failureClass == .network ? 0 : (previous?.failureCount ?? 0)
        let nextCount = currentCount + 1
        let metadata: LyricsDiskCache.TrackBackoffMetadata

        switch failure {
        case .noLyrics:
            registerNoLyricsCooldown(trackId: trackId)
            metadata = LyricsDiskCache.TrackBackoffMetadata(
                failureClass: .noLyrics,
                failureCount: nextCount,
                nextEligibleFetchAt: now.addingTimeInterval(Self.noLyricsCooldownDuration)
            )
        case .decoding:
            metadata = LyricsDiskCache.TrackBackoffMetadata(
                failureClass: .decoding,
                failureCount: nextCount,
                nextEligibleFetchAt: now.addingTimeInterval(Self.decodingCooldownDuration)
            )
        case .rateLimited(let retryAfter):
            let cooldown = max(Self.rateLimitedFallbackCooldownDuration, retryAfter ?? 0)
            metadata = LyricsDiskCache.TrackBackoffMetadata(
                failureClass: .rateLimited,
                failureCount: nextCount,
                nextEligibleFetchAt: now.addingTimeInterval(cooldown)
            )
        case .http(let code):
            if code >= 500 {
                let exp = min(
                    Self.transientMaxCooldownDuration,
                    Self.transientBaseCooldownDuration * pow(2, Double(min(nextCount, 5))))
                metadata = LyricsDiskCache.TrackBackoffMetadata(
                    failureClass: .transient,
                    failureCount: nextCount,
                    nextEligibleFetchAt: now.addingTimeInterval(exp)
                )
            } else {
                metadata = LyricsDiskCache.TrackBackoffMetadata(
                    failureClass: .permanent,
                    failureCount: nextCount,
                    nextEligibleFetchAt: now.addingTimeInterval(Self.permanentCooldownDuration)
                )
            }
        case .invalidURL, .none:
            metadata = LyricsDiskCache.TrackBackoffMetadata(
                failureClass: .permanent,
                failureCount: nextCount,
                nextEligibleFetchAt: now.addingTimeInterval(Self.permanentCooldownDuration)
            )
        }

        // Kept a day past its cooldown so repeated failures still back off further, like the disk copy.
        Self.backoffMetadata = Self.backoffMetadata.filter {
            $0.value.nextEligibleFetchAt > now.addingTimeInterval(-24 * 60 * 60)
        }
        Self.backoffMetadata[trackId] = metadata
        // `LrcLibClient` logged the failure itself; this is what the app does about it.
        let wait = Int(metadata.nextEligibleFetchAt.timeIntervalSince(now).rounded())
        if case .noLyrics = failure {
            SpotiglassLog.info(.api, "LRCLIB has no lyrics for this song; no new fetch for \(wait) s")
        } else {
            SpotiglassLog.info(
                .api,
                "Lyrics failed (\(Self.logKind(of: failure))) \(nextCount) time(s) for this song; no new fetch for \(wait) s"
            )
        }
        do {
            try diskCache?.saveTrackBackoffMetadata(trackKey: trackId, metadata: metadata)
        } catch {
            SpotiglassLog.error(
                .persistence,
                "Saving the lyrics wait to the disk cache failed: \(SpotiglassLog.describe(error)); it ends at relaunch"
            )
        }
    }

    /// The kind of failure for the log: never the song or artist (#599, #603).
    private static func logKind(of failure: LrcLibClient.Failure?) -> String {
        switch failure {
        case .noLyrics: return "no lyrics"
        case .decoding: return "unreadable answer"
        case .rateLimited(let retryAfter):
            return "rate limited, Retry-After \(retryAfter.map { "\(Int($0.rounded())) s" } ?? "not sent")"
        case .http(let code): return "HTTP \(code)"
        case .invalidURL: return "invalid request"
        case .none: return "unknown error"
        }
    }
}
