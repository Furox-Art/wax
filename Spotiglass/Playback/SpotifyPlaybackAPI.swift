import Foundation

// MARK: - Queue response decoding (declared before `SpotifyPlaybackAPI` so the type is in scope for instance methods)

private enum SpotifyQueueUnionDTO: Decodable {
    case track(SpotifyTrackDTO)
    case episode(SpotifyEpisodeDTO)

    enum CodingKeys: String, CodingKey {
        case type
        case show
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decodeIfPresent(String.self, forKey: .type)
        if type == "episode" || container.contains(.show) {
            self = .episode(try SpotifyEpisodeDTO(from: decoder))
        } else {
            self = .track(try SpotifyTrackDTO(from: decoder))
        }
    }

    var domainModel: MusicPlaybackItem? {
        switch self {
        case .track(let dto):
            guard let track = dto.domainModel() else { return nil }
            return .track(track)
        case .episode(let dto):
            guard let episode = dto.domainModel() else { return nil }
            return .episode(episode)
        }
    }
}

private struct SpotifyConnectDeviceDTO: Decodable {
    let id: String
    let isActive: Bool
    let isRestricted: Bool
    let name: String
    let type: String
    let volumePercent: Int?

    enum CodingKeys: String, CodingKey {
        case id
        case isActive = "is_active"
        case isRestricted = "is_restricted"
        case name, type
        case volumePercent = "volume_percent"
    }

    func domainModel() -> MusicPlaybackDevice {
        MusicPlaybackDevice(
            deviceID: id,
            isActive: isActive,
            isRestricted: isRestricted,
            name: name,
            type: type,
            volumePercent: volumePercent
        )
    }
}

private struct SpotifyPlayerSnapshotDTO: Decodable {
    let shuffleState: Bool
    let repeatState: String
    let device: SpotifyConnectDeviceDTO?
    let isPlaying: Bool
    let item: SpotifyQueueUnionDTO?
    let progressMilliseconds: Int?

    enum CodingKeys: String, CodingKey {
        case shuffleState = "shuffle_state"
        case repeatState = "repeat_state"
        case device
        case isPlaying = "is_playing"
        case item
        case progressMilliseconds = "progress_ms"
    }

    func domainModel() -> MusicPlaybackSnapshot {
        MusicPlaybackSnapshot(
            transport: MusicPlaybackTransport(
                shuffle: shuffleState,
                repeatMode: MusicRepeatMode(rawValue: repeatState) ?? .off
            ),
            activeDevice: device?.domainModel(),
            isPlaying: isPlaying,
            item: item?.domainModel,
            progressMilliseconds: progressMilliseconds
        )
    }
}

private struct SpotifyDevicesListDTO: Decodable {
    let devices: [SpotifyConnectDeviceDTO]

    func domainModels() -> [MusicPlaybackDevice] {
        devices.map { $0.domainModel() }
    }
}

private struct SpotifyQueueResponseDTO: Decodable {
    /// What this answer says plays now. The app shows the now-playing song from the Web Playback
    /// SDK; this copy only tells whether the answer is from before the latest song change (#777).
    let currentlyPlaying: SpotifyQueueUnionDTO?
    let queue: [SpotifyQueueUnionDTO]

    enum CodingKeys: String, CodingKey {
        case currentlyPlaying = "currently_playing"
        case queue
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // try?: an item this app can't read leaves it unknown instead of failing the whole queue.
        currentlyPlaying = (try? container.decodeIfPresent(SpotifyQueueUnionDTO.self, forKey: .currentlyPlaying)) ?? nil
        queue = try container.decodeIfPresent([SpotifyQueueUnionDTO].self, forKey: .queue) ?? []
    }

    func domainModel() -> MusicPlaybackQueue {
        let queued = queue.compactMap(\.domainModel)
        return MusicPlaybackQueue(queue: queued, origin: .server(playing: currentlyPlaying?.domainModel))
    }
}

protocol SpotifyPlaybackControlling {
    func transferPlayback(to deviceID: String, play: Bool) async throws
    func play(uri: String, deviceID: String) async throws
    func play(contextURI: String, deviceID: String) async throws
    func play(uris: [String], deviceID: String) async throws
    func play(uris: [String], offsetURI: String, deviceID: String) async throws
    func pause(deviceID: String) async throws
    func resume(deviceID: String) async throws
    func seek(to milliseconds: Int, deviceID: String) async throws
    func next(deviceID: String) async throws
    func previous(deviceID: String) async throws
    func fetchQueue() async throws -> MusicPlaybackQueue
    func addToQueue(uri: String, deviceID: String) async throws
    /// `nil` when Spotify returns **204** (no active player).
    func fetchPlayerSnapshot() async throws -> MusicPlaybackSnapshot?
    func fetchAvailableDevices() async throws -> [MusicPlaybackDevice]
    func setShuffle(enabled: Bool, deviceID: String) async throws
    func setRepeat(mode: MusicRepeatMode, deviceID: String) async throws
}

extension SpotifyPlaybackControlling {
    func play(uri: String, deviceID: String) async throws {
        try await play(uris: [uri], deviceID: deviceID)
    }
}

/// Coalesces concurrent `GET /v1/me/player` calls into one in-flight URLSession task.
private actor PlayerSnapshotFetchCoalescer {
    private var inFlight: Task<MusicPlaybackSnapshot?, Error>?
    /// How many callers joined a fetch already under way, so tests can tell a caller has
    /// joined before they let the fetch finish (`SpotiglassTests` only).
    // periphery:ignore
    private(set) var joinedCallers = 0

    func fetch(
        _ operation: @Sendable @escaping () async throws -> MusicPlaybackSnapshot?
    ) async throws -> MusicPlaybackSnapshot? {
        if let inFlight {
            joinedCallers += 1
            return try await inFlight.value
        }
        let task = Task { try await operation() }
        inFlight = task
        defer { inFlight = nil }
        return try await task.value
    }
}

struct SpotifyPlaybackAPI: SpotifyPlaybackControlling {
    private static let maxQueuedURIs = 100
    private static let maxGETRetryAttempts = 3
    private let baseURL: URL
    private let tokenProvider: PlaybackAccessTokenProviding
    private let scopeProvider: (any SpotifyScopeProviding)?
    private let httpClient: HTTPClient
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let playerSnapshotFetchCoalescer = PlayerSnapshotFetchCoalescer()

    init(
        baseURL: URL = ScreenshotMode.webAPIBaseURL,
        tokenProvider: PlaybackAccessTokenProviding,
        httpClient: HTTPClient = URLSession.shared,
        scopeProvider: (any SpotifyScopeProviding)? = nil
    ) {
        self.baseURL = baseURL
        self.tokenProvider = tokenProvider
        self.scopeProvider = scopeProvider ?? (tokenProvider as? any SpotifyScopeProviding)
        self.httpClient = httpClient
    }

    func transferPlayback(to deviceID: String, play: Bool) async throws {
        let body = TransferPlaybackRequest(deviceIDs: [deviceID], play: play)
        try await send(path: "/v1/me/player", method: "PUT", body: body, queryItems: [])
    }

    func play(contextURI: String, deviceID: String) async throws {
        let body = PlayContextRequest(contextURI: contextURI)
        try await send(
            path: "/v1/me/player/play", method: "PUT", body: body,
            queryItems: [URLQueryItem(name: "device_id", value: deviceID)])
    }

    func pause(deviceID: String) async throws {
        try await send(
            path: "/v1/me/player/pause",
            method: "PUT",
            body: EmptyBody(),
            queryItems: [URLQueryItem(name: "device_id", value: deviceID)]
        )
    }

    func resume(deviceID: String) async throws {
        try await send(
            path: "/v1/me/player/play",
            method: "PUT",
            body: EmptyBody(),
            queryItems: [URLQueryItem(name: "device_id", value: deviceID)]
        )
    }

    func play(uris: [String], deviceID: String) async throws {
        // Explicitly reset track position to 0ms when starting a new URI list.
        // Without this, Spotify can occasionally resume at the previous
        // playback offset when switching tracks on the same device.
        try await sendURIPlay(uris: uris, offsetURI: nil, deviceID: deviceID)
    }

    func play(uris: [String], offsetURI: String, deviceID: String) async throws {
        try await sendURIPlay(uris: uris, offsetURI: offsetURI, deviceID: deviceID)
    }

    private func sendURIPlay(uris: [String], offsetURI: String?, deviceID: String) async throws {
        let sanitizedURIs = Array(uris.prefix(Self.maxQueuedURIs))
        guard !sanitizedURIs.isEmpty else {
            throw SpotifyAPIError.invalidRequest("At least one Spotify URI is required to start playback.")
        }
        let body = PlayURIRequest(
            uris: sanitizedURIs,
            offset: offsetURI.map { ["uri": $0] },
            positionMilliseconds: 0
        )
        try await send(
            path: "/v1/me/player/play", method: "PUT", body: body,
            queryItems: [URLQueryItem(name: "device_id", value: deviceID)])
    }

    func seek(to milliseconds: Int, deviceID: String) async throws {
        try await send(
            path: "/v1/me/player/seek",
            method: "PUT",
            body: EmptyBody(),
            queryItems: [
                URLQueryItem(name: "position_ms", value: String(milliseconds)),
                URLQueryItem(name: "device_id", value: deviceID),
            ]
        )
    }

    func next(deviceID: String) async throws {
        try await send(
            path: "/v1/me/player/next", method: "POST", body: EmptyBody(),
            queryItems: [URLQueryItem(name: "device_id", value: deviceID)])
    }

    func previous(deviceID: String) async throws {
        try await send(
            path: "/v1/me/player/previous", method: "POST", body: EmptyBody(),
            queryItems: [URLQueryItem(name: "device_id", value: deviceID)])
    }

    func fetchQueue() async throws -> MusicPlaybackQueue {
        let data = try await get(path: "/v1/me/player/queue", queryItems: [])
        let dto = try decoder.decode(SpotifyQueueResponseDTO.self, from: data)
        return dto.domainModel()
    }

    func addToQueue(uri: String, deviceID: String) async throws {
        let queryItems: [URLQueryItem] = [
            URLQueryItem(name: "uri", value: uri),
            URLQueryItem(name: "device_id", value: deviceID),
        ]
        try await send(path: "/v1/me/player/queue", method: "POST", body: EmptyBody(), queryItems: queryItems)
    }

    /// How many `fetchPlayerSnapshot` callers joined one already under way (`SpotiglassTests` only).
    // periphery:ignore
    func joinedPlayerSnapshotCallers() async -> Int {
        await playerSnapshotFetchCoalescer.joinedCallers
    }

    func fetchPlayerSnapshot() async throws -> MusicPlaybackSnapshot? {
        try await playerSnapshotFetchCoalescer.fetch { [self] in
            try await fetchPlayerSnapshotUncoalesced()
        }
    }

    private func fetchPlayerSnapshotUncoalesced() async throws -> MusicPlaybackSnapshot? {
        let (data, response) = try await performGET(path: "/v1/me/player", queryItems: [])
        if response.statusCode == 204 {
            return nil
        }
        guard (200..<300).contains(response.statusCode) else {
            throw loggedGETFailure(path: "/v1/me/player", data: data, response: response)
        }
        let dto = try decoder.decode(SpotifyPlayerSnapshotDTO.self, from: data)
        return dto.domainModel()
    }

    func fetchAvailableDevices() async throws -> [MusicPlaybackDevice] {
        let data = try await get(path: "/v1/me/player/devices", queryItems: [])
        let dto = try decoder.decode(SpotifyDevicesListDTO.self, from: data)
        return dto.domainModels()
    }

    func setShuffle(enabled: Bool, deviceID: String) async throws {
        try await send(
            path: "/v1/me/player/shuffle",
            method: "PUT",
            body: EmptyBody(),
            queryItems: [
                URLQueryItem(name: "state", value: enabled ? "true" : "false"),
                URLQueryItem(name: "device_id", value: deviceID),
            ]
        )
    }

    func setRepeat(mode: MusicRepeatMode, deviceID: String) async throws {
        try await send(
            path: "/v1/me/player/repeat",
            method: "PUT",
            body: EmptyBody(),
            queryItems: [
                URLQueryItem(name: "state", value: mode.rawValue),
                URLQueryItem(name: "device_id", value: deviceID),
            ]
        )
    }

    private func get(path: String, queryItems: [URLQueryItem]) async throws -> Data {
        let (data, response) = try await performGET(path: path, queryItems: queryItems)
        guard (200..<300).contains(response.statusCode) else {
            throw loggedGETFailure(path: path, data: data, response: response)
        }
        return data
    }

    /// Successful polls stay out of the log; a failed one is what a stuck player bar needs.
    private func loggedGETFailure(path: String, data: Data, response: HTTPURLResponse) -> Error {
        let error = mapPlaybackError(statusCode: response.statusCode, data: data, response: response)
        SpotiglassLog.error(
            .api,
            "Spotify GET \(path) -> status=\(response.statusCode) (\(SpotiglassLog.describe(error))); passed to the player"
        )
        return error
    }

    private func performGET(path: String, queryItems: [URLQueryItem]) async throws -> (Data, HTTPURLResponse) {
        try await enforceScopeRequirement(path: path, method: "GET")
        let accessToken = try await tokenProvider.playbackAccessToken()
        var components = URLComponents(
            url: baseURL.appendingPathComponent(path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))),
            resolvingAgainstBaseURL: false)!
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        var request = URLRequest(url: components.url!)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await performGETWithRetry(request: request, path: path)
        guard response.statusCode == 401 else { return (data, response) }
        // The player's token ran out between refreshes: refresh it once, like the rest of the
        // API does, and ask again. A second 401 goes to the player as "sign in again" (#598).
        let refreshedToken = try await refreshedTokenAfterUnauthorized(accessToken, method: "GET", path: path)
        request.setValue("Bearer \(refreshedToken)", forHTTPHeaderField: "Authorization")
        return try await performGETWithRetry(request: request, path: path)
    }

    private func refreshedTokenAfterUnauthorized(_ rejectedToken: String, method: String, path: String) async throws
        -> String
    {
        SpotiglassLog.info(
            .api, "Spotify \(method) \(path) -> status=401; refreshing the token once and sending it again")
        do {
            return try await tokenProvider.refreshedPlaybackAccessToken(afterRejecting: rejectedToken)
        } catch {
            if !Self.isCancellation(error) {
                SpotiglassLog.error(
                    .api,
                    "Spotify \(method) \(path) token refresh after 401 failed: \(SpotiglassLog.describe(error)); passed to the player"
                )
            }
            throw error
        }
    }

    private func performGETWithRetry(request: URLRequest, path: String) async throws -> (Data, HTTPURLResponse) {
        var attempt = 0
        while true {
            attempt += 1
            do {
                let (data, response) = try await httpClient.data(for: request)
                let retryAfter = SpotifyRetryAfter.seconds(
                    fromHeader: response.value(forHTTPHeaderField: "Retry-After"))
                // A cooldown longer than the inline ceiling goes back to the caller as `.rateLimited`
                // instead of being slept through or retried early (#601).
                let cooldownTooLong =
                    response.statusCode == 429 && (retryAfter ?? 0) > SpotifyAPIClient.inlineRateLimitRetryCeiling
                if !cooldownTooLong, shouldRetryGET(statusCode: response.statusCode, path: path, attempt: attempt) {
                    let delay = retryDelaySeconds(retryAfter: retryAfter, attempt: attempt)
                    SpotiglassLog.info(
                        .api,
                        "Spotify GET \(path) -> status=\(response.statusCode) on attempt \(attempt); retrying in \(String(format: "%.1f", delay)) s"
                    )
                    try await Task.sleep(for: .seconds(delay))
                    continue
                }
                return (data, response)
            } catch {
                guard shouldRetryGET(error: error, path: path, attempt: attempt) else {
                    if !Self.isCancellation(error) {
                        SpotiglassLog.error(
                            .api,
                            "Spotify GET \(path) failed on attempt \(attempt): \(SpotiglassLog.describe(error)); passed to the player"
                        )
                    }
                    throw error
                }
                let delay = retryDelaySeconds(retryAfter: nil, attempt: attempt)
                SpotiglassLog.info(
                    .api,
                    "Spotify GET \(path) failed on attempt \(attempt) (\(SpotiglassLog.describe(error))); retrying in \(String(format: "%.1f", delay)) s"
                )
                try await Task.sleep(for: .seconds(delay))
            }
        }
    }

    private func shouldRetryGET(statusCode: Int, path: String, attempt: Int) -> Bool {
        guard attempt < Self.maxGETRetryAttempts else { return false }
        guard shouldRetryGETPath(path) else { return false }
        return statusCode == 429 || (500...599).contains(statusCode)
    }

    private func shouldRetryGET(error: Error, path: String, attempt: Int) -> Bool {
        guard attempt < Self.maxGETRetryAttempts else { return false }
        guard shouldRetryGETPath(path) else { return false }
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost,
            .dnsLookupFailed:
            return true
        default:
            return false
        }
    }

    private func shouldRetryGETPath(_ path: String) -> Bool {
        path == "/v1/me/player" || path == "/v1/me/player/devices"
    }

    private func retryDelaySeconds(retryAfter: TimeInterval?, attempt: Int) -> TimeInterval {
        let baseDelay: TimeInterval
        if let retryAfter, retryAfter > 0 {
            baseDelay = min(retryAfter, SpotifyAPIClient.inlineRateLimitRetryCeiling)
        } else {
            baseDelay = min(pow(2, Double(attempt - 1)), 4)
        }
        let jitter = Double.random(in: 0...0.35)
        return baseDelay + jitter
    }

    private func send<Body: Encodable>(
        path: String,
        method: String,
        body: Body,
        queryItems: [URLQueryItem]
    ) async throws {
        try await enforceScopeRequirement(path: path, method: method)
        let accessToken = try await tokenProvider.playbackAccessToken()
        var components = URLComponents(
            url: baseURL.appendingPathComponent(path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))),
            resolvingAgainstBaseURL: false)!
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var bodyPreview = ""
        if Body.self != EmptyBody.self {
            let bodyData = try encoder.encode(body)
            request.httpBody = bodyData
            bodyPreview = String(data: bodyData, encoding: .utf8) ?? "<binary>"
        }

        let queryString = queryItems.map { "\($0.name)=\($0.value ?? "")" }.joined(separator: "&")
        SpotiglassLog.info(
            .api,
            "Spotify \(method) \(path)\(queryString.isEmpty ? "" : "?\(queryString)") body=\(bodyPreview.isEmpty ? "" : SpotiglassLog.personal(bodyPreview))"
        )
        var (data, response) = try await performSend(request: request, method: method, path: path)
        if response.statusCode == 401 {
            let refreshedToken = try await refreshedTokenAfterUnauthorized(accessToken, method: method, path: path)
            request.setValue("Bearer \(refreshedToken)", forHTTPHeaderField: "Authorization")
            (data, response) = try await performSend(request: request, method: method, path: path)
        }
        guard (200..<300).contains(response.statusCode) || response.statusCode == 204 else {
            throw mapPlaybackError(statusCode: response.statusCode, data: data, response: response)
        }
    }

    private func performSend(request: URLRequest, method: String, path: String) async throws -> (Data, HTTPURLResponse)
    {
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await httpClient.data(for: request)
        } catch {
            if Self.isCancellation(error) {
                // The caller went away (a newer command replaced this one): nothing failed.
                SpotiglassLog.info(.api, "Spotify \(method) \(path) cancelled (\(SpotiglassLog.describe(error)))")
            } else {
                SpotiglassLog.error(
                    .api, "Spotify \(method) \(path) failed: \(SpotiglassLog.describe(error)); passed to the caller")
            }
            throw error
        }
        SpotiglassLog.info(.api, "Spotify \(method) \(path) -> status=\(response.statusCode)")
        return (data, response)
    }

    /// A task cancelled in Swift, or the request URLSession cancelled for it (`URLError -999`).
    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    private func mapPlaybackError(statusCode: Int, data: Data, response: HTTPURLResponse) -> SpotifyAPIError {
        let message = try? JSONDecoder().decode(SpotifyAPIErrorResponse.self, from: data).error.message
        switch statusCode {
        case 401:
            return .unauthorized
        case 403:
            // No text from Spotify: the screens fall back to their own translated Premium sentence (#470).
            return .forbidden(message: message, details: nil)
        case 404:
            return .notFound(message: message)
        case 429:
            return .rateLimited(
                retryAfter: SpotifyRetryAfter.seconds(fromHeader: response.value(forHTTPHeaderField: "Retry-After")))
        default:
            return .server(statusCode: statusCode, message: message, details: nil)
        }
    }

    private func enforceScopeRequirement(path: String, method: String) async throws {
        guard let scopeProvider else { return }
        let normalisedMethod = method.uppercased()
        let requirement: SpotifyScopeRequirement
        if path == "/v1/me/player" || path == "/v1/me/player/devices" || path == "/v1/me/player/queue" {
            requirement = SpotifyScopeRequirement(
                allOf: normalisedMethod == "GET"
                    ? SpotifyAuthConfiguration.requiredPlaybackReadScopes
                    : SpotifyAuthConfiguration.requiredPlaybackModifyScopes
            )
        } else if path.hasPrefix("/v1/me/player/") {
            requirement = SpotifyScopeRequirement(
                allOf: normalisedMethod == "GET"
                    ? SpotifyAuthConfiguration.requiredPlaybackReadScopes
                    : SpotifyAuthConfiguration.requiredPlaybackModifyScopes
            )
        } else {
            return
        }

        let missing = requirement.missingScopes(from: await scopeProvider.grantedScopes())
        guard !missing.isEmpty else { return }
        let details = "Scope preflight denied \(normalisedMethod) \(path): missing \(missing.joined(separator: ", "))"
        SpotiglassLog.error(.api, details)
        throw SpotifyAPIError.insufficientScope(
            requiredScopes: missing,
            message: nil,
            details: details
        )
    }
}

private struct TransferPlaybackRequest: Encodable {
    let deviceIDs: [String]
    let play: Bool

    enum CodingKeys: String, CodingKey {
        case deviceIDs = "device_ids"
        case play
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(deviceIDs, forKey: .deviceIDs)
        try c.encode(play, forKey: .play)
    }
}

private struct PlayContextRequest: Encodable {
    let contextURI: String

    enum CodingKeys: String, CodingKey {
        case contextURI = "context_uri"
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(contextURI, forKey: .contextURI)
    }
}

private struct PlayURIRequest: Encodable {
    let uris: [String]
    let offset: [String: String]?
    let positionMilliseconds: Int

    enum CodingKeys: String, CodingKey {
        case uris
        case offset
        case positionMilliseconds = "position_ms"
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(uris, forKey: .uris)
        try c.encodeIfPresent(offset, forKey: .offset)
        try c.encode(positionMilliseconds, forKey: .positionMilliseconds)
    }
}

private struct EmptyBody: Encodable {}
