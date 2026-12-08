import Foundation

/// Pure transport-poll scheduling rules for ``PlaybackSessionViewModel`` (testable without timers).
enum TransportPollScheduling {
    static func transportPollingKey(
        for state: PlaybackConnectionState,
        resolvedTrackURI: (String?) -> String
    ) -> String {
        switch state {
        case .disconnected:
            "disconnected"
        case .connecting:
            "connecting"
        case .ready(let deviceID):
            "ready:\(deviceID)"
        case .transferring(let deviceID):
            "transferring:\(deviceID)"
        case .playing(let nowPlaying), .paused(.some(let nowPlaying)):
            "track:\(resolvedTrackURI(nowPlaying.uri))"
        case .paused(.none):
            "paused-empty"
        case .unavailable(let message):
            "unavailable:\(message.string)"
        case .error(let error):
            "error:\(error.title)"
        }
    }

    /// `playerPushesState` is false for a player whose state is only read
    /// (no Web Playback SDK events). Reads are then the only way the session
    /// learns that a track advanced or ended, so polling keeps running while
    /// the app is in the background.
    ///
    /// `readsOtherDeviceInBackground` is true while another device plays and something
    /// follows it from the background (Autoplay, #980): that device's state is only read too,
    /// so reads go on with the app inactive, at ``backgroundReadInterval``.
    static func shouldRunTransportPolling(
        isAppActive: Bool,
        playerPushesState: Bool = true,
        readsOtherDeviceInBackground: Bool = false,
        deviceID: String?,
        localMutationSettleTicksRemaining: Int,
        state: PlaybackConnectionState
    ) -> Bool {
        guard isAppActive || !playerPushesState || readsOtherDeviceInBackground else { return false }
        if localMutationSettleTicksRemaining > 0 { return true }
        guard deviceID != nil else { return false }
        switch state {
        case .playing, .paused, .ready, .transferring:
            return true
        case .disconnected, .connecting, .unavailable, .error:
            return false
        }
    }

    struct PollDelayInputs {
        var now: ContinuousClock.Instant
        var transportRateLimitedUntil: ContinuousClock.Instant?
        var localMutationSettleTicksRemaining: Int
        var hasPendingVolumeMutation: Bool
        /// A play command waits for a player without pushed state to start;
        /// only a read can tell the session that it did.
        var isAwaitingReadOnlyPlayerStart = false
        /// Another device plays and the app, in the background, only follows it (#980): reads of
        /// a playing song slow to ``backgroundReadInterval``.
        var readsOtherDeviceInBackground = false
        var transportTransientErrorCount: Int
        var hasLatestPlayerSnapshot: Bool
        var isPlaybackActiveForPolling: Bool
        var connectionState: PlaybackConnectionState
    }

    /// How often another device that plays is read while the app is in the background (#980).
    /// Often enough for Autoplay to hear each new song and to read near a song's end (#930),
    /// and well under Spotify's rate limits for a session that runs for hours.
    static let backgroundReadInterval: Duration = .seconds(5)

    static func pollDelay(for inputs: PollDelayInputs) -> Duration {
        let playingInterval = inputs.readsOtherDeviceInBackground ? backgroundReadInterval : .seconds(2)
        if let rateLimitedUntil = inputs.transportRateLimitedUntil {
            if rateLimitedUntil > inputs.now {
                return max(rateLimitedUntil - inputs.now, .seconds(1))
            }
            return .seconds(15)
        }
        if inputs.localMutationSettleTicksRemaining > 0 || inputs.hasPendingVolumeMutation
            || inputs.isAwaitingReadOnlyPlayerStart
        {
            return .seconds(1)
        }
        if inputs.transportTransientErrorCount > 0 {
            let seconds = min(1 << inputs.transportTransientErrorCount, 16)
            return .seconds(seconds)
        }
        if !inputs.hasLatestPlayerSnapshot {
            return .seconds(20)
        }
        if inputs.isPlaybackActiveForPolling {
            return playingInterval
        }
        switch inputs.connectionState {
        case .paused:
            return .seconds(8)
        case .ready, .transferring:
            return .seconds(20)
        case .playing:
            return playingInterval
        case .disconnected, .connecting, .unavailable, .error:
            return .seconds(30)
        }
    }
}
