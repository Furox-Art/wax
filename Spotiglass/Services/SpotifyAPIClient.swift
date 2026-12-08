import Foundation

protocol SpotifyAccessTokenProviding {
    func accessToken() async throws -> String
    /// Called after Spotify answered 401 for `rejectedToken`. When a refresh
    /// already replaced that token (another request's 401 started and finished
    /// one), return the newer token instead of refreshing a second time.
    func refreshAccessTokenAfterUnauthorized(rejectedToken: String) async throws -> String
}

extension URLRequest {
    /// The bearer token this request was sent with, or "" when it has none.
    var bearerToken: String {
        let authorization = value(forHTTPHeaderField: "Authorization") ?? ""
        let prefix = "Bearer "
        return authorization.hasPrefix(prefix) ? String(authorization.dropFirst(prefix.count)) : ""
    }
}

struct SpotifyAPIClient {
    private let baseURL: URL
    let tokenProvider: SpotifyAccessTokenProviding
    let httpClient: HTTPClient
    let decoder: JSONDecoder
    let getResponseCache: SpotifyGETResponseCache?
    let albumTrackRequestCoalescer: AlbumTrackRequestCoalescer
    /// Scope information is supplied by the live auth model. Lightweight
    /// token-only clients (including catalog test doubles) leave this nil and
    /// retain their existing behavior.
    let scopeProvider: (any SpotifyScopeProviding)?

    init(
        baseURL: URL = ScreenshotMode.webAPIBaseURL,
        tokenProvider: SpotifyAccessTokenProviding,
        httpClient: HTTPClient = URLSession.shared,
        getResponseCache: SpotifyGETResponseCache? = nil,
        albumTrackRequestCoalescer: AlbumTrackRequestCoalescer = AlbumTrackRequestCoalescer(),
        scopeProvider: (any SpotifyScopeProviding)? = nil
    ) {
        self.baseURL = baseURL
        self.tokenProvider = tokenProvider
        self.httpClient = httpClient
        self.decoder = JSONDecoder.spotifyWebAPI
        self.getResponseCache = getResponseCache
        self.albumTrackRequestCoalescer = albumTrackRequestCoalescer
        self.scopeProvider = scopeProvider ?? (tokenProvider as? any SpotifyScopeProviding)
    }

    func makeRequest(path: String, queryItems: [URLQueryItem] = [], accessToken: String) throws -> URLRequest {
        guard
            var components = URLComponents(
                url: baseURL.appendingPathComponent(path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))),
                resolvingAgainstBaseURL: false)
        else {
            throw SpotifyAPIError.invalidRequest("Invalid Spotify API path: \(path)")
        }
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        guard let url = components.url else {
            throw SpotifyAPIError.invalidRequest("Invalid Spotify API query for path: \(path)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    func collectPaged<ItemDTO: Decodable, Domain>(
        path: String,
        limit: Int,
        maxPages: Int? = nil,
        transform: (ItemDTO, Int) -> Domain
    ) async throws -> [Domain] {
        var offset = 0
        var results: [Domain] = []
        var nextURL: URL?
        var pagesFetched = 0
        var seenNextURLs: Set<String> = []
        let pageCap = Self.pageCap(maxPages)

        repeat {
            try Task.checkCancellation()
            let page: SpotifyPagingDTO<ItemDTO>
            if let nextURL {
                page = try await send(url: nextURL)
            } else {
                page = try await send(
                    path: path,
                    queryItems: [
                        URLQueryItem(name: "limit", value: String(limit)),
                        URLQueryItem(name: "offset", value: String(offset)),
                    ]
                )
            }

            let startIndex = results.count
            results.append(
                contentsOf: page.items.enumerated().map { index, item in
                    transform(item, startIndex + index)
                })

            pagesFetched += 1
            if pagesFetched >= pageCap {
                Self.logPageCapIfMore(page.next, path: path, maxPages: maxPages)
                break
            }

            nextURL = page.next
            if let nextURL {
                // Defensive loop protection: stop if Spotify returns a repeated
                // `next` URL, so a broken response can't cause a page storm.
                let key = nextURL.absoluteString
                if seenNextURLs.contains(key) {
                    throw Self.repeatedPageError(path: path)
                }
                seenNextURLs.insert(key)
            }
            offset += page.limit
        } while nextURL != nil

        return results
    }

    /// Pages any one list reads at most when the caller sets no cap: 2,000 pages of 50 is
    /// 100,000 items, past any real library, but a response that keeps linking to new pages can't
    /// keep the requests (and the memory) growing forever (#601).
    static let longestPaging = 2000

    static func pageCap(_ maxPages: Int?) -> Int {
        maxPages.map { min(max(1, $0), longestPaging) } ?? longestPaging
    }

    /// Stopping at a caller's own cap is expected; stopping at ``longestPaging`` with more pages
    /// left is worth a line in the log.
    static func logPageCapIfMore(_ next: URL?, path: String, maxPages: Int?) {
        guard next != nil, maxPages == nil else { return }
        SpotiglassLog.error(.api, "Spotify \(path) still had pages after \(longestPaging); stopped there")
    }

    /// A `next` link back to a page already read means a broken response. The list read so far
    /// is incomplete, so it fails rather than passing as the whole list (#595).
    static func repeatedPageError(path: String) -> SpotifyAPIError {
        SpotiglassLog.error(.api, "Spotify \(path) linked back to a page it already sent; the list is incomplete")
        return .decoding("Spotify linked back to a page it already sent.")
    }

    func send<Response: Decodable>(
        path: String,
        queryItems: [URLQueryItem] = [],
        cacheMode: MusicRequestCacheMode = .freshOnly
    ) async throws -> Response {
        let traceSearch = path.hasPrefix("/v1/search")
        let tokenStart = Date()
        var request: URLRequest?
        let operationStart = Date()
        do {
            let accessToken = try await tokenProvider.accessToken()
            let tokenMs = Int(Date().timeIntervalSince(tokenStart) * 1000)
            request = try makeRequest(path: path, queryItems: queryItems, accessToken: accessToken)
            let result: Response = try await send(
                request: request!,
                didRefreshAfterUnauthorized: false,
                rateLimitRetryCount: 0,
                cacheMode: cacheMode
            )
            if traceSearch {
                SpotiglassLog.info(
                    .api, "GET \(path) token=\(tokenMs)ms net=\(Int(Date().timeIntervalSince(operationStart) * 1000))ms"
                )
            }
            return result
        } catch {
            logRequestFailure(request: request, method: "GET", fallbackPath: path, error: error)
            if traceSearch {
                SpotiglassLog.info(
                    .api, "GET \(path) net=\(Int(Date().timeIntervalSince(operationStart) * 1000))ms error")
            }
            throw error
        }
    }

    func sendCached<Response: Decodable>(
        path: String,
        queryItems: [URLQueryItem] = [],
        cacheMode: MusicRequestCacheMode = .allowStale
    ) async throws -> MusicCachedResponse<Response> {
        var request: URLRequest?
        do {
            let accessToken = try await tokenProvider.accessToken()
            request = try makeRequest(path: path, queryItems: queryItems, accessToken: accessToken)
            return try await sendCached(
                request: request!,
                didRefreshAfterUnauthorized: false,
                rateLimitRetryCount: 0,
                cacheMode: cacheMode
            )
        } catch {
            logRequestFailure(request: request, method: "GET", fallbackPath: path, error: error)
            throw error
        }
    }

    /// Follows a `next` link from a Spotify page. The link comes from the response, so it is only
    /// followed on the API's own scheme, host and port: anywhere else would get the user's token
    /// (#601). Such a link ends the paging with an error instead.
    func send<Response: Decodable>(
        url: URL,
        cacheMode: MusicRequestCacheMode = .freshOnly
    ) async throws -> Response {
        guard isOnAPIHost(url) else {
            SpotiglassLog.error(
                .api,
                "Spotify sent a next-page link to \(url.scheme ?? "?")://\(url.host ?? "?"), not \(baseURL.host ?? "?"); not followed"
            )
            throw SpotifyAPIError.decoding("Spotify sent a next-page link to another address.")
        }
        var request: URLRequest?
        do {
            let accessToken = try await tokenProvider.accessToken()
            var builtRequest = URLRequest(url: url)
            builtRequest.httpMethod = "GET"
            builtRequest.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            builtRequest.setValue("application/json", forHTTPHeaderField: "Accept")
            request = builtRequest
            return try await send(
                request: builtRequest,
                didRefreshAfterUnauthorized: false,
                rateLimitRetryCount: 0,
                cacheMode: cacheMode
            )
        } catch {
            logRequestFailure(request: request, method: "GET", fallbackPath: url.path, error: error)
            throw error
        }
    }

    func sendCached<Response: Decodable>(
        request: URLRequest,
        didRefreshAfterUnauthorized: Bool,
        rateLimitRetryCount: Int,
        cacheMode: MusicRequestCacheMode
    ) async throws -> MusicCachedResponse<Response> {
        try await enforceScopeRequirement(for: request)
        if !didRefreshAfterUnauthorized,
            cacheMode != .bypassCache,
            let cache = getResponseCache,
            SpotifyGETResponseCachePolicy.shouldCache(request),
            let key = SpotifyGETResponseCachePolicy.normalizedCacheKey(for: request),
            let cacheHit = cache.cachedEntry(forCacheKey: key, allowExpired: cacheMode == .allowStale),
            // try?: a cached answer that no longer decodes is a miss; the request goes out below.
            let cachedValue = try? decoder.decode(Response.self, from: cacheHit.data)
        {
            return MusicCachedResponse(value: cachedValue, isStale: cacheHit.isExpired)
        }

        let value: Response = try await send(
            request: request,
            didRefreshAfterUnauthorized: didRefreshAfterUnauthorized,
            rateLimitRetryCount: rateLimitRetryCount,
            cacheMode: .bypassCache
        )
        return MusicCachedResponse(value: value, isStale: false)
    }

    func send<Response: Decodable>(
        request: URLRequest,
        didRefreshAfterUnauthorized: Bool,
        rateLimitRetryCount: Int,
        cacheMode: MusicRequestCacheMode,
        cacheWriteOwnership: SpotifyGETResponseCacheWriteOwnership? = nil
    ) async throws -> Response {
        try await enforceScopeRequirement(for: request)
        if !didRefreshAfterUnauthorized,
            cacheMode != .bypassCache,
            let cache = getResponseCache,
            SpotifyGETResponseCachePolicy.shouldCache(request),
            let key = SpotifyGETResponseCachePolicy.normalizedCacheKey(for: request),
            let cachedData = cache.cachedEntry(forCacheKey: key, allowExpired: cacheMode == .allowStale)?.data,
            // try?: a cached answer that no longer decodes is a miss; the request goes out below.
            let cachedValue = try? decoder.decode(Response.self, from: cachedData)
        {
            return cachedValue
        }

        let writeOwnership =
            cacheWriteOwnership
            ?? beginCacheWriteOwnership(
                for: request,
                didRefreshAfterUnauthorized: didRefreshAfterUnauthorized
            )

        do {
            let (data, response) = try await httpClient.data(for: request)
            if !(200..<300).contains(response.statusCode) {
                let responseDetails = diagnosticDetails(
                    statusCode: response.statusCode,
                    data: data,
                    headers: response.allHeaderFields,
                    request: request
                )
                SpotiglassLog.error(
                    .api,
                    "Spotify API failure: \(request.httpMethod ?? "GET") \(request.url?.absoluteString ?? "<missing URL>") HTTP \(response.statusCode), headers and body: \(SpotiglassLog.personal(responseDetails))"
                )
            }
            if response.statusCode == 401 && !didRefreshAfterUnauthorized {
                let refreshedToken = try await tokenProvider.refreshAccessTokenAfterUnauthorized(
                    rejectedToken: request.bearerToken
                )
                var refreshedRequest = request
                refreshedRequest.setValue("Bearer \(refreshedToken)", forHTTPHeaderField: "Authorization")
                return try await send(
                    request: refreshedRequest,
                    didRefreshAfterUnauthorized: true,
                    rateLimitRetryCount: rateLimitRetryCount,
                    cacheMode: cacheMode,
                    cacheWriteOwnership: writeOwnership
                )
            }
            guard (200..<300).contains(response.statusCode) else {
                let mappedError = mapHTTPError(
                    statusCode: response.statusCode,
                    data: data,
                    headers: response.allHeaderFields,
                    request: request
                )
                if case .rateLimited(let retryAfter) = mappedError,
                    shouldRetryAfterRateLimit(
                        request: request,
                        rateLimitRetryCount: rateLimitRetryCount,
                        retryAfter: retryAfter
                    )
                {
                    try await sleepBeforeRateLimitRetry(retryAfter: retryAfter, retryCount: rateLimitRetryCount)
                    return try await send(
                        request: request,
                        didRefreshAfterUnauthorized: didRefreshAfterUnauthorized,
                        rateLimitRetryCount: rateLimitRetryCount + 1,
                        cacheMode: cacheMode,
                        cacheWriteOwnership: writeOwnership
                    )
                }
                throw mappedError
            }
            do {
                let value = try decoder.decode(Response.self, from: data)
                if !didRefreshAfterUnauthorized,
                    let cache = getResponseCache,
                    SpotifyGETResponseCachePolicy.shouldCache(request),
                    let cacheKey = SpotifyGETResponseCachePolicy.normalizedCacheKey(for: request),
                    let url = request.url,
                    let ttl = SpotifyGETResponseCachePolicy.ttl(for: url),
                    let writeOwnership
                {
                    cache.store(body: data, cacheKey: cacheKey, ttl: ttl, ownership: writeOwnership)
                }
                return value
            } catch {
                throw SpotifyAPIError.decoding(Self.describeDecodingError(error))
            }
        } catch let apiError as SpotifyAPIError {
            throw apiError
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch {
            // The error carries the sentence a listener reads; the cause (which URLError code,
            // which domain) goes to the log for bug reports (#470).
            SpotiglassLog.error(.api, "Spotify request failed: \(SpotiglassLog.describe(error))")
            throw SpotifyAPIError.network(SpotifyAPIError.userMessage(for: error))
        }
    }

    /// Whether `url` is on the same scheme, host and port as the API this client talks to.
    func isOnAPIHost(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == baseURL.scheme?.lowercased(),
            let host = url.host?.lowercased(), host == baseURL.host?.lowercased()
        else {
            return false
        }
        return url.port == baseURL.port
    }

    private func beginCacheWriteOwnership(
        for request: URLRequest,
        didRefreshAfterUnauthorized: Bool
    ) -> SpotifyGETResponseCacheWriteOwnership? {
        guard !didRefreshAfterUnauthorized,
            let cache = getResponseCache,
            SpotifyGETResponseCachePolicy.shouldCache(request),
            let key = SpotifyGETResponseCachePolicy.normalizedCacheKey(for: request)
        else {
            return nil
        }
        return cache.beginWrite(forCacheKey: key)
    }

    /// Inline 429 retry only fires for short `Retry-After` values. When Spotify advertises a longer
    /// cooldown we bubble `.rateLimited(retryAfter:)` up so the caller-side breakers (e.g. the
    /// per-artist batched-albums cooldown in `PlaylistBrowserViewModel`) can pause the flow without
    /// stacking extra requests inside the throttle window.
    static let inlineRateLimitRetryCeiling: TimeInterval = 8

    private func shouldRetryAfterRateLimit(
        request: URLRequest,
        rateLimitRetryCount: Int,
        retryAfter: TimeInterval?
    ) -> Bool {
        guard request.httpMethod?.uppercased() == "GET" else {
            return false
        }
        return Self.retriesInline(retryAfter: retryAfter, retryCount: rateLimitRetryCount)
    }

    /// A 429 is retried in place at most twice, and only when Spotify's cooldown fits inside
    /// ``inlineRateLimitRetryCeiling``; a longer one goes back to the caller as `.rateLimited`
    /// so nothing is sent again before the cooldown is over (#601).
    static func retriesInline(retryAfter: TimeInterval?, retryCount: Int) -> Bool {
        guard retryCount < 2 else { return false }
        if let retryAfter, retryAfter > inlineRateLimitRetryCeiling {
            return false
        }
        return true
    }

    func sleepBeforeRateLimitRetry(retryAfter: TimeInterval?, retryCount: Int) async throws {
        try Task.checkCancellation()
        let baseDelay: TimeInterval
        if let retryAfter, retryAfter > 0 {
            // `shouldRetryAfterRateLimit` already rejects values above the ceiling; the clamp here
            // is a defensive safeguard so the in-line wait can never exceed the inline retry budget.
            baseDelay = min(retryAfter, Self.inlineRateLimitRetryCeiling)
        } else {
            baseDelay = min(pow(2, Double(retryCount)), 4)
        }
        let jitter = Double.random(in: 0...0.35)
        let nanoseconds = UInt64((baseDelay + jitter) * 1_000_000_000)
        try await Task.sleep(nanoseconds: nanoseconds)
    }

    func mapHTTPError(statusCode: Int, data: Data, headers: [AnyHashable: Any], request: URLRequest) -> SpotifyAPIError
    {
        let message = try? decoder.decode(SpotifyAPIErrorResponse.self, from: data).error.message
        let details = diagnosticDetails(statusCode: statusCode, data: data, headers: headers, request: request)
        switch statusCode {
        case 401:
            return .unauthorized
        case 400:
            return .badRequest(message: message, details: details)
        case 403:
            let requiredScopes = requiredScopes(for: request)
            let knownScopeRequirement = scopeRequirement(for: request)
            // Spotify does not consistently send `insufficient_scope` for
            // user-library mutations. A known user-scoped endpoint is enough
            // to classify the denial as a missing permission, while unknown
            // 403s retain the generic forbidden case.
            if isInsufficientScope(headers: headers, message: message) || !knownScopeRequirement.isEmpty {
                return .insufficientScope(
                    requiredScopes: requiredScopes,
                    message: message,
                    details: details
                )
            }
            return .forbidden(message: message, details: details)
        case 404:
            return .notFound(message: message)
        case 429:
            return .rateLimited(retryAfter: SpotifyRetryAfter.seconds(from: headers))
        case 500...599:
            return .server(statusCode: statusCode, message: message, details: details)
        default:
            return .server(statusCode: statusCode, message: message, details: details)
        }
    }

    private func isInsufficientScope(headers: [AnyHashable: Any], message: String?) -> Bool {
        let authenticateHeader = headerValue(named: "WWW-Authenticate", in: headers)
        let combined = [authenticateHeader, message]
            .compactMap { $0?.lowercased() }
            .joined(separator: " ")

        return combined.contains("insufficient_scope")
            || combined.contains("playlist-read-private")
            || combined.contains("playlist-read-collaborative")
            || combined.contains("insufficient client scope")
    }

    private func headerValue(named name: String, in headers: [AnyHashable: Any]) -> String? {
        headers.first { key, _ in
            String(describing: key).caseInsensitiveCompare(name) == .orderedSame
        }?.value as? String
    }

    private func diagnosticDetails(
        statusCode: Int,
        data: Data,
        headers: [AnyHashable: Any],
        request: URLRequest
    ) -> String {
        let body = String(data: data, encoding: .utf8) ?? "<non-UTF8 response body>"
        // Goes to the log and into the error's copyable details: a cookie Spotify sets or a token
        // the body echoes stays out of both (#974).
        return SpotiglassLog.redactSecrets(
            """
            \(request.httpMethod ?? "GET") \(request.url?.absoluteString ?? "<missing URL>")
            HTTP \(statusCode)

            Response headers:
            \(headers.rawHeaderDump)

            Response body:
            \(body)
            """)
    }

    private func requiredScopes(for request: URLRequest) -> [String] {
        let listed = scopeRequirement(for: request).listedScopes
        guard listed.isEmpty,
            request.httpMethod?.uppercased() == "GET",
            request.url?.path.hasPrefix("/v1/playlists/") == true
        else {
            return listed
        }
        // Keep the read capability in explicit `insufficient_scope` diagnostics
        // without preflighting followed/public playlist reads (whose 403 has a
        // separate locked-playlist meaning).
        return SpotifyAuthConfiguration.requiredPlaylistReadScopes
    }

    /// Classifies the OAuth capability needed by an endpoint. The mapping is
    /// deliberately endpoint-based so a 403 remains diagnosable even when
    /// Spotify omits the `WWW-Authenticate` scope hint.
    func scopeRequirement(for request: URLRequest) -> SpotifyScopeRequirement {
        let path = request.url?.path ?? ""
        let method = (request.httpMethod ?? "GET").uppercased()

        if path == "/v1/me/playlists" {
            if method == "GET" {
                return SpotifyScopeRequirement(allOf: SpotifyAuthConfiguration.requiredPlaylistReadScopes)
            }
            if method == "POST" {
                let isPublic =
                    request.httpBody
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["public"] as? Bool
                return SpotifyScopeRequirement(
                    allOf: [
                        isPublic == true
                            ? SpotifyAuthConfiguration.requiredPlaylistModifyScopes[1]
                            : SpotifyAuthConfiguration.requiredPlaylistModifyScopes[0]
                    ]
                )
            }
        }

        if path == "/v1/me/tracks" {
            return SpotifyScopeRequirement(
                allOf: method == "GET"
                    ? SpotifyAuthConfiguration.requiredSavedTracksReadScopes
                    : SpotifyAuthConfiguration.requiredSavedTracksModifyScopes
            )
        }
        if path == "/v1/me/tracks/contains" && method == "GET" {
            return SpotifyScopeRequirement(allOf: SpotifyAuthConfiguration.requiredSavedTracksReadScopes)
        }
        if path == "/v1/me/following" && method == "GET" {
            return SpotifyScopeRequirement(allOf: SpotifyAuthConfiguration.requiredFollowReadScopes)
        }
        if path == "/v1/me/player/recently-played" && method == "GET" {
            return SpotifyScopeRequirement(allOf: SpotifyAuthConfiguration.requiredRecentlyPlayedScopes)
        }
        if path.hasPrefix("/v1/me/top/") && method == "GET" {
            return SpotifyScopeRequirement(allOf: SpotifyAuthConfiguration.requiredTopReadScopes)
        }
        if path == "/v1/me/player" || path == "/v1/me/player/devices" || path == "/v1/me/player/queue" {
            return SpotifyScopeRequirement(
                allOf: method == "GET"
                    ? SpotifyAuthConfiguration.requiredPlaybackReadScopes
                    : SpotifyAuthConfiguration.requiredPlaybackModifyScopes
            )
        }
        if path.hasPrefix("/v1/me/player/") {
            return SpotifyScopeRequirement(
                allOf: method == "GET"
                    ? SpotifyAuthConfiguration.requiredPlaybackReadScopes
                    : SpotifyAuthConfiguration.requiredPlaybackModifyScopes)
        }
        if path.hasPrefix("/v1/playlists/") && method != "GET" {
            // The playlist's visibility is not present in every summary, so
            // either modification scope is sufficient for the preflight.
            return SpotifyScopeRequirement(anyOf: SpotifyAuthConfiguration.requiredPlaylistModifyScopes)
        }
        // A playlist item's 403 can mean a private followed playlist rather
        // than a missing OAuth scope, so leave GET /playlists/{id}/items as a
        // generic denial unless Spotify explicitly supplies scope metadata.
        return SpotifyScopeRequirement()
    }

    /// Refuse a feature before its HTTP request when the live auth model knows
    /// the token lacks the capability. Token-only test/catalog clients do not
    /// provide scope information and intentionally skip this preflight.
    func enforceScopeRequirement(for request: URLRequest) async throws {
        guard let scopeProvider else { return }
        let requirement = scopeRequirement(for: request)
        guard !requirement.isEmpty else { return }
        let missing = requirement.missingScopes(from: await scopeProvider.grantedScopes())
        guard !missing.isEmpty else { return }

        let details =
            "Scope preflight denied \(request.httpMethod ?? "GET") \(request.url?.absoluteString ?? "<missing URL>"): missing \(missing.joined(separator: ", "))"
        SpotiglassLog.error(.api, details)
        throw SpotifyAPIError.insufficientScope(
            requiredScopes: missing,
            message: nil,
            details: details
        )
    }

    private func logRequestFailure(request: URLRequest?, method: String, fallbackPath: String, error: Error) {
        let target = request?.url?.absoluteString ?? fallbackPath
        SpotiglassLog.error(.api, "Spotify API failure: \(method) \(target) — \(SpotiglassLog.describe(error))")
    }

    private static func describeDecodingError(_ error: Error) -> String {
        guard let decodingError = error as? DecodingError else {
            return error.localizedDescription
        }

        switch decodingError {
        case .keyNotFound(let key, let context):
            return "Missing key '\(key.stringValue)' at \(context.codingPath.readablePath)."
        case .valueNotFound(let type, let context):
            return "Missing \(type) value at \(context.codingPath.readablePath)."
        case .typeMismatch(let type, let context):
            return "Expected \(type) at \(context.codingPath.readablePath): \(context.debugDescription)"
        case .dataCorrupted(let context):
            return "Invalid data at \(context.codingPath.readablePath): \(context.debugDescription)"
        @unknown default:
            return error.localizedDescription
        }
    }
}

extension JSONDecoder {
    fileprivate static var spotifyWebAPI: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

extension Array where Element == CodingKey {
    fileprivate var readablePath: String {
        guard !isEmpty else { return "response root" }
        return map(\.stringValue).joined(separator: ".")
    }
}

extension Dictionary where Key == AnyHashable, Value == Any {
    fileprivate var rawHeaderDump: String {
        guard !isEmpty else {
            return "<none>"
        }

        return map { key, value in
            "\(String(describing: key)): \(String(describing: value))"
        }
        .sorted()
        .joined(separator: "\n")
    }
}
