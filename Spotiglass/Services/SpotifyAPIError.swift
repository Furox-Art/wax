import Foundation

extension String {
    /// `nil` when the string is empty or only whitespace, so a diagnostics blob
    /// assembled from optional parts collapses to "no diagnostics" rather than
    /// an empty disclosure triangle.
    var nilWhenEmpty: String? {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self
    }
}

enum SpotifyAPIError: Error, Equatable, LocalizedError, CustomStringConvertible {
    case unauthorized
    case insufficientScope(requiredScopes: [String], message: String?, details: String?)
    case forbidden(message: String?, details: String?)
    case rateLimited(retryAfter: TimeInterval?)
    case notFound(message: String?)
    /// HTTP 400 — client rejected parameters (copy-paste diagnostics when present).
    case badRequest(message: String?, details: String?)
    case server(statusCode: Int, message: String?, details: String?)
    case decoding(String)
    case network(String)
    case invalidRequest(String)

    var userMessage: String {
        switch self {
        case .unauthorized:
            return SpotiglassL10n.string("error.spotify.unauthorized")
        case .insufficientScope:
            // The scope names are developer facts and are carried in
            // diagnosticDetails; the sentence says what to do instead (#157).
            return SpotiglassL10n.string("error.spotify.insufficientPermissions")
        case .forbidden:
            // The server text here is the bare HTTP reason phrase ("Forbidden"),
            // which is not a sentence and is never translated, so the localized
            // one always wins. The server text stays in diagnosticDetails.
            return SpotiglassL10n.string("error.spotify.forbidden")
        case .rateLimited(let retryAfter):
            return SpotiglassL10n.format(
                "error.spotify.rateLimited",
                SpotifyRateLimitDisplay.retryAfterClause(seconds: retryAfter)
            )
        case .notFound(let message):
            return message ?? SpotiglassL10n.string("error.spotify.notFound")
        case .badRequest(let message, _):
            if let message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return SpotiglassL10n.format("error.spotify.rejectedRequest", message)
            }
            return SpotiglassL10n.string("error.spotify.rejectedRequestGeneric")
        case .server(let statusCode, let message, _) where statusCode < 500:
            // A 4xx other than the ones above is Spotify turning the request down
            // ("Invalid track uri"): its reason is what says what to change, and
            // trying again can't fix it (#470).
            if let message = message?.nilWhenEmpty {
                return SpotiglassL10n.format("error.spotify.rejectedRequest", message)
            }
            return SpotiglassL10n.string("error.spotify.rejectedRequestGeneric")
        case .server:
            // The status code and the server's own text are developer facts, so
            // they belong in diagnosticDetails rather than in the sentence the
            // listener reads (#157).
            return SpotiglassL10n.string("error.spotify.serverProblem")
        case .decoding:
            return SpotiglassL10n.string("error.spotify.unexpectedShape")
        case .network(let message):
            // Resolved when the request failed; shown in the language the app has now (#548).
            return SpotiglassL10n.inAppLanguage(message)
        case .invalidRequest(let message):
            return message
        }
    }

    var diagnosticDetails: String? {
        switch self {
        case .insufficientScope(let requiredScopes, let message, let details):
            // Everything the message no longer says, kept where a bug report can
            // still reach it.
            [
                requiredScopes.isEmpty ? nil : "required scopes: \(requiredScopes.joined(separator: ", "))",
                message,
                details,
            ]
            .compactMap { $0 }
            .joined(separator: "\n")
            .nilWhenEmpty
        case .forbidden(let message, let details):
            [message, details].compactMap { $0 }.joined(separator: "\n").nilWhenEmpty
        case .badRequest(_, let details):
            details
        case .server(let statusCode, let message, let details):
            ["status code \(statusCode)", message, details]
                .compactMap { $0 }
                .joined(separator: "\n")
                .nilWhenEmpty
        case .decoding(let message):
            message
        case .rateLimited(let retryAfter):
            SpotifyRateLimitDisplay.rawRetryDiagnostic(seconds: retryAfter)
        case .unauthorized, .notFound, .network, .invalidRequest:
            nil
        }
    }

    var errorDescription: String? { userMessage }

    /// The case and its developer facts, as ``SpotiglassLog/describe(_:)`` writes it (#974). Spotify's
    /// own text (a response body, a server message) goes in the log's quotes, so the bug-report copy
    /// replaces it (#603), and the request's headers stay behind ``SpotiglassLog/redactSecrets(_:)``.
    var description: String {
        let name: String
        let text: String?
        switch self {
        case .unauthorized: (name, text) = ("unauthorized", nil)
        case .insufficientScope: (name, text) = ("insufficientScope", diagnosticDetails)
        case .forbidden: (name, text) = ("forbidden", diagnosticDetails)
        case .rateLimited(let retryAfter):
            (name, text) = ("rateLimited(retryAfter: \(retryAfter.map { "\($0)" } ?? "nil"))", nil)
        case .notFound(let message): (name, text) = ("notFound", message)
        case .badRequest(let message, let details):
            (name, text) = ("badRequest", [message, details].compactMap { $0 }.joined(separator: "\n").nilWhenEmpty)
        case .server(let statusCode, _, _): (name, text) = ("server(statusCode: \(statusCode))", diagnosticDetails)
        case .decoding: (name, text) = ("decoding", diagnosticDetails)
        case .network(let message): (name, text) = ("network", message)
        case .invalidRequest(let message): (name, text) = ("invalidRequest", message)
        }
        guard let text else { return "SpotifyAPIError.\(name)" }
        return "SpotifyAPIError.\(name) \(SpotiglassLog.personal(text))"
    }

    /// The sentence a listener reads for any error a Spotify request threw. A `URLError`'s own
    /// text follows the Mac's language, not the one picked in Spotiglass, so a German window
    /// read "Could not connect to the server." (#470): transport failures get the app's own
    /// sentence instead. Code that isn't Spotify's asks ``MusicServiceErrorText`` with its service.
    static func userMessage(for error: Error) -> String {
        MusicServiceErrorText.userMessage(for: error, service: .spotify)
    }

    /// Whether a `.network` sentence is one of the app's own for a request that reached Spotify
    /// but got nothing usable back (a garbled or empty answer): that isn't "Network unavailable".
    static func isUnusableAnswerMessage(_ message: String) -> Bool {
        ["error.playback.spotify.failed", "error.generic.tryAgain", "error.spotify.unexpectedShape"]
            .contains { SpotiglassL10n.string($0) == message }
    }

    /// A transport failure reaching Spotify, in the app's language
    /// (``MusicServiceErrorText/networkMessage(for:service:fallback:)``).
    static func networkMessage(for error: URLError, fallback: String? = nil) -> String {
        MusicServiceErrorText.networkMessage(for: error, service: .spotify, fallback: fallback)
    }
}

struct SpotifyAPIErrorResponse: Decodable {
    let error: SpotifyAPIErrorBody
}

struct SpotifyAPIErrorBody: Decodable {
    let message: String?
}

/// Spotify's `Retry-After` header, read the same way for every Spotify request: the Web API's
/// GETs and writes, playback, and the token refresh (#601). Seconds or an HTTP date; anything
/// negative, not a number or unreadable is no answer (`nil`), and a value past
/// ``longest`` is held to it, so a wait is always finite and never below zero.
enum SpotifyRetryAfter {
    /// A week. Spotify's longest cooldowns are around a day; this only keeps a broken value finite.
    static let longest: TimeInterval = 7 * 24 * 3600

    static func seconds(from headers: [AnyHashable: Any], now: Date = Date()) -> TimeInterval? {
        let raw =
            headers.first { key, _ in
                String(describing: key).caseInsensitiveCompare("Retry-After") == .orderedSame
            }?.value as? String
        return seconds(fromHeader: raw, now: now)
    }

    static func seconds(fromHeader raw: String?, now: Date = Date()) -> TimeInterval? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        if let seconds = TimeInterval(trimmed) {
            guard seconds.isFinite, seconds >= 0 else { return nil }
            return min(seconds, longest)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEE, dd MMM yyyy HH:mm:ss 'GMT'"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) {
                return min(max(0, date.timeIntervalSince(now)), longest)
            }
        }
        return nil
    }
}
