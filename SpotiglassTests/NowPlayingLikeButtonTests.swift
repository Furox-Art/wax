import AppKit
import SwiftUI
import XCTest

@testable import Spotiglass

/// The heart beside the playing song as it shows in a window (#982): what it says, what a click
/// does, and when it doesn't show at all.
@MainActor
final class NowPlayingLikeButtonTests: XCTestCase {
    private var windows: [NSWindow] = []

    override func tearDown() async throws {
        for window in windows { AppKitTestSupport.closeWindowSafely(window) }
        windows = []
        try await super.tearDown()
    }

    private func playing(_ uri: String) -> PlaybackNowPlaying {
        PlaybackNowPlaying(
            name: "Midnight City", artists: ["M83"], albumName: "Hurry Up, We're Dreaming", albumID: "a1",
            albumArtURL: nil, durationMilliseconds: 243_000, positionMilliseconds: 12_000, uri: uri)
    }

    /// The heart in a window of its own, as the player bar (or with `onArtwork`, the pop-out) shows it.
    private func show(
        _ uri: String, service: MusicService = .spotify, hub: LikedSongsHub?, onArtwork: Bool = false
    ) -> NSWindow {
        AppKitTestSupport.activateAppIfNeeded()
        let heart = NowPlayingLikeButton(service: service, playing: playing(uri), onArtwork: onArtwork)
            .environment(\.likedSongsHub, hub)
        let window = KeyOffscreenTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 80), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: heart)
        window.orderFrontRegardless()
        windows.append(window)
        return window
    }

    private func heart(in window: NSWindow) -> NSButton? {
        func buttons(in view: NSView) -> [NSButton] {
            ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap(buttons(in:))
        }
        let labels = [true, false].map { NowPlayingLikeButton.accessibilityLabel(isLiked: $0) }
        return window.contentView.flatMap { buttons(in: $0) }?.first {
            labels.contains($0.accessibilityLabel() ?? "")
        }
    }

    private func label(isLiked: Bool) -> String {
        NowPlayingLikeButton.accessibilityLabel(isLiked: isLiked)
    }

    /// A click on the empty heart likes the song: it says so at once and asks Spotify to save it,
    /// with the playing song handed over as the row to show.
    func testAClickLikesThePlayingSong() async throws {
        let api = MockBrowsingAPI(
            playlistResults: [], trackResults: [:], savedTrackStatusesHandler: { ids in ids.map { _ in false } })
        let hub = LikedSongsHub { $0 == .spotify ? api : nil }
        let window = show("spotify:track:t1", hub: hub)

        let ready = await AppKitTestSupport.settle(until: {
            self.heart(in: window)?.accessibilityLabel() == self.label(isLiked: false)
                && self.heart(in: window)?.isEnabled == true
        })
        XCTAssertTrue(ready, "the heart showed what the lookup said")
        XCTAssertEqual(heart(in: window)?.toolTip, label(isLiked: false), "hovering says what a click does")

        try XCTUnwrap(heart(in: window)).performClick(nil)
        let liked = await AppKitTestSupport.settle(until: {
            api.saveTracksCalls == [["t1"]] && self.heart(in: window)?.accessibilityLabel() == self.label(isLiked: true)
        })
        XCTAssertTrue(liked, "the heart filled and the save went out")
    }

    /// In the pop-out, on the dimmed artwork, the heart works the same.
    func testThePopOutsHeartUnlikes() async throws {
        let api = MockBrowsingAPI(
            playlistResults: [], trackResults: [:], savedTrackStatusesHandler: { ids in ids.map { _ in true } })
        let hub = LikedSongsHub { $0 == .spotify ? api : nil }
        let window = show("spotify:track:t1", hub: hub, onArtwork: true)
        let ready = await AppKitTestSupport.settle(until: {
            self.heart(in: window)?.accessibilityLabel() == self.label(isLiked: true)
        })
        XCTAssertTrue(ready)

        try XCTUnwrap(heart(in: window)).performClick(nil)
        let unliked = await AppKitTestSupport.settle(until: { api.removeSavedTracksCalls == [["t1"]] })
        XCTAssertTrue(unliked, "Spotify removes without asking")
    }

    /// An episode, a local file, or a window without the app's Liked Songs state: no heart.
    func testNoHeartForWhatCantBeLiked() async {
        let api = MockBrowsingAPI(playlistResults: [], trackResults: [:])
        let hub = LikedSongsHub { $0 == .spotify ? api : nil }
        let episode = show("spotify:episode:e1", hub: hub)
        let noHub = show("spotify:track:t1", hub: nil)
        let unsupported = show("applemusic:song:1440", service: .appleMusic, hub: hub)
        await AppKitTestSupport.settle()

        XCTAssertNil(heart(in: episode))
        XCTAssertNil(heart(in: noHub))
        XCTAssertNil(heart(in: unsupported))
    }

    /// Unliking an Apple Music song removes it from the library and every playlist: the heart
    /// asks first, as the song menu does, and removes it only after Remove.
    func testUnlikingAnAppleMusicSongAsksFirst() async throws {
        let api = MockBrowsingAPI(
            playlistResults: [], trackResults: [:], savedTrackStatusesHandler: { ids in ids.map { _ in true } },
            supportedLibraryEdits: [.confirmLibraryRemoval])
        let hub = LikedSongsHub { _ in api }
        let window = show("applemusic:song:1440", service: .appleMusic, hub: hub)
        let ready = await AppKitTestSupport.settle(until: {
            self.heart(in: window)?.accessibilityLabel() == self.label(isLiked: true)
        })
        XCTAssertTrue(ready)

        try XCTUnwrap(heart(in: window)).performClick(nil)
        let asked = await AppKitTestSupport.settle(until: { window.attachedSheet != nil })
        XCTAssertTrue(asked, "the removal asks first")
        XCTAssertEqual(api.removeSavedTracksCalls, [], "nothing removed before Remove")
        XCTAssertEqual(hub.isLiked(LikedSongsHub.Key(service: .appleMusic, id: "1440")), true)

        let sheet = try XCTUnwrap(window.attachedSheet)
        func buttons(in view: NSView) -> [NSButton] {
            ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap(buttons(in:))
        }
        let remove = try XCTUnwrap(
            sheet.contentView.flatMap { buttons(in: $0) }?.first {
                $0.title == SpotiglassL10n.string("libraryRemoval.confirm.remove")
            })
        remove.performClick(nil)
        let removed = await AppKitTestSupport.settle(until: { api.removeSavedTracksCalls == [["1440"]] })
        XCTAssertTrue(removed, "Remove removes it")
    }

    /// A failed like: the heart goes back, and its note says why.
    func testAFailedLikeShowsWhyAtTheHeart() async throws {
        let api = MockBrowsingAPI(
            playlistResults: [], trackResults: [:],
            saveTracksHandler: { _ in throw URLError(.notConnectedToInternet) },
            savedTrackStatusesHandler: { ids in ids.map { _ in false } })
        let hub = LikedSongsHub { $0 == .spotify ? api : nil }
        let window = show("spotify:track:t1", hub: hub)
        let ready = await AppKitTestSupport.settle(until: { self.heart(in: window)?.isEnabled == true })
        XCTAssertTrue(ready)

        try XCTUnwrap(heart(in: window)).performClick(nil)
        let failed = await AppKitTestSupport.settle(until: { hub.failure != nil })
        XCTAssertTrue(failed)
        await AppKitTestSupport.settle()
        XCTAssertEqual(heart(in: window)?.accessibilityLabel(), label(isLiked: false), "the heart went back")

        let failure = try XCTUnwrap(hub.failure)
        let note = NSHostingView(rootView: NowPlayingLikeFailureNote(failure: failure))
        XCTAssertGreaterThan(note.fittingSize.height, 0, "the note has its title and reason")
        hub.dismissFailure()
        XCTAssertNil(hub.failure)
    }
}
