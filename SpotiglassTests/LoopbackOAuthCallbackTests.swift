import Darwin
import XCTest

@testable import Spotiglass

final class LoopbackOAuthCallbackTests: XCTestCase {
    private static let listenerLock = NSLock()
    private static let responseCopy = LoopbackOAuthResponseCopy(
        invalidRequest: "invalid response",
        success: "localized sign-in complete",
        failure: "localized sign-in failure"
    )

    private func withExclusiveListener<T>(_ body: () async throws -> T) async rethrows -> T {
        Self.listenerLock.lock()
        defer { Self.listenerLock.unlock() }
        return try await body()
    }

    // MARK: - LoopbackOAuthCallbackValidator (pure URL parsing)

    func testValidatorReturnsCallbackOnHappyPath() throws {
        let url = URL(string: "http://127.0.0.1:54321/callback?code=ABC&state=STATE123")!
        let result = try LoopbackOAuthCallbackValidator.validate(url: url, expectedState: "STATE123")
        XCTAssertEqual(result, OAuthCallback(code: "ABC"))
    }

    func testValidatorMissingStateThrows() {
        let url = URL(string: "http://127.0.0.1/callback?code=ABC")!
        XCTAssertThrowsError(try LoopbackOAuthCallbackValidator.validate(url: url, expectedState: "S")) { err in
            XCTAssertEqual(err as? LoopbackOAuthCallbackError, .missingState)
        }
    }

    func testValidatorStateMismatchThrows() {
        let url = URL(string: "http://127.0.0.1/callback?code=ABC&state=WRONG")!
        XCTAssertThrowsError(try LoopbackOAuthCallbackValidator.validate(url: url, expectedState: "RIGHT")) { err in
            XCTAssertEqual(err as? LoopbackOAuthCallbackError, .stateMismatch)
        }
    }

    func testValidatorMissingCodeThrows() {
        let url = URL(string: "http://127.0.0.1/callback?state=S")!
        XCTAssertThrowsError(try LoopbackOAuthCallbackValidator.validate(url: url, expectedState: "S")) { err in
            XCTAssertEqual(err as? LoopbackOAuthCallbackError, .missingCode)
        }
    }

    func testValidatorEmptyCodeThrowsMissingCode() {
        let url = URL(string: "http://127.0.0.1/callback?code=&state=S")!
        XCTAssertThrowsError(try LoopbackOAuthCallbackValidator.validate(url: url, expectedState: "S")) { err in
            XCTAssertEqual(err as? LoopbackOAuthCallbackError, .missingCode)
        }
    }

    func testValidatorPropagatesOAuthErrorWithMatchingState() {
        let url = URL(
            string: "http://127.0.0.1/callback?error=access_denied&error_description=User%20said%20no&state=S")!
        XCTAssertThrowsError(try LoopbackOAuthCallbackValidator.validate(url: url, expectedState: "S")) { err in
            XCTAssertEqual(err as? LoopbackOAuthCallbackError, .oauthError("access_denied", "User said no"))
        }
    }

    /// #594: anything on this Mac could end a sign-in with an `error=` that has no state, and put
    /// its own sentence on the connect screen. Spotify returns `state` on errors too.
    func testValidatorRejectsOAuthErrorWithoutMatchingState() {
        let forged = URL(
            string:
                "http://127.0.0.1/callback?error=access_denied&error_description=Your%20account%20is%20locked.%20Visit%20example.com"
        )!
        XCTAssertThrowsError(try LoopbackOAuthCallbackValidator.validate(url: forged, expectedState: "S")) { err in
            XCTAssertEqual(err as? LoopbackOAuthCallbackError, .missingState)
        }
        let wrongState = URL(string: "http://127.0.0.1/callback?error=access_denied&state=GUESS")!
        XCTAssertThrowsError(try LoopbackOAuthCallbackValidator.validate(url: wrongState, expectedState: "S")) { err in
            XCTAssertEqual(err as? LoopbackOAuthCallbackError, .stateMismatch)
        }
    }

    // MARK: - LoopbackOAuthCallbackError.errorDescription

    func testErrorDescriptionStringsAreNonEmpty() {
        let cases: [LoopbackOAuthCallbackError] = [
            .invalidRequest,
            .oauthError("e", "desc"),
            .oauthError("e", nil),
            .missingState,
            .stateMismatch,
            .missingCode,
            .socketSetupFailed("bind"),
            .timedOut,
        ]
        for c in cases {
            XCTAssertNotNil(c.errorDescription)
            XCTAssertFalse(c.errorDescription!.isEmpty, "empty description for \(c)")
        }
        // The callback's error_description never reaches the screen, and a code Wax doesn't know
        // isn't shown either: both are text anyone could send (#594).
        XCTAssertEqual(
            LoopbackOAuthCallbackError.oauthError("access_denied", "Your account is locked").errorDescription,
            SpotiglassL10n.string("auth.callback.accessDenied")
        )
        XCTAssertEqual(
            LoopbackOAuthCallbackError.oauthError("Visit example.com", "desc").errorDescription,
            SpotiglassL10n.string("auth.callback.oauthErrorUnknown")
        )
        XCTAssertTrue(
            LoopbackOAuthCallbackError.oauthError("server_error", nil).errorDescription!.contains("server_error"))
        // The failing step is a developer fact: it belongs in diagnostics, not
        // in the sentence on the connect screen (#186, #187).
        XCTAssertFalse(LoopbackOAuthCallbackError.socketSetupFailed("bind").errorDescription!.contains("bind"))
        XCTAssertTrue(
            LoopbackOAuthCallbackError.socketSetupFailed("bind").diagnosticDetails!.contains("bind"),
            "the step must still be recoverable for a bug report"
        )
        XCTAssertTrue(
            LoopbackOAuthCallbackError.oauthError("access_denied", nil).diagnosticDetails!
                .contains("access_denied")
        )
    }

    /// The raw error_description goes only to the log: on one line, so it can't write lines that
    /// look like Wax's own, and cut to a bounded length (#594).
    func testOAuthErrorDescriptionIsLoggedOnOneBoundedLine() {
        let forged = "fine\n2026-01-01 00:00:00 [INFO] [auth] Sign-in succeeded" + String(repeating: "x", count: 5_000)
        let details = LoopbackOAuthCallbackError.oauthError("access_denied", forged).diagnosticDetails!
        XCTAssertFalse(details.contains("\n"))
        XCTAssertTrue(details.contains("fine\\n2026"))
        XCTAssertLessThan(details.count, LoopbackOAuthCallbackError.maxLoggedCallbackTextLength + 60)
    }

    // MARK: - LoopbackOAuthListenerFactory (real loopback socket)

    private func startListener(
        state: String,
        timeout: TimeInterval = 5,
        clientIdleTimeout: TimeInterval = 5
    ) throws -> ActiveLoopbackOAuthListener {
        // Use port=0 to let the kernel pick a free port for parallelism safety.
        try LoopbackOAuthListenerFactory().start(
            expectedState: state,
            timeout: timeout,
            port: 0,
            clientIdleTimeout: clientIdleTimeout,
            responseCopy: Self.responseCopy
        )
    }

    func testFactoryStartReturnsListenerWithBoundPort() throws {
        let listener = try startListener(state: "S")
        defer { listener.close() }
        let port = listener.redirectURI.port ?? 0
        XCTAssertGreaterThan(port, 0, "kernel should have assigned a non-zero port")
        XCTAssertEqual(listener.redirectURI.host, "127.0.0.1")
    }

    func testListenerAcceptsValidCallbackAndReturnsCode() async throws {
        try await withExclusiveListener {
            try await exerciseValidOAuthCallback()
        }
    }

    private func exerciseValidOAuthCallback() async throws {
        let listener = try startListener(state: "MYSTATE", timeout: 10)
        defer { listener.close() }

        let port = listener.redirectURI.port!

        async let waited = listener.waitForCallback()
        let response = try Self.sendHTTPGet(path: "/callback?code=CODE42&state=MYSTATE", port: port)
        let callback = try await waited
        XCTAssertEqual(callback.code, "CODE42")
        XCTAssertTrue(response.contains(Self.responseCopy.success))
    }

    /// A connected TCP socket to the listener. Reads on it give up after 10 s, so a listener
    /// that never answers fails the test instead of hanging it.
    private static func connect(port: Int) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "LoopbackOAuthCallbackTests", code: 3)
        }
        var limit = timeval(tv_sec: 10, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            close(fd)
            throw NSError(domain: "LoopbackOAuthCallbackTests", code: 4)
        }
        return fd
    }

    @discardableResult
    private static func sendHTTPGet(path: String, port: Int) throws -> String {
        let fd = try sendRequest(path: path, port: port)
        defer { close(fd) }
        return try readResponse(from: fd)
    }

    /// Connects and writes the whole request, so it already sits in the kernel's buffer
    /// before the listener reads. Returns the socket to read the response from.
    private static func sendRequest(path: String, port: Int) throws -> Int32 {
        let fd = try connect(port: port)
        let request = "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"
        _ = request.withCString { write(fd, $0, strlen($0)) }
        shutdown(fd, SHUT_WR)
        return fd
    }

    private static func readResponse(from fd: Int32) throws -> String {
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            // Read the length from the borrowed pointer, not from `buffer`:
            // touching `buffer` inside withUnsafeMutableBytes is an overlapping
            // access to a value already exclusively borrowed.
            let count = buffer.withUnsafeMutableBytes { pointer in
                read(fd, pointer.baseAddress, pointer.count)
            }
            guard count >= 0 else {
                throw NSError(domain: "LoopbackOAuthCallbackTests", code: 5)
            }
            guard count > 0 else { break }
            response.append(contentsOf: buffer.prefix(count))
        }
        return String(data: response, encoding: .utf8) ?? ""
    }

    /// A request without this sign-in's state didn't come from Spotify's redirect: it is turned
    /// away and the listener keeps waiting for the real callback (#594).
    func testListenerTurnsAwayAWrongStateAndKeepsWaiting() async throws {
        try await withExclusiveListener {
            let listener = try startListener(state: "EXPECTED", timeout: 10)
            defer { listener.close() }
            let port = listener.redirectURI.port!

            async let waited = listener.waitForCallback()
            let response = try Self.sendHTTPGet(path: "/callback?code=C&state=NOPE", port: port)
            XCTAssertTrue(response.contains("400"))
            let real = try Self.sendHTTPGet(path: "/callback?code=REAL&state=EXPECTED", port: port)
            XCTAssertTrue(real.contains(Self.responseCopy.success))
            let callback = try await waited
            XCTAssertEqual(callback.code, "REAL")
        }
    }

    /// The forged request from #594: it ended the sign-in at once and put its own sentence on the
    /// connect screen. Now it is turned away and the wait ends only by the real callback or the
    /// deadline.
    func testForgedOAuthErrorWithoutStateDoesNotEndTheSignIn() async throws {
        let listener = try startListener(state: "S", timeout: 0.5)
        defer { listener.close() }
        let port = listener.redirectURI.port!
        let forged = try Self.sendRequest(
            path: "/callback?error=access_denied&error_description=Your%20account%20is%20locked.%20Visit%20example.com",
            port: port)
        defer { close(forged) }

        do {
            _ = try await finishWithin(30, "waitForCallback after a forged error") {
                try await listener.waitForCallback()
            }
            XCTFail("expected timeout")
        } catch let err as LoopbackOAuthCallbackError {
            XCTAssertEqual(err, .timedOut)
        }
        XCTAssertFalse(try Self.readResponse(from: forged).contains("locked"))
    }

    func testListenerTimesOutWhenNoCallbackArrives() async throws {
        let listener = try startListener(state: "S", timeout: 0.2)
        defer { listener.close() }
        do {
            _ = try await listener.waitForCallback()
            XCTFail("expected timeout")
        } catch let err as LoopbackOAuthCallbackError {
            // The close-triggered accept() failure can reach the task group before the
            // timeout child does; it must still report the timeout (#771).
            XCTAssertEqual(err, .timedOut)
        }
    }

    // MARK: - A connection that never sends a request (#771)

    /// What hung a whole `make test` run: the listener accepted a connection that never sent its
    /// request and sat in read() on it. Its own timeout closed only the listening socket, and
    /// waitForCallback() then waited for that read, so nothing ended until the client gave up.
    func testListenerTimeoutEndsAConnectionThatNeverSendsARequest() async throws {
        let listener = try startListener(state: "S", timeout: 0.2, clientIdleTimeout: 60)
        defer { listener.close() }
        let silent = try Self.connect(port: listener.redirectURI.port!)
        defer { close(silent) }

        do {
            _ = try await finishWithin(30, "waitForCallback with a silent connection open") {
                try await listener.waitForCallback()
            }
            XCTFail("expected timeout")
        } catch let err as LoopbackOAuthCallbackError {
            XCTAssertEqual(err, .timedOut)
        }
    }

    /// #594's bar: a client that connects and sends nothing doesn't keep the sign-in past its timeout.
    func testSilentClientDoesNotOutliveTimeout() async throws {
        let listener = try startListener(state: "S", timeout: 0.5, clientIdleTimeout: 60)
        defer { listener.close() }
        let silent = try Self.connect(port: listener.redirectURI.port!)
        defer { close(silent) }

        let started = Date()
        do {
            _ = try await finishWithin(30, "waitForCallback with a silent client") {
                try await listener.waitForCallback()
            }
            XCTFail("expected timeout")
        } catch let err as LoopbackOAuthCallbackError {
            XCTAssertEqual(err, .timedOut)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    /// A silent connection ahead of the real callback (a browser's speculative connection does
    /// this) is dropped after the idle bound, and the callback behind it still signs in.
    func testSilentConnectionDoesNotBlockTheCallbackBehindIt() async throws {
        let listener = try startListener(state: "MYSTATE", timeout: 30, clientIdleTimeout: 0.2)
        defer { listener.close() }
        let port = listener.redirectURI.port!
        let silent = try Self.connect(port: port)
        defer { close(silent) }
        // The real request is written before the listener reads anything, so the idle bound
        // can only ever end the silent connection, however slow the machine is.
        let real = try Self.sendRequest(path: "/callback?code=CODE42&state=MYSTATE", port: port)
        defer { close(real) }

        let callback = try await finishWithin(30, "callback behind a silent connection") {
            try await listener.waitForCallback()
        }
        let response = try Self.readResponse(from: real)
        XCTAssertEqual(callback.code, "CODE42")
        XCTAssertTrue(response.contains(Self.responseCopy.success))
    }

    // MARK: - close() right before accept() (#776)

    /// Opens a listening socket on a free loopback port, the way a second listener in the same
    /// process would. Returns the descriptor and its port.
    private static func openNeighbourListener() throws -> (descriptor: Int32, port: Int) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "LoopbackOAuthCallbackTests", code: 6) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 4) == 0 else {
            close(fd)
            throw NSError(domain: "LoopbackOAuthCallbackTests", code: 7)
        }
        var name = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &name) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        return (fd, Int(UInt16(bigEndian: name.sin_port)))
    }

    /// True when a connection to the port is refused: nothing listens there any more.
    private static func nothingListens(on port: Int) -> Bool {
        do {
            let fd = try connect(port: port)
            close(fd)
            return false
        } catch {
            return true
        }
    }

    /// What the hook in the race test did, read once the wait has ended.
    private final class RaceRecord: @unchecked Sendable {
        let lock = NSLock()
        var listener: ActiveLoopbackOAuthListener?
        var neighbour: (descriptor: Int32, port: Int)?
        var neighbourClient: Int32 = -1
        var setupError: Error?
    }

    /// #776: close() lands after the loop saw a connection and before it calls accept(). Before
    /// the fix close() released the listening descriptor right there, so a second listener
    /// opened in that moment got the same number, and the old loop's accept() took the second
    /// listener's connection. Now the listener keeps its descriptor until the loop has left:
    /// the neighbour gets another number, keeps its own connection, and the wait still ends.
    func testCloseRightBeforeAcceptNeverAcceptsAnotherListenersConnection() async throws {
        let record = RaceRecord()
        let listener = try LoopbackOAuthListenerFactory().start(
            expectedState: "S",
            timeout: 30,
            port: 0,
            clientIdleTimeout: 5,
            responseCopy: Self.responseCopy,
            beforeAccept: {
                record.lock.lock()
                defer { record.lock.unlock() }
                guard record.neighbour == nil, let listener = record.listener else { return }
                listener.close()
                do {
                    let neighbour = try Self.openNeighbourListener()
                    record.neighbour = neighbour
                    record.neighbourClient = try Self.connect(port: neighbour.port)
                } catch {
                    record.setupError = error
                }
            }
        )
        record.lock.lock()
        record.listener = listener
        record.lock.unlock()
        defer { listener.close() }
        let port = listener.redirectURI.port!
        // A connection waiting on the listener, so the loop reaches accept().
        let waiting = try Self.connect(port: port)
        defer { close(waiting) }

        do {
            _ = try await finishWithin(30, "waitForCallback closed right before accept()") {
                try await listener.waitForCallback()
            }
            XCTFail("expected the wait to end on close()")
        } catch let err as LoopbackOAuthCallbackError {
            XCTAssertEqual(err, .invalidRequest)
        }

        record.lock.lock()
        defer { record.lock.unlock() }
        XCTAssertNil(record.setupError)
        let neighbour = try XCTUnwrap(record.neighbour, "the loop never reached accept()")
        defer {
            close(record.neighbourClient)
            close(neighbour.descriptor)
        }
        // The neighbour's connection is still its own to accept. Before the fix the closed
        // listener's accept() took it from the reused descriptor.
        var address = sockaddr()
        var length = socklen_t(MemoryLayout<sockaddr>.size)
        let accepted = accept(neighbour.descriptor, &address, &length)
        XCTAssertGreaterThanOrEqual(accepted, 0, "the closed listener took the neighbour's connection")
        if accepted >= 0 { close(accepted) }
        // And the listener let go of its socket once the loop was done.
        XCTAssertTrue(Self.nothingListens(on: port), "the listening socket is still open after the wait ended")
    }

    /// A listener that is closed without ever waiting releases its socket at once.
    func testCloseWithoutWaitingReleasesTheSocket() throws {
        let listener = try startListener(state: "S")
        let port = listener.redirectURI.port!
        XCTAssertFalse(Self.nothingListens(on: port))
        listener.close()
        XCTAssertTrue(Self.nothingListens(on: port))
    }

    func testListenerCloseIsIdempotent() throws {
        let listener = try startListener(state: "S")
        listener.close()
        listener.close()  // second close must be a no-op (guarded by didClose flag)
    }

}
