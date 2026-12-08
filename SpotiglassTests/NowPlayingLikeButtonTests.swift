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

    /// The heart in a window of its own, as the player bar (or the pop-out) shows it.
    private func show(
        _ uri: String, service: MusicService = .spotify, hub: LikedSongsHub?,
        placement: NowPlayingLikeButton.Placement = .playerBar
    ) -> NSWindow {
        host(
            NowPlayingLikeButton(service: service, playing: playing(uri), placement: placement)
                .environment(\.likedSongsHub, hub),
            size: CGSize(width: 120, height: 80))
    }

    private func host(_ view: some View, size: CGSize) -> NSWindow {
        AppKitTestSupport.activateAppIfNeeded()
        let window = KeyOffscreenTestWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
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
        let window = show("spotify:track:t1", hub: hub, placement: .artwork)
        let ready = await AppKitTestSupport.settle(until: {
            self.heart(in: window)?.accessibilityLabel() == self.label(isLiked: true)
        })
        XCTAssertTrue(ready)

        try XCTUnwrap(heart(in: window)).performClick(nil)
        let unliked = await AppKitTestSupport.settle(until: { api.removeSavedTracksCalls == [["t1"]] })
        XCTAssertTrue(unliked, "Spotify removes without asking")
    }

    /// An episode, a local file, or a window without the app's Liked Songs state: no heart in the
    /// pop-out. The player bar keeps a greyed heart that does nothing in its place (#976).
    func testNoHeartForWhatCantBeLiked() async {
        let api = MockBrowsingAPI(playlistResults: [], trackResults: [:])
        let hub = LikedSongsHub { $0 == .spotify ? api : nil }
        let episode = show("spotify:episode:e1", hub: hub, placement: .artwork)
        let noHub = show("spotify:track:t1", hub: nil)
        let unsupported = show("applemusic:song:1440", service: .appleMusic, hub: hub)
        let barEpisode = show("spotify:episode:e1", hub: hub)
        await AppKitTestSupport.settle()

        XCTAssertNil(heart(in: episode))
        XCTAssertNil(heart(in: noHub))
        XCTAssertNil(heart(in: unsupported))
        let off = heart(in: barEpisode)
        XCTAssertNotNil(off, "the bar's heart keeps its place")
        XCTAssertEqual(off?.isEnabled, false)
        XCTAssertEqual(api.savedTrackStatusesCalls, [], "nothing to ask about an episode")
    }

    /// Unliking an Apple Music song removes it from the library and every playlist: the heart
    /// asks first, as the song menu does, and removes it only after Remove.
    func testUnlikingAnAppleMusicSongAsksFirst() async throws {
        for placement in [NowPlayingLikeButton.Placement.playerBar, .artwork] {
            try await unlikeAsksFirst(placement)
        }
    }

    private func unlikeAsksFirst(_ placement: NowPlayingLikeButton.Placement) async throws {
        let api = MockBrowsingAPI(
            playlistResults: [], trackResults: [:], savedTrackStatusesHandler: { ids in ids.map { _ in true } },
            supportedLibraryEdits: [.confirmLibraryRemoval])
        let hub = LikedSongsHub { _ in api }
        let window = show("applemusic:song:1440", service: .appleMusic, hub: hub, placement: placement)
        let ready = await AppKitTestSupport.settle(until: {
            self.heart(in: window)?.accessibilityLabel() == self.label(isLiked: true)
        })
        XCTAssertTrue(ready)

        try XCTUnwrap(heart(in: window)).performClick(nil)
        let asked = await AppKitTestSupport.settle(until: { window.attachedSheet != nil })
        XCTAssertTrue(asked, "the removal asks first")
        XCTAssertEqual(api.removeSavedTracksCalls, [], "nothing removed before Remove")
        XCTAssertEqual(hub.isLiked(LikedSongsHub.Key(service: .appleMusic, id: "1440")), true)
        XCTAssertEqual(
            heart(in: window)?.accessibilityLabel(), label(isLiked: true), "the heart stays full while it asks")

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

    /// Remove asked in the bar and in the pop-out at once: the first Remove takes the song out,
    /// and the second, confirmed after that, leaves it out instead of liking it again (#1003).
    func testASecondConfirmedRemoveDoesntLikeTheSongAgain() async throws {
        let api = MockBrowsingAPI(
            playlistResults: [], trackResults: [:], savedTrackStatusesHandler: { ids in ids.map { _ in true } },
            supportedLibraryEdits: [.confirmLibraryRemoval])
        let hub = LikedSongsHub { _ in api }
        let bar = show("applemusic:song:1440", service: .appleMusic, hub: hub, placement: .playerBar)
        let popOut = show("applemusic:song:1440", service: .appleMusic, hub: hub, placement: .artwork)
        let ready = await AppKitTestSupport.settle(until: {
            [bar, popOut].allSatisfy { self.heart(in: $0)?.accessibilityLabel() == self.label(isLiked: true) }
        })
        XCTAssertTrue(ready)

        for window in [bar, popOut] { try XCTUnwrap(heart(in: window)).performClick(nil) }
        let asked = await AppKitTestSupport.settle(until: { bar.attachedSheet != nil && popOut.attachedSheet != nil })
        XCTAssertTrue(asked, "both hearts ask")

        func remove(in window: NSWindow) throws -> NSButton {
            func buttons(in view: NSView) -> [NSButton] {
                ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap(buttons(in:))
            }
            return try XCTUnwrap(
                window.attachedSheet?.contentView.flatMap { buttons(in: $0) }?.first {
                    $0.title == SpotiglassL10n.string("libraryRemoval.confirm.remove")
                })
        }
        try remove(in: popOut).performClick(nil)
        let removed = await AppKitTestSupport.settle(until: {
            api.removeSavedTracksCalls == [["1440"]]
                && self.heart(in: bar)?.accessibilityLabel() == self.label(isLiked: false)
        })
        XCTAssertTrue(removed, "the pop-out's Remove took it out, and the bar's heart emptied")

        try remove(in: bar).performClick(nil)
        await AppKitTestSupport.settle()
        XCTAssertEqual(api.saveTracksCalls, [], "the bar's Remove didn't like it again")
        XCTAssertEqual(api.removeSavedTracksCalls, [["1440"]], "nor removed it a second time")
        XCTAssertEqual(hub.isLiked(LikedSongsHub.Key(service: .appleMusic, id: "1440")), false)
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

    /// The player bar's heart and the pop-out's are one heart on one state (#1003): a click in the
    /// real player bar fills the pop-out's at once, a click in the pop-out empties the bar's, the
    /// song is looked up once for both, and each click goes out once.
    func testThePlayerBarAndThePopOutShowOneHeart() async throws {
        let (gate, open) = AsyncStream<Void>.makeStream()
        let api = MockBrowsingAPI(
            playlistResults: [], trackResults: [:],
            saveTracksHandler: { _ in
                for await _ in gate { break }
            },
            savedTrackStatusesHandler: { ids in ids.map { _ in false } })
        let hub = LikedSongsHub { $0 == .spotify ? api : nil }
        let playback = PlaybackSessionViewModel(
            provider: SpotifyPlaybackProvider(playbackAPI: MockPlaybackAPI(), webCommander: MockWebPlaybackCommander()))
        playback.handle(.ready(deviceID: "device-1"))
        playback.handle(.stateChanged(playing("spotify:track:t1"), isPaused: false, nextTracks: []))
        let bar = host(
            PlaybackControlsView(viewModel: playback, isLyricsPresented: .constant(false), openArtist: { _ in })
                .environment(\.likedSongsHub, hub),
            size: CGSize(width: 900, height: 160))
        let popOut = show("spotify:track:t1", hub: hub, placement: .artwork)

        let ready = await AppKitTestSupport.settle(until: {
            [bar, popOut].allSatisfy {
                self.heart(in: $0)?.isEnabled == true
                    && self.heart(in: $0)?.accessibilityLabel() == self.label(isLiked: false)
            }
        })
        XCTAssertTrue(ready, "both hearts show the lookup's answer")
        XCTAssertEqual(api.savedTrackStatusesCalls, [["t1"]], "one lookup answers both")

        try XCTUnwrap(heart(in: bar)).performClick(nil)
        let shown = await AppKitTestSupport.settle(until: {
            self.heart(in: popOut)?.accessibilityLabel() == self.label(isLiked: true)
        })
        XCTAssertTrue(shown, "the bar's like filled the pop-out's heart before Spotify answered")
        open.yield()
        open.finish()
        let liked = await AppKitTestSupport.settle(until: {
            api.saveTracksCalls == [["t1"]] && !hub.isEditing(LikedSongsHub.Key(service: .spotify, id: "t1"))
        })
        XCTAssertTrue(liked, "the like went out")

        try XCTUnwrap(heart(in: popOut)).performClick(nil)
        let unliked = await AppKitTestSupport.settle(until: {
            api.removeSavedTracksCalls == [["t1"]]
                && self.heart(in: bar)?.accessibilityLabel() == self.label(isLiked: false)
        })
        XCTAssertTrue(unliked, "the pop-out's unlike emptied the bar's heart")
        XCTAssertEqual(api.saveTracksCalls, [["t1"]], "each click went out once")
    }
}
