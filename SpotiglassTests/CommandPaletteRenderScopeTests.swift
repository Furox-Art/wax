import Combine
import MusicKit
import SwiftUI
import XCTest

@testable import Spotiglass

/// Opening the palette, closing it and every key typed in it reach only the palette (#671).
/// Before, each of them went from the palette through its manager and the window's scene to the
/// scene registry, so the window's root body and the menu bar's ran again before the palette could
/// show the change: 70-100 ms for ⌘K, esc and each letter in a Release build.
@MainActor
final class CommandPaletteRenderScopeTests: XCTestCase {
    override func tearDown() {
        ViewBodyTally.counts = nil
        ViewTestHost.tearDownAll()
        super.tearDown()
    }

    /// Everything a palette user does: open it, type, move the highlight, clear the field, close it.
    private func useThePalette(_ palette: CommandPaletteViewModel) {
        palette.show()
        palette.query = "m"
        palette.query = "mo"
        palette.selectedIndex = 1
        palette.query = ""
        palette.hide()
    }

    func testUsingThePaletteDoesNotChangeTheSceneOrTheMenuBar() {
        let manager = CommandPaletteManager()
        let scene = SpotiglassSceneHost(commandPaletteManager: manager)
        let registry = SpotiglassSceneRegistry()
        registry.activate(scene)

        var changes: [String: Int] = [:]
        let subscriptions: [AnyCancellable] = [
            manager.objectWillChange.sink { changes["manager", default: 0] += 1 },
            scene.objectWillChange.sink { changes["scene", default: 0] += 1 },
            // The menu bar observes the registry: a change here builds every menu again.
            registry.objectWillChange.sink { changes["menu bar", default: 0] += 1 },
        ]
        defer { for subscription in subscriptions { subscription.cancel() } }

        useThePalette(manager.viewModel)

        XCTAssertEqual(changes, [:], "using the palette told these to redraw")
    }

    /// Hosted on Apple Music's permission screen, which has no text field of its own: a page field
    /// handing focus to the palette writes its text back into what the root observes, and that is
    /// the page's doing, not the palette's.
    func testThePaletteShowsWithoutRunningTheWindowsRootAgain() async throws {
        let services = MusicServiceStore(
            storage: InMemoryMusicServiceSelectionStorage(
                services: [.appleMusic], active: .appleMusic
            ))
        let session = AppleMusicSession(authorization: PermissionDenied())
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
        let controller = ViewTestHost.host(root, size: CGSize(width: 900, height: 640))
        let window = try XCTUnwrap(controller.view.window)
        AppKitTestSupport.activateAppIfNeeded()
        window.makeKeyAndOrderFront(nil)
        await AppKitTestSupport.settle()
        let manager = try XCTUnwrap(registry.activeScene?.commandPaletteManager)
        let field = try XCTUnwrap(
            Self.firstTextField(in: window.contentView, placeholder: Self.fieldPlaceholder),
            "the palette is built with the window"
        )
        XCTAssertFalse(field.isEnabled, "closed, the palette's field can't take focus")
        let fieldHasFocus = {
            guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor else { return false }
            return editor.delegate === field
        }

        let palette = manager.viewModel
        ViewBodyTally.counts = [:]
        palette.show()
        XCTAssertTrue(Self.settle(fieldHasFocus), "the palette's field should have focus once it opens")
        palette.query = "m"
        await AppKitTestSupport.settle()
        palette.selectedIndex = 1
        await AppKitTestSupport.settle()
        palette.hide()
        XCTAssertTrue(Self.settle { !fieldHasFocus() && !field.isEnabled }, "the palette should be closed")
        let counts = ViewBodyTally.counts ?? [:]
        ViewBodyTally.counts = nil

        XCTAssertNil(counts["RootView"], "the window's root ran its body again for the palette: \(counts)")

        // esc and ⌘K right after each other, while the panel still fades out: its field takes
        // focus again, so what you type next goes into it.
        let esc = Self.key(53, "\u{1b}", [], in: window)
        let commandK = Self.key(40, "k", [.command], in: window)
        XCTAssertTrue(manager.handleKeyEvent(commandK), "⌘K should open the palette")
        XCTAssertTrue(Self.settle(fieldHasFocus))
        XCTAssertTrue(manager.handleKeyEvent(esc), "esc should close the palette")
        await AppKitTestSupport.settle(passes: 1)
        XCTAssertTrue(manager.handleKeyEvent(commandK), "⌘K should open the palette again")
        XCTAssertTrue(Self.settle(fieldHasFocus), "the field should have focus when the palette opens again at once")

        // esc and ⌘K handled in the same run-loop turn (both keys queued while the app was busy):
        // the panel never got to close, but esc handed focus back to the page. The field takes it
        // again, or what you type next goes nowhere.
        XCTAssertTrue(manager.handleKeyEvent(esc), "esc should close the palette")
        XCTAssertTrue(manager.handleKeyEvent(commandK), "⌘K should open the palette again")
        XCTAssertTrue(Self.settle(fieldHasFocus), "the field should have focus after esc and ⌘K in one turn")
        XCTAssertTrue(manager.handleKeyEvent(esc), "esc should close the palette")
        XCTAssertTrue(Self.settle { !fieldHasFocus() && !field.isEnabled }, "the palette should be closed")
    }

    /// Esc's frame only hides the panel (#949). Handing focus back to the page inside it laid out
    /// the palette's field resigning and the page's control taking focus in that same frame: esc
    /// took 42-45 ms (checked 50-53) on a Mac mini at a load of 6-9. Focus goes back right after
    /// the frame, and a palette opened again before that keeps it.
    func testEscHandsFocusBackAfterItsFrame() {
        let settings = SpotiglassSettingsStore(fileURL: makeCommandPaletteTestsTempSettingsURL())
        let manager = CommandPaletteManager(keymapStore: CommandPaletteKeymapStore(settingsStore: settings))
        let palette = manager.viewModel
        var remembered = 0
        var restored: [Int] = []
        palette.rememberFocus = {
            remembered += 1
            let opening = remembered
            return { restored.append(opening) }
        }

        palette.show()
        XCTAssertTrue(manager.handleKeyEvent(Self.key(53)), "esc should close the palette")
        XCTAssertEqual(restored, [], "focus moved inside esc's frame")
        XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: { !restored.isEmpty }), "focus never went back")
        XCTAssertEqual(restored, [1])

        // Opened again from the menu bar before focus went back (⌘K hands it back first, below):
        // the palette keeps focus.
        palette.show()
        palette.dismiss()
        palette.show()
        AppKitTestSupport.settle()
        XCTAssertEqual(restored, [1], "focus left the palette that is open again")

        // Its next close goes back to what had focus before the first of them, not to the
        // palette's own field.
        palette.dismiss()
        XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: { restored.count == 2 }), "focus never went back")
        XCTAssertEqual(restored, [1, 2])
        XCTAssertEqual(remembered, 2, "the reopening remembered the palette's own field as the place to go back to")

        // A key queued behind esc (the app was busy) is handled before esc's frame: focus goes back
        // first, so the key reaches the page and not the closed palette's field.
        palette.show()
        palette.dismiss()
        _ = manager.handleKeyEvent(Self.key(0, "a"))
        XCTAssertEqual(restored, [1, 2, 3], "a key after esc went to the closed palette's field")
        AppKitTestSupport.settle()
        XCTAssertEqual(restored, [1, 2, 3], "focus went back twice")

        // ⌘K queued behind esc is such a key: focus is back on the page as the palette reopens, so
        // the reopening remembers the page, not the palette's field.
        palette.show()
        palette.dismiss()
        XCTAssertTrue(manager.handleKeyEvent(Self.key(40, "k", [.command])), "⌘K should open the palette")
        XCTAssertTrue(palette.isPresented)
        XCTAssertEqual(restored, [1, 2, 3, 4], "⌘K reopened the palette before focus went back")
        XCTAssertEqual(remembered, 5, "the reopening didn't remember where focus was")
        palette.hide()
        XCTAssertEqual(restored, [1, 2, 3, 4, 5])

        // A command run from the palette closes it with focus back on the page at once: the command
        // (Show Lyrics, Show all results) moves it on from there in the same turn.
        palette.show()
        palette.hide()
        XCTAssertEqual(restored, [1, 2, 3, 4, 5, 6], "a command's close left focus in the palette's field")
    }

    private static func key(
        _ code: UInt16, _ characters: String = "", _ modifiers: NSEvent.ModifierFlags = [], in window: NSWindow? = nil
    ) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: window?.windowNumber ?? 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
        )!
    }

    /// Runs the main run loop until `done` holds: focus moves a frame or two after the palette's
    /// state changes, and its fade runs on the animation's clock.
    private static func settle(_ done: () -> Bool) -> Bool {
        AppKitTestSupport.pumpRunLoop(until: done)
    }

    private static var fieldPlaceholder: String {
        SpotiglassL10n.format("palette.searchPlaceholder.songs.all", MusicServiceSelection.current.displayName)
    }

    private static func firstTextField(in view: NSView?, placeholder: String) -> NSTextField? {
        guard let view else { return nil }
        if let field = view as? NSTextField, field.placeholderString == placeholder { return field }
        for subview in view.subviews {
            if let found = firstTextField(in: subview, placeholder: placeholder) { return found }
        }
        return nil
    }
}

private struct PermissionDenied: AppleMusicAuthorizing {
    func currentStatus() -> MusicAuthorization.Status { .denied }
    func requestAuthorization() async -> MusicAuthorization.Status { .denied }
    func canPlayCatalogContent() async -> Bool? { false }
}
