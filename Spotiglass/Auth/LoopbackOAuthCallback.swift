import Darwin
import Foundation

struct OAuthCallback: Equatable {
    let code: String
}

/// User-facing copy for the browser response. It is resolved before the socket
/// worker starts because ``SpotiglassL10n`` intentionally falls back to English
/// when queried off the main thread.
struct LoopbackOAuthResponseCopy: Equatable, Sendable {
    let invalidRequest: String
    let success: String
    let failure: String

    @MainActor
    static var localized: Self {
        Self(
            invalidRequest: SpotiglassL10n.string("auth.callback.response.invalidRequest"),
            success: SpotiglassL10n.string("auth.callback.response.success"),
            failure: SpotiglassL10n.string("auth.callback.response.failure")
        )
    }
}

enum LoopbackOAuthCallbackError: Error, Equatable, LocalizedError {
    case invalidRequest
    case oauthError(String, String?)
    case missingState
    case stateMismatch
    case missingCode
    case socketSetupFailed(String)
    case timedOut

    var errorDescription: String? {
        switch self {
        // These reach the connect screen, so they come from the catalog. The
        // OAuth code and the failing socket step are developer facts and live
        // in diagnosticDetails instead (#186, #187).
        case .invalidRequest:
            SpotiglassL10n.string("auth.callback.invalidRequest")
        case .oauthError(let code, _):
            // Our own sentence, never the callback's error_description: anything on this Mac
            // can send one, and Spotify's own text is for the log (#594).
            Self.oauthErrorMessage(for: code)
        case .missingState:
            SpotiglassL10n.string("auth.callback.missingState")
        case .stateMismatch:
            SpotiglassL10n.string("auth.callback.stateMismatch")
        case .missingCode:
            SpotiglassL10n.string("auth.callback.missingCode")
        case .socketSetupFailed:
            SpotiglassL10n.string("auth.callback.socketSetupFailed")
        case .timedOut:
            SpotiglassL10n.string("auth.callback.timedOut")
        }
    }

    /// The OAuth error code and the socket step that failed. Both are for a bug
    /// report, so they stay off the connect screen but are not thrown away.
    var diagnosticDetails: String? {
        switch self {
        case .oauthError(let code, let description):
            let code = Self.capped(code)
            return description.map { "oauth error: \(code) (\(Self.capped($0)))" } ?? "oauth error: \(code)"
        case .socketSetupFailed(let step):
            return "loopback listener failed at step: \(step)"
        case .invalidRequest, .missingState, .stateMismatch, .missingCode, .timedOut:
            return nil
        }
    }

    /// The longest piece of callback text that goes into the log. The log escapes newlines
    /// itself; this keeps one line from growing without bound (#594).
    static let maxLoggedCallbackTextLength = 200

    private static func capped(_ text: String) -> String {
        let oneLine = FileLogSink.oneLine(text)
        guard oneLine.count > maxLoggedCallbackTextLength else { return oneLine }
        return String(oneLine.prefix(maxLoggedCallbackTextLength)) + "…"
    }

    /// Codes from RFC 6749 4.1.2.1 that Spotify sends. Any other code is shown as the generic
    /// refusal without the code, so a made-up one can't put its own words on the screen.
    private static let knownOAuthErrorCodes: Set<String> = [
        "invalid_request", "unauthorized_client", "unsupported_response_type", "invalid_scope",
        "server_error", "temporarily_unavailable",
    ]

    private static func oauthErrorMessage(for code: String) -> String {
        if code == "access_denied" {
            return SpotiglassL10n.string("auth.callback.accessDenied")
        }
        if knownOAuthErrorCodes.contains(code) {
            return SpotiglassL10n.format("auth.callback.oauthError", code)
        }
        return SpotiglassL10n.string("auth.callback.oauthErrorUnknown")
    }
}

enum LoopbackOAuthCallbackValidator {
    static func validate(url: URL, expectedState: String) throws -> OAuthCallback {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let items = components?.queryItems ?? []

        // State first: Spotify sends it back on errors too, so an `error=` without it came from
        // something else on this Mac and must not end the sign-in (#594).
        guard let state = items.first(where: { $0.name == "state" })?.value else {
            throw LoopbackOAuthCallbackError.missingState
        }
        guard state == expectedState else {
            throw LoopbackOAuthCallbackError.stateMismatch
        }

        if let error = items.first(where: { $0.name == "error" })?.value {
            let description = items.first(where: { $0.name == "error_description" })?.value
            throw LoopbackOAuthCallbackError.oauthError(error, description)
        }
        guard let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
            throw LoopbackOAuthCallbackError.missingCode
        }

        return OAuthCallback(code: code)
    }
}

final class ActiveLoopbackOAuthListener {
    let redirectURI: URL

    /// The listening socket. It stays open while the accept loop runs, so its number can never
    /// belong to another socket while the loop may still call accept() on it (#776).
    private let socketDescriptor: Int32
    /// A pipe close() writes to. The accept loop waits on it together with the listening
    /// socket, so close() wakes the loop without releasing the descriptor under it (#776).
    private let wakeRead: Int32
    private let wakeWrite: Int32
    /// Runs after the loop saw a connection waiting and before it calls accept(): the window
    /// close() could land in. Only tests set it (#776).
    private let beforeAccept: (@Sendable () -> Void)?
    private let expectedState: String
    private let timeout: TimeInterval
    /// How long one accepted connection may stay silent before it is dropped. A browser sends
    /// its request together with the connection, so this only ever ends a connection that
    /// would never send one.
    private let clientIdleTimeout: TimeInterval
    private let responseCopy: LoopbackOAuthResponseCopy
    private var didClose = false
    private var didTimeOut = false
    private var activeClient: Int32 = -1
    private var isAccepting = false
    private var didReleaseDescriptors = false
    private let closeLock = NSLock()

    init(
        socketDescriptor: Int32,
        wakeRead: Int32,
        wakeWrite: Int32,
        beforeAccept: (@Sendable () -> Void)?,
        port: UInt16,
        expectedState: String,
        timeout: TimeInterval,
        clientIdleTimeout: TimeInterval,
        responseCopy: LoopbackOAuthResponseCopy
    ) {
        self.clientIdleTimeout = clientIdleTimeout
        self.socketDescriptor = socketDescriptor
        self.wakeRead = wakeRead
        self.wakeWrite = wakeWrite
        self.beforeAccept = beforeAccept
        self.redirectURI = SpotifyAuthConfiguration.loopbackRedirectURI(port: port)
        self.expectedState = expectedState
        self.timeout = timeout
        self.responseCopy = responseCopy
    }

    deinit {
        close()
    }

    func waitForCallback() async throws -> OAuthCallback {
        try await withThrowingTaskGroup(of: OAuthCallback.self) { group in
            group.addTask {
                try await self.acceptSingleCallback()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(self.timeout * 1_000_000_000))
                self.close(timedOut: true)
                throw LoopbackOAuthCallbackError.timedOut
            }

            guard let result = try await group.next() else {
                throw LoopbackOAuthCallbackError.invalidRequest
            }
            group.cancelAll()
            close()
            return result
        }
    }

    private func acceptSingleCallback() async throws -> OAuthCallback {
        let responseCopy = self.responseCopy
        return try await Task.detached(priority: .userInitiated) {
            // While the loop runs, close() only wakes it and the loop releases the listening
            // socket on its way out. So accept() always runs on our own socket, even when close()
            // lands right before it: the number can't have gone to another socket yet (#776).
            guard self.beginAccepting() else {
                throw self.endedError
            }
            defer { self.endAccepting() }
            while true {
                // After close() a dropped read lands back here too, and this ends it (#771).
                guard self.waitForConnection() else {
                    throw self.endedError
                }
                self.beforeAccept?()
                var address = sockaddr()
                var length = socklen_t(MemoryLayout<sockaddr>.size)
                // The listening socket doesn't block: a connection that went away between the
                // wait and here gives EWOULDBLOCK, and the loop waits again.
                let client = Darwin.accept(self.socketDescriptor, &address, &length)
                guard client >= 0 else {
                    let failure = errno
                    if failure == EWOULDBLOCK || failure == EINTR || failure == ECONNABORTED {
                        continue
                    }
                    throw self.endedError
                }
                guard self.track(client: client) else {
                    // close() ran while accept() returned: the listener is done.
                    Darwin.close(client)
                    throw self.endedError
                }
                defer { self.finish(client: client) }
                Self.prepare(client: client, idleTimeout: self.clientIdleTimeout)

                var buffer = [UInt8](repeating: 0, count: 4096)
                let bufferCount = buffer.count
                let count = buffer.withUnsafeMutableBytes { pointer in
                    Darwin.read(client, pointer.baseAddress, bufferCount)
                }
                guard count > 0 else {
                    // A connection that sends nothing (a browser's speculative connection, or a
                    // client that gave up) must not hold the listener: drop it and take the next.
                    // close() also lands here, and the check at the top of the loop ends it (#771).
                    continue
                }
                guard let request = String(bytes: buffer.prefix(count), encoding: .utf8),
                    let requestLine = request.components(separatedBy: "\r\n").first
                else {
                    self.writeResponse(to: client, status: "400 Bad Request", body: responseCopy.invalidRequest)
                    continue
                }

                let parts = requestLine.split(separator: " ")
                guard parts.count >= 2,
                    parts[0] == "GET",
                    let callbackURL = URL(string: "http://127.0.0.1\(parts[1])")
                else {
                    self.writeResponse(to: client, status: "400 Bad Request", body: responseCopy.invalidRequest)
                    continue
                }

                do {
                    let callback = try LoopbackOAuthCallbackValidator.validate(
                        url: callbackURL, expectedState: self.expectedState)
                    self.writeResponse(to: client, status: "200 OK", body: responseCopy.success)
                    return callback
                } catch let error as LoopbackOAuthCallbackError where error == .missingState || error == .stateMismatch
                {
                    // Not the browser coming back from this sign-in: only Spotify's redirect has
                    // our state. Turn it away and keep waiting for the real one until the
                    // deadline, so a stray request can't end the sign-in (#594).
                    SpotiglassLog.info(
                        .auth,
                        "Turned away a request on the sign-in port (\(SpotiglassLog.describe(error))); still waiting for Spotify's redirect"
                    )
                    self.writeResponse(to: client, status: "400 Bad Request", body: responseCopy.invalidRequest)
                    continue
                } catch {
                    self.writeResponse(to: client, status: "400 Bad Request", body: responseCopy.failure)
                    throw error
                }
            }
        }.value
    }

    /// Waits until a connection is waiting on the listening socket. Returns false when close()
    /// woke the wait or the socket failed.
    private func waitForConnection() -> Bool {
        var descriptors = [
            pollfd(fd: socketDescriptor, events: Int16(POLLIN), revents: 0),
            pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0),
        ]
        while true {
            let ready = Darwin.poll(&descriptors, nfds_t(descriptors.count), -1)
            if ready < 0 {
                if errno == EINTR { continue }
                return false
            }
            if descriptors[1].revents != 0 || isClosed {
                return false
            }
            if descriptors[0].revents & Int16(POLLIN) != 0 {
                return true
            }
            if descriptors[0].revents != 0 {
                return false
            }
        }
    }

    private func beginAccepting() -> Bool {
        closeLock.lock()
        defer { closeLock.unlock() }
        guard !didClose, !isAccepting else { return false }
        isAccepting = true
        return true
    }

    /// The loop is done with the listening socket. If close() already ran, it left releasing the
    /// descriptors to the loop, so do it now.
    private func endAccepting() {
        closeLock.lock()
        defer { closeLock.unlock() }
        isAccepting = false
        if didClose { releaseDescriptors() }
    }

    /// Call with closeLock held.
    private func releaseDescriptors() {
        guard !didReleaseDescriptors else { return }
        didReleaseDescriptors = true
        Darwin.close(socketDescriptor)
        Darwin.close(wakeRead)
        Darwin.close(wakeWrite)
    }

    private static func prepare(client: Int32, idleTimeout: TimeInterval) {
        // An accepted socket takes over the listening socket's non-blocking flag. The read below
        // has to wait, bounded by the idle timeout.
        let flags = fcntl(client, F_GETFL)
        if flags >= 0 {
            _ = fcntl(client, F_SETFL, flags & ~O_NONBLOCK)
        }
        let wholeSeconds = idleTimeout.rounded(.down)
        var limit = timeval(
            tv_sec: Int(wholeSeconds),
            tv_usec: Int32((idleTimeout - wholeSeconds) * 1_000_000)
        )
        let size = socklen_t(MemoryLayout<timeval>.size)
        _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &limit, size)
        _ = setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &limit, size)
        // A client that hangs up before the answer is written must not take Wax down with
        // SIGPIPE: the write then just fails (#594).
        var noSignal: Int32 = 1
        _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Why the listening socket stopped. The timeout closes it, which also wakes accept(), and
    /// either child can reach the task group first: both must then say the wait timed out, or
    /// sign-in reports a timeout as an invalid request depending on scheduling (#771).
    private var endedError: LoopbackOAuthCallbackError {
        closeLock.lock()
        defer { closeLock.unlock() }
        return didTimeOut ? .timedOut : .invalidRequest
    }

    private var isClosed: Bool {
        closeLock.lock()
        defer { closeLock.unlock() }
        return didClose
    }

    /// Remembers the accepted connection so close() can end a read that is in flight.
    /// Returns false when the listener is already closed.
    private func track(client: Int32) -> Bool {
        closeLock.lock()
        defer { closeLock.unlock() }
        guard !didClose else { return false }
        activeClient = client
        return true
    }

    /// Closes the accepted connection under the lock, so close() never shuts down a
    /// descriptor number the system has already handed to someone else.
    private func finish(client: Int32) {
        closeLock.lock()
        defer { closeLock.unlock() }
        if activeClient == client { activeClient = -1 }
        Darwin.close(client)
    }

    private func writeResponse(to client: Int32, status: String, body: String) {
        let response = """
            HTTP/1.1 \(status)\r
            Content-Type: text/plain; charset=utf-8\r
            Content-Length: \(body.utf8.count)\r
            Connection: close\r
            \r
            \(body)
            """
        _ = response.withCString { pointer in
            Darwin.write(client, pointer, strlen(pointer))
        }
    }

    func close() {
        close(timedOut: false)
    }

    private func close(timedOut: Bool) {
        closeLock.lock()
        defer { closeLock.unlock() }

        guard !didClose else { return }
        didClose = true
        didTimeOut = timedOut
        // Ends a read on an accepted connection too, so the listener's timeout bounds the
        // whole exchange and not only the wait for a connection (#771).
        if activeClient >= 0 {
            Darwin.shutdown(activeClient, SHUT_RDWR)
        }
        if isAccepting {
            // The loop may be about to call accept(): wake it and let it release the listening
            // socket when it leaves, so the number isn't reused under it (#776).
            var byte: UInt8 = 1
            _ = Darwin.write(wakeWrite, &byte, 1)
        } else {
            releaseDescriptors()
        }
    }
}

struct LoopbackOAuthListenerFactory {
    func start(
        expectedState: String,
        timeout: TimeInterval = 120,
        port: UInt16 = SpotifyAuthConfiguration.defaultLoopbackPort,
        clientIdleTimeout: TimeInterval = 5,
        responseCopy: LoopbackOAuthResponseCopy,
        beforeAccept: (@Sendable () -> Void)? = nil
    ) throws -> ActiveLoopbackOAuthListener {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard descriptor >= 0 else {
            throw LoopbackOAuthCallbackError.socketSetupFailed("socket")
        }

        var reuse: Int32 = 1
        guard setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            Darwin.close(descriptor)
            throw LoopbackOAuthCallbackError.socketSetupFailed("setsockopt")
        }

        var address = sockaddr_in(
            sin_len: UInt8(MemoryLayout<sockaddr_in>.size),
            sin_family: sa_family_t(AF_INET),
            sin_port: in_port_t(port).bigEndian,
            sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")),
            sin_zero: (0, 0, 0, 0, 0, 0, 0, 0)
        )

        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.bind(descriptor, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            Darwin.close(descriptor)
            throw LoopbackOAuthCallbackError.socketSetupFailed("bind")
        }

        // Room for the real callback behind a connection that never sends anything (#771).
        guard Darwin.listen(descriptor, 4) == 0 else {
            Darwin.close(descriptor)
            throw LoopbackOAuthCallbackError.socketSetupFailed("listen")
        }

        var boundAddress = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddress) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.getsockname(descriptor, sockaddrPointer, &length)
            }
        }
        guard nameResult == 0 else {
            Darwin.close(descriptor)
            throw LoopbackOAuthCallbackError.socketSetupFailed("getsockname")
        }

        // The accept loop waits with poll() and must not block in accept() if the connection
        // it saw is gone by then (#776).
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
            Darwin.close(descriptor)
            throw LoopbackOAuthCallbackError.socketSetupFailed("fcntl")
        }

        var wake: [Int32] = [-1, -1]
        guard Darwin.pipe(&wake) == 0 else {
            Darwin.close(descriptor)
            throw LoopbackOAuthCallbackError.socketSetupFailed("pipe")
        }
        for end in wake {
            _ = fcntl(end, F_SETFL, fcntl(end, F_GETFL) | O_NONBLOCK)
            _ = fcntl(end, F_SETFD, FD_CLOEXEC)
        }

        return ActiveLoopbackOAuthListener(
            socketDescriptor: descriptor,
            wakeRead: wake[0],
            wakeWrite: wake[1],
            beforeAccept: beforeAccept,
            port: UInt16(bigEndian: boundAddress.sin_port),
            expectedState: expectedState,
            timeout: timeout,
            clientIdleTimeout: clientIdleTimeout,
            responseCopy: responseCopy
        )
    }
}
