import AppKit
import SwiftUI
import XCTest

@testable import Spotiglass

@MainActor
final class MenuKeyEquivalentTests: XCTestCase {
    private func makeStore() -> CommandPaletteKeymapStore {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpotiglassMenuKeyEquivalent-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("settings.json", isDirectory: false)
        return CommandPaletteKeymapStore(fileURL: url)
    }

    private func makeSettingsStore() -> SpotiglassSettingsStore {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpotiglassMenuLocalization-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("settings.json", isDirectory: false)
        return SpotiglassSettingsStore(fileURL: url)
    }

    private func makeCommands(manager: CommandPaletteManager) -> SpotiglassMenuCommands {
        let scene = SpotiglassSceneHost(commandPaletteManager: manager)
        let registry = SpotiglassSceneRegistry()
        registry.activate(scene)
        return SpotiglassMenuCommands(
            sceneRegistry: registry,
            mainWindowFront: registry.mainWindowFront,
            keymapStore: manager.keymapStore,
            settingsStore: makeSettingsStore(),
            serviceStore: MusicServiceStore(
                storage: InMemoryMusicServiceSelectionStorage(services: [.spotify], active: .spotify)
            ),
            isSignedIn: true
        )
    }

    func testModifierBearingChordBecomesMenuKeyEquivalent() throws {
        let shortcut = try XCTUnwrap(try CommandShortcut(keystroke: "shift-cmd-right").menuKeyboardShortcut)

        XCTAssertEqual(shortcut.key.character, KeyEquivalent.rightArrow.character)
        XCTAssertEqual(shortcut.modifiers, [.command, .shift])
    }

    /// A menu key equivalent is matched before the key reaches the focused view,
    /// so the bare Space binding for Play/Pause must never reach the menu bar.
    func testBareAndShiftOnlyChordsAreRefusedAsMenuKeyEquivalents() throws {
        XCTAssertNil(try CommandShortcut(keystroke: "space").menuKeyboardShortcut)
        XCTAssertNil(try CommandShortcut(keystroke: "shift-return").menuKeyboardShortcut)
        XCTAssertNotNil(try CommandShortcut(keystroke: "ctrl-space").menuKeyboardShortcut)
        XCTAssertNotNil(try CommandShortcut(keystroke: "alt-cmd-q").menuKeyboardShortcut)
    }

    func testDefaultKeymapDrivesTheMenuBarShortcuts() throws {
        let store = makeStore()

        let next = try XCTUnwrap(store.menuShortcut(for: CommandPaletteCommandID.nextTrack))
        XCTAssertEqual(next.key.character, KeyEquivalent.rightArrow.character)
        XCTAssertEqual(next.modifiers, [.command, .shift])

        let queue = try XCTUnwrap(store.menuShortcut(for: CommandPaletteCommandID.toggleQueue))
        XCTAssertEqual(queue.key.character, "q")
        XCTAssertEqual(queue.modifiers, [.command, .option])

        let lyrics = try XCTUnwrap(store.menuShortcut(for: CommandPaletteCommandID.toggleLyrics))
        XCTAssertEqual(lyrics.key.character, "l")
        XCTAssertEqual(lyrics.modifiers, [.command, .option])

        XCTAssertNil(store.menuShortcut(for: CommandPaletteCommandID.togglePlayback))
        XCTAssertNil(store.menuShortcut(for: CommandPaletteCommandID.toggleShuffle))
    }

    /// Rebinding a command in Settings → Keyboard has to move its menu shortcut,
    /// otherwise the menu bar would keep firing the abandoned chord.
    func testRebindingACommandMovesItsMenuShortcut() throws {
        let store = makeStore()
        try store.setBinding(
            commandID: CommandPaletteCommandID.nextTrack,
            shortcut: try CommandShortcut(keystroke: "ctrl-alt-n"),
            replaceConflicting: true
        )

        let rebound = try XCTUnwrap(store.menuShortcut(for: CommandPaletteCommandID.nextTrack))
        XCTAssertEqual(rebound.key.character, "n")
        XCTAssertEqual(rebound.modifiers, [.control, .option])
    }

    func testClearingABindingRemovesTheMenuShortcut() throws {
        let store = makeStore()
        try store.clearBinding(commandID: CommandPaletteCommandID.toggleQueue)

        XCTAssertNil(store.menuShortcut(for: CommandPaletteCommandID.toggleQueue))
    }

    /// The menu bar dispatches through the same manager the palette and the keymap
    /// use, so shuffle and repeat must land on the wired playback closures.
    func testMenuOnlyShuffleAndRepeatDispatchThroughTheManager() {
        let manager = CommandPaletteManager(keymapStore: makeStore())
        var shuffled = 0
        var repeated = 0
        // The closures end the wait themselves, so it ends because they ran.
        let shuffleRan = expectation(description: "the shuffle closure ran")
        let repeatRan = expectation(description: "the repeat closure ran")
        manager.toggleShuffle = {
            shuffled += 1
            shuffleRan.fulfill()
        }
        manager.cycleRepeat = {
            repeated += 1
            repeatRan.fulfill()
        }
        manager.playbackTransportMutationPrerequisite = { true }
        manager.repeatMutationPrerequisite = { true }

        manager.execute(commandID: CommandPaletteCommandID.toggleShuffle)
        manager.execute(commandID: CommandPaletteCommandID.cycleRepeat)

        wait(for: [shuffleRan, repeatRan], timeout: mustHappenTimeout)

        XCTAssertEqual(shuffled, 1)
        XCTAssertEqual(repeated, 1)
    }

    func testMenuKeyEquivalentsAreUniqueAcrossMenuTree() throws {
        AppKitTestSupport.activateAppIfNeeded()
        // The app sets up its menus and AppKit hands it the Services menu on a later turn of the
        // run loop: wait for both, however late that is.
        XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: { NSApp.mainMenu != nil && NSApp.servicesMenu != nil }))
        let menu = try XCTUnwrap(NSApp.mainMenu)
        XCTAssertNotNil(
            NSApp.servicesMenu,
            "The Services menu must be reachable so its system-injected items can be skipped"
        )
        let keyedItems = menuKeyEquivalentItems(in: menu)
        XCTAssertFalse(keyedItems.isEmpty, "Expected the application menu to expose key equivalents")

        let grouped = Dictionary(grouping: keyedItems) { item in
            "\(item.key.lowercased())|\(item.modifiers.rawValue)"
        }
        let duplicates = grouped.values.filter { $0.count > 1 }
        XCTAssertTrue(
            duplicates.isEmpty,
            "Every menu key equivalent must be unique; duplicates: \(duplicates.map { $0.map(\.path) })"
        )
    }

    /// The key monitor finds Shuffle, Repeat and Back by their titles (#730). If one of them were
    /// renamed in the menu and not there, its key would quietly go the slow way again.
    func testTheMenuHasEveryItemTheKeyMonitorRunsItself() throws {
        AppKitTestSupport.activateAppIfNeeded()
        XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: { NSApp.mainMenu != nil }))
        let menu = try XCTUnwrap(NSApp.mainMenu)
        let keyedTitles = Set(
            menuKeyEquivalentItems(in: menu).compactMap { $0.path.components(separatedBy: " > ").last })
        for title in MenuOnlyShortcuts.titles {
            XCTAssertTrue(keyedTitles.contains(title), "no menu item with a shortcut is titled \"\(title)\"")
        }
    }

    /// The key monitor matches the key the item shows, as typed on this Mac's layout. On a Swiss
    /// German layout macOS shows Back as ⌘ö, not ⌘[: if the item kept "[" there, the key you press
    /// would never match and ⌘[ would quietly go the slow way again (#730).
    func testTheKeysTheMenuShowsReachTheKeyMonitorOnThisLayout() throws {
        AppKitTestSupport.activateAppIfNeeded()
        XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: { NSApp.mainMenu != nil }))
        let menu = try XCTUnwrap(NSApp.mainMenu)
        func items(in menu: NSMenu) -> [NSMenuItem] {
            menu.items.flatMap { item in [item] + (item.submenu.map(items) ?? []) }
        }
        for title in MenuOnlyShortcuts.titles {
            let item = try XCTUnwrap(
                items(in: menu).first { $0.title == title && !$0.keyEquivalent.isEmpty },
                "no menu item with a shortcut is titled \"\(title)\""
            )
            let code = try XCTUnwrap(
                InteractionLatencyProbe.keyCode(typing: item.keyEquivalent),
                "no key on this Mac's layout types \"\(item.keyEquivalent)\", the key \(title) shows"
            )
            let event = try XCTUnwrap(
                InteractionLatencyProbe.keyEvent(
                    code: code, item.keyEquivalentModifierMask, arrow: false, keyDown: true
                ))
            XCTAssertTrue(MenuOnlyShortcuts.matches(event, item), "\(title)'s key doesn't reach the key monitor")
        }
    }

    /// The probe's `menu.firstShortcut` step times the first shortcut after launch, where the menu
    /// bar's own key lookup was slow (#862). It pressed ⌥⌘S, which the key monitor runs itself, so
    /// that lookup could get slow again without the probe showing it (#962). The key it presses now
    /// is a menu bar item's that no keymap entry and no `MenuOnlyShortcuts` item takes, so only the
    /// menu bar finds it.
    func testTheProbesFirstShortcutGoesThroughTheMenuBarsOwnLookup() throws {
        AppKitTestSupport.activateAppIfNeeded()
        XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: { NSApp.mainMenu != nil }))
        let menu = try XCTUnwrap(NSApp.mainMenu)
        func items(in menu: NSMenu) -> [NSMenuItem] {
            menu.items.flatMap { item in [item] + (item.submenu.map(items) ?? []) }
        }
        func pressed(_ key: InteractionLatencyProbe.Key, _ modifiers: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(
                InteractionLatencyProbe.keyEvent(
                    code: InteractionLatencyProbe.keyCode(for: key), modifiers, arrow: key.isArrow, keyDown: true))
        }
        let shortcut = InteractionLatencyProbe.seekForward
        let event = try pressed(shortcut.key, shortcut.modifiers)

        let found = items(in: menu).filter { MenuOnlyShortcuts.matches(event, $0) }.map(\.title)
        XCTAssertEqual(found, [SpotiglassL10n.string("menu.playback.seekForward")])
        let runByTheKeyMonitor = found.filter(MenuOnlyShortcuts.titles.contains)
        XCTAssertTrue(runByTheKeyMonitor.isEmpty, "the key monitor runs \(runByTheKeyMonitor) for it")
        let store = makeStore()
        for context: CommandPaletteContext in [.signedIn, .signedOut, .paletteOpen] {
            XCTAssertEqual(store.commandBindings(for: event, context: context).map(\.command), [], "\(context)")
        }

        // What the step pressed before: Shuffle's key, which the key monitor takes.
        let shuffle = try pressed(.s, [.command, .option])
        XCTAssertEqual(
            items(in: menu).filter { MenuOnlyShortcuts.matches(shuffle, $0) }.map(\.title).filter(
                MenuOnlyShortcuts.titles.contains),
            [SpotiglassL10n.string("menu.playback.shuffle")])
    }

    /// At launch the app looks up ⌃⌥⇧⌘F19 in the menu bar, so the first real shortcut doesn't
    /// pay for the first lookup (#862). No item in the real menu bar has it, so it runs nothing.
    func testTheLaunchWarmUpLooksUpAShortcutNoMenuItemHas() throws {
        AppKitTestSupport.activateAppIfNeeded()
        XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: { NSApp.mainMenu != nil }))
        let menu = try XCTUnwrap(NSApp.mainMenu)
        let taken = menuKeyEquivalentItems(in: menu).filter {
            $0.key.unicodeScalars.first?.value == UInt32(NSF19FunctionKey)
                && $0.modifiers == SpotiglassApplicationDelegate.warmUpModifiers
        }
        XCTAssertTrue(taken.isEmpty, "the warm-up shortcut runs \(taken.map(\.path))")
        XCTAssertTrue(SpotiglassApplicationDelegate.warmUpShortcuts(in: menu))
    }

    /// A shortcut someone set to ⌃⌥⇧⌘F19 themselves: the warm-up leaves the menu alone, so the
    /// command doesn't run at launch.
    func testTheLaunchWarmUpNeverRunsAnItemWithItsShortcut() throws {
        final class Target: NSObject {
            var ran = 0
            @objc func run(_ sender: Any?) { ran += 1 }
        }
        let target = Target()
        let item = NSMenuItem(
            title: "Mine", action: #selector(Target.run(_:)),
            keyEquivalent: String(Character(UnicodeScalar(UInt16(NSF19FunctionKey))!)))
        item.keyEquivalentModifierMask = SpotiglassApplicationDelegate.warmUpModifiers
        item.target = target
        let submenu = NSMenu(title: "Sub")
        submenu.addItem(item)
        let menu = NSMenu(title: "Main")
        menu.addItem(withTitle: "Sub", action: nil, keyEquivalent: "").submenu = submenu

        XCTAssertFalse(SpotiglassApplicationDelegate.warmUpShortcuts(in: menu))
        XCTAssertEqual(target.ran, 0)

        // The same key, pressed for real, does run it: the warm-up held back on purpose.
        let press = try XCTUnwrap(
            InteractionLatencyProbe.keyEvent(
                code: UInt16(SpotiglassApplicationDelegate.warmUpKeyCode),
                SpotiglassApplicationDelegate.warmUpModifiers, arrow: false, keyDown: true))
        XCTAssertTrue(menu.performKeyEquivalent(with: press))
        XCTAssertEqual(target.ran, 1)
    }

    /// A warm-up that counts its lookups instead of making them, on a short quiet time.
    @MainActor
    private final class CountedWarmUp {
        var lookups = 0
        lazy var warmUp = MenuBarWarmUp(quietSeconds: 0.05) { [unowned self] in
            self.lookups += 1
            return true
        }
    }

    /// The menu bar changing, as SwiftUI changes it after a command.
    private func changeTheMenuBar() throws {
        let menu = try XCTUnwrap(NSApp.mainMenu)
        NotificationCenter.default.post(name: NSMenu.didChangeItemNotification, object: menu)
    }

    /// Until the first key or click, each time the menu bar settles gets a lookup (#862).
    func testTheWarmUpLooksUpAgainAfterEachMenuChangeUntilTheFirstInput() throws {
        XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: { NSApp.mainMenu != nil }))
        let counted = CountedWarmUp()
        counted.warmUp.start()
        defer { counted.warmUp.stop() }
        XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: { counted.lookups == 1 }))
        try changeTheMenuBar()
        XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: { counted.lookups == 2 }))
        XCTAssertTrue(counted.warmUp.isRunning)
    }

    /// A click while the window appears, before the first lookup: the launch warm-up keeps going,
    /// since the menu bar is still changing then, and the first input after a lookup ends it: from
    /// then on the app is in use.
    func testAClickBeforeTheFirstWarmUpDoesntEndIt() throws {
        XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: { NSApp.mainMenu != nil }))
        let counted = CountedWarmUp()
        counted.warmUp.start()
        defer { counted.warmUp.stop() }
        counted.warmUp.inputArrived()

        XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: { counted.lookups == 1 }))
        XCTAssertTrue(counted.warmUp.isRunning)
        try changeTheMenuBar()
        XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: { counted.lookups == 2 }))
        counted.warmUp.inputArrived()
        XCTAssertTrue(counted.warmUp.isInUse)
    }

    /// A warm-up whose waits the test runs by hand: each lookup it schedules lands in `waiting`
    /// with how long it would wait.
    @MainActor
    private final class SteppedWarmUp {
        var lookups = 0
        var waiting: [(seconds: Double, work: DispatchWorkItem)] = []
        lazy var warmUp = MenuBarWarmUp(
            after: { [unowned self] seconds, work in self.waiting.append((seconds, work)) },
            lookUp: { [unowned self] in
                self.lookups += 1
                return true
            })

        /// The waits not put off since, as the run loop would reach them.
        var live: [(seconds: Double, work: DispatchWorkItem)] { waiting.filter { !$0.work.isCancelled } }

        /// Runs the one wait that's still on, as its time coming would.
        func runTheWait() {
            let live = self.live
            XCTAssertEqual(live.count, 1, "one lookup waiting")
            waiting = []
            live.first?.work.perform()
        }

        /// Past launch: the launch lookup done, then a key or click.
        func pastLaunch() {
            warmUp.start()
            runTheWait()
            warmUp.inputArrived()
        }
    }

    /// After launch, selecting a song turns Pin and Add to Queue on in the menu bar, and the next
    /// shortcut paid for bringing those items up to date: ⌥⌘P pressed 0.35 s after the click took
    /// 53-75 ms (#997). The warm-up used to stop at the first input after a lookup, so nothing
    /// looked up after that change; now the change gets its lookup before such a key comes.
    func testAMenuChangeAfterLaunchGetsALookupBeforeTheNextKey() throws {
        XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: { NSApp.mainMenu != nil }))
        let stepped = SteppedWarmUp()
        defer { stepped.warmUp.stop() }
        stepped.pastLaunch()
        XCTAssertTrue(stepped.warmUp.isInUse)
        XCTAssertEqual(stepped.lookups, 1)

        // The menu bar changing after the click that selected the song.
        try changeTheMenuBar()
        // Well before the probe's key, 0.35 s after the click.
        XCTAssertEqual(stepped.live.map(\.seconds), [MenuBarWarmUp.quietSecondsInUse])
        XCTAssertLessThan(MenuBarWarmUp.quietSecondsInUse, 0.2)
        stepped.runTheWait()
        XCTAssertEqual(stepped.lookups, 2)
        XCTAssertTrue(stepped.warmUp.isRunning)
    }

    /// Once someone uses the app, a key, click, drag or scroll puts off a lookup that's waiting, so
    /// it doesn't run in the middle of a stream of input; it runs once the input stops. Input with no
    /// menu change waiting starts none.
    func testInputPutsOffALookupWhileTheAppIsInUse() throws {
        XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: { NSApp.mainMenu != nil }))
        let stepped = SteppedWarmUp()
        defer { stepped.warmUp.stop() }
        stepped.pastLaunch()
        XCTAssertTrue(stepped.live.isEmpty)
        stepped.warmUp.inputArrived()
        XCTAssertTrue(stepped.live.isEmpty)

        try changeTheMenuBar()
        let first = try XCTUnwrap(stepped.live.first?.work)
        stepped.warmUp.inputArrived()
        XCTAssertTrue(first.isCancelled)
        XCTAssertEqual(stepped.live.count, 1)
        XCTAssertEqual(stepped.lookups, 1)
        stepped.runTheWait()
        XCTAssertEqual(stepped.lookups, 2)

        stepped.warmUp.inputArrived()
        XCTAssertTrue(stepped.live.isEmpty)
    }

    func testRepeatCycleCommandAdvancesThroughAllModes() async {
        let manager = CommandPaletteManager(keymapStore: makeStore())
        manager.playbackTransportMutationPrerequisite = { true }
        manager.repeatMutationPrerequisite = { true }
        var mode = MusicRepeatMode.off

        for expectedMode in [MusicRepeatMode.context, .track, .off] {
            let advanced = expectation(description: "repeat advanced to \(expectedMode.rawValue)")
            manager.cycleRepeat = {
                mode = mode.next
                advanced.fulfill()
            }

            manager.execute(commandID: CommandPaletteCommandID.cycleRepeat)
            await fulfillment(of: [advanced], timeout: mustHappenTimeout)
            XCTAssertEqual(mode, expectedMode)
        }
    }

    func testPlaybackMenuUsesEffectiveToggleReadiness() {
        let manager = CommandPaletteManager(keymapStore: makeStore())
        let commands = makeCommands(manager: manager)
        XCTAssertFalse(commands.isPlaybackToggleEnabled)

        manager.setPlaybackToggleAvailability(true)
        XCTAssertTrue(commands.isPlaybackToggleEnabled)
    }

    func testPlaybackMenuMirrorsLiveShuffleAndRepeatState() {
        let manager = CommandPaletteManager(keymapStore: makeStore())
        let playback = PlaybackSessionViewModel(
            provider: SpotifyPlaybackProvider(playbackAPI: MockPlaybackAPI(), webCommander: MockWebPlaybackCommander()))
        manager.bindPlaybackReadiness(to: playback)
        let commands = makeCommands(manager: manager)

        playback.deviceID = "device-1"
        playback.setConnectionState(.ready(deviceID: "device-1"))
        playback.setTransportStateKnown(true)
        playback.shuffleEnabled = true
        playback.repeatMode = .track

        XCTAssertTrue(commands.isShuffleEnabled)
        XCTAssertEqual(commands.selectedRepeatMode, .track)
        XCTAssertTrue(commands.isPlaybackTransportMutationEnabled)
        XCTAssertTrue(commands.isRepeatMutationEnabled, "one service: Repeat follows the same player")
    }

    func testPlaybackMenuCanSelectSpecificRepeatMode() async {
        let manager = CommandPaletteManager(keymapStore: makeStore())
        manager.playbackTransportMutationPrerequisite = { true }
        manager.repeatMutationPrerequisite = { true }
        let selected = expectation(description: "specific repeat mode selected")
        var selectedMode: MusicRepeatMode?
        manager.setRepeatModeAction = { mode in
            selectedMode = mode
            selected.fulfill()
        }

        manager.requestRepeatMode(.track)
        await fulfillment(of: [selected], timeout: mustHappenTimeout)

        XCTAssertEqual(selectedMode, .track)
    }

    func testPrefetchMenuTitleReflectsInFlightState() {
        let manager = CommandPaletteManager(keymapStore: makeStore())
        let commands = makeCommands(manager: manager)

        XCTAssertEqual(commands.prefetchItemTitle, SpotiglassL10n.string("menu.file.loadAllSongs"))
        manager.setPrefetchProgress(
            PrefetchAllPlaylistsProgress(
                phase: .running, total: 4, completed: 1, skipped: 0, failed: 0
            )
        )
        XCTAssertTrue(commands.isPrefetchInFlight)
        XCTAssertEqual(commands.prefetchItemTitle, SpotiglassL10n.string("menu.file.stopLoadingSongs"))

        manager.setPrefetchProgress(
            PrefetchAllPlaylistsProgress(
                phase: .finished, total: 4, completed: 4, skipped: 0, failed: 0
            )
        )
        XCTAssertFalse(commands.isPrefetchInFlight)
        XCTAssertEqual(commands.prefetchItemTitle, SpotiglassL10n.string("menu.file.loadAllSongs"))
    }

    func testPrefetchProgressSurvivesOpeningAndClosingPalette() {
        let manager = CommandPaletteManager(keymapStore: makeStore())
        let progress = PrefetchAllPlaylistsProgress(
            phase: .running, total: 4, completed: 1, skipped: 0, failed: 0
        )
        manager.setPrefetchProgress(progress)

        manager.viewModel.show()
        XCTAssertEqual(manager.prefetchProgress, progress)
        XCTAssertEqual(manager.viewModel.prefetchProgress, progress)
        manager.viewModel.hide()
        XCTAssertEqual(manager.viewModel.prefetchProgress, progress)
    }

    func testLyricsMenuRequiresCurrentMusicTrack() {
        let manager = CommandPaletteManager(keymapStore: makeStore())
        let playback = PlaybackSessionViewModel(
            provider: SpotifyPlaybackProvider(playbackAPI: MockPlaybackAPI(), webCommander: MockWebPlaybackCommander()))
        manager.bindPlaybackReadiness(to: playback)
        let commands = makeCommands(manager: manager)

        XCTAssertFalse(commands.isLyricsToggleEnabled)
        playback.setConnectionState(
            .playing(
                PlaybackNowPlaying(
                    name: "Episode",
                    artists: ["Host"],
                    albumName: nil,
                    albumID: nil,
                    albumArtURL: nil,
                    durationMilliseconds: 100,
                    positionMilliseconds: 0,
                    uri: "spotify:episode:1"
                )
            ))
        XCTAssertFalse(commands.isLyricsToggleEnabled)

        playback.setConnectionState(
            .playing(
                PlaybackNowPlaying(
                    name: "Song",
                    artists: ["Artist"],
                    albumName: nil,
                    albumID: nil,
                    albumArtURL: nil,
                    durationMilliseconds: 100,
                    positionMilliseconds: 0,
                    uri: "spotify:track:1"
                )
            ))
        XCTAssertTrue(commands.isLyricsToggleEnabled)

        playback.setConnectionState(.ready(deviceID: "device-1"))
        XCTAssertFalse(commands.isLyricsToggleEnabled)
    }

    /// #486: while the lyrics wait for a song that is on its way, the bar has none, and
    /// View › Hide Lyrics (and ⌥⌘L, which goes through the menu) stays enabled.
    func testHideLyricsStaysEnabledWhileTheLyricsShowWithoutASong() {
        let manager = CommandPaletteManager(keymapStore: makeStore())
        let playback = PlaybackSessionViewModel(
            provider: SpotifyPlaybackProvider(playbackAPI: MockPlaybackAPI(), webCommander: MockWebPlaybackCommander()))
        manager.bindPlaybackReadiness(to: playback)
        let scene = SpotiglassSceneHost(commandPaletteManager: manager)
        let registry = SpotiglassSceneRegistry()
        registry.activate(scene)
        let commands = SpotiglassMenuCommands(
            sceneRegistry: registry,
            mainWindowFront: registry.mainWindowFront,
            keymapStore: manager.keymapStore,
            settingsStore: makeSettingsStore(),
            serviceStore: MusicServiceStore(
                storage: InMemoryMusicServiceSelectionStorage(services: [.spotify], active: .spotify)
            ),
            isSignedIn: true
        )

        XCTAssertFalse(commands.isLyricsToggleEnabled, "Show Lyrics with no song in the bar")
        scene.lyricsOverlayController.isPresented = true
        XCTAssertTrue(commands.isLyricsToggleEnabled, "Hide Lyrics is greyed out while the lyrics show")
        scene.lyricsOverlayController.isPresented = false
    }

    /// #438: View › Refresh (⌘R) reloaded the page hidden under the lyrics. It dims while they're open.
    func testRefreshMenuItemDimsWhileLyricsAreOpen() {
        let manager = CommandPaletteManager(keymapStore: makeStore())
        let scene = SpotiglassSceneHost(commandPaletteManager: manager)
        let registry = SpotiglassSceneRegistry()
        registry.activate(scene)
        let commands = SpotiglassMenuCommands(
            sceneRegistry: registry,
            mainWindowFront: registry.mainWindowFront,
            keymapStore: manager.keymapStore,
            settingsStore: makeSettingsStore(),
            serviceStore: MusicServiceStore(
                storage: InMemoryMusicServiceSelectionStorage(services: [.spotify], active: .spotify)
            ),
            isSignedIn: true
        )

        XCTAssertTrue(commands.isRefreshEnabled)
        scene.lyricsOverlayController.isPresented = true
        XCTAssertFalse(commands.isRefreshEnabled, "View › Refresh still reloads the page under the lyrics")
        scene.lyricsOverlayController.isPresented = false
        XCTAssertTrue(commands.isRefreshEnabled)
    }

    /// #438: with the lyrics open, Back (⌘[) and the selection commands (⌥⌘E, ⌥⌘P) acted on
    /// the page under them, which you can't see; the toolbar already hides Back there.
    func testPageCommandsDimWhileLyricsAreOpen() {
        let manager = CommandPaletteManager(keymapStore: makeStore())
        manager.canNavigateBack = true
        manager.canEnqueueTrackSelection = true
        manager.trackSelectionPinState = .pin
        let scene = SpotiglassSceneHost(commandPaletteManager: manager)
        let registry = SpotiglassSceneRegistry()
        registry.activate(scene)
        let commands = SpotiglassMenuCommands(
            sceneRegistry: registry,
            mainWindowFront: registry.mainWindowFront,
            keymapStore: manager.keymapStore,
            settingsStore: makeSettingsStore(),
            serviceStore: MusicServiceStore(
                storage: InMemoryMusicServiceSelectionStorage(services: [.spotify], active: .spotify)
            ),
            isSignedIn: true
        )

        XCTAssertTrue(commands.isBackEnabled)
        XCTAssertTrue(commands.isTrackSelectionEnqueueEnabled)
        XCTAssertTrue(commands.isTrackSelectionPinEnabled)
        scene.lyricsOverlayController.isPresented = true
        XCTAssertFalse(commands.isBackEnabled, "Back still goes back from the page under the lyrics")
        XCTAssertFalse(commands.isTrackSelectionEnqueueEnabled, "Add to Queue still queues rows you can't see")
        XCTAssertFalse(commands.isTrackSelectionPinEnabled, "Pin still pins rows you can't see")
        scene.lyricsOverlayController.isPresented = false
        XCTAssertTrue(commands.isBackEnabled)
        XCTAssertTrue(commands.isTrackSelectionEnqueueEnabled)
        XCTAssertTrue(commands.isTrackSelectionPinEnabled)
    }

    func testLyricsMenuTitleReflectsPresentedState() {
        let manager = CommandPaletteManager(keymapStore: makeStore())
        let scene = SpotiglassSceneHost(commandPaletteManager: manager)
        let registry = SpotiglassSceneRegistry()
        registry.activate(scene)
        let commands = SpotiglassMenuCommands(
            sceneRegistry: registry,
            mainWindowFront: registry.mainWindowFront,
            keymapStore: manager.keymapStore,
            settingsStore: makeSettingsStore(),
            serviceStore: MusicServiceStore(
                storage: InMemoryMusicServiceSelectionStorage(services: [.spotify], active: .spotify)
            ),
            isSignedIn: true
        )

        XCTAssertEqual(commands.lyricsItemTitle, SpotiglassL10n.string("menu.view.showLyrics"))
        scene.lyricsOverlayController.isPresented = true
        XCTAssertEqual(commands.lyricsItemTitle, SpotiglassL10n.string("menu.view.hideLyrics"))
    }

    /// The View menu's Show/Hide Queue item watches the queue flag on its own (#673). The app's
    /// scene no longer reads the flag, so nothing else would bring the menu up to date when the
    /// queue opens or closes: read the title off the real menu bar each time.
    func testViewMenuQueueItemFollowsTheQueueOpeningAndClosing() async throws {
        AppKitTestSupport.activateAppIfNeeded()
        XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: { NSApp.mainMenu != nil }))
        let flag = StoredFlag.queuePanelVisible
        flag.isOn = false
        defer { flag.isOn = false }
        let show = SpotiglassL10n.string("menu.view.showQueue")
        let hide = SpotiglassL10n.string("menu.view.hideQueue")
        func titles() -> Set<String> {
            guard let menu = NSApp.mainMenu else { return [] }
            return Set(Self.allItems(in: menu).map(\.title)).intersection([show, hide])
        }
        for visible in [false, true, false, true, false] {
            flag.isOn = visible
            let expected: Set<String> = [visible ? hide : show]
            let shown = await AppKitTestSupport.settle(until: { titles() == expected })
            XCTAssertTrue(
                shown, "with the queue \(visible ? "open" : "closed") the View menu says \(titles().sorted())")
        }
    }

    /// Every item, each submenu brought up to date the way AppKit does just before it opens.
    private static func allItems(in menu: NSMenu) -> [NSMenuItem] {
        menu.delegate?.menuNeedsUpdate?(menu)
        menu.update()
        return menu.items.flatMap { item in [item] + (item.submenu.map { allItems(in: $0) } ?? []) }
    }

    private struct MenuKeyEquivalentItem {
        let path: String
        let key: String
        let modifiers: NSEvent.ModifierFlags
    }

    private static let systemEditActions: Set<Selector> = [
        NSSelectorFromString("startDictation:"),
        #selector(NSApplication.orderFrontCharacterPalette(_:)),
    ]

    /// Walks the menu tree, skipping the Services submenu. macOS populates that
    /// one from whatever other apps are installed on the running machine, and
    /// those items bring their own key equivalents (Terminal alone contributes
    /// Cmd-A and Cmd-M). They are not ours to deduplicate, and including them
    /// makes this test fail or pass depending on the host, not on the code.
    private func menuKeyEquivalentItems(
        in menu: NSMenu,
        parentPath: String = ""
    ) -> [MenuKeyEquivalentItem] {
        menu.items.flatMap { item in
            guard item.submenu !== NSApp.servicesMenu else { return [MenuKeyEquivalentItem]() }
            // AppKit adds Start Dictation… and Emoji & Symbols to the Edit menu itself, each with a
            // hidden twin; once the menu has been updated (opened, or after a change since #677)
            // the pair share one shortcut. The hidden twin is the system's; the visible item is
            // still checked against the app's own shortcuts.
            if item.isHidden, let action = item.action, Self.systemEditActions.contains(action) { return [] }
            let path = parentPath.isEmpty ? item.title : "\(parentPath) > \(item.title)"
            let current =
                item.keyEquivalent.isEmpty
                ? []
                : [
                    MenuKeyEquivalentItem(
                        path: path,
                        key: item.keyEquivalent,
                        modifiers: item.keyEquivalentModifierMask
                    )
                ]
            let children =
                item.submenu.map {
                    menuKeyEquivalentItems(in: $0, parentPath: path)
                } ?? []
            return current + children
        }
    }

    // MARK: - Help menu (#177)

    /// The default Help item was a silent no-op: the bundle declares no
    /// CFBundleHelpBookName, so choosing it did nothing at all. These are the
    /// destinations that replaced it, and a typo in either one would ship a
    /// Help menu that fails exactly as quietly as the old one did.
    @MainActor
    func testHelpMenuPointsAtRealDestinations() {
        XCTAssertEqual(
            SpotiglassMenuCommands.readmeURL.absoluteString,
            "https://github.com/isaaclins/spotiglass#readme"
        )
        XCTAssertEqual(
            SpotiglassMenuCommands.newIssueURL.absoluteString,
            "https://github.com/isaaclins/spotiglass/issues/new"
        )
        for url in [SpotiglassMenuCommands.readmeURL, SpotiglassMenuCommands.newIssueURL] {
            XCTAssertEqual(url.scheme, "https", "help destinations must not be plain http")
            XCTAssertNotNil(url.host, "a hostless URL opens nothing")
        }
    }

}
