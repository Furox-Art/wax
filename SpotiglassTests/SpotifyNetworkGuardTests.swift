import XCTest

@testable import Spotiglass

/// #731: view tests built a real API client with a made-up token and sent requests to
/// api.spotify.com. The guard stops such a request before it leaves the Mac and fails the test
/// that sent it, so a new test can't quietly depend on the network again.
final class SpotifyNetworkGuardTests: XCTestCase {
    override func tearDown() {
        SpotifyNetworkGuardObserver.shared.capturingReports(nil)
        super.tearDown()
    }

    /// The client the view tests used to build: the shared URLSession and a made-up token.
    func testARealRequestToSpotifyIsStoppedBeforeItLeavesTheMac() async {
        let stopped = StoppedRequests()
        SpotifyNetworkGuardObserver.shared.capturingReports { request in stopped.append(request) }
        let client = SpotifyAPIClient(tokenProvider: StaticSpotifyAccessTokenProvider(token: "made-up"))
        do {
            _ = try await client.currentUserProfile()
            XCTFail("the request got an answer, so it reached Spotify")
        } catch let error as SpotifyAPIError {
            XCTAssertNotEqual(error, .unauthorized, "Spotify answered the made-up token with a 401")
        } catch {}
        XCTAssertEqual(stopped.all, ["GET https://api.spotify.com/v1/me"])
    }

    func testAStoppedRequestFailsTheRunningTest() {
        XCTExpectFailure("the guard fails the test that reached Spotify") { issue in
            issue.compactDescription.contains(
                "A test sent a real request to Spotify: GET https://api.spotify.com/v1/me")
        }
        SpotifyNetworkGuardObserver.shared.report("GET https://api.spotify.com/v1/me")
    }

    func testOnlySpotifyHostsAreStopped() {
        XCTAssertTrue(SpotifyNetworkGuard.isSpotify(URL(string: "https://api.spotify.com/v1/me")))
        XCTAssertTrue(SpotifyNetworkGuard.isSpotify(URL(string: "https://accounts.spotify.com/api/token")))
        XCTAssertFalse(SpotifyNetworkGuard.isSpotify(URL(string: "https://lrclib.net/api/get")))
        XCTAssertFalse(SpotifyNetworkGuard.isSpotify(URL(string: "https://notspotify.com/")))
    }
}

private final class StoppedRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [String] = []
    var all: [String] { lock.withLock { requests } }
    func append(_ request: String) { lock.withLock { requests.append(request) } }
}
