import AppKit
import Foundation
import Network
import os

private struct AuthTransitionInvalidatedError: Error {}

/// Moments a paused sign-in should try again: the network came back, or the Mac woke (#593).
enum AuthRecoverySignals {
    static func live() -> AsyncStream<Void> {
        AsyncStream { continuation in
            let monitor = NWPathMonitor()
            // The monitor reports the current path first; only a path that comes back counts.
            let wasSatisfied = OSAllocatedUnfairLock<Bool?>(initialState: nil)
            monitor.pathUpdateHandler = { path in
                let isSatisfied = path.status == .satisfied
                let cameBack = wasSatisfied.withLock { previous in
                    defer { previous = isSatisfied }
                    return previous == false && isSatisfied
                }
                if cameBack { continuation.yield() }
            }
            monitor.start(queue: DispatchQueue(label: "com.isaaclins.spotiglass.auth-recovery"))
            let wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: nil
            ) { _ in
                continuation.yield()
            }
            continuation.onTermination = { _ in
                monitor.cancel()
                NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            }
        }
    }
}

@MainActor
final class AuthViewModel: ObservableObject {
    @Published var clientID: String {
        didSet {
            settings.clientID = clientID
        }
    }
    @Published private(set) var state: AppConnectionState
    /// `true` from the moment ``signOut()`` deletes the saved sign-in until it publishes
    /// `.signedOut`. `state` still says signed in while the caches are cleared, but that session
    /// is already gone and must not be shown or reused.
    @Published private(set) var isSigningOut = false
    /// Goes up each time a reconnect saves a sign-in that may be another account's: what showed
    /// and played the account from before (library, pins, player) starts over on the new one.
    /// A reconnect to the same account leaves it alone and keeps playing (#629).
    @Published private(set) var spotifyAccountSwitches = 0

    private var currentSession: AuthenticatedSession?
    private var settings: SpotifyAuthSettings
    private let authorizationFlow: any SpotifyAuthorizationFlowing
    private var signInTask: Task<Void, Never>?
    /// A sign-in Cancel ended that may still be closing its loopback listener.
    private var cancelledSignInTask: Task<Void, Never>?
    private var signInOwnerGeneration: Int?
    private var signInRetryCooldownUntil: Date?
    private let tokenClient: SpotifyTokenClient
    private let refreshTokenStore: RefreshTokenStore
    private let signOutDataCleaner: () -> Void
    private let artworkCacheClearer: () async -> Void
    private let now: () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private var inFlightRefreshTask: Task<String, Error>?
    /// The last refresh a Cancel, a sign-out or a saved sign-in stopped. Spotify may already have
    /// answered it with a new refresh token that it is still about to save; the next refresh waits
    /// for that before it picks the token to send (#992).
    private var stoppedRefreshTask: Task<String, Error>?
    private var authTransitionGeneration = 0
    private var refreshCooldownUntil: Date?
    /// Temporary failures in a row without a refresh that worked; each one doubles the wait.
    private var temporaryFailureStreak = 0
    /// Tries a paused sign-in again once Spotify's Retry-After (or the busy cooldown) is over.
    private var pausedRetryTask: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?
    /// The Spotify user ID an access token belongs to; `nil` means unknown, so every reconnect
    /// counts as a switch to another account.
    private let spotifyAccountID: (@Sendable (String) async throws -> String)?
    /// The Spotify user ID the app already knows for the sign-in on screen (the one its pins are
    /// bound to), or `nil`. A reconnect compares the new token's account with it, so the check
    /// still works when the old token has run out and can't be asked any more (#861).
    var knownSpotifyAccountID: () -> String? = { nil }

    init(
        settings: SpotifyAuthSettings = SpotifyAuthSettings(),
        authorizationFlow: any SpotifyAuthorizationFlowing = SpotifyAuthorizationFlow(),
        tokenClient: SpotifyTokenClient = SpotifyTokenClient(),
        refreshTokenStore: RefreshTokenStore = KeychainRefreshTokenStore(),
        signOutDataCleaner: @escaping () -> Void = AuthViewModel.defaultSignOutDataCleaner,
        artworkCacheClearer: @escaping () async -> Void = { await ArtworkImageStore.shared.clearAllCachedImages() },
        initialState: AppConnectionState = .signedOut,
        now: @escaping () -> Date = Date.init,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { delay in
            try await Task.sleep(for: .seconds(delay))
        },
        recoverySignals: AsyncStream<Void> = AuthRecoverySignals.live(),
        spotifyAccountID: (@Sendable (String) async throws -> String)? = nil
    ) {
        self.spotifyAccountID = spotifyAccountID
        self.settings = settings
        self.clientID = settings.clientID
        self.authorizationFlow = authorizationFlow
        self.tokenClient = tokenClient
        self.refreshTokenStore = refreshTokenStore
        self.signOutDataCleaner = signOutDataCleaner
        self.artworkCacheClearer = artworkCacheClearer
        self.now = now
        self.sleep = sleep
        self.state = initialState
        recoveryTask = Task { @MainActor [weak self] in
            for await _ in recoverySignals {
                await self?.retryPausedSignIn(waitForBusyCooldown: true)
            }
        }
    }

    deinit {
        recoveryTask?.cancel()
        pausedRetryTask?.cancel()
    }

    static let defaultSignOutDataCleaner: () -> Void = {
        // Wipe account-bound library data so signing out, or signing out
        // and signing back in as a different Spotify account, cannot leak
        // the previous account's library through the cache layer. Public GET
        // catalog responses and per-account pins have separate ownership.
        do {
            try SpotifyLocalCache().clearPrivateAccountData()
        } catch {
            // Nothing on screen can fix it, but a report about the old account's library
            // showing up again starts here.
            SpotiglassLog.error(
                .auth,
                "Sign-out could not delete the cached library (playlists.json, tracks/): \(SpotiglassLog.describe(error)); the old account's data may stay on disk"
            )
        }
    }

    func restoreSessionIfAvailable() async {
        guard currentSession == nil else { return }
        let generation = authTransitionGeneration
        do {
            guard
                let refreshToken = try loadSavedRefreshToken(for: "Restoring the session", outcome: "showed the error"),
                !settings.clientID.isEmpty
            else {
                guard generation == authTransitionGeneration else { return }
                SpotiglassLog.info(.auth, "No saved sign-in to restore")
                state = .signedOut
                return
            }
            _ = try await refreshAccessTokenSingleFlight(
                refreshToken: refreshToken,
                previousSession: nil,
                generation: generation
            )
        } catch {
            guard generation == authTransitionGeneration else { return }
            _ = await handleRefreshFailure(error: error, previousSession: nil)
        }
    }

    func signIn() async {
        guard signInTask == nil, !isSignInRetryCoolingDown else { return }
        if let cancelled = cancelledSignInTask {
            // A Connect click right after Cancel: the cancelled attempt closes its listener as it
            // ends, so the two never hold the port at once. Another click may have started a
            // sign-in meanwhile; then this one is a duplicate like any other.
            await cancelled.value
            if cancelledSignInTask == cancelled { cancelledSignInTask = nil }
            guard signInTask == nil, !isSignInRetryCoolingDown else { return }
        }
        // The sign-in from before stays saved and usable until the new grant is: a reconnect
        // that is cancelled, denied or fails leaves it working (#593).
        let stateBeforeSignIn = state
        let sessionBeforeSignIn = currentSession ?? state.pausedOrLiveSession
        let isReconnect = state.isConnectedOrRefreshing || currentSession != nil
        // A sign-in that failed for another reason keeps its token and library caches, and may be
        // another account's: those caches go too once the new grant arrives (#233, #234).
        let replacesSavedSignIn = isReconnect || (try? refreshTokenStore.loadRefreshToken()) != nil
        let generation = invalidateAuthOperations()
        reconnectFailure = nil
        // Set before the task starts, so a Cancel that comes first still goes back to it.
        signInRestorePoint = isReconnect ? (stateBeforeSignIn, sessionBeforeSignIn) : nil
        SpotiglassLog.info(.auth, isReconnect ? "Sign-in started (reconnect)" : "Sign-in started")
        // A session that is live keeps the library and the music going through the browser step
        // (#629); only the new sign-in being saved hands them over.
        state = stateBeforeSignIn.hasSpotifySession ? .reconnecting(sessionBeforeSignIn) : .signingIn
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performSignIn(
                generation: generation,
                replacesSavedSignIn: replacesSavedSignIn
            )
        }
        signInTask = task
        signInOwnerGeneration = generation
        await task.value
        if signInOwnerGeneration == generation {
            signInTask = nil
            signInOwnerGeneration = nil
        }
    }

    /// Stops an in-progress browser sign-in and closes the loopback listener. Safe to call when not signing in.
    func cancelSignIn() {
        // Once the new grant is saved, the sign-in finishes: cancelling then would leave the new
        // token saved but nothing signed in (#593).
        guard signInTask != nil, !isCommittingSignIn else { return }
        let restorePoint = signInRestorePoint
        _ = invalidateAuthOperations()
        signInRestorePoint = restorePoint
        // Connect works again right away (#594): the next signIn() waits for this attempt to let
        // go of the loopback port instead of returning without doing anything.
        cancelledSignInTask = signInTask
        signInTask = nil
        signInOwnerGeneration = nil
        if state.isSigningIn {
            restoreStateBeforeSignIn()
        }
    }

    /// Set while a saved new grant clears the old caches; Cancel waits it out.
    private var isCommittingSignIn = false

    /// What a cancelled or failed reconnect goes back to; `nil` for a first sign-in.
    private var signInRestorePoint: (state: AppConnectionState, session: AuthenticatedSession?)?

    /// Why the last reconnect didn't finish, while the sign-in from before carries on. Settings
    /// shows it under Status until the next sign-in or sign-out.
    @Published private(set) var reconnectFailure: DisplayError?

    private func restoreStateBeforeSignIn() {
        guard let restorePoint = signInRestorePoint else {
            state = .signedOut
            return
        }
        signInRestorePoint = nil
        isOldGrantRefusedDuringReconnect = false
        currentSession = restorePoint.session
        switch restorePoint.state {
        case .signedIn:
            state = restorePoint.state
        case .refreshing(.some(let session)):
            // The refresh it showed was cancelled by the sign-in; the next request refreshes.
            state = .signedIn(session)
        case .paused(let pause):
            // Starting the sign-in cancelled the pause's own retry: set it up again, keeping
            // Spotify's Retry-After.
            state = restorePoint.state
            let wait =
                pause.retryAt.map { max(0, $0.timeIntervalSince(now())) }
                ?? Self.temporaryFailureCooldown(afterFailures: 0)
            refreshCooldownUntil = now().addingTimeInterval(wait)
            schedulePausedRetry(after: wait)
        case .refreshing(.none):
            // The refresh it was waiting on was cancelled by the sign-in: try it again.
            state = .signedOut
            Task { await self.restoreSessionIfAvailable() }
        case .failed:
            // Back to the same error and Connect, not to a blank signed-out screen.
            state = restorePoint.state
        case .signedOut, .signingIn, .reconnecting:
            state = .signedOut
        }
    }

    var isSignInRetryCoolingDown: Bool {
        guard let signInRetryCooldownUntil else { return false }
        return signInRetryCooldownUntil > now()
    }

    private func performSignIn(
        generation: Int,
        replacesSavedSignIn: Bool
    ) async {
        // What the failure log line says was being attempted.
        var step = "waiting for the browser"
        do {
            try ensureAuthTransitionIsCurrent(generation)
            let authorizationCode = try await authorizationFlow.requestAuthorizationCode(clientID: clientID)
            try ensureAuthTransitionIsCurrent(generation)
            step = "exchanging the code"
            let configuration = try SpotifyAuthConfiguration(
                clientID: clientID, redirectURI: authorizationCode.redirectURI)
            let grant = try await tokenClient.exchangeAuthorizationCode(
                clientID: configuration.clientID,
                code: authorizationCode.code,
                codeVerifier: authorizationCode.codeVerifier,
                redirectURI: configuration.redirectURI
            )
            try ensureAuthTransitionIsCurrent(generation)

            let session = grant.authenticatedSession
            step = "checking the granted scopes"
            // A reconnect keeps the sign-in from before unless the new one can browse the library.
            if signInRestorePoint != nil {
                try validateBrowsingScopes(in: session)
            }
            // Asked before the save, while Cancel can still go back: whether the library and the
            // player on screen belong to the new sign-in too.
            var switchesAccount = false
            var sameAccountAsBefore = false
            if case .reconnecting(let previous) = state {
                step = "comparing the account"
                sameAccountAsBefore = await isSameAccount(previous, session)
                switchesAccount = !sameAccountAsBefore
                try ensureAuthTransitionIsCurrent(generation)
            }

            // Only now does the new grant replace the old one, and it is saved first: a save that
            // fails leaves the old sign-in and its caches as they were. From here on the sign-in
            // finishes: Cancel has nothing left to go back to.
            step = "saving the sign-in to the Keychain"
            if let refreshToken = grant.refreshToken {
                try refreshTokenStore.saveRefreshToken(refreshToken)
            } else {
                try refreshTokenStore.deleteRefreshToken()
            }
            step = "checking the granted scopes"
            signInRestorePoint = nil
            // A refresh of the old grant still on its way must not save its token over the new one
            // or put its session back on screen (#860).
            stopInFlightRefresh()
            savedGrantGeneration &+= 1
            isCommittingSignIn = true
            defer { isCommittingSignIn = false }
            if switchesAccount {
                // Nothing of the old account is fetched again with its token while its caches go,
                // so nothing of it is cached under the new one.
                currentSession = nil
            }
            // It may be a different account, so the library caches of the sign-in before go before
            // its session is shown (#233, #234). The same account's caches stay: they still hold
            // its library, which stays on screen (#629).
            if replacesSavedSignIn, !sameAccountAsBefore {
                await clearSignOutData()
                try ensureAuthTransitionIsCurrent(generation)
            }
            // Persist the server's scope result before validation. A newly
            // authorized token can legitimately omit an optional feature
            // scope; the feature gate needs to remember that fact instead of
            // allowing the next request to discover it through a 403.
            settings.grantedScope = session.scope
            try validateBrowsingScopes(in: session)
            currentSession = session
            signInRetryCooldownUntil = nil
            SpotiglassLog.info(.auth, "Sign-in succeeded (scopes: \(session.scope ?? "none returned"))")
            if switchesAccount {
                // Only now, with the old caches gone and the new token in place: the library made
                // afresh for the new account loads with it, instead of failing for want of a token.
                spotifyAccountSwitches += 1
            }
            state = .signedIn(session)
        } catch is AuthTransitionInvalidatedError {
            return
        } catch is CancellationError {
            guard generation == authTransitionGeneration else { return }
            SpotiglassLog.info(.auth, "Sign-in cancelled while \(step)")
            signInRetryCooldownUntil = nil
            if state.isSigningIn {
                restoreStateBeforeSignIn()
            }
        } catch {
            guard generation == authTransitionGeneration else { return }
            if Task.isCancelled {
                SpotiglassLog.info(.auth, "Sign-in cancelled while \(step) (\(AuthFailureDescription.describe(error)))")
                signInRetryCooldownUntil = nil
                restoreStateBeforeSignIn()
                return
            }
            signInRetryCooldownUntil = now().addingTimeInterval(2)
            if let restorePoint = signInRestorePoint,
                restorePoint.state.hasSpotifySession || restorePoint.state == .refreshing(nil)
            {
                // The reason still reaches the log; the session from before keeps working (or, at
                // launch, its refresh is tried again).
                let shown = Self.report(
                    error,
                    while: "reconnecting (\(step)); kept the previous sign-in, Connect works again in 2 s"
                )
                if restorePoint.state.hasSpotifySession {
                    reconnectFailure = shown
                }
                restoreStateBeforeSignIn()
            } else {
                // Nothing was working before (a failed refresh): show why this sign-in failed.
                signInRestorePoint = nil
                state = .failed(Self.report(error, while: "signing in (\(step)); Connect works again in 2 s"))
            }
        }
    }

    /// Whether a reconnect signed in to the account that was signed in before. The new token's
    /// account is compared with the one the app already knows (#861), which still works when the
    /// old token has run out. When they differ, or nothing is known yet, the old token is asked
    /// too, so a known ID that is out of date never turns a same-account reconnect into a switch.
    /// Unknown counts as another account: then the library and the player start over, as after
    /// any sign-in.
    private func isSameAccount(_ previous: AuthenticatedSession?, _ new: AuthenticatedSession) async -> Bool {
        guard let spotifyAccountID, let previous else { return false }
        let known = knownSpotifyAccountID().flatMap { $0.isEmpty ? nil : $0 }
        do {
            let same: Bool
            if let known {
                let afterID = try await spotifyAccountID(new.accessToken)
                if afterID == known {
                    same = true
                } else {
                    // An old token that can't be asked any more leaves the known ID's answer standing (#861).
                    // try?: that answer is "another account", the same as an old token that says so.
                    same = (try? await spotifyAccountID(previous.accessToken)) == afterID
                }
            } else {
                async let before = spotifyAccountID(previous.accessToken)
                async let after = spotifyAccountID(new.accessToken)
                let (beforeID, afterID) = try await (before, after)
                same = beforeID == afterID
            }
            SpotiglassLog.info(
                .auth, same ? "Reconnected to the same account" : "Reconnected to another account: switching over")
            return same
        } catch {
            SpotiglassLog.info(
                .auth,
                "Could not tell whether the reconnect is the same account (\(AuthFailureDescription.describe(error))); switching over"
            )
            return false
        }
    }

    func signOut() async {
        let generation = invalidateAuthOperations()
        reconnectFailure = nil
        isSigningOut = true
        defer {
            if generation == authTransitionGeneration { isSigningOut = false }
        }
        do {
            try refreshTokenStore.deleteRefreshToken()
            settings.grantedScope = nil
            currentSession = nil
            await clearSignOutData()
            guard generation == authTransitionGeneration else { return }
            SpotiglassLog.info(.auth, "Signed out; deleted the saved sign-in and the cached library")
            state = .signedOut
        } catch {
            state = .failed(Self.report(error, while: "signing out (deleting the saved sign-in); still signed in"))
        }
    }

    private func refreshAccessToken(
        refreshToken: String,
        previousSession: AuthenticatedSession?,
        generation: Int
    ) async throws {
        try ensureAuthTransitionIsCurrent(generation)
        // A paused sign-in keeps its library on screen while it tries again, and a reconnect keeps
        // its browser step and Cancel (#860).
        if case .paused = state {
        } else if !isRefreshingDuringReconnect {
            state = .refreshing(previousSession)
        }
        let configuration = try SpotifyAuthConfiguration(
            clientID: clientID,
            redirectURI: SpotifyAuthConfiguration.loopbackRedirectURI()
        )
        let grant = try await tokenClient.refreshAccessToken(
            clientID: configuration.clientID, refreshToken: refreshToken)
        if let replacementRefreshToken = grant.refreshToken {
            try saveReplacementRefreshToken(replacementRefreshToken, replacing: refreshToken, generation: generation)
        }
        try ensureAuthTransitionIsCurrent(generation)
        let restoredSession = previousSession?.refreshed(with: grant) ?? grant.authenticatedSession
        let session = sessionWithPersistedScopeIfNeeded(restoredSession)
        // Spotify may omit `scope` on refresh. In that case the previous
        // session (or the persisted grant used during restore) remains the
        // source of truth. When Spotify does return a scope, save it even if
        // validation below rejects a stale/incomplete session.
        if let returnedScope = grant.scope?.trimmingCharacters(in: .whitespacesAndNewlines), !returnedScope.isEmpty {
            settings.grantedScope = returnedScope
        } else if let sessionScope = session.scope {
            settings.grantedScope = sessionScope
        }
        try validateBrowsingScopes(in: session)
        currentSession = session
        pausedRetryTask?.cancel()
        pausedRetryTask = nil
        temporaryFailureStreak = 0
        reconnectRefreshPause = nil
        SpotiglassLog.info(
            .auth,
            "Token refreshed (valid for \(Int(session.expiresAt.timeIntervalSince(now()))) s"
                + (grant.refreshToken == nil ? ")" : ", new refresh token saved)")
                + (isRefreshingDuringReconnect ? " while the reconnect waits for the browser" : "")
        )
        if isRefreshingDuringReconnect {
            // The reconnect goes on; a Cancel or a failed browser step now falls back to the
            // refreshed sign-in instead of the token that ran out (#860).
            state = .reconnecting(session)
            signInRestorePoint = (.signedIn(session), session)
        } else {
            state = .signedIn(session)
        }
    }

    /// Spotify may retire the refresh token it just replaced, so its replacement is saved even when
    /// a Cancel, a new Reconnect or a sign-out stopped this refresh after Spotify answered: the
    /// next refresh would otherwise send the retired one and sign out for nothing (#947). It is
    /// saved then only while the store still holds the token this refresh sent, so it never comes
    /// back after a sign-out deleted it or overwrites a grant a sign-in saved meanwhile (#860).
    private func saveReplacementRefreshToken(_ replacement: String, replacing sent: String, generation: Int) throws {
        if generation == authTransitionGeneration, !Task.isCancelled {
            try refreshTokenStore.saveRefreshToken(replacement)
            return
        }
        do {
            guard try refreshTokenStore.loadRefreshToken() == sent else { return }
            try refreshTokenStore.saveRefreshToken(replacement)
            SpotiglassLog.info(.auth, "Token refresh stopped after Spotify answered; kept its new refresh token")
        } catch {
            SpotiglassLog.error(
                .auth,
                "Could not keep the new refresh token of a stopped refresh (\(AuthFailureDescription.describe(error)))"
            )
        }
    }

    /// Whether a reconnect's browser step is running while the sign-in from before still serves the
    /// library and the player (#629). Its token is refreshed as usual then, but the refresh must
    /// neither end the reconnect nor delete the sign-in it falls back to (#860). Once the new grant
    /// is being saved, there is nothing left to fall back to.
    private var isRefreshingDuringReconnect: Bool {
        guard case .reconnecting = state, signInRestorePoint != nil, !isCommittingSignIn else { return false }
        return true
    }

    /// Why the old grant can't be refreshed right now during a reconnect, while its cooldown runs.
    /// The reconnect isn't paused for it: only requests are answered with it.
    private var reconnectRefreshPause: SpotifySignInPause?

    /// Set when Spotify called the old grant dead during a reconnect's browser step: the rest of
    /// that reconnect answers "unauthorized" without asking Spotify again with a grant it already
    /// refused. A Cancel or a failed browser step settles it on the next refresh (#860).
    private var isOldGrantRefusedDuringReconnect = false

    /// Goes up each time a sign-in saves a new grant. A refresh of the grant from before can end
    /// just before the save while the request waiting on it only gets its answer after: that
    /// answer is about a grant that is gone, and settling it then would delete the new one (#860).
    private var savedGrantGeneration = 0

    /// What a request gets when the refresh it waited on was for a grant a sign-in has replaced
    /// since: the new sign-in's token once it is in place, otherwise the request is dropped.
    private func tokenAfterTheGrantWasReplaced() throws -> String {
        if let currentSession, !currentSession.expires(within: 60) { return currentSession.accessToken }
        throw CancellationError()
    }

    private func refreshAccessTokenSingleFlight(
        refreshToken: String,
        previousSession: AuthenticatedSession?,
        generation: Int
    ) async throws -> String {
        try ensureAuthTransitionIsCurrent(generation)
        if let cooldownUntil = refreshCooldownUntil, cooldownUntil > now() {
            if case .paused(let pause) = state {
                throw SpotifySignInPausedError(pause: pause)
            }
            if isRefreshingDuringReconnect, let pause = reconnectRefreshPause {
                throw SpotifySignInPausedError(pause: pause)
            }
        }

        if let inFlightRefreshTask {
            return try await inFlightRefreshTask.value
        }

        // Taken now: a stop that lands before this task's body starts makes this task the stopped
        // one, and it must not wait for itself.
        let stoppedBefore = stoppedRefreshTask
        let task = Task<String, Error> { @MainActor [weak self] in
            guard let self else { throw SpotifyAPIError.unauthorized }
            do {
                let refreshToken = try await self.refreshTokenAfterStoppedRefresh(
                    stoppedBefore, refreshToken, generation: generation)
                try await self.refreshAccessToken(
                    refreshToken: refreshToken,
                    previousSession: previousSession,
                    generation: generation
                )
                try self.ensureAuthTransitionIsCurrent(generation)
                self.refreshCooldownUntil = nil
                guard let token = self.currentSession?.accessToken else {
                    throw SpotifyAPIError.unauthorized
                }
                return token
            } catch {
                guard generation == self.authTransitionGeneration else {
                    throw AuthTransitionInvalidatedError()
                }
                // A reconnect saving its new grant cancels this refresh of the old one; the network
                // layer may report that as a failed connection, which would pause the new sign-in.
                if Task.isCancelled { throw CancellationError() }
                // Logged here, once per refresh that ran: every waiter on this task gets the
                // same error, and `handleRefreshFailure` acts on it the way this line says.
                if !(error is CancellationError || error is AuthTransitionInvalidatedError
                    || error is SpotifySignInPausedError)
                {
                    var alreadyPaused = false
                    if case .paused = self.state { alreadyPaused = true }
                    SpotiglassLog.error(
                        .auth,
                        "Token refresh failed (\(AuthFailureDescription.describe(error))); "
                            + Self.refreshFailureOutcome(
                                error, alreadyPaused: alreadyPaused,
                                duringReconnect: self.isRefreshingDuringReconnect)
                    )
                }
                throw error
            }
        }

        inFlightRefreshTask = task
        defer {
            // A sign-in that saved its grant meanwhile let go of this task; a refresh started since
            // is another one and stays.
            if authTransitionGeneration == generation, inFlightRefreshTask == task {
                inFlightRefreshTask = nil
            }
        }
        return try await task.value
    }

    private func invalidateAuthOperations() -> Int {
        authTransitionGeneration &+= 1
        // A new sign-in or refresh takes over from a sign-out still clearing its caches.
        isSigningOut = false
        signInTask?.cancel()
        stopInFlightRefresh()
        pausedRetryTask?.cancel()
        pausedRetryTask = nil
        refreshCooldownUntil = nil
        reconnectRefreshPause = nil
        isOldGrantRefusedDuringReconnect = false
        temporaryFailureStreak = 0
        signInRestorePoint = nil
        return authTransitionGeneration
    }

    private func stopInFlightRefresh() {
        guard let inFlightRefreshTask else { return }
        inFlightRefreshTask.cancel()
        stoppedRefreshTask = inFlightRefreshTask
        self.inFlightRefreshTask = nil
    }

    /// The refresh token a new refresh sends. A refresh that was stopped after Spotify answered
    /// saves Spotify's replacement only once it gets to handle that answer, and Spotify may retire
    /// the token it replaced right away: a refresh that read the store before then would send the
    /// retired token and sign out for nothing. So it waits for the stopped refresh to finish and
    /// reads the store again (#992).
    private func refreshTokenAfterStoppedRefresh(
        _ stopped: Task<String, Error>?, _ refreshToken: String, generation: Int
    ) async throws -> String {
        guard let stopped else { return refreshToken }
        _ = await stopped.result
        if stoppedRefreshTask == stopped { stoppedRefreshTask = nil }
        try ensureAuthTransitionIsCurrent(generation)
        let saved = try loadSavedRefreshToken(
            for: "The token refresh after a stopped one", outcome: "the refresh failed")
        guard let saved, saved != refreshToken else { return refreshToken }
        SpotiglassLog.info(.auth, "Token refresh waited for a stopped refresh; sending the refresh token it saved")
        return saved
    }

    private func ensureAuthTransitionIsCurrent(_ generation: Int) throws {
        guard generation == authTransitionGeneration else {
            throw AuthTransitionInvalidatedError()
        }
        try Task.checkCancellation()
    }

    /// Settles a failed refresh and returns what the request that asked for it should throw.
    ///
    /// Only a grant Spotify calls dead deletes the sign-in. A temporary problem (no network,
    /// Spotify busy) keeps the token and the library and pauses the sign-in, which tries again by
    /// itself (#593).
    private func handleRefreshFailure(error: Error, previousSession: AuthenticatedSession?) async -> Error {
        if let pausedError = error as? SpotifySignInPausedError {
            return pausedError
        }
        // The request that asked went away (its screen reloaded or closed) before the refresh
        // started. Nothing about the sign-in changed: counting it as a failure dropped a paused
        // sign-in to "failed", and the next request then ignored Spotify's Retry-After.
        if error is CancellationError || error is AuthTransitionInvalidatedError {
            return error
        }
        if isRefreshingDuringReconnect {
            return settleRefreshFailureDuringReconnect(error: error, previousSession: previousSession)
        }
        switch Self.refreshFailureKind(error) {
        case .deadGrant:
            let generation = authTransitionGeneration
            do {
                try refreshTokenStore.deleteRefreshToken()
            } catch {
                SpotiglassLog.error(
                    .auth,
                    "Could not delete the rejected sign-in (\(AuthFailureDescription.describe(error))); the next launch will try it again"
                )
            }
            settings.grantedScope = nil
            currentSession = nil
            await clearSignOutData()
            guard generation == authTransitionGeneration else { return SpotifyAPIError.unauthorized }
            state = .failed(Self.report(error, level: .loggedWhereCaught, while: "showing a sign-in Spotify rejected"))
            return SpotifyAPIError.unauthorized
        case .temporary(let reason, let retryAfter):
            // Every request waiting on the same refresh lands here; the first one settled it.
            if let refreshCooldownUntil, refreshCooldownUntil > now(), case .paused(let pause) = state {
                return SpotifySignInPausedError(pause: pause)
            }
            // Spotify's Retry-After when it is longer; a short or zero one doesn't undercut the
            // backoff, or repeated 429s would ask again almost at once.
            let cooldown = max(retryAfter ?? 0, Self.temporaryFailureCooldown(afterFailures: temporaryFailureStreak))
            temporaryFailureStreak += 1
            refreshCooldownUntil = now().addingTimeInterval(cooldown)
            let pause = SpotifySignInPause(
                session: previousSession ?? state.pausedOrLiveSession,
                reason: reason,
                retryAt: reason == .busy ? refreshCooldownUntil : nil
            )
            SpotiglassLog.info(
                .auth, "Sign-in paused (\(reason)); it tries again by itself in \(Int(cooldown.rounded())) s")
            state = .paused(pause)
            schedulePausedRetry(after: cooldown)
            return SpotifySignInPausedError(pause: pause)
        case .other:
            state = .failed(Self.report(error, level: .loggedWhereCaught, while: "showing a refresh that failed"))
            return SpotifyAPIError.unauthorized
        }
    }

    /// A refresh of the old grant failed while a reconnect's browser step runs: the request that
    /// asked gets the same answer as outside a reconnect, but the reconnect goes on, and a grant
    /// Spotify calls dead stays saved until the reconnect ends. If the reconnect then fails or is
    /// cancelled, the next refresh of that grant settles it the usual way (#860).
    private func settleRefreshFailureDuringReconnect(error: Error, previousSession: AuthenticatedSession?) -> Error {
        switch Self.refreshFailureKind(error) {
        case .deadGrant:
            isOldGrantRefusedDuringReconnect = true
            return SpotifyAPIError.unauthorized
        case .other:
            return SpotifyAPIError.unauthorized
        case .temporary(let reason, let retryAfter):
            if let refreshCooldownUntil, refreshCooldownUntil > now(), let reconnectRefreshPause {
                return SpotifySignInPausedError(pause: reconnectRefreshPause)
            }
            let cooldown = max(retryAfter ?? 0, Self.temporaryFailureCooldown(afterFailures: temporaryFailureStreak))
            temporaryFailureStreak += 1
            let cooldownUntil = now().addingTimeInterval(cooldown)
            refreshCooldownUntil = cooldownUntil
            let pause = SpotifySignInPause(
                session: previousSession ?? state.pausedOrLiveSession,
                reason: reason,
                retryAt: reason == .busy ? cooldownUntil : nil
            )
            reconnectRefreshPause = pause
            return SpotifySignInPausedError(pause: pause)
        }
    }

    /// How long a temporary failure holds back the next refresh, unless the network comes back
    /// or the Mac wakes first. Spotify's own Retry-After replaces it when it sends one.
    static let temporaryFailureCooldown: TimeInterval = 30
    /// The longest a temporary failure waits before trying again by itself.
    static let longestTemporaryFailureCooldown: TimeInterval = 300

    /// 30 s after the first temporary failure, doubling with each one after it up to 5 min, so a
    /// long time offline or a long Spotify outage isn't asked about every 30 s.
    nonisolated static func temporaryFailureCooldown(afterFailures failures: Int) -> TimeInterval {
        min(temporaryFailureCooldown * pow(2, Double(min(failures, 10))), longestTemporaryFailureCooldown)
    }

    private func schedulePausedRetry(after delay: TimeInterval) {
        pausedRetryTask?.cancel()
        let generation = authTransitionGeneration
        let sleep = self.sleep
        pausedRetryTask = Task { @MainActor [weak self] in
            do {
                try await sleep(delay)
            } catch {
                return
            }
            guard let self, generation == self.authTransitionGeneration else { return }
            self.pausedRetryTask = nil
            await self.retryPausedSignIn(waitForBusyCooldown: false)
        }
    }

    /// Tries a paused sign-in again. A network or wake signal skips the offline cooldown, but not
    /// a Retry-After Spotify asked for.
    private func retryPausedSignIn(waitForBusyCooldown: Bool) async {
        guard case .paused(let pause) = state else { return }
        if waitForBusyCooldown, pause.reason == .busy,
            let refreshCooldownUntil, refreshCooldownUntil > now()
        {
            return
        }
        refreshCooldownUntil = nil
        let generation = authTransitionGeneration
        do {
            guard
                let refreshToken = try loadSavedRefreshToken(
                    for: "Retrying the paused sign-in",
                    outcome: "showed the error"
                )
            else {
                state = .signedOut
                return
            }
            _ = try await refreshAccessTokenSingleFlight(
                refreshToken: refreshToken,
                previousSession: pause.session,
                generation: generation
            )
        } catch {
            guard generation == authTransitionGeneration else { return }
            _ = await handleRefreshFailure(error: error, previousSession: pause.session)
        }
    }

    /// Every read of the saved sign-in before a refresh: a Keychain failure throws before the
    /// refresh starts, so the refresh's own failure line never covers it (#602).
    func loadSavedRefreshToken(for attempt: String, outcome: String) throws -> String? {
        do {
            return try refreshTokenStore.loadRefreshToken()
        } catch {
            SpotiglassLog.error(
                .auth,
                "\(attempt) could not read the saved sign-in (\(AuthFailureDescription.describe(error))); \(outcome)"
            )
            throw error
        }
    }

    private func clearSignOutData() async {
        signOutDataCleaner()
        await artworkCacheClearer()
    }

    enum RefreshFailureKind: Equatable {
        /// Spotify says the grant itself is gone: only a new sign-in helps.
        case deadGrant
        /// The grant may well still work; Spotify couldn't be asked right now.
        case temporary(SpotifySignInPause.Reason, retryAfter: TimeInterval?)
        /// Anything else: shown, but the saved sign-in stays.
        case other
    }

    /// What ``handleRefreshFailure(error:previousSession:)`` does about a failure, for the log.
    /// `alreadyPaused`: a paused sign-in retrying, which a temporary failure keeps paused.
    nonisolated static func refreshFailureOutcome(
        _ error: Error, alreadyPaused: Bool = false, duringReconnect: Bool = false
    ) -> String {
        if duringReconnect {
            return switch refreshFailureKind(error) {
            case .deadGrant:
                "Spotify rejected the saved sign-in: kept it while the reconnect waits for the browser, and not asked again"
            case .temporary: "kept the sign-in; the reconnect goes on"
            case .other: "kept the saved sign-in; the reconnect goes on"
            }
        }
        switch refreshFailureKind(error) {
        case .deadGrant: return "Spotify rejected the saved sign-in: signed out, deleting it and the cached library"
        case .temporary:
            return alreadyPaused ? "kept the sign-in paused" : "kept the sign-in and paused it"
        case .other: return "kept the saved sign-in and showed the error"
        }
    }

    nonisolated static func refreshFailureKind(_ error: Error) -> RefreshFailureKind {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .networkConnectionLost:
                return .temporary(.offline, retryAfter: nil)
            default:
                return .temporary(.unreachable, retryAfter: nil)
            }
        }
        guard let tokenError = error as? SpotifyTokenClientError,
            case .httpError(let status, _, let oauthError, let retryAfter) = tokenError
        else {
            return .other
        }
        if status == 429 {
            return .temporary(.busy, retryAfter: retryAfter)
        }
        if (500...599).contains(status) {
            return .temporary(.busy, retryAfter: retryAfter)
        }
        switch oauthError?.lowercased() {
        case "invalid_grant", "invalid_client", "unauthorized_client":
            return .deadGrant
        default:
            return .other
        }
    }

    private func sessionWithPersistedScopeIfNeeded(_ session: AuthenticatedSession) -> AuthenticatedSession {
        guard session.scope == nil,
            let persistedScope = settings.grantedScope?.trimmingCharacters(in: .whitespacesAndNewlines),
            !persistedScope.isEmpty
        else {
            return session
        }
        return AuthenticatedSession(
            accessToken: session.accessToken,
            tokenType: session.tokenType,
            scope: persistedScope,
            expiresAt: session.expiresAt
        )
    }

    private func validateBrowsingScopes(in session: AuthenticatedSession) throws {
        guard session.includesRequiredBrowsingScopes() else {
            let missing = session.missingScopes(SpotifyAuthConfiguration.requiredBrowsingScopes)
            throw SpotifyAPIError.insufficientScope(
                requiredScopes: SpotifyAuthConfiguration.requiredBrowsingScopes,
                message: SpotiglassL10n.string("auth.insufficientScope.message"),
                // Which of them this grant lacks, for the log (#602).
                details: "missing scopes: \(missing.sorted().joined(separator: " "))"
            )
        }
    }

    /// Logs a sign-in failure once and returns what Connect or Settings shows (#608). The
    /// sentence stays free of OAuth codes and socket steps; the log line has them through
    /// `AuthFailureDescription` (#186, #602). The sentence is looked up each time it is shown,
    /// so it follows a language switch (#571).
    private static func report(_ error: Error, level: ErrorReporting.Level = .error, while operation: String)
        -> DisplayError
    {
        ErrorReporting.report(
            error,
            while: operation,
            in: .auth,
            context: [.public("cause", AuthFailureDescription.describe(error))],
            level: level,
            showing: ErrorMessage(
                title: SpotiglassL10n.string("app.connection.failed.title"),
                message: displayMessage(for: error)
            )
        )
    }

    private static func displayMessage(for error: Error) -> String {
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return description
        }
        if let apiError = error as? SpotifyAPIError {
            return apiError.userMessage
        }
        if let urlError = error as? URLError {
            // A code that isn't a connection problem keeps sign-in's generic sentence.
            return SpotifyAPIError.networkMessage(for: urlError, fallback: Self.genericAuthFailureMessage)
        }
        if error is DecodingError {
            return SpotiglassL10n.string("auth.error.decode")
        }
        return Self.genericAuthFailureMessage
    }

    private static var genericAuthFailureMessage: String {
        SpotiglassL10n.string("auth.error.generic")
    }
}

extension AuthViewModel: PlaybackAccessTokenProviding {
    func playbackAccessToken() async throws -> String {
        if let currentSession, !currentSession.expires(within: 60) {
            return currentSession.accessToken
        }
        return try await refreshedPlaybackAccessToken()
    }

    func refreshedPlaybackAccessToken() async throws -> String {
        // A first sign-in has no old grant on screen to refresh. A reconnect keeps the library and
        // the song going on the sign-in from before (#629), so its token is refreshed when it runs
        // out; the refresh keeps the reconnect and its fallback as they are (#593, #860).
        guard signInTask == nil || isRefreshingDuringReconnect else { throw SpotifyAPIError.unauthorized }
        if isRefreshingDuringReconnect, isOldGrantRefusedDuringReconnect { throw SpotifyAPIError.unauthorized }
        guard
            let refreshToken = try loadSavedRefreshToken(
                for: "The player's token refresh",
                outcome: "passed to the player"
            )
        else {
            throw SpotifyAPIError.unauthorized
        }
        let previousSession = currentSession ?? state.pausedOrLiveSession
        let generation = authTransitionGeneration
        let grantGeneration = savedGrantGeneration
        do {
            let token = try await refreshAccessTokenSingleFlight(
                refreshToken: refreshToken,
                previousSession: previousSession,
                generation: generation
            )
            guard grantGeneration == savedGrantGeneration else { return try tokenAfterTheGrantWasReplaced() }
            return token
        } catch {
            guard generation == authTransitionGeneration else {
                throw CancellationError()
            }
            guard grantGeneration == savedGrantGeneration else { return try tokenAfterTheGrantWasReplaced() }
            // The same settling as restoreSessionIfAvailable, so browsing and playback agree.
            // A temporary failure throws the calm "offline" / "Spotify is busy" error, not
            // "session expired" (#593).
            throw await handleRefreshFailure(error: error, previousSession: previousSession)
        }
    }
}

extension AuthViewModel {
    func refreshedPlaybackAccessToken(afterRejecting rejectedToken: String) async throws -> String {
        try await refreshAccessTokenAfterUnauthorized(rejectedToken: rejectedToken)
    }
}

extension AuthViewModel: SpotifyScopeProviding {
    func grantedScopes() async -> Set<String> {
        if let currentSession {
            return currentSession.grantedScopes
        }
        return switch state {
        case .signedIn(let session), .refreshing(.some(let session)):
            session.grantedScopes
        case .paused(let pause):
            // A launch while offline has no session yet: the scope saved with the grant still holds.
            pause.session?.grantedScopes ?? savedGrantedScopes
        case .reconnecting(let session):
            session?.grantedScopes ?? savedGrantedScopes
        case .refreshing(.none):
            // The launch's first refresh: while Spotify is slow to answer it, a player read in the
            // meantime said permissions were missing, before the calm pause (#623).
            savedGrantedScopes
        case .signedOut, .signingIn, .failed:
            []
        }
    }

    private var savedGrantedScopes: Set<String> {
        Set((settings.grantedScope ?? "").split(whereSeparator: \.isWhitespace).map(String.init))
    }
}

extension AuthViewModel: SpotifyAccessTokenProviding {
    func accessToken() async throws -> String {
        try await playbackAccessToken()
    }

    func refreshAccessTokenAfterUnauthorized(rejectedToken: String) async throws -> String {
        // Two requests sent with the same expired token both get a 401. When
        // the second 401 arrives after the first one's refresh already
        // finished, the session holds a newer token: retry with it instead of
        // refreshing again.
        if let currentSession,
            currentSession.accessToken != rejectedToken,
            !currentSession.expires(within: 60)
        {
            return currentSession.accessToken
        }
        return try await refreshedPlaybackAccessToken()
    }
}

extension AuthViewModel {
    static func preview(state: AppConnectionState = .signedOut) -> AuthViewModel {
        AuthViewModel(initialState: state)
    }
}

extension AppConnectionState {
    fileprivate var pausedOrLiveSession: AuthenticatedSession? {
        switch self {
        case .signedIn(let session), .refreshing(.some(let session)): session
        case .paused(let pause): pause.session
        case .reconnecting(let session): session
        case .signedOut, .signingIn, .failed, .refreshing(.none): nil
        }
    }
}

extension AuthViewModel {
    /// Asks Spotify whose account an access token belongs to (`GET /v1/me`), so a reconnect to the
    /// same account keeps the music playing (#629).
    static let liveSpotifyAccountID: @Sendable (String) async throws -> String = { token in
        try await SpotifyAPIClient(tokenProvider: FixedSpotifyAccessToken(token: token)).currentUserProfile().id
    }
}

/// One access token as it is: a 401 is an answer, not a reason to refresh.
private struct FixedSpotifyAccessToken: SpotifyAccessTokenProviding {
    let token: String

    func accessToken() async throws -> String { token }

    func refreshAccessTokenAfterUnauthorized(rejectedToken: String) async throws -> String {
        throw SpotifyAPIError.unauthorized
    }
}
