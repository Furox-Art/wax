import Foundation
import MusicKit

/// The two system answers Apple Music browsing depends on: the user's permission for this app,
/// and whether the account has a subscription that can play catalog music.
protocol AppleMusicAuthorizing: Sendable {
    func currentStatus() -> MusicAuthorization.Status
    func requestAuthorization() async -> MusicAuthorization.Status
    /// `true` when the account can play catalog content, `nil` when that is unknown.
    func canPlayCatalogContent() async -> Bool?
    /// Whether an Apple Account is signed in to Music on this Mac: `false` only when MusicKit
    /// says so, `nil` when it can't tell (offline, say), which counts as signed in.
    func isSignedInToMusic() async -> Bool?
    /// Fires whenever the account's Apple Music status changes, e.g. on a sign-in or sign-out in
    /// the Music app (#654).
    func accountChanges() -> AsyncStream<Void>
    /// Names the Apple Account signed in to Music, the same name for as long as it is the same
    /// account, so a switch to another one can be told from a change of that account's
    /// subscription or Sync Library (#898). `nil` when it can't tell.
    func accountIdentity() async -> String?
}

extension AppleMusicAuthorizing {
    func isSignedInToMusic() async -> Bool? { nil }
    func accountChanges() -> AsyncStream<Void> { AsyncStream { $0.finish() } }
    func accountIdentity() async -> String? { nil }
}

/// Apple Music sign-in state for the browser. There is no account to sign in to in Spotiglass:
/// the system permission prompt is the flow, and the Apple Account is the one signed in to Music.
@MainActor
final class AppleMusicSession: ObservableObject {
    enum State: Equatable {
        case checking
        /// The user has not been asked yet.
        case needsPermission
        /// The user said no (or a device policy does); only System Settings can change it.
        case denied
        /// Access is allowed, but Music on this Mac has no Apple Account signed in, so there is
        /// no library to read (#654). Signing in happens in the Music app.
        case signedOut
        case authorized
    }

    @Published private(set) var state: State = .checking
    /// Known once authorized; browsing works without a subscription, playback will not.
    @Published private(set) var canPlayCatalogContent: Bool?

    private let authorization: any AppleMusicAuthorizing
    /// The library edits Wax lays over its reads: they belong to the account signed in now, so
    /// a sign-out forgets them (#712).
    private let pendingEdits: AppleMusicPendingLibraryEdits
    /// The sign-in check's grace period and the signed-out recheck wait on this clock (a test
    /// steps it).
    private let clock: any PlaybackClock
    /// Bumped by every refresh, so an answer that a newer refresh overtook is dropped.
    private var applyGeneration = 0
    /// Shows the library once the sign-in check takes longer than ``signInCheckGrace``; a newer
    /// refresh cancels it, since its own answer decides then.
    private var graceTask: Task<Void, Never>?
    /// When MusicKit last confirmed that an account is signed in to Music, so coming back to the
    /// front doesn't ask Apple again right away (#666).
    private var lastSignedInAnswer: ContinuousClock.Instant?
    /// Bumped whenever an app where the sign-in can change comes to the front, so a check that
    /// was already on its way then doesn't count as a fresh answer.
    private var signInInvalidations = 0

    init(
        authorization: any AppleMusicAuthorizing = SystemAppleMusicAuthorization(),
        clock: any PlaybackClock = ContinuousClock(),
        pendingEdits: AppleMusicPendingLibraryEdits = .shared
    ) {
        self.authorization = authorization
        self.clock = clock
        self.pendingEdits = pendingEdits
    }

    /// Apple Music was removed from Wax: what it remembers of that account's library goes with it,
    /// so adding it again under another Apple Account starts clean (#712).
    func forgetAccount() {
        pendingEdits.forgetAccount()
    }

    /// How long the window waits on the sign-in check before it shows the library anyway. The
    /// check asks Apple's servers, so on a slow network it can take as long as the request's
    /// timeout; the library then shows meanwhile and the sign-in screen follows if the answer
    /// is "signed out".
    static let signInCheckGrace: Duration = .seconds(1)

    /// Reads the current permission and sign-in without prompting.
    func refresh() async {
        await apply(authorization.currentStatus())
    }

    /// Like ``refresh()``, for Wax coming back to the front. Permission and subscription are read
    /// again, but the sign-in check, a round trip to Apple, is skipped when MusicKit confirmed a
    /// signed-in account less than ``signInAnswerLifetime`` ago and no app where the sign-in can
    /// change came to the front since (``otherAppCameToTheFront(bundleID:)``). The sign-in screen
    /// always asks, since there the answer is expected to change (#666).
    func refreshOnReturn() async {
        await apply(authorization.currentStatus(), reusingRecentSignIn: true)
    }

    /// How long a confirmed sign-in is trusted when Wax comes back to the front.
    static let signInAnswerLifetime: Duration = .seconds(300)

    /// Another app came to the front. When it is one where the Music sign-in can change, the next
    /// return to the front asks again: a sign-out isn't always announced as an account change,
    /// since the subscription can read the same before and after (#666).
    func otherAppCameToTheFront(bundleID: String?) {
        guard let bundleID, Self.signInApps.contains(bundleID) else { return }
        lastSignedInAnswer = nil
        signInInvalidations += 1
    }

    /// Music, System Settings (Apple Account › Media & Purchases), and the App Store and TV,
    /// which share that account.
    static let signInApps: Set<String> = [
        musicAppBundleID, "com.apple.systempreferences", "com.apple.AppStore", "com.apple.TV",
    ]

    /// Shows the system prompt when the user has not answered it yet.
    func requestAccess() async {
        let current = authorization.currentStatus()
        guard current == .notDetermined else {
            await apply(current)
            return
        }
        await apply(await authorization.requestAuthorization())
    }

    /// While Music is signed out, looks again every few seconds until it isn't or the calling
    /// task is cancelled: Music doesn't always announce a sign-in, and the sign-in screen should
    /// go away by itself.
    func recheckWhileSignedOut() async {
        while state == .signedOut, !Task.isCancelled {
            // try?: the wait only fails when cancelled, checked on the next line.
            try? await clock.sleep(until: clock.now.advanced(by: Self.signedOutRecheckInterval), tolerance: nil)
            guard !Task.isCancelled else { return }
            await refresh()
        }
    }

    /// How often the sign-in screen looks whether Music was signed in meanwhile.
    static let signedOutRecheckInterval: Duration = .seconds(3)

    /// Refreshes on every account change until the calling task is cancelled, so signing in or
    /// out of Music while Spotiglass is open shows without a relaunch (#654). `afterEach` runs
    /// after each refresh, e.g. to read the library again once Sync Library turned on (#661).
    func followAccountChanges(afterEach: @MainActor () async -> Void = {}) async {
        // Nothing followed the account while Wax showed another service, and the stream doesn't
        // repeat a change from then: the playlists read before may be another account's (#712).
        pendingEdits.forgetListedPlaylists()
        for await _ in authorization.accountChanges() {
            guard !Task.isCancelled else { return }
            // Possibly another Apple Account now: its playlists aren't the ones read before.
            pendingEdits.forgetListedPlaylists()
            await refresh()
            await afterEach()
        }
    }

    private func apply(_ status: MusicAuthorization.Status, reusingRecentSignIn: Bool = false) async {
        // Account updates, coming back to the front and the signed-out recheck can each start
        // a refresh while another one still waits for Apple; only the newest one's answer counts.
        applyGeneration += 1
        let generation = applyGeneration
        graceTask?.cancel()
        graceTask = nil
        switch status {
        case .authorized:
            let trustsSignIn = reusingRecentSignIn && state == .authorized && signedInRecently
            let invalidations = signInInvalidations
            let check = Task { [authorization, pendingEdits] () -> (canPlay: Bool?, signedIn: Bool?, asked: Bool) in
                // Music may have switched to another Apple Account without ever showing signed
                // out: the pending edits were made in the old one (#898). The account is read
                // from disk, so this is settled before the subscription check waits on Apple and
                // a library read meanwhile doesn't lay the old account's edits over the new one.
                if let account = await authorization.accountIdentity() {
                    pendingEdits.belong(toAccount: account)
                }
                let canPlay = await authorization.canPlayCatalogContent()
                // A subscription that plays means an account is signed in; only otherwise ask,
                // and not again so soon after Apple said yes.
                if canPlay == true || trustsSignIn { return (canPlay, true, false) }
                return (canPlay, await authorization.isSignedInToMusic(), true)
            }
            // Nothing on screen yet: hold the spinner for the answer, but not for longer than
            // the grace period.
            if !Self.showsLibraryOrSignIn(state) {
                graceTask = showLibraryAfterGrace(generation: generation)
            }
            let (canPlay, signedIn, asked) = await check.value
            guard generation == applyGeneration else { return }
            graceTask?.cancel()
            graceTask = nil
            if asked {
                // A visit to Music meanwhile may have changed what Apple said.
                let fresh = signedIn == true && invalidations == signInInvalidations
                lastSignedInAnswer = fresh ? clock.now : nil
            }
            canPlayCatalogContent = canPlay
            state = signedIn == false ? .signedOut : .authorized
        case .notDetermined:
            state = .needsPermission
        case .denied, .restricted:
            state = .denied
        @unknown default:
            state = .denied
        }
        // No account to read any more: the next one that signs in has its own library (#712).
        if state == .signedOut || state == .denied {
            pendingEdits.forgetAccount()
        }
    }

    private var signedInRecently: Bool {
        guard let lastSignedInAnswer else { return false }
        return clock.now < lastSignedInAnswer.advanced(by: Self.signInAnswerLifetime)
    }

    private static func showsLibraryOrSignIn(_ state: State) -> Bool {
        state == .authorized || state == .signedOut
    }

    private func showLibraryAfterGrace(generation: Int) -> Task<Void, Never> {
        let clock = clock
        return Task { [weak self] in
            // try?: the wait only fails when cancelled (answered, or a newer refresh), checked below.
            try? await clock.sleep(until: clock.now.advanced(by: Self.signInCheckGrace), tolerance: nil)
            guard let self, !Task.isCancelled, generation == self.applyGeneration,
                !Self.showsLibraryOrSignIn(self.state)
            else { return }
            self.state = .authorized
        }
    }

    /// Privacy & Security > Media & Apple Music.
    static let privacySettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Media"
    )!

    /// The Music app, where the Apple Account is signed in (Account › Sign In).
    static let musicAppBundleID = "com.apple.Music"
}
