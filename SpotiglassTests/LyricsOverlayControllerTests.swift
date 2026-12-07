import AppKit
import Combine
import SwiftUI
import XCTest

@testable import Spotiglass

@MainActor
final class LyricsOverlayControllerTests: XCTestCase {
    private func keyDown(
        keyCode: UInt16,
        characters: String = "",
        modifiers: NSEvent.ModifierFlags = [],
        windowNumber: Int
    ) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        )!
    }

    override func tearDown() {
        ImmersiveLyricsViewModel.resetSharedStateForTesting()
        super.tearDown()
    }

    func testAttachDetachAndDismiss() async {
        let controller = LyricsOverlayController()
        let api = MockPlaybackAPI()
        let playback = PlaybackSessionViewModel(
            provider: SpotifyPlaybackProvider(playbackAPI: api, webCommander: MockWebPlaybackCommander()))
        let queue = QueueViewModel(
            provider: SpotifyPlaybackProvider(playbackAPI: api),
            playbackSession: playback,
            pollIntervalNanoseconds: 60_000_000_000
        )
        let lyrics = ImmersiveLyricsViewModel { _ in .instrumental }

        controller.attach(
            playback: playback,
            queue: queue,
            lyrics: lyrics,
            navigateToArtist: { _ in },
            navigateToAlbum: { _, _, _ in }
        )
        XCTAssertNotNil(controller.playbackViewModel)
        XCTAssertNotNil(controller.queueViewModel)
        XCTAssertNotNil(controller.lyricsModel)

        controller.isPresented = true
        controller.dismiss()
        XCTAssertFalse(controller.isPresented)
        XCTAssertNotNil(controller.playbackViewModel)

        controller.detach()
        XCTAssertNil(controller.playbackViewModel)
        XCTAssertNil(controller.queueViewModel)
        XCTAssertNil(controller.lyricsModel)
        XCTAssertFalse(controller.isPresented)
    }

    /// ⌥⌘L's first frame shows the lyrics and hides the page; the player bar's Lyrics buttons
    /// follow in the next one, so they don't hold it back (#674). A toggle
    /// back within the same frame leaves them as they were.
    func testTheFrameAroundTheLyricsFollowsOneFrameLater() {
        let controller = LyricsOverlayController()
        var chromeChanges = 0
        let watch = controller.chromePresentation.objectWillChange.sink { chromeChanges += 1 }
        defer { watch.cancel() }

        controller.isPresented = true
        XCTAssertTrue(controller.presentation.isPresented)
        XCTAssertFalse(
            controller.chromePresentation.isPresented, "the frame around the lyrics changed in their own frame")
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: { controller.chromePresentation.isPresented }),
            "the frame around the lyrics never followed")
        XCTAssertEqual(chromeChanges, 1)

        controller.isPresented = false
        controller.isPresented = true
        AppKitTestSupport.settle()
        XCTAssertTrue(controller.chromePresentation.isPresented)
        XCTAssertEqual(
            chromeChanges, 1, "closing and opening again within one frame swapped the frame around the lyrics twice")
    }

    /// Work left for after a frame runs one piece per frame. Opening the lyrics leaves the frame
    /// around them, the keyboard and the lyrics following the song for after its first frame; run
    /// together right after it they made the next frame about 37 ms, two refreshes, so the lyrics'
    /// 0.22 s fade skipped steps (#752). Core Animation commits each frame in a run loop observer
    /// at order 2,000,000: one commits between every two pieces.
    func testWorkLeftForAfterAFrameRunsOnePiecePerFrame() {
        var commits = 0
        let commitPoint = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault, CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue, true,
            2_000_000
        ) { _, _ in commits += 1 }
        CFRunLoopAddObserver(CFRunLoopGetMain(), commitPoint, .commonModes)
        defer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), commitPoint, .commonModes) }

        var ranAfterCommit: [Int] = []
        for _ in 0..<3 { AfterThisFrame.run { ranAfterCommit.append(commits) } }
        XCTAssertTrue(ranAfterCommit.isEmpty, "work ran before the frame it was left for")
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: { ranAfterCommit.count == 3 }), "the work left for later never ran")
        XCTAssertEqual(
            Set(ranAfterCommit).count, 3, "two pieces of work ran after the same frame: \(ranAfterCommit)")
        XCTAssertEqual(ranAfterCommit, ranAfterCommit.sorted(), "the work ran out of order")
    }

    /// #953: a test that opened or closed the lyrics and ended before their follow-ups ran left
    /// them in the after-frame queue, and the next test's own work, the lyrics taking the
    /// keyboard, waited behind them, one piece per frame, while its checks ran. The test bundle
    /// drops what a finished test left before the next one starts, so new work runs after the
    /// first frame, and nothing a finished test left runs at all.
    func testWorkAnEarlierTestLeftForAFrameDoesNotHoldUpTheNextTest() {
        var leftoversRan = 0
        for _ in 0..<20 { AfterThisFrame.run { leftoversRan += 1 } }

        TestLeftoversObserver.shared.testCaseWillStart(self)
        var ran = false
        AfterThisFrame.run { ran = true }
        AppKitTestSupport.settle(passes: 1)

        XCTAssertTrue(ran, "new work waited behind work an earlier test left")
        AppKitTestSupport.settle()
        XCTAssertEqual(leftoversRan, 0, "work a finished test left still ran")
    }

    /// What changes while the lyrics fade is light: the bar's Lyrics buttons, and, closing, the
    /// page coming back for the keyboard and VoiceOver as it fades in. The toolbar laying out its
    /// items again (about 20 ms; the window's name is in it, so it waits too, #933), switching the
    /// covered page off (about 15 ms) and the menu bar rebuilding (two frames of 20-35 ms) wait
    /// until the fade has played, in frames of their own, so no frame of the fade takes longer
    /// than the display's refresh (#752).
    func testTheToolbarCoverAndMenusFollowOnceTheFadeHasPlayed() {
        let controller = LyricsOverlayController()
        var order: [String] = []
        var watches: [AnyCancellable] = []
        for (name, state) in [
            ("chrome", controller.chromePresentation), ("cover", controller.coverPresentation),
            ("toolbar", controller.toolbarPresentation), ("menus", controller.menuPresentation),
        ] {
            watches.append(state.objectWillChange.sink { order.append(name) })
        }
        defer { for watch in watches { watch.cancel() } }
        func settled(_ presented: Bool) -> Bool {
            [
                controller.chromePresentation, controller.coverPresentation, controller.toolbarPresentation,
                controller.menuPresentation,
            ].allSatisfy { $0.isPresented == presented }
        }

        let opened = Date()
        controller.isPresented = true
        XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: { settled(true) }), "opening never settled")
        XCTAssertGreaterThanOrEqual(
            Date().timeIntervalSince(opened), LyricsOverlayController.fadeSeconds,
            "the toolbar, the cover or the menus changed while the lyrics faded in")
        XCTAssertEqual(order, ["chrome", "toolbar", "cover", "menus"])

        order = []
        let closed = Date()
        controller.isPresented = false
        XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: { settled(false) }), "closing never settled")
        XCTAssertGreaterThanOrEqual(
            Date().timeIntervalSince(closed), LyricsOverlayController.fadeSeconds,
            "the toolbar or the menus changed while the page faded in")
        XCTAssertEqual(order, ["cover", "chrome", "toolbar", "menus"], "the page came back after the fade")
    }

    /// Closing and opening again before the fade has played starts the wait over: the toolbar and
    /// the menus follow the lyrics as they end up, once, and never mid-fade.
    func testAToggleDuringTheFadeWaitsForItsOwnFade() {
        let controller = LyricsOverlayController()
        var toolbarChanges = 0
        let watch = controller.toolbarPresentation.objectWillChange.sink { toolbarChanges += 1 }
        defer { watch.cancel() }

        controller.isPresented = true
        controller.isPresented = false
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: { controller.chromePresentation.isPresented == false })
        )
        let reopened = Date()
        controller.isPresented = true
        XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: { controller.menuPresentation.isPresented }))
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(reopened), LyricsOverlayController.fadeSeconds)
        XCTAssertTrue(controller.toolbarPresentation.isPresented)
        XCTAssertEqual(toolbarChanges, 1, "the toolbar swapped for a state the lyrics had already left")
    }

    /// Opening again while a close's toolbar, cover and menus are still on their way, a frame each
    /// once its fade has played: what's left of them waits for the new fade instead of switching
    /// the page off for the keyboard and VoiceOver in the middle of it (about 15 ms).
    func testOpeningAgainWhileACloseCatchesUpLeavesTheRestToTheNewFade() throws {
        let controller = LyricsOverlayController()
        controller.isPresented = true
        XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: { controller.menuPresentation.isPresented }))

        // Reopen right as the close's toolbar swaps, the first of the three.
        var reopened: Date?
        let reopen = controller.toolbarPresentation.$isPresented.dropFirst().sink { presented in
            guard !presented, reopened == nil else { return }
            reopened = Date()
            controller.isPresented = true
        }
        defer { reopen.cancel() }
        var coveredAt: Date?
        let cover = controller.coverPresentation.$isPresented.dropFirst().sink { covered in
            if covered, reopened != nil, coveredAt == nil { coveredAt = Date() }
        }
        defer { cover.cancel() }

        controller.isPresented = false
        XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: { coveredAt != nil }), "the page never got covered again")
        let reopenedAt = try XCTUnwrap(reopened)
        XCTAssertGreaterThanOrEqual(
            try XCTUnwrap(coveredAt).timeIntervalSince(reopenedAt), LyricsOverlayController.fadeSeconds,
            "the close's cover switched the page off during the new fade")
    }

    /// ⌥⌘L's frame only shows the built lyrics. Catching up with the song (the current line, the
    /// style of every line around it, the scroll to it) starts in the frame after it: in the same
    /// frame it took 20-30 ms at the full window size and pushed ⌥⌘L to 50-58 ms (#870). Closing
    /// stops them in its own frame, and a close before the next frame keeps them stopped.
    func testTheLyricsFollowTheSongFromTheFrameAfterTheyOpen() {
        let seen = LyricsFollowSongSeen()
        let host = NSHostingView(rootView: LyricsFollowSongProbe(isShowing: false, seen: seen))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.borderless], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        AppKitTestSupport.settle()
        XCTAssertEqual(seen.last, LyricsFollowSongSeen.State(isShowing: false, follows: false))

        // The frame that answers ⌥⌘L.
        host.rootView = LyricsFollowSongProbe(isShowing: true, seen: seen)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(
            seen.last, LyricsFollowSongSeen.State(isShowing: true, follows: false),
            "the lyrics caught up with the song in ⌥⌘L's own frame")
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: {
                host.layoutSubtreeIfNeeded()
                return seen.last?.follows == true
            }),
            "the open lyrics never followed the song")

        host.rootView = LyricsFollowSongProbe(isShowing: false, seen: seen)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(
            seen.last, LyricsFollowSongSeen.State(isShowing: false, follows: false),
            "closed lyrics kept following the song")

        // Opened and closed again before the frame after the open ends.
        host.rootView = LyricsFollowSongProbe(isShowing: true, seen: seen)
        host.layoutSubtreeIfNeeded()
        host.rootView = LyricsFollowSongProbe(isShowing: false, seen: seen)
        host.layoutSubtreeIfNeeded()
        AppKitTestSupport.settle()
        XCTAssertEqual(
            seen.last, LyricsFollowSongSeen.State(isShowing: false, follows: false),
            "a close right after an open left the closed lyrics following the song")
    }

    func testLyricsFocusContainerRestoresTheResponderOnDismiss() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        let previousResponder = LyricsTestFirstResponderView(frame: NSRect(x: 0, y: 0, width: 100, height: 32))
        root.addSubview(previousResponder)

        let keymapStore = CommandPaletteKeymapStore(fileURL: makeCommandPaletteTestsTempSettingsURL())
        let focusContainer = LyricsOverlayFocusContainerView(
            content: Text("Lyrics"),
            isActive: false,
            keymapStore: keymapStore
        )
        focusContainer.frame = root.bounds
        focusContainer.autoresizingMask = [.width, .height]
        root.addSubview(focusContainer)

        let window = OffscreenTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = root
        defer {
            focusContainer.deactivate()
            AppKitTestSupport.closeWindowSafely(window)
        }

        XCTAssertTrue(AppKitTestSupport.makeFirstResponder(previousResponder, in: window))
        focusContainer.setActive(true)
        AppKitTestSupport.settle()
        XCTAssertTrue(
            window.firstResponder === focusContainer,
            "expected lyrics focus, got \(String(describing: window.firstResponder))"
        )

        let lyricsToggle = keyDown(
            keyCode: 37,
            characters: "l",
            modifiers: [.option, .command],
            windowNumber: window.windowNumber
        )
        let space = keyDown(
            keyCode: 49,
            characters: " ",
            windowNumber: window.windowNumber
        )
        let commandPalette = keyDown(
            keyCode: 40,
            characters: "k",
            modifiers: [.command],
            windowNumber: window.windowNumber
        )
        let escape = keyDown(
            keyCode: 53,
            windowNumber: window.windowNumber
        )
        let plainX = keyDown(
            keyCode: 7,
            characters: "x",
            windowNumber: window.windowNumber
        )

        XCTAssertFalse(focusContainer.ownsKeyEvent(lyricsToggle))
        XCTAssertFalse(focusContainer.ownsKeyEvent(space))
        XCTAssertFalse(focusContainer.ownsKeyEvent(commandPalette))
        XCTAssertFalse(focusContainer.ownsKeyEvent(escape))
        XCTAssertTrue(focusContainer.ownsKeyEvent(plainX))
        focusContainer.keyDown(with: plainX)
        XCTAssertFalse(focusContainer.performKeyEquivalent(with: lyricsToggle))
        XCTAssertFalse(focusContainer.performKeyEquivalent(with: space))
        XCTAssertFalse(focusContainer.performKeyEquivalent(with: commandPalette))
        XCTAssertFalse(focusContainer.performKeyEquivalent(with: escape))
        XCTAssertTrue(focusContainer.performKeyEquivalent(with: plainX))

        focusContainer.setActive(false)
        AppKitTestSupport.settle()
        XCTAssertTrue(
            window.firstResponder === previousResponder,
            "expected restored focus, got \(String(describing: window.firstResponder))"
        )
    }

    /// #438: the sidebar and the queue stay usable next to the lyrics. Clicking a sidebar row
    /// (which also closes the lyrics) or pressing Escape in the queue put the keyboard back on
    /// whatever had it before the lyrics opened, so the arrows stopped moving in the sidebar.
    /// With the keyboard moved out, the lyrics also stop claiming shortcuts, and they never
    /// claim ⌘ shortcuts, which belong to the menu bar (Repeat ⌥⌘R, seeking).
    func testKeyboardMovedOutOfTheLyricsStaysWhereTheUserPutIt() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        let previousResponder = LyricsTestFirstResponderView(frame: NSRect(x: 0, y: 0, width: 100, height: 32))
        let sidebar = LyricsTestFirstResponderView(frame: NSRect(x: 0, y: 40, width: 100, height: 32))
        root.addSubview(previousResponder)
        root.addSubview(sidebar)
        let keymapStore = CommandPaletteKeymapStore(fileURL: makeCommandPaletteTestsTempSettingsURL())
        let focusContainer = LyricsOverlayFocusContainerView(
            content: Text("Lyrics"),
            isActive: false,
            keymapStore: keymapStore
        )
        focusContainer.frame = NSRect(x: 120, y: 0, width: 200, height: 240)
        root.addSubview(focusContainer)
        let window = OffscreenTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = root
        defer {
            focusContainer.deactivate()
            AppKitTestSupport.closeWindowSafely(window)
        }

        XCTAssertTrue(AppKitTestSupport.makeFirstResponder(previousResponder, in: window))
        focusContainer.setActive(true)
        AppKitTestSupport.settle()
        XCTAssertTrue(focusContainer.hasKeyboardFocus)
        XCTAssertFalse(focusContainer.keyboardFocusMovedAway)

        let plainX = keyDown(keyCode: 7, characters: "x", windowNumber: window.windowNumber)
        let repeatShortcut = keyDown(
            keyCode: 15,
            characters: "r",
            modifiers: [.option, .command],
            windowNumber: window.windowNumber
        )
        XCTAssertTrue(focusContainer.performKeyEquivalent(with: plainX))
        XCTAssertFalse(
            focusContainer.performKeyEquivalent(with: repeatShortcut),
            "the lyrics swallowed ⌥⌘R before the menu bar saw it"
        )

        XCTAssertTrue(AppKitTestSupport.makeFirstResponder(sidebar, in: window))
        XCTAssertTrue(focusContainer.keyboardFocusMovedAway)
        XCTAssertFalse(
            focusContainer.performKeyEquivalent(with: plainX),
            "the lyrics claimed a key while the keyboard was in the sidebar"
        )

        focusContainer.setActive(false)
        AppKitTestSupport.settle()
        XCTAssertTrue(
            window.firstResponder === sidebar,
            "closing the lyrics moved the keyboard out of the sidebar to \(String(describing: window.firstResponder))"
        )
    }

    /// #438: opening the lyrics left the keyboard on the invisible container around them, so
    /// the arrow and page keys did nothing until Tab was pressed. The lyrics list now takes
    /// focus once it is laid out. Hosts the real list (`ImmersiveLyricsScrollCore`) with the
    /// same focus request `ImmersiveLyricsView` makes, in the real focus container.
    func testOpeningTheLyricsPutsFocusOnTheLyricsList() throws {
        let box = FocusProbeBox()
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        let previousResponder = LyricsTestFirstResponderView(frame: NSRect(x: 0, y: 0, width: 100, height: 32))
        root.addSubview(previousResponder)
        let focusContainer = LyricsOverlayFocusContainerView(
            content: FocusProbeLyrics(box: box),
            isActive: false,
            keymapStore: CommandPaletteKeymapStore(fileURL: makeCommandPaletteTestsTempSettingsURL())
        )
        focusContainer.frame = root.bounds
        root.addSubview(focusContainer)
        let window = OffscreenTestWindow(
            contentRect: root.bounds,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = root
        defer {
            focusContainer.deactivate()
            AppKitTestSupport.closeWindowSafely(window)
        }

        XCTAssertTrue(AppKitTestSupport.makeFirstResponder(previousResponder, in: window))
        focusContainer.setActive(true)
        // The focus request retries on its own timer (up to 1.35 s in): wait until it is done
        // and its last focus change has reached the view, however late a busy machine runs it,
        // not for a fixed time (#510). The request ends right after it sets focus, one SwiftUI
        // pass before `box.focused` follows, so waiting for the end alone is too early.
        _ = AppKitTestSupport.pumpRunLoop(until: { box.requestFinished && box.focused })
        XCTAssertTrue(box.requestFinished, "the focus request never finished")

        XCTAssertTrue(box.focused, "the lyrics list does not have the keyboard after opening")
        let responder = try XCTUnwrap(window.firstResponder as? NSView, "nothing has the keyboard")
        XCTAssertTrue(responder.isDescendant(of: focusContainer), "focus is outside the lyrics: \(responder)")

        focusContainer.setActive(false)
        AppKitTestSupport.settle()
        XCTAssertTrue(window.firstResponder === previousResponder, "closing the lyrics did not give focus back")
    }

    /// #438: lyrics that finish loading after the user clicked into the sidebar must not take
    /// the keyboard from there.
    func testListFocusIsNotTakenBackAfterTheUserMovedIt() async {
        var focusRequests = 0
        await ImmersiveLyricsView.requestListFocus(
            isFocused: { false },
            movedAway: { true },
            focus: { focusRequests += 1 }
        )
        XCTAssertEqual(focusRequests, 0, "the lyrics took the keyboard back from the sidebar")
    }

    /// #438: without a lyrics list (loading, instrumental, no lyrics) the container has the
    /// keyboard, and Tab must move on to the sidebar, the queue and the player bar next to it.
    func testTabLeavesTheLyricsContainer() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        let sidebar = LyricsTestFirstResponderView(frame: NSRect(x: 0, y: 0, width: 100, height: 32))
        root.addSubview(sidebar)
        let focusContainer = LyricsOverlayFocusContainerView(
            content: Text("Loading"),
            isActive: false,
            keymapStore: CommandPaletteKeymapStore(fileURL: makeCommandPaletteTestsTempSettingsURL())
        )
        focusContainer.frame = NSRect(x: 120, y: 0, width: 200, height: 240)
        root.addSubview(focusContainer)
        focusContainer.nextKeyView = sidebar
        sidebar.nextKeyView = focusContainer
        let window = OffscreenTestWindow(
            contentRect: root.bounds,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = root
        defer {
            focusContainer.deactivate()
            AppKitTestSupport.closeWindowSafely(window)
        }

        focusContainer.setActive(true)
        AppKitTestSupport.settle()
        XCTAssertTrue(window.firstResponder === focusContainer)
        focusContainer.keyDown(with: keyDown(keyCode: 48, characters: "\t", windowNumber: window.windowNumber))
        XCTAssertTrue(
            window.firstResponder === sidebar,
            "Tab stayed in the lyrics: \(String(describing: window.firstResponder))"
        )
    }

    /// #704: the closed lyrics are built in the window, hidden, and followed every skip: at the
    /// full window size their cover, the song's details and Next in Queue were laid out in the
    /// skip's own frame, which pushed Previous and Next a frame late. A song change while they are
    /// closed takes them out of the window before that frame, so it doesn't run them; they catch
    /// up once the songs settle, and opening sooner puts them back at once.
    func testASongChangeDoesNotRunTheClosedLyrics() {
        let song = ClosedLyricsSong()
        let changes = PassthroughSubject<Void, Never>()
        let focusContainer = LyricsOverlayFocusContainerView(
            content: ClosedLyricsProbe(song: song),
            isActive: false,
            keymapStore: CommandPaletteKeymapStore(fileURL: makeCommandPaletteTestsTempSettingsURL())
        )
        var settle: (@MainActor () -> Void)?
        focusContainer.scheduleSettle = { _, work in
            settle = work
            return nil
        }
        focusContainer.followSongChanges(changes.eraseToAnyPublisher())

        let window = OffscreenTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        focusContainer.frame = NSRect(x: 0, y: 0, width: 320, height: 240)
        focusContainer.autoresizingMask = [.width, .height]
        window.contentView = focusContainer
        defer {
            focusContainer.deactivate()
            AppKitTestSupport.closeWindowSafely(window)
        }
        // Built, closed and hidden, as the window holds them a second after it shows.
        focusContainer.isHidden = false
        AppKitTestSupport.settle()
        focusContainer.isHidden = true
        AppKitTestSupport.settle()
        XCTAssertEqual(song.shown, "Song 1")

        // Three skips in a row, each told before the player shows its song.
        for number in 2...4 {
            changes.send()
            song.title = "Song \(number)"
            AppKitTestSupport.settle()
        }
        XCTAssertFalse(focusContainer.lyricsAreInWindow)
        XCTAssertEqual(song.shown, "Song 1", "the skips ran the closed lyrics")

        // The songs settled: the lyrics come back and catch up, out of any skip's frame.
        settle?()
        AppKitTestSupport.settle()
        XCTAssertTrue(focusContainer.lyricsAreInWindow)
        XCTAssertEqual(song.shown, "Song 4")

        // ⌥⌘L before the songs settled puts them back in its own frame.
        changes.send()
        song.title = "Song 5"
        AppKitTestSupport.settle()
        XCTAssertFalse(focusContainer.lyricsAreInWindow)
        focusContainer.setActive(true)
        XCTAssertTrue(focusContainer.lyricsAreInWindow)
        AppKitTestSupport.settle()
        XCTAssertEqual(song.shown, "Song 5")

        // Open, they follow the song as before.
        changes.send()
        song.title = "Song 6"
        AppKitTestSupport.settle()
        XCTAssertTrue(focusContainer.lyricsAreInWindow)
        XCTAssertEqual(song.shown, "Song 6")
    }

    /// A ⌥⌘L right after a skip finds the closed lyrics out of the window and puts them back in
    /// its own frame. Coming back must not start them following the song in that frame: catching
    /// up there is the 20-30 ms that #870 moved to the frame after the open.
    func testOpeningRightAfterASkipStillFollowsTheSongFromTheNextFrame() {
        let seen = LyricsFollowSongSeen()
        let changes = PassthroughSubject<Void, Never>()
        let focusContainer = LyricsOverlayFocusContainerView(
            content: LyricsFollowSongProbe(isShowing: false, seen: seen),
            isActive: false,
            keymapStore: CommandPaletteKeymapStore(fileURL: makeCommandPaletteTestsTempSettingsURL())
        )
        focusContainer.scheduleSettle = { _, _ in nil }
        focusContainer.followSongChanges(changes.eraseToAnyPublisher())

        let window = OffscreenTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        focusContainer.frame = NSRect(x: 0, y: 0, width: 320, height: 240)
        focusContainer.autoresizingMask = [.width, .height]
        window.contentView = focusContainer
        defer {
            focusContainer.deactivate()
            AppKitTestSupport.closeWindowSafely(window)
        }
        focusContainer.isHidden = false
        AppKitTestSupport.settle()
        focusContainer.isHidden = true
        AppKitTestSupport.settle()

        // A skip takes the closed lyrics out of the window.
        changes.send()
        AppKitTestSupport.settle()
        XCTAssertFalse(focusContainer.lyricsAreInWindow)

        // ⌥⌘L before they came back, in the order the representable applies it.
        focusContainer.updateContent(LyricsFollowSongProbe(isShowing: true, seen: seen))
        focusContainer.setActive(true)
        focusContainer.layoutSubtreeIfNeeded()
        XCTAssertEqual(
            seen.last, LyricsFollowSongSeen.State(isShowing: true, follows: false),
            "the lyrics caught up with the song in ⌥⌘L's own frame")
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: {
                focusContainer.layoutSubtreeIfNeeded()
                return seen.last?.follows == true
            }),
            "the open lyrics never followed the song")
    }

    /// While the other service is the one you hear, the closed lyrics show its song, so its skips
    /// take them out of the window too, not only the on-screen player's. Moving the position does
    /// neither.
    func testTheClosedLyricsStepAsideForEitherServicesSongChanges() {
        let api = MockPlaybackAPI()
        let onScreen = PlaybackSessionViewModel(
            provider: SpotifyPlaybackProvider(playbackAPI: api, webCommander: MockWebPlaybackCommander()))
        let other = PlaybackSessionViewModel(
            provider: SpotifyPlaybackProvider(playbackAPI: api, webCommander: MockWebPlaybackCommander()))
        onScreen.otherServicePlayer = other
        func song(_ uri: String, at position: Int = 0) -> PlaybackConnectionState {
            .playing(
                PlaybackNowPlaying(
                    name: uri, artists: [], albumName: nil, albumID: nil, albumArtURL: nil,
                    durationMilliseconds: 200_000, positionMilliseconds: position, uri: uri))
        }
        var changes = 0
        let subscription = LyricsOverlayLayer.songChanges(of: onScreen).sink { changes += 1 }
        defer { subscription.cancel() }
        XCTAssertEqual(changes, 0, "the state it started with counted as a change")

        other.setConnectionState(song("other:1"))
        XCTAssertEqual(changes, 1, "a song change on the service you hear didn't reach the closed lyrics")
        onScreen.setConnectionState(song("own:1"))
        XCTAssertEqual(changes, 2)
        other.setConnectionState(song("other:1", at: 30_000))
        XCTAssertEqual(changes, 2, "moving the position took the closed lyrics out of the window")
    }

    func testLyricsFocusContainerRepresentableLifecycle() {
        let wrapper = LyricsOverlayFocusContainer(
            content: Text("Lyrics"),
            isActive: true,
            keymapStore: CommandPaletteKeymapStore(fileURL: makeCommandPaletteTestsTempSettingsURL())
        )
        let controller = ViewTestHost.host(wrapper, size: CGSize(width: 160, height: 80))
        XCTAssertTrue(controller.view.window?.firstResponder is LyricsOverlayFocusContainerView<Text>)
        ViewTestHost.tearDownAll()
    }

    func testLyricsFocusContainerDismantlesAnActiveView() {
        let keymapStore = CommandPaletteKeymapStore(fileURL: makeCommandPaletteTestsTempSettingsURL())
        let view = LyricsOverlayFocusContainerView(
            content: Text("Lyrics"),
            isActive: true,
            keymapStore: keymapStore
        )

        LyricsOverlayFocusContainer<Text>.dismantleNSView(view, coordinator: ())
    }

    func testDetachingOneSceneLeavesAnotherSceneOverlayAttached() {
        let first = LyricsOverlayController()
        let second = LyricsOverlayController()

        let firstAPI = MockPlaybackAPI()
        let firstPlayback = PlaybackSessionViewModel(
            provider: SpotifyPlaybackProvider(playbackAPI: firstAPI, webCommander: MockWebPlaybackCommander()))
        let firstQueue = QueueViewModel(
            provider: SpotifyPlaybackProvider(playbackAPI: firstAPI),
            playbackSession: firstPlayback,
            pollIntervalNanoseconds: 60_000_000_000
        )
        first.attach(
            playback: firstPlayback,
            queue: firstQueue,
            lyrics: ImmersiveLyricsViewModel { _ in .instrumental },
            navigateToArtist: { _ in },
            navigateToAlbum: { _, _, _ in }
        )

        let secondAPI = MockPlaybackAPI()
        let secondPlayback = PlaybackSessionViewModel(
            provider: SpotifyPlaybackProvider(playbackAPI: secondAPI, webCommander: MockWebPlaybackCommander()))
        let secondQueue = QueueViewModel(
            provider: SpotifyPlaybackProvider(playbackAPI: secondAPI),
            playbackSession: secondPlayback,
            pollIntervalNanoseconds: 60_000_000_000
        )
        second.attach(
            playback: secondPlayback,
            queue: secondQueue,
            lyrics: ImmersiveLyricsViewModel { _ in .instrumental },
            navigateToArtist: { _ in },
            navigateToAlbum: { _, _, _ in }
        )
        first.isPresented = true
        second.isPresented = true

        first.detach()

        XCTAssertFalse(first.isPresented)
        XCTAssertTrue(second.isPresented)
        XCTAssertTrue(second.playbackViewModel === secondPlayback)
        XCTAssertTrue(second.queueViewModel === secondQueue)
        XCTAssertNotNil(second.lyricsModel)
    }

    // MARK: - #644: the current line in the middle as soon as the lyrics open

    /// #644: opening the lyrics while a song played once left them scrolled to the top, the
    /// current line near the bottom, until the next line started. The first scroll ran before
    /// the list and the room above its first line had their real height: a window that opens
    /// small and then takes its size (as the pop-out does, restoring its last frame) shows it.
    /// Hosts the real list on line 30 of 60, opens it, then checks where line 30 sits.
    func testTheLyricsOpenWithTheCurrentLineInTheMiddle() throws {
        try assertOpensCentred(openingSize: CGSize(width: 360, height: 420), finalSize: nil)
    }

    func testTheLyricsOpenCentredWhenTheWindowTakesItsSizeAfterOpening() throws {
        try assertOpensCentred(
            openingSize: CGSize(width: 360, height: 60),
            finalSize: CGSize(width: 360, height: 520)
        )
    }

    func testTheLyricsOpenCentredWhenTheWindowStartsWithNoHeight() throws {
        try assertOpensCentred(
            openingSize: CGSize(width: 360, height: 0),
            finalSize: CGSize(width: 360, height: 420)
        )
    }

    /// #753: closed lyrics stay built (#674), so a list scrolled away from the current line before
    /// it closed would open there again. Opened again, it starts on the current line, as when each
    /// open built it anew.
    func testLyricsScrolledAwayBeforeClosingOpenAgainOnTheCurrentLine() throws {
        defer { ViewTestHost.tearDownAll() }
        let showing = ReopenProbeShowing()
        let size = CGSize(width: 360, height: 420)
        let geometry = ReopenProbeGeometry()
        let controller = ViewTestHost.host(
            ReopenProbeLyrics(showing: showing, geometry: geometry), size: size, measuresLayout: true)
        // In the list: half its height of room before the first line, then the lines.
        let currentLineMidY =
            size.height / 2 + (CGFloat(ReopenProbeLyrics.activeLine) + 0.5) * ReopenProbeLyrics.lineHeight
        // While they open, the lyrics put the current line back in the middle each time the list
        // reports a new height or a new height of its lines. On a busy runner the last report can
        // come after `settle()` returned, and its snap then undid the scroll below (#968). So wait
        // until the list reported its real sizes, after which nothing moves it on its own.
        let finalGeometry = ReopenProbeGeometry.Sizes(
            visible: size.height,
            content: size.height + CGFloat(ReopenProbeLyrics.lineCount) * ReopenProbeLyrics.lineHeight)
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: { geometry.last == finalGeometry }),
            "the lyrics never reported their real size: \(String(describing: geometry.last))")
        AppKitTestSupport.settle()
        let scrollView = try XCTUnwrap(Self.firstScrollView(in: controller.view))
        func isCentred() -> Bool {
            abs(scrollView.contentView.bounds.midY - currentLineMidY) < ReopenProbeLyrics.lineHeight / 2
        }
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: isCentred),
            "the lyrics didn't open on the current line: \(scrollView.contentView.bounds)")

        // Scrolled to the top, far from the current line, then closed.
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        AppKitTestSupport.settle()
        XCTAssertFalse(isCentred(), "scrolling to the top left the current line in the middle")
        showing.isShowing = false
        AppKitTestSupport.settle()
        XCTAssertFalse(isCentred(), "closing alone scrolled the lyrics")

        showing.isShowing = true
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: isCentred),
            "opened again, the lyrics are where they were scrolled before closing: \(scrollView.contentView.bounds)")
    }

    private static func firstScrollView(in view: NSView) -> NSScrollView? {
        if let scrollView = view as? NSScrollView { return scrollView }
        for subview in view.subviews {
            if let found = firstScrollView(in: subview) { return found }
        }
        return nil
    }

    private func assertOpensCentred(
        openingSize: CGSize,
        finalSize: CGSize?,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        defer { ViewTestHost.tearDownAll() }
        let box = CentreProbeBox()
        let controller = ViewTestHost.host(CentreProbeLyrics(box: box), size: openingSize, measuresLayout: true)
        let window = try XCTUnwrap(controller.view.window, file: file, line: line)
        AppKitTestSupport.settle()
        if let finalSize {
            window.setContentSize(finalSize)
            AppKitTestSupport.settle()
        }
        let height = finalSize?.height ?? openingSize.height
        // No motion (reduce motion is on), so once the window has caught up the line is where it
        // stays until the next line starts.
        AppKitTestSupport.settle()
        let centred = box.activeLineMidY.map { abs($0 - box.viewMidY) < CentreProbeLyrics.lineHeight / 2 } ?? false
        XCTAssertEqual(
            box.viewHeight, height, accuracy: 1, "the list is not the window's height", file: file, line: line)
        XCTAssertTrue(
            centred,
            """
            the current line is not in the middle after opening: line at \(String(describing: box.activeLineMidY)), \
            middle at \(box.viewMidY)
            """,
            file: file,
            line: line
        )
    }

}

@MainActor
private final class ClosedLyricsSong: ObservableObject {
    @Published var title = "Song 1"
    /// The title the lyrics' body last ran with.
    var shown: String?
}

/// Stands in for the lyrics: follows the player's song, and notes every time its body runs.
private struct ClosedLyricsProbe: View {
    @ObservedObject var song: ClosedLyricsSong

    var body: some View {
        song.shown = song.title
        return Text(song.title)
    }
}

@MainActor
private final class LyricsTestFirstResponderView: NSView {
    override var acceptsFirstResponder: Bool { true }
}

final class FocusProbeBox {
    var focused = false
    /// The focus request stopped retrying.
    var requestFinished = false
}

/// The real lyrics list with the real focus request `ImmersiveLyricsView` makes on opening.
private struct FocusProbeLyrics: View {
    let box: FocusProbeBox
    @FocusState private var focused: Bool

    var body: some View {
        ImmersiveLyricsScrollCore(activeID: 0, reduceMotion: true, usesLyricsScrollEdgeFade: false) { _ in
            VStack { ForEach(0..<40) { Text("Line \($0)").id($0) } }
        }
        .environment(\.lyricsListFocus, $focused)
        .onChange(of: focused) { _, new in box.focused = new }
        .task {
            await ImmersiveLyricsView.requestListFocus(
                isFocused: { focused },
                movedAway: { false },
                focus: { focused = true }
            )
            box.requestFinished = true
        }
    }
}

final class CentreProbeBox {
    var activeLineMidY: CGFloat?
    var viewMidY: CGFloat = 0
    var viewHeight: CGFloat = 0
}

/// The real lyrics list, opened on line 30 of 60, reporting where that line and the list sit.
private struct CentreProbeLyrics: View {
    static let lineHeight: CGFloat = 32
    static let activeLine = 30
    let box: CentreProbeBox

    /// Lyrics lines differ in height (long lines wrap): the list only guesses the height of the
    /// lines it hasn't drawn yet. The first ones are short, the ones before the current line tall.
    static func height(of index: Int) -> CGFloat {
        index < 10 ? lineHeight : (index == activeLine ? lineHeight : lineHeight * 3)
    }

    var body: some View {
        ImmersiveLyricsScrollCore(activeID: Self.activeLine, reduceMotion: true, usesLyricsScrollEdgeFade: false) { _ in
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(0..<60) { index in
                    Text("Line \(index)")
                        .frame(height: Self.height(of: index))
                        .onGeometryChange(for: CGFloat.self) {
                            $0.frame(in: .global).midY
                        } action: { midY in
                            if index == Self.activeLine { box.activeLineMidY = midY }
                        }
                        .id(index)
                }
            }
            .scrollTargetLayout()
        }
        .onGeometryChange(for: CGRect.self) {
            $0.frame(in: .global)
        } action: { frame in
            box.viewMidY = frame.midY
            box.viewHeight = frame.height
        }
    }
}

/// Opens and closes ``ReopenProbeLyrics`` the way the main window does (#674).
@MainActor
private final class ReopenProbeShowing: ObservableObject {
    @Published var isShowing = true
}

/// The sizes the list in ``ReopenProbeLyrics`` last reported, the same reports that make the
/// lyrics snap to the current line while they open.
@MainActor
private final class ReopenProbeGeometry {
    struct Sizes: Equatable {
        let visible: CGFloat
        let content: CGFloat
    }

    private(set) var last: Sizes?
    func note(_ sizes: Sizes) { last = sizes }
}

/// The real lyrics list on line 30 of 60, kept built while it is closed.
private struct ReopenProbeLyrics: View {
    static let lineHeight: CGFloat = 32
    static let lineCount = 60
    static let activeLine = 30
    @ObservedObject var showing: ReopenProbeShowing
    let geometry: ReopenProbeGeometry

    var body: some View {
        ImmersiveLyricsScrollCore(activeID: Self.activeLine, reduceMotion: true, usesLyricsScrollEdgeFade: false) { _ in
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(0..<Self.lineCount, id: \.self) { index in
                    Text("Line \(index)").frame(height: Self.lineHeight).id(index)
                }
            }
            .scrollTargetLayout()
        }
        .onScrollGeometryChange(for: ReopenProbeGeometry.Sizes.self) {
            .init(visible: $0.containerSize.height, content: $0.contentSize.height)
        } action: { _, sizes in
            geometry.note(sizes)
        }
        .environment(\.lyricsAreShowing, showing.isShowing)
    }
}

/// What ``LyricsFollowSongOnceShown`` handed the lyrics each time they were drawn.
@MainActor
private final class LyricsFollowSongSeen {
    struct State: Equatable {
        let isShowing: Bool
        let follows: Bool
    }

    private(set) var last: State?
    func note(_ state: State) { last = state }
}

private struct LyricsFollowSongProbe: View {
    let isShowing: Bool
    let seen: LyricsFollowSongSeen

    var body: some View {
        LyricsFollowSongReader(isShowing: isShowing, seen: seen)
            .modifier(LyricsFollowSongOnceShown(isShowing: isShowing))
    }
}

private struct LyricsFollowSongReader: View {
    let isShowing: Bool
    let seen: LyricsFollowSongSeen
    @Environment(\.lyricsAreShowing) private var follows

    var body: some View {
        seen.note(.init(isShowing: isShowing, follows: follows))
        return Color.clear
    }
}
