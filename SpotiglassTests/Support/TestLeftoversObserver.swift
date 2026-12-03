import XCTest

@testable import Spotiglass

/// Each test starts without work an earlier test left waiting (#953). ``AfterThisFrame`` keeps its
/// queue for the whole process and runs one piece per frame; a test that opens or closes the
/// lyrics and ends before their follow-ups ran left them there, and the next test's own work,
/// like the lyrics taking the keyboard, waited behind them while its checks ran. Installed by the
/// test bundle's principal class with ``SpotifyNetworkGuard``.
final class TestLeftoversObserver: NSObject, XCTestObservation {
    static let shared = TestLeftoversObserver()

    func testCaseWillStart(_ testCase: XCTestCase) {
        MainActor.assumeIsolated { AfterThisFrame.discardPendingWorkForTesting() }
    }
}
