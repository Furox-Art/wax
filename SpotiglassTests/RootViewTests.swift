import MusicKit
import SwiftUI
import ViewInspector
import XCTest

@testable import Spotiglass

@MainActor
final class RootViewTests: XCTestCase {
    override func tearDown() {
        ViewTestHost.tearDownAll()
        super.tearDown()
    }

    private func makeRootView(
        auth: AuthViewModel,
        palette: CommandPaletteManager
    ) throws -> some View {
        let playbackHost = SpotiglassPlaybackHost.standIn()
        return RootView(commandPaletteManager: palette, playbackHost: playbackHost)
            .environmentObject(try ViewTestHost.makeSettingsStore())
            .environmentObject(auth)
            .pinnedItemsStore(PinnedItemsStore(cache: InMemoryPinnedItemsCache()))
    }

    func testSignedOutShowsConnectChrome() throws {
        let auth = AuthViewModel(
            settings: SpotifyAuthSettings(defaults: makeEphemeralDefaults()),
            refreshTokenStore: MemoryOnlyRefreshTokenStore(),
            initialState: .signedOut
        )
        auth.clientID = "test-client"
        let palette = CommandPaletteManager()
        let view = try makeRootView(auth: auth, palette: palette)
        ViewTestHost.host(view, size: CGSize(width: 720, height: 520))
        XCTAssertNoThrow(try view.inspect().find(text: "Connect Spotify"))
        XCTAssertFalse(palette.isSignedIn)
    }

    func testOnAppearWiresPaletteManagerCallbacks() throws {
        let auth = AuthViewModel(
            settings: SpotifyAuthSettings(defaults: makeEphemeralDefaults()),
            refreshTokenStore: MemoryOnlyRefreshTokenStore(),
            initialState: .signedOut
        )
        let palette = CommandPaletteManager()
        let view = try makeRootView(auth: auth, palette: palette)
        ViewTestHost.host(view, size: CGSize(width: 400, height: 300))
        _ = view
        XCTAssertNotNil(palette.signOut)
        XCTAssertNotNil(palette.openSettings)
    }

    func testSceneTeardownDetachesOnlyTheCurrentHost() {
        let first = SpotiglassSceneHost(commandPaletteManager: CommandPaletteManager())
        let second = SpotiglassSceneHost(commandPaletteManager: CommandPaletteManager())
        let registry = SpotiglassSceneRegistry()
        registry.activate(first)
        registry.activate(second)
        first.commandPaletteManager.viewModel.show()
        second.commandPaletteManager.viewModel.show()
        first.lyricsOverlayController.isPresented = true
        second.lyricsOverlayController.isPresented = true

        // Closing an inactive scene must not run teardown against it. Its
        // controller is already isolated, and the active scene keeps its state.
        registry.deactivate(first)

        XCTAssertTrue(first.commandPaletteManager.viewModel.isPresented)
        XCTAssertTrue(first.lyricsOverlayController.isPresented)
        XCTAssertTrue(second.commandPaletteManager.viewModel.isPresented)
        XCTAssertTrue(second.lyricsOverlayController.isPresented)
        XCTAssertTrue(registry.activeScene === second)

        // The current host is the only one whose transient state is detached.
        registry.deactivate(second)

        XCTAssertFalse(second.commandPaletteManager.viewModel.isPresented)
        XCTAssertFalse(second.lyricsOverlayController.isPresented)
        XCTAssertNil(registry.activeScene)
    }

    func testSignOutCallbackHidesPaletteBeforeAuthTransition() throws {
        let auth = AuthViewModel(
            settings: SpotifyAuthSettings(defaults: makeEphemeralDefaults()),
            refreshTokenStore: MemoryOnlyRefreshTokenStore(),
            signOutDataCleaner: {},
            artworkCacheClearer: {},
            initialState: .signedOut
        )
        let palette = CommandPaletteManager()
        let view = try makeRootView(auth: auth, palette: palette)
        ViewTestHost.host(view, size: CGSize(width: 400, height: 300))

        palette.viewModel.show()
        palette.viewModel.query = "stale query"
        palette.signOut?()

        XCTAssertFalse(palette.viewModel.isPresented)
        XCTAssertEqual(palette.viewModel.query, "")
    }

    /// Spotify's player starts new music only while Spotify is on screen (#373): the window keeps
    /// the app-wide player's gate in step with the service on screen, from the first frame on.
    func testSpotifyPlayerOnlyStartsMusicInTheSpotifySpace() async throws {
        let services = MusicServiceStore(
            storage: InMemoryMusicServiceSelectionStorage(
                services: [.appleMusic, .spotify], active: .appleMusic
            ))
        let session = AppleMusicSession(authorization: DeniedMusicAuthorization())
        await session.refresh()
        let settings = try ViewTestHost.makeSettingsStore()
        let playbackHost = SpotiglassPlaybackHost.standIn()
        let root = RootView(
            keymapStore: CommandPaletteKeymapStore(settingsStore: settings),
            sceneRegistry: SpotiglassSceneRegistry(),
            playbackHosts: .forTests(spotify: playbackHost),
            serviceStore: services,
            appleMusicSession: session
        )
        .environmentObject(settings)
        .environmentObject(
            AuthViewModel(
                settings: SpotifyAuthSettings(defaults: makeEphemeralDefaults()),
                refreshTokenStore: MemoryOnlyRefreshTokenStore(),
                signOutDataCleaner: {}
            )
        )
        .pinnedItemsStore(PinnedItemsStore(cache: InMemoryPinnedItemsCache()))
        ViewTestHost.host(root)
        // SwiftUI applies each change on a later pass of the run loop, however late (#535).
        XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: { playbackHost.playbackViewModel.refusesNewPlayback }))

        services.activate(.spotify)
        XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: { !playbackHost.playbackViewModel.refusesNewPlayback }))

        services.activate(.appleMusic)
        XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: { playbackHost.playbackViewModel.refusesNewPlayback }))
    }

    /// Spotify's sign-in screen after its session lapsed, with Apple Music added too: Disconnect
    /// takes Spotify out of the service menu and hands the window to Apple Music (#399). On its own,
    /// Spotify keeps Disconnect off.
    func testSignInScreenDisconnectRemovesALapsedSpotify() async throws {
        let services = MusicServiceStore(
            storage: InMemoryMusicServiceSelectionStorage(
                services: [.appleMusic, .spotify], active: .spotify
            ))
        let session = AppleMusicSession(authorization: DeniedMusicAuthorization())
        await session.refresh()
        let settings = try ViewTestHost.makeSettingsStore()
        let root = RootView(
            keymapStore: CommandPaletteKeymapStore(settingsStore: settings),
            sceneRegistry: SpotiglassSceneRegistry(),
            playbackHosts: .forTests(
                spotify: SpotiglassPlaybackHost.standIn()),
            serviceStore: services,
            appleMusicSession: session
        )
        .environmentObject(settings)
        .environmentObject(
            AuthViewModel(
                settings: SpotifyAuthSettings(defaults: makeEphemeralDefaults()),
                refreshTokenStore: MemoryOnlyRefreshTokenStore(),
                signOutDataCleaner: {},
                artworkCacheClearer: {},
                initialState: .signedOut
            )
        )
        .pinnedItemsStore(PinnedItemsStore(cache: InMemoryPinnedItemsCache()))
        ViewTestHost.host(root, size: CGSize(width: 720, height: 520))
        await AppKitTestSupport.settle()

        try root.inspect().find(button: SpotiglassL10n.string("auth.disconnect.button")).tap()
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: { services.services == [.appleMusic] }),
            "Disconnect never took Spotify out"
        )
        await AppKitTestSupport.settle()

        XCTAssertEqual(services.services, [.appleMusic])
        XCTAssertEqual(services.active, .appleMusic)

        let lone = try makeRootView(
            auth: AuthViewModel(
                settings: SpotifyAuthSettings(defaults: makeEphemeralDefaults()),
                refreshTokenStore: MemoryOnlyRefreshTokenStore(),
                initialState: .signedOut
            ),
            palette: CommandPaletteManager()
        )
        ViewTestHost.host(lone, size: CGSize(width: 720, height: 520))
        XCTAssertTrue(try lone.inspect().find(button: SpotiglassL10n.string("auth.disconnect.button")).isDisabled())
    }

    /// Disconnect Spotify in Settings while Apple Music is on screen, then add Spotify again before
    /// the sign-out has finished clearing caches. The saved sign-in is already deleted, so adding
    /// must wait for a fresh sign-in instead of taking the session that is being torn down.
    func testReaddingSpotifyDuringSignOutRequiresFreshSignIn() async throws {
        let cleanupStarted = AsyncSignal()
        let finishCleanup = AsyncSignal()
        let tokens = MemoryOnlyRefreshTokenStore(refreshToken: "old-refresh")
        let auth = AuthViewModel(
            settings: SpotifyAuthSettings(defaults: makeEphemeralDefaults()),
            refreshTokenStore: tokens,
            signOutDataCleaner: {},
            artworkCacheClearer: {
                cleanupStarted.signal()
                await finishCleanup.wait()
            },
            initialState: .signedIn(
                AuthenticatedSession(
                    accessToken: "old-access", tokenType: "Bearer", scope: "", expiresAt: .distantFuture
                ))
        )
        let services = MusicServiceStore(
            storage: InMemoryMusicServiceSelectionStorage(
                services: [.appleMusic], active: .appleMusic
            ))
        let session = AppleMusicSession(authorization: DeniedMusicAuthorization())
        await session.refresh()
        let settings = try ViewTestHost.makeSettingsStore()
        let root = RootView(
            keymapStore: CommandPaletteKeymapStore(settingsStore: settings),
            sceneRegistry: SpotiglassSceneRegistry(),
            playbackHosts: .forTests(
                spotify: SpotiglassPlaybackHost.standIn()),
            serviceStore: services,
            appleMusicSession: session
        )
        .environmentObject(settings)
        .environmentObject(auth)
        .pinnedItemsStore(PinnedItemsStore(cache: InMemoryPinnedItemsCache()))
        let seen = SeenByWindow()
        ViewTestHost.host(WindowUpdateProbe(services: services, auth: auth, seen: seen) { root })

        // Spotify connected from Settings: added without moving the window.
        services.completeAddition(of: .spotify)
        // Settings' Disconnect removes the space, then signs out asynchronously.
        services.signOutRemoving(.spotify)
        let signingOut = Task { await auth.signOut() }
        await cleanupStarted.wait()
        XCTAssertNil(try tokens.loadRefreshToken())
        XCTAssertTrue(auth.isSigningOut)

        services.beginAddition(of: .spotify)
        // The window has run its change handlers for the new addition (#510).
        XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: { seen.pendingAddition == .spotify }))
        XCTAssertEqual(seen.isSigningOut, true, "the window never saw the sign-out start")
        XCTAssertFalse(services.isAdded(.spotify), "Deleted credentials must require a fresh sign-in")
        XCTAssertEqual(services.pendingAddition, .spotify)

        finishCleanup.signal()
        await signingOut.value
        XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: { seen.isSigningOut == false }))
        XCTAssertFalse(auth.isSigningOut)
        XCTAssertFalse(services.isAdded(.spotify))
        XCTAssertEqual(services.pendingAddition, .spotify)
    }

    // MARK: - The palette is modal for VoiceOver (#501)

    /// Opens the palette over `root` and checks that VoiceOver reaches only the palette, then
    /// closes it and checks the page comes back. With `typingInPage`, the page's text field is
    /// being edited when the palette opens and must be again after esc, with the caret where it was
    /// (a field that takes focus selects all its text, so the next key would replace it).
    private func assertPaletteIsModal(
        over root: some View,
        palette paletteOfWindow: () -> CommandPaletteManager?,
        pageElement: String,
        typingInPage: Bool = false,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let controller = ViewTestHost.host(root, size: CGSize(width: 900, height: 640))
        let window = try XCTUnwrap(controller.view.window)
        AppKitTestSupport.activateAppIfNeeded()
        window.makeKeyAndOrderFront(nil)
        let palette = try XCTUnwrap(paletteOfWindow(), file: file, line: line)
        let fieldPlaceholder = SpotiglassL10n.format(
            "palette.searchPlaceholder.songs.all", MusicServiceSelection.current.displayName
        )
        let mentions = { (elements: [String], text: String) in elements.contains { $0.contains(text) } }

        let before = try AppKitTestSupport.settledAccessibilityElements(in: window) { mentions($0, pageElement) }
        XCTAssertTrue(mentions(before, pageElement), "The page should be reachable: \(before)", file: file, line: line)
        var pageField: NSTextField?
        let caret = NSRange(location: 4, length: 0)
        if typingInPage {
            let field = try XCTUnwrap(
                firstTextField(in: controller.view), "The page has no text field", file: file, line: line)
            XCTAssertTrue(AppKitTestSupport.makeFirstResponder(field, in: window), file: file, line: line)
            XCTAssertTrue(isEditing(field, in: window), "The page's field should be focused", file: file, line: line)
            // The caret in the middle of the text: neither where focusing puts it nor select-all.
            field.currentEditor()?.selectedRange = caret
            pageField = field
        }
        let pageFocus = window.firstResponder

        palette.viewModel.show()
        // With the page's field being edited, the palette's field takes the window's field editor
        // over: that is what made handing the editor back focus nothing.
        let paletteHasFocus = { pageField.map { !self.isEditing($0, in: window) } ?? true }
        let open = try AppKitTestSupport.settledAccessibilityElements(in: window) {
            mentions($0, fieldPlaceholder) && !mentions($0, pageElement) && paletteHasFocus()
        }
        XCTAssertTrue(
            paletteHasFocus(), "The palette's field should have focus while it is open", file: file, line: line)
        XCTAssertTrue(
            mentions(open, fieldPlaceholder), "The palette's field should be reachable: \(open)", file: file, line: line
        )
        XCTAssertFalse(
            mentions(open, pageElement),
            "VoiceOver still reaches the page behind the palette: \(open)",
            file: file,
            line: line
        )

        // Esc the way the window gets it: focus goes back after the frame that hides the panel (#949).
        XCTAssertTrue(
            palette.handleKeyEvent(Self.esc(in: window)), "esc should close the palette", file: file, line: line)
        let after = try AppKitTestSupport.settledAccessibilityElements(in: window) {
            mentions($0, pageElement) && !mentions($0, fieldPlaceholder)
        }
        XCTAssertTrue(
            mentions(after, pageElement), "The page should be back after esc: \(after)", file: file, line: line)
        XCTAssertFalse(
            mentions(after, fieldPlaceholder), "The palette should be gone: \(after)", file: file, line: line)
        if let pageField {
            XCTAssertTrue(
                isEditing(pageField, in: window),
                "The page's field should have focus again, not \(String(describing: window.firstResponder))",
                file: file,
                line: line
            )
            XCTAssertEqual(
                pageField.currentEditor()?.selectedRange,
                caret,
                "The caret should be back where it was, not the whole text selected",
                file: file,
                line: line
            )
            try assertEscAndCommandKKeepTheCaret(
                palette: palette, window: window, pageField: pageField, caret: caret, file: file, line: line)
        } else {
            XCTAssertTrue(
                window.firstResponder === pageFocus, "Focus should return to where it was", file: file, line: line)
        }
    }

    /// Esc and ⌘K right after each other, in one turn (both queued while the app was busy) and
    /// while the panel fades out: the palette's field takes focus again, and its own esc still puts
    /// focus and the caret back on the page's field (#949).
    private func assertEscAndCommandKKeepTheCaret(
        palette: CommandPaletteManager,
        window: NSWindow,
        pageField: NSTextField,
        caret: NSRange,
        file: StaticString,
        line: UInt
    ) throws {
        let commandK = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "k", charactersIgnoringModifiers: "k",
                isARepeat: false, keyCode: 40
            ), file: file, line: line)
        let paletteFieldHasFocus = {
            guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor else { return false }
            return editor.delegate !== pageField
        }
        for sameTurn in [true, false] {
            let when = sameTurn ? "in one turn" : "during the fade"
            XCTAssertTrue(palette.handleKeyEvent(commandK), "⌘K should open the palette", file: file, line: line)
            XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: paletteFieldHasFocus), file: file, line: line)
            XCTAssertTrue(palette.handleKeyEvent(Self.esc(in: window)), file: file, line: line)
            if !sameTurn { AppKitTestSupport.settle(passes: 1) }
            XCTAssertTrue(palette.handleKeyEvent(commandK), "⌘K should open the palette again", file: file, line: line)
            XCTAssertTrue(
                AppKitTestSupport.pumpRunLoop(until: paletteFieldHasFocus),
                "The palette's field should have focus after esc and ⌘K \(when)", file: file, line: line)
            XCTAssertTrue(palette.handleKeyEvent(Self.esc(in: window)), file: file, line: line)
            XCTAssertTrue(
                AppKitTestSupport.pumpRunLoop(until: { self.isEditing(pageField, in: window) }),
                "The page's field should have focus again after esc and ⌘K \(when)", file: file, line: line)
            XCTAssertEqual(
                pageField.currentEditor()?.selectedRange, caret,
                "The caret should be back where it was after esc and ⌘K \(when)", file: file, line: line)
        }
    }

    /// A click queued behind esc (the app was busy) is handled before esc's frame. It keeps the
    /// focus it gives: the palette hands its own back first, not after the click (#949).
    func testAClickRightAfterEscKeepsTheFocusItGave() throws {
        let auth = AuthViewModel(
            settings: SpotifyAuthSettings(defaults: makeEphemeralDefaults()),
            refreshTokenStore: MemoryOnlyRefreshTokenStore(),
            initialState: .signedOut
        )
        auth.clientID = "test-client"
        let palette = CommandPaletteManager()
        let controller = ViewTestHost.host(
            try makeRootView(auth: auth, palette: palette), size: CGSize(width: 900, height: 640))
        let window = try XCTUnwrap(controller.view.window)
        AppKitTestSupport.activateAppIfNeeded()
        window.makeKeyAndOrderFront(nil)
        AppKitTestSupport.settle()
        let pageField = try XCTUnwrap(firstTextField(in: controller.view), "The page has no text field")
        // Focus on the window itself before the palette opens, so going back there is visible.
        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertFalse(isEditing(pageField, in: window), "The page's field shouldn't have focus before the click")

        palette.viewModel.show()
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: { window.firstResponder is NSTextView }),
            "The palette's field should have focus while it is open")
        XCTAssertTrue(palette.handleKeyEvent(Self.esc(in: window)), "esc should close the palette")

        // The click, in the same turn as esc: the palette sees it first, then the field takes focus.
        let click = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        XCTAssertNotNil(CommandPaletteEventMonitor.Coordinator.handle(click, with: palette), "the click was swallowed")
        XCTAssertTrue(window.makeFirstResponder(pageField))
        XCTAssertTrue(isEditing(pageField, in: window))

        AppKitTestSupport.settle(passes: 6)
        XCTAssertTrue(
            isEditing(pageField, in: window),
            "Focus went back to where it was before the palette, not \(String(describing: window.firstResponder))"
        )
    }

    private static func esc(in window: NSWindow) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        )!
    }

    private func firstTextField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        for subview in view.subviews {
            if let field = firstTextField(in: subview) { return field }
        }
        return nil
    }

    /// A field being edited hands first responder to the window's field editor.
    private func isEditing(_ field: NSTextField, in window: NSWindow) -> Bool {
        window.firstResponder === field || (window.firstResponder as? NSTextView)?.delegate === field
    }

    /// "Show all results" puts the palette's query into the Search page's field as the palette
    /// closes. The caret the old text had would land mid-word in the new one, so it goes to the end;
    /// on unchanged text it goes back where it was.
    func testFocusReturnKeepsTheCaretOnlyOnTheSameText() throws {
        let field = NSTextField(string: "nig")
        let controller = NSViewController()
        controller.view = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 60))
        controller.view.addSubview(field)
        let window = OffscreenTestWindow(
            contentRect: controller.view.frame, styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentViewController = controller
        defer { AppKitTestSupport.closeWindowSafely(window) }
        XCTAssertTrue(AppKitTestSupport.makeFirstResponder(field, in: window))
        field.currentEditor()?.selectedRange = NSRange(location: 1, length: 0)
        let focus = try XCTUnwrap(CommandPaletteFocusReturn(window: window))
        window.makeFirstResponder(nil)

        focus.restore()
        XCTAssertTrue(isEditing(field, in: window))
        XCTAssertEqual(field.currentEditor()?.selectedRange, NSRange(location: 1, length: 0))

        window.makeFirstResponder(nil)
        field.stringValue = "midnight city"
        focus.restore()
        XCTAssertTrue(isEditing(field, in: window))
        XCTAssertEqual(field.currentEditor()?.selectedRange, NSRange(location: 13, length: 0))
    }

    func testPaletteHidesTheSpotifyPageFromVoiceOver() throws {
        let auth = AuthViewModel(
            settings: SpotifyAuthSettings(defaults: makeEphemeralDefaults()),
            refreshTokenStore: MemoryOnlyRefreshTokenStore(),
            initialState: .signedOut
        )
        auth.clientID = "test-client"
        let palette = CommandPaletteManager()
        try assertPaletteIsModal(
            over: try makeRootView(auth: auth, palette: palette),
            palette: { palette },
            pageElement: SpotiglassL10n.string("auth.clientID.label"),
            typingInPage: true
        )
    }

    func testPaletteHidesTheAppleMusicPageFromVoiceOver() async throws {
        let services = MusicServiceStore(
            storage: InMemoryMusicServiceSelectionStorage(
                services: [.appleMusic], active: .appleMusic
            ))
        let session = AppleMusicSession(authorization: DeniedMusicAuthorization())
        await session.refresh()
        let settings = try ViewTestHost.makeSettingsStore()
        let registry = SpotiglassSceneRegistry()
        let root = RootView(
            keymapStore: CommandPaletteKeymapStore(settingsStore: settings),
            sceneRegistry: registry,
            playbackHosts: .forTests(
                spotify: SpotiglassPlaybackHost.standIn()),
            serviceStore: services,
            appleMusicSession: session
        )
        .environmentObject(settings)
        .environmentObject(
            AuthViewModel(
                settings: SpotifyAuthSettings(defaults: makeEphemeralDefaults()),
                refreshTokenStore: MemoryOnlyRefreshTokenStore(),
                signOutDataCleaner: {}
            )
        )
        .pinnedItemsStore(PinnedItemsStore(cache: InMemoryPinnedItemsCache()))
        try assertPaletteIsModal(
            over: root,
            palette: { registry.activeScene?.commandPaletteManager },
            pageElement: SpotiglassL10n.string("appleMusic.permission.openSettings")
        )
    }
}

/// What the hosted window last rendered.
@MainActor
private final class SeenByWindow {
    var pendingAddition: MusicService?
    var isSigningOut: Bool?
}

/// Wraps a root view and notes each change it renders. SwiftUI runs every `onChange` of one
/// update together, so once the probe saw a change, the root's own handlers for it have run:
/// a test waits for that instead of for a fixed time.
private struct WindowUpdateProbe<Content: View>: View {
    @ObservedObject var services: MusicServiceStore
    @ObservedObject var auth: AuthViewModel
    let seen: SeenByWindow
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .onChange(of: services.pendingAddition, initial: true) { _, new in seen.pendingAddition = new }
            .onChange(of: auth.isSigningOut, initial: true) { _, new in seen.isSigningOut = new }
    }
}

private struct DeniedMusicAuthorization: AppleMusicAuthorizing {
    func currentStatus() -> MusicAuthorization.Status { .denied }
    func requestAuthorization() async -> MusicAuthorization.Status { .denied }
    func canPlayCatalogContent() async -> Bool? { false }
}

private struct GrantedMusicAuthorization: AppleMusicAuthorizing {
    func currentStatus() -> MusicAuthorization.Status { .authorized }
    func requestAuthorization() async -> MusicAuthorization.Status { .authorized }
    func canPlayCatalogContent() async -> Bool? { false }
}

/// Adding a service puts its library on screen before the addition finishes. Finishing it must not
/// clear the pins that library's browser just bound: Apple Music added from "Add a service…" used
/// to show no pins at all, and every pin made before the next switch was never saved.
@MainActor
final class RootViewPinsAfterAddingTests: XCTestCase {
    override func tearDown() {
        ViewTestHost.tearDownAll()
        super.tearDown()
    }

    private func hostRoot(services: MusicServiceStore) async throws -> PinnedItemsStore {
        let cache = InMemoryPinnedItemsCache()
        try cache.savePinnedItems(
            [
                PinnedItem(
                    id: "album:l.saved", kind: .album, title: "Saved Album", subtitle: "A",
                    artworkURL: nil, spotifyURI: nil, isStale: false
                )
            ],
            userID: AppleMusicBrowsingProvider.libraryUserID
        )
        let pinned = PinnedItemsStore(cache: cache)
        let auth = AuthViewModel(
            settings: SpotifyAuthSettings(defaults: makeEphemeralDefaults()),
            refreshTokenStore: MemoryOnlyRefreshTokenStore(),
            signOutDataCleaner: {}
        )
        let session = AppleMusicSession(authorization: GrantedMusicAuthorization())
        await session.refresh()
        let settings = try ViewTestHost.makeSettingsStore()
        let root = RootView(
            keymapStore: CommandPaletteKeymapStore(settingsStore: settings),
            sceneRegistry: SpotiglassSceneRegistry(),
            playbackHosts: .forTests(
                spotify: SpotiglassPlaybackHost.standIn()),
            serviceStore: services,
            appleMusicSession: session
        )
        .environmentObject(settings)
        .environmentObject(auth)
        .pinnedItemsStore(pinned)
        ViewTestHost.host(root, size: CGSize(width: 1100, height: 700))
        return pinned
    }

    /// Lets the window and its tasks run until `done` holds, however long a busy machine takes,
    /// then until what that change queued has run too, so a late overwrite would still show.
    private func settle(until done: () -> Bool) async throws {
        while !done() {
            await AppKitTestSupport.settle(passes: 1)
            try await Task.sleep(for: .milliseconds(10))
        }
        await AppKitTestSupport.settle()
    }

    func testAddingAppleMusicShowsItsPins() async throws {
        let services = MusicServiceStore(
            storage: InMemoryMusicServiceSelectionStorage(services: [.spotify], active: .spotify))
        let pinned = try await hostRoot(services: services)

        services.beginAddition(of: .appleMusic)
        try await settle(until: { pinned.boundUserID != nil })

        XCTAssertTrue(services.isAdded(.appleMusic))
        XCTAssertNil(services.pendingAddition)
        XCTAssertEqual(pinned.boundUserID, AppleMusicBrowsingProvider.libraryUserID)
        XCTAssertEqual(pinned.items.map(\.id), ["album:l.saved"])
    }

    func testPinMadeRightAfterAddingAppleMusicIsKept() async throws {
        let services = MusicServiceStore(
            storage: InMemoryMusicServiceSelectionStorage(services: [.spotify], active: .spotify))
        let pinned = try await hostRoot(services: services)
        services.beginAddition(of: .appleMusic)
        try await settle(until: { pinned.boundUserID != nil })

        pinned.pin(
            PinnedItem(
                id: "album:l.new", kind: .album, title: "Pinned After Adding", subtitle: "B",
                artworkURL: nil, spotifyURI: nil, isStale: false
            ))
        services.activate(.spotify)
        // Switching away clears the pins, so switching back has to load them from disk.
        try await settle(until: { pinned.boundUserID == nil && pinned.items.isEmpty })
        XCTAssertNil(pinned.boundUserID, "switching to Spotify should clear Apple Music's pins")
        services.activate(.appleMusic)
        try await settle(until: { pinned.items.count == 2 })

        XCTAssertEqual(pinned.items.map(\.id), ["album:l.saved", "album:l.new"])
    }
}

extension SpotiglassPlaybackHosts {
    /// View tests: the given player is Spotify's; Apple Music's is made on first use.
    @MainActor
    static func forTests(spotify: SpotiglassPlaybackHost) -> SpotiglassPlaybackHosts {
        SpotiglassPlaybackHosts(spotify: spotify) {
            SpotiglassPlaybackHost(provider: AppleMusicPlaybackProvider())
        }
    }
}

/// Going from a screen without a toolbar (Welcome, Spotify's sign-in) to a library made SwiftUI
/// give the window its first toolbar in the middle of a layout pass. Showing that toolbar grows the
/// window, and AppKit lays out the window's frame view again while it is still being laid out:
/// "It's not legal to call -layoutSubtreeIfNeeded on a view which is already being laid out".
/// AppKit logs that once per process and raises when it can't recover, which crashed the test host
/// in the middle of `testPinMadeRightAfterAddingAppleMusicIsKept` (#515). In the app it is the
/// same window on signing in to Spotify or adding a service.
@MainActor
final class RootViewToolbarLayoutTests: XCTestCase {
    override func tearDown() {
        FrameViewLayoutReentry.stop()
        ViewTestHost.tearDownAll()
        super.tearDown()
    }

    func testSignInScreenToAppleMusicLibraryLaysTheWindowOutOnce() async throws {
        let services = MusicServiceStore(
            storage: InMemoryMusicServiceSelectionStorage(services: [.spotify], active: .spotify))
        let window = try await hostRoot(services: services)
        let toolbar = window.toolbar

        services.beginAddition(of: .appleMusic)
        try await settle(until: { Self.showsLibrary(window) })

        XCTAssertEqual(services.active, .appleMusic)
        XCTAssertTrue(Self.showsLibrary(window), "the library never appeared")
        assertLaidOutOnce(window, keeping: toolbar)
    }

    func testWelcomeToAppleMusicLibraryLaysTheWindowOutOnce() async throws {
        let services = MusicServiceStore(storage: InMemoryMusicServiceSelectionStorage(services: [], active: nil))
        let window = try await hostRoot(services: services)
        let toolbar = window.toolbar

        services.beginAddition(of: .appleMusic)
        try await settle(until: { Self.showsLibrary(window) })

        XCTAssertEqual(services.active, .appleMusic)
        XCTAssertTrue(Self.showsLibrary(window), "the library never appeared")
        assertLaidOutOnce(window, keeping: toolbar)
    }

    /// The other way: disconnecting the last service takes the library's toolbar items away.
    func testAppleMusicLibraryBackToWelcomeLaysTheWindowOutOnce() async throws {
        let services = MusicServiceStore(
            storage: InMemoryMusicServiceSelectionStorage(services: [.appleMusic], active: .appleMusic))
        let window = try await hostRoot(services: services)
        try await settle(until: { Self.showsLibrary(window) })
        XCTAssertTrue(Self.showsLibrary(window), "the library never appeared")
        let toolbar = window.toolbar
        FrameViewLayoutReentry.watch(window)

        services.remove(.appleMusic)
        try await settle(until: { !Self.showsLibrary(window) })

        XCTAssertNil(services.active)
        XCTAssertFalse(Self.showsLibrary(window), "the library's toolbar items stayed")
        assertLaidOutOnce(window, keeping: toolbar)
    }

    private func assertLaidOutOnce(
        _ window: NSWindow,
        keeping toolbar: NSToolbar?,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(
            FrameViewLayoutReentry.reentries, 0,
            "the window's frame view was laid out inside its own layout", file: file, line: line
        )
        XCTAssertNotNil(toolbar, "the window had no toolbar before", file: file, line: line)
        XCTAssertTrue(window.toolbar === toolbar, "the window got another toolbar", file: file, line: line)
        XCTAssertTrue(window.toolbar?.isVisible == true, "the window's toolbar was hidden", file: file, line: line)
    }

    private func hostRoot(services: MusicServiceStore) async throws -> NSWindow {
        let auth = AuthViewModel(
            settings: SpotifyAuthSettings(defaults: makeEphemeralDefaults()),
            refreshTokenStore: MemoryOnlyRefreshTokenStore(),
            signOutDataCleaner: {}
        )
        let session = AppleMusicSession(authorization: GrantedMusicAuthorization())
        await session.refresh()
        let settings = try ViewTestHost.makeSettingsStore()
        let root = RootView(
            keymapStore: CommandPaletteKeymapStore(settingsStore: settings),
            sceneRegistry: SpotiglassSceneRegistry(),
            playbackHosts: .forTests(
                spotify: SpotiglassPlaybackHost.standIn()),
            serviceStore: services,
            appleMusicSession: session
        )
        .environmentObject(settings)
        .environmentObject(auth)
        .pinnedItemsStore(PinnedItemsStore(cache: InMemoryPinnedItemsCache()))
        let controller = ViewTestHost.host(root, size: CGSize(width: 1100, height: 700))
        let window = try XCTUnwrap(controller.view.window)
        FrameViewLayoutReentry.watch(window)
        return window
    }

    /// The library declares its own toolbar items next to the spacer every screen has; Welcome and
    /// the sign-in screen have only that spacer.
    private static func showsLibrary(_ window: NSWindow) -> Bool {
        (window.toolbar?.items.count ?? 0) > 1
    }

    /// Runs the main run loop until `done` holds, however long a busy machine takes (#535). A
    /// switch that never comes runs into the per-test limit.
    private func settle(until done: () -> Bool) async throws {
        while !done() {
            await AppKitTestSupport.settle(passes: 1)
            try await Task.sleep(for: .milliseconds(10))
        }
        // Until what the switch queued has run, so a layout it scheduled for the next display
        // cycle runs while watched.
        await AppKitTestSupport.settle()
    }
}

/// Counts the times AppKit lays out a window's frame view (the root of all its views) while a
/// layout of that window is already running: the call AppKit says is not legal. It wraps
/// `-[NSView layoutSubtreeIfNeeded]`, which a window's own layout pass goes through too, and only
/// looks at the watched window.
@MainActor
private enum FrameViewLayoutReentry {
    private(set) static var reentries = 0
    private static weak var window: NSWindow?
    private static var depth = 0
    private static var installed = false

    static func watch(_ window: NSWindow) {
        installIfNeeded()
        self.window = window
        depth = 0
        reentries = 0
    }

    static func stop() {
        window = nil
        depth = 0
    }

    private static func installIfNeeded() {
        guard !installed, let method = class_getInstanceMethod(NSView.self, #selector(NSView.layoutSubtreeIfNeeded))
        else { return }
        installed = true
        typealias Original = @convention(c) (NSView, Selector) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Original.self)
        let selector = #selector(NSView.layoutSubtreeIfNeeded)
        let wrapped: @convention(block) (NSView) -> Void = { view in
            // The wrapper stays installed for the rest of the run and sees every view in the
            // process; only a main-thread call can be the watched window's.
            guard Thread.isMainThread else {
                original(view, selector)
                return
            }
            MainActor.assumeIsolated {
                guard let window, view.window === window else {
                    original(view, selector)
                    return
                }
                if depth > 0, view === window.contentView?.superview {
                    reentries += 1
                }
                depth += 1
                original(view, selector)
                depth -= 1
            }
        }
        method_setImplementation(method, imp_implementationWithBlock(wrapped))
    }
}
