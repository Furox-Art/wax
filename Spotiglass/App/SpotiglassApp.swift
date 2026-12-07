import SwiftUI

@main
struct SpotiglassApp: App {
    private let sparkleUpdater = SparkleUpdaterController()
    /// Settings lives in a window the app keeps, so ⌘, only has to bring it forward (#676).
    private let settingsWindow = SettingsWindowController()
    /// Keeps the unit-test host in the background (#418); a normal launch is untouched.
    @NSApplicationDelegateAdaptor(SpotiglassApplicationDelegate.self) private var applicationDelegate
    @StateObject private var authViewModel: AuthViewModel
    /// Held, not observed: every settings edit re-ran this body, every scene and the whole menu
    /// bar in the click's frame (#796). Only the language shows here, through ``language``.
    @State private var settingsStore: SpotiglassSettingsStore
    /// The menu titles and the pop-out window's title follow the app language. Only observed,
    /// never read.
    // periphery:ignore
    @ObservedObject private var language = SpotiglassL10n.languageSignal
    /// Main-window palette state lives in each ``SpotiglassSceneHost``; the
    /// keymap store is the shared persisted dependency.
    @StateObject private var keymapStore: CommandPaletteKeymapStore
    @StateObject private var sceneRegistry = SpotiglassSceneRegistry()
    /// Held, not observed: the scene and its menus read nothing from the pins, and a
    /// `@StateObject` here ran this whole body again, menu bar included, on every pin (#797).
    /// The views that show pins observe the store themselves.
    @State private var pinnedStore: PinnedItemsStore
    @StateObject private var equalizerEngine: AudioEqualizerEngine
    /// Whether the playing song is in Liked Songs, for the hearts in the player bar and the pop-out,
    /// shared by every window (#982). `@State`, not `@StateObject`: each like would otherwise run
    /// this whole body again, menu bar included (#797).
    @State private var likedSongsHub: LikedSongsHub
    /// The Spotify Web Playback SDK is account-scoped, so its model, commander
    /// and hidden web view live for the lifetime of the app rather than a
    /// particular WindowGroup scene.
    /// One player per service (#373); Apple Music's is created the first time it's on screen.
    @StateObject private var playbackHosts: SpotiglassPlaybackHosts
    /// Apple Music access is a system permission for the whole app, so one session serves every
    /// window, the menu bar and Settings.
    @StateObject private var appleMusicSession: AppleMusicSession
    /// The added services and the one on screen (#373), shared by every window, the menu bar
    /// and Settings.
    @StateObject private var serviceStore: MusicServiceStore
    /// The language the menu titles and the pop-out window's title are built in.
    private var appLocale: Locale {
        settingsStore.appLocale
    }
    /// The narrowest a window gets with the queue closed.
    static let windowMinWidth: CGFloat = 520
    /// The shortest a window gets.
    static let windowMinHeight: CGFloat = 360

    init() {
        SpotiglassLog.boot()
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        SpotiglassLog.info(.persistence, "Wax launching (version=\(version) build=\(build))")
        if !AppMetadata.isRunningUnitTests {
            // Before anything starts: a copy about to rename itself must not touch the equalizer,
            // the updater or playback, because it quits as soon as the renamed copy is running.
            LegacyBundleRelaunch.relaunchFromRenamedBundleIfNeeded()
            AudioOutputTrace.shared.start()
            // The full log (#734): interactions, hangs. Calls, artwork and the player log themselves.
            InteractionLog.shared.start()
            HangWatch.shared.start(followingAppActivity: true)
        }
        // Under the unit-test host, point the store at a throwaway file so running
        // tests never read, write, or migrate the developer's real settings (#27).
        let store: SpotiglassSettingsStore
        if AppMetadata.isRunningUnitTests {
            store = SpotiglassSettingsStore(
                fileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("SpotiglassTestHost-\(UUID().uuidString)", isDirectory: true)
                    .appendingPathComponent("settings.json", isDirectory: false)
            )
        } else {
            store = SpotiglassSettingsStore()
        }
        let keymapStore = CommandPaletteKeymapStore(settingsStore: store)
        _settingsStore = State(initialValue: store)
        _keymapStore = StateObject(wrappedValue: keymapStore)
        let pinningCache: PinnedItemsCache
        if let diskCache = try? SpotifyLocalCache() {
            pinningCache = diskCache
        } else {
            SpotiglassLog.info(SpotiglassLog.persistence, "Using in-memory pinned-items cache")
            pinningCache = InMemoryPinnedItemsCache()
        }
        _pinnedStore = State(
            initialValue: PinnedItemsStore(cache: pinningCache, aliases: AppleMusicPinAliases()) { pinID in
                AppleMusicArtworkRegistry.shared.url(forItemKey: pinID, size: AppleMusicItemMapping.ArtworkSize.cover)
            })
        let authVM: AuthViewModel
        if AppMetadata.isRunningUnitTests {
            authVM = AuthViewModel(refreshTokenStore: MemoryOnlyRefreshTokenStore())
        } else if ScreenshotMode.isActive {
            authVM = AuthViewModel(
                refreshTokenStore: MemoryOnlyRefreshTokenStore(refreshToken: ScreenshotMode.refreshToken),
                spotifyAccountID: AuthViewModel.liveSpotifyAccountID
            )
        } else {
            authVM = AuthViewModel(spotifyAccountID: AuthViewModel.liveSpotifyAccountID)
        }
        _authViewModel = StateObject(wrappedValue: authVM)
        // Screenshot mode's Apple Music is a stand-in that needs no account (#805).
        let standIn = ScreenshotAppleMusic.isActive
        _appleMusicSession = StateObject(
            wrappedValue: standIn
                ? AppleMusicSession(authorization: ScreenshotAppleMusicAuthorization()) : AppleMusicSession()
        )
        let services = MusicServiceStore.live()
        services.followSpotifySignIn(authVM.$state)
        services.followSpotifyAccountSwitches(authVM.$spotifyAccountSwitches)
        // A reconnect tells the same account by the user ID the pins were bound to, which still
        // works when the old token has run out (#861).
        authVM.knownSpotifyAccountID = { [weak services] in services?.lastPinnedUserID[.spotify] }
        _serviceStore = StateObject(wrappedValue: services)
        let makeAppleMusicCatalog = Self.appleMusicCatalog
        let likedSongs = LikedSongsHub { [weak authVM] service in
            switch service {
            case .spotify:
                guard let authVM else { return nil }
                return SpotifyAPIClient(tokenProvider: authVM, getResponseCache: .shared, scopeProvider: authVM)
            case .appleMusic:
                return makeAppleMusicCatalog()
            }
        }
        likedSongs.followAccounts(
            spotifySession: authVM.$state.map(\.hasSpotifySession),
            spotifyAccountSwitches: authVM.$spotifyAccountSwitches,
            appleMusicAdded: services.$services.combineLatest(services.$pendingAddition)
                .map { added, adding in added.contains(.appleMusic) || adding == .appleMusic }
        )
        _likedSongsHub = State(wrappedValue: likedSongs)

        let equalizer = AudioEqualizerEngine()
        // Screenshot mode never touches the audio driver, so a seeded EQ stays editable on screen.
        if !ScreenshotMode.isActive {
            Self.restoreEqualizerIfEnabled(settingsStore: store, engine: equalizer)
            equalizer.observe(settingsStore: store)
            if !AppMetadata.isRunningUnitTests {
                SpotiglassApplicationDelegate.equalizerEngine = equalizer
                // The output must not stay on the EQ device once nothing drives it (#606).
                NotificationCenter.default.addObserver(
                    forName: NSApplication.willTerminateNotification,
                    object: nil,
                    queue: .main
                ) { _ in
                    MainActor.assumeIsolated { equalizer.releaseOutputForQuit() }
                }
            }
        }
        _equalizerEngine = StateObject(wrappedValue: equalizer)
        // Built lazily (after NSApp exists). Apple Music plays through MusicKit's own player:
        // no Web Playback SDK page, created only once Apple Music is on screen.
        let playbackHosts = SpotiglassPlaybackHosts(
            spotify: SpotiglassPlaybackHost(
                tokenProvider: authVM, catalogTokenProvider: authVM, equalizerEngine: equalizer),
            makeAppleMusic: {
                SpotiglassPlaybackHost(
                    provider: AppleMusicPlaybackProvider(player: standIn ? ScreenshotAppleMusicPlayer() : nil),
                    equalizerEngine: equalizer)
            }
        )
        // Signing out of a service stops its player, even with no window open (#396).
        playbackHosts.follow(addedServices: services.$services)
        playbackHosts.followSpotifySession(authVM.$state)
        playbackHosts.followSpotifyAccountSwitches(authVM.$spotifyAccountSwitches)
        _playbackHosts = StateObject(wrappedValue: playbackHosts)
        SpotiglassL10n.settingsStore = store
    }

    /// Re-engage the EQ only when the persisted master switch was on. The
    /// settings toggle is the source of truth across launches: an off value
    /// leaves the engine stopped. An on value is picked up by the engine's
    /// settings observer, which starts the route off the main actor once the
    /// app is running, so the window comes up first (#604); an unavailable
    /// driver is logged and the persisted switch is reset instead of claiming
    /// the EQ is active.
    private static func restoreEqualizerIfEnabled(
        settingsStore: SpotiglassSettingsStore,
        engine: AudioEqualizerEngine
    ) {
        let equalizerSettings = settingsStore.settings.equalizer
        guard equalizerSettings.enabled else {
            // An earlier failed run may have left the Mac's sound on the EQ
            // device with nothing processing it (#587).
            if !AppMetadata.isRunningUnitTests { engine.releaseStrandedOutput() }
            return
        }
        engine.apply(settings: equalizerSettings)
    }

    /// Where Apple Music's library is read and changed. Screenshot mode's is a stand-in (#805).
    static var appleMusicCatalog: () -> any MusicBrowsingProvider {
        ScreenshotAppleMusic.isActive
            ? { ScreenshotAppleMusicLibrary() } : { AppleMusicBrowsingProvider(catalogMatches: .shared) }
    }

    /// Mirrors the sign-in mapping ``RootView`` uses to gate the palette, so menu
    /// items dim in step with the commands actually being wired up.
    private var isSignedIn: Bool {
        Self.menuIsSignedIn(
            service: serviceStore.active,
            spotifyState: authViewModel.state,
            appleMusicState: appleMusicSession.state
        )
    }

    /// Apple Music can play once the account has a subscription; Spotify always has its player.
    private var hasPlayback: Bool {
        switch serviceStore.active {
        case .spotify: true
        // Apple Music without a subscription can browse but not play.
        case .appleMusic: appleMusicSession.canPlayCatalogContent != false
        case nil: false
        }
    }

    /// Apple Music never signs in to Spotify: its permission is what wires the browser up, so
    /// under Apple Music the menu follows that permission instead of the Spotify session.
    static func menuIsSignedIn(
        service: MusicService?,
        spotifyState: AppConnectionState,
        appleMusicState: AppleMusicSession.State
    ) -> Bool {
        switch service {
        case nil:
            return false
        case .appleMusic:
            return appleMusicState == .authorized
        case .spotify:
            break
        }
        switch spotifyState {
        case .signedIn, .refreshing(.some), .paused, .reconnecting:
            return true
        case .signedOut, .signingIn, .failed, .refreshing(.none):
            return false
        }
    }

    /// What the Settings window shows. Built once, the first time Settings opens.
    private var settingsContent: some View {
        SpotiglassSettingsView(
            keymapStore: keymapStore,
            settingsStore: settingsStore,
            equalizerEngine: equalizerEngine,
            onSignOut: {
                // The account view starts AuthViewModel.signOut() after this
                // synchronous preparation; RootView also clears account-bound
                // stores when the auth state publishes its loss.
                sceneRegistry.resetTransientState()
            },
            onHotkeyRecordingChange: { isRecording in
                sceneRegistry.setHotkeyRecording(isRecording)
            },
            serviceStore: serviceStore,
            appleMusicSession: appleMusicSession,
            updater: sparkleUpdater.updater
        )
        .environmentObject(authViewModel)
        .spotiglassLanguage(settingsStore)
    }

    private var openSettings: OpenWaxSettingsAction {
        OpenWaxSettingsAction { [settingsWindow] in
            settingsWindow.show { settingsContent }
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView(
                keymapStore: keymapStore,
                sceneRegistry: sceneRegistry,
                playbackHosts: playbackHosts,
                serviceStore: serviceStore,
                appleMusicSession: appleMusicSession,
                // Screenshot mode keeps them in memory: its captures go public, so they must
                // never show (or add to) the searches of whoever runs it.
                recentSearches: ScreenshotMode.isActive ? .inMemory() : .userDefaults(.standard),
                appleMusicCatalog: Self.appleMusicCatalog
            )
            .environment(\.likedSongsHub, likedSongsHub)
            .environmentObject(authViewModel)
            .environmentObject(settingsStore)
            .pinnedItemsStore(pinnedStore)
            .environmentObject(playbackHosts.spotify)
            .environment(\.openWaxSettings, openSettings)
            // After the window is on screen, so it doesn't hold up the launch; once built,
            // the first ⌘, only has to show Settings (#676).
            .task {
                await Task.yield()
                settingsWindow.prepare { settingsContent }
            }
            .spotiglassLanguage(settingsStore)
            .modifier(QueuePanelWindowMinSize())
        }
        .windowResizability(.contentMinSize)
        // The unit-test host opens no main window (#418): tests that need a window make their own.
        .defaultLaunchBehavior(AppMetadata.isRunningUnitTests ? .suppressed : .automatic)
        .commands {
            // The system's own Settings… item opens a `Settings` scene, which this app no longer has.
            CommandGroup(replacing: .appSettings) {
                Button(SpotiglassL10n.string("app.menu.settings", locale: appLocale)) {
                    openSettings()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(after: .appInfo) {
                CheckForUpdatesView(updater: sparkleUpdater.updater, locale: appLocale)
                Button(SpotiglassL10n.string("app.menu.openPalette", locale: appLocale)) {
                    sceneRegistry.activeScene?.performMenuCommand(CommandPaletteCommandID.openPalette)
                }
                // The palette belongs to a main window: with none open it has nowhere to show (#439).
                .disabled(sceneRegistry.activeScene == nil)
                // Derived from the keymap like every other menu item, so a
                // rebind moves the chord instead of leaving Command-K alive as
                // a second, undisclosed trigger (#131).
                .keyboardShortcut(
                    keymapStore.menuShortcut(
                        for: CommandPaletteCommandID.openPalette
                    )
                )
            }

            // CommandMenu captures its title when the commands tree is
            // resolved. Keep the language in the tree identity so the menu bar
            // is rebuilt for every supported locale, not just its child labels.
            if appLocale.identifier == AppLanguage.english.rawValue {
                SpotiglassMenuCommands(
                    sceneRegistry: sceneRegistry,
                    mainWindowFront: sceneRegistry.mainWindowFront,
                    keymapStore: keymapStore,
                    settingsStore: settingsStore,
                    serviceStore: serviceStore,
                    isSignedIn: isSignedIn,
                    hasPlayback: hasPlayback
                )
            } else if appLocale.identifier == AppLanguage.spanish.rawValue {
                SpotiglassMenuCommands(
                    sceneRegistry: sceneRegistry,
                    mainWindowFront: sceneRegistry.mainWindowFront,
                    keymapStore: keymapStore,
                    settingsStore: settingsStore,
                    serviceStore: serviceStore,
                    isSignedIn: isSignedIn,
                    hasPlayback: hasPlayback
                )
            } else {
                SpotiglassMenuCommands(
                    sceneRegistry: sceneRegistry,
                    mainWindowFront: sceneRegistry.mainWindowFront,
                    keymapStore: keymapStore,
                    settingsStore: settingsStore,
                    serviceStore: serviceStore,
                    isSignedIn: isSignedIn,
                    hasPlayback: hasPlayback
                )
            }
        }

        // One window, not a group: opening it again brings it forward (#439). It shows the
        // app-scoped players, so closing it never stops the music.
        Window(
            SpotiglassL10n.string("lyrics.popOut.windowTitle", locale: appLocale),
            id: LyricsPopOutWindow.sceneID
        ) {
            LyricsPopOutRoot(playbackHosts: playbackHosts, serviceStore: serviceStore, keymapStore: keymapStore)
                .environmentObject(settingsStore)
                .environment(\.likedSongsHub, likedSongsHub)
                .spotiglassLanguage(settingsStore)
        }
        .windowStyle(.hiddenTitleBar)
        // Its three sizes come from the content (#977), not from dragging an edge.
        .windowResizability(.contentMinSize)
        .defaultSize(LyricsPopOutWindow.defaultSize)
        // Its size and place are remembered by the window itself; it opens when asked, never
        // by itself at launch.
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)
    }
}

/// App-level AppKit hooks that SwiftUI has no scene modifier for.
final class SpotiglassApplicationDelegate: NSObject, NSApplicationDelegate {
    /// Set at launch, so quitting can wait for an equalizer start that is still running (#604).
    @MainActor static weak var equalizerEngine: AudioEqualizerEngine?

    /// Quitting while the equalizer is still starting waits until the start has ended and the
    /// output is off the EQ device, at most 5 s so a start that hangs can't keep Wax open (#604).
    @MainActor
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let engine = Self.equalizerEngine else { return .terminateNow }
        var replied = false
        let reply: @MainActor () -> Void = {
            guard !replied else { return }
            replied = true
            sender.reply(toApplicationShouldTerminate: true)
        }
        guard engine.releaseOutputForQuitAfterRouteChange(reply) else { return .terminateNow }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            MainActor.assumeIsolated { reply() }
        }
        return .terminateLater
    }

    /// Under `make test` the app is only the XCTest host. Several test runs share the Mac with
    /// people using it, so the host must never come to the front or take keyboard focus (#418).
    /// Setting the policy before launch finishes is what stops the launch-time activation.
    func applicationWillFinishLaunching(_ notification: Notification) {
        // Before the first window shows, so it opens in the chosen scheme.
        MainActor.assumeIsolated {
            if let store = SpotiglassL10n.settingsStore {
                AppColorScheme.apply(store.settings.appearance.colorScheme)
            }
        }
        guard AppMetadata.isRunningUnitTests else { return }
        NSApp.setActivationPolicy(.prohibited)
    }

    /// The menu bar looks up a shortcut nobody uses whenever it has settled, so the next real one
    /// is quick: the first after launch (#862) and the first after a selection (#997). Not in the
    /// test host: nothing presses a key there, so it would only add work after every menu change.
    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !AppMetadata.isRunningUnitTests else { return }
        MainActor.assumeIsolated { MenuBarWarmUp.shared.start() }
    }

    /// The shortcut the warm-up looks up: ⌃⌥⇧⌘F19, which no keyboard has a key for unless it
    /// is mapped there on purpose. Code 80 is F19.
    static let warmUpKeyCode: CGKeyCode = 80
    static let warmUpModifiers: NSEvent.ModifierFlags = [.control, .option, .shift, .command]

    /// Looks up the warm-up shortcut in `menu`, the way a key press does, unless an item in it
    /// has that shortcut: then it would run. Returns whether it looked.
    @MainActor
    @discardableResult
    static func warmUpShortcuts(in menu: NSMenu) -> Bool {
        guard let cgEvent = CGEvent(keyboardEventSource: nil, virtualKey: warmUpKeyCode, keyDown: true) else {
            return false
        }
        cgEvent.flags = [.maskControl, .maskAlternate, .maskShift, .maskCommand]
        // Made from a Core Graphics event, as a real press is: SwiftUI's menu items skip a key
        // made with `NSEvent.keyEvent` (#677), and so would the warm-up.
        guard let event = NSEvent(cgEvent: cgEvent), let key = event.charactersIgnoringModifiers, !key.isEmpty,
            !hasItem(in: menu, keyEquivalent: key, modifiers: warmUpModifiers)
        else { return false }
        _ = menu.performKeyEquivalent(with: event)
        return true
    }

    @MainActor
    static func hasItem(in menu: NSMenu, keyEquivalent key: String, modifiers: NSEvent.ModifierFlags) -> Bool {
        menu.items.contains { item in
            (item.keyEquivalent.lowercased() == key.lowercased()
                && item.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask) == modifiers)
                || item.submenu.map { hasItem(in: $0, keyEquivalent: key, modifiers: modifiers) } == true
        }
    }

    /// Clicking the Dock icon with no main window open brings one back. The pop-out lyrics window
    /// counts as a visible window, so with only it open the system would bring nothing back
    /// (#439): open a main window the way File › New Window does.
    @MainActor
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        switch Self.reopenAction(for: sender.windows) {
        case .system:
            return true
        case .restore(let window):
            window.deminiaturize(nil)
        case .newWindow:
            Self.performNewWindow(in: sender.mainMenu)
        }
        return false
    }

    enum ReopenAction: Equatable {
        /// A main window or Settings is open: the system handles the click as before.
        case system
        /// Only the pop-out is open and a main window waits in the Dock: it comes back.
        case restore(NSWindow)
        /// Only the pop-out is open: a new main window, like File › New Window.
        case newWindow
    }

    @MainActor
    static func reopenAction(for windows: [NSWindow]) -> ReopenAction {
        guard onlyThePopOutIsOpen(windows) else { return .system }
        if let minimized = minimizedMainWindow(windows) { return .restore(minimized) }
        return .newWindow
    }

    /// A main window minimised to the Dock, if there is one; never Settings or another window.
    @MainActor
    static func minimizedMainWindow(_ windows: [NSWindow]) -> NSWindow? {
        windows.first { $0.isMiniaturized && SpotiglassMainWindows.contains($0) }
    }

    /// True when the pop-out is the only window that could be a main window: no main window and
    /// no Settings, just the pop-out (menus, tooltips and panels don't count).
    @MainActor
    static func onlyThePopOutIsOpen(_ windows: [NSWindow]) -> Bool {
        let visible = windows.filter { $0.isVisible && $0.canBecomeMain }
        return !visible.isEmpty && visible.allSatisfy { LyricsPopOutWindow.isPopOut($0) }
    }

    /// Runs File › New Window (⌘N), the item SwiftUI adds for the main windows.
    @MainActor
    @discardableResult
    static func performNewWindow(in mainMenu: NSMenu?) -> Bool {
        func find(in menu: NSMenu) -> (NSMenu, Int)? {
            for (index, item) in menu.items.enumerated() {
                if item.keyEquivalent == "n", item.keyEquivalentModifierMask == [.command], item.isEnabled {
                    return (menu, index)
                }
                if let submenu = item.submenu, let found = find(in: submenu) { return found }
            }
            return nil
        }
        guard let mainMenu, let (menu, index) = find(in: mainMenu) else { return false }
        menu.performActionForItem(at: index)
        return true
    }
}

/// Light, Dark or System from Settings, as the appearance of the whole app: every window, sheet
/// and menu takes it from there in one pass, and System leaves it to macOS, so a change in macOS
/// while the app runs is followed by AppKit itself (#557).
@MainActor
enum AppColorScheme {
    static func appearance(for scheme: AppearanceColorScheme) -> NSAppearance? {
        switch scheme {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }

    /// Called by the store whenever its settings change. Only the store the app uses counts
    /// (``SpotiglassL10n/settingsStore``), like the language.
    static func settingsDidChange(in store: SpotiglassSettingsStore) {
        guard SpotiglassL10n.settingsStore === store else { return }
        apply(store.settings.appearance.colorScheme)
    }

    static func apply(_ scheme: AppearanceColorScheme) {
        guard let app = NSApp else { return }
        let target = appearance(for: scheme)
        guard app.appearance?.name != target?.name else { return }
        app.appearance = target
    }
}

/// Sparkle installs an update under the installed filename, so an update from Spotiglass lands in
/// `Spotiglass.app`. That copy renames itself to `Wax.app`, opens the renamed copy and quits.
/// `AppBundleMigration.migrate` waits for the open to answer, so the old copy doesn't go on
/// launching while the new one starts; if the open fails or doesn't answer, the rename is undone
/// and this copy carries on as before.
private enum LegacyBundleRelaunch {
    static func relaunchFromRenamedBundleIfNeeded() {
        guard Bundle.main.bundleIdentifier == "com.isaaclins.spotiglass" else { return }
        let source = Bundle.main.bundleURL
        let loginItems = LegacyLoginItemSnapshot(source: source)
        AppBundleMigration.migrate(
            source: source,
            register: { LSRegisterURL($0 as CFURL, true) },
            relaunch: { destination, completion in
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.createsNewApplicationInstance = true
                configuration.arguments = Array(CommandLine.arguments.dropFirst())
                configuration.environment = ProcessInfo.processInfo.environment
                // AppKit answers on a concurrent queue, so `migrate` can wait on the main thread.
                NSWorkspace.shared.openApplication(at: destination, configuration: configuration) { app, _ in
                    // Refused when it came too late: this copy already rolled back and carries on,
                    // so close the second one.
                    if !completion(app != nil), let app { app.terminate() }
                }
            },
            finish: { destination in
                loginItems.commit(destination: destination)
                exit(EXIT_SUCCESS)
            },
            log: { SpotiglassLog.info(.persistence, $0) }
        )
    }
}

/// A failed move/relaunch leaves the user's original login item untouched.
private final class LegacyLoginItemSnapshot {
    private var snapshot: UnsafeMutableRawPointer?
    init(source: URL) {
        guard source.lastPathComponent == "Spotiglass.app",
            !source.pathComponents.contains("AppTranslocation")
        else { return }
        snapshot = source.path.withCString { WaxCaptureLegacyLoginItems($0) }
    }
    func commit(destination: URL) {
        destination.path.withCString { WaxFinishLegacyLoginItems(snapshot, $0) }
        snapshot = nil
    }
    deinit { WaxFinishLegacyLoginItems(snapshot, nil) }
}

/// The window's minimum size. With the queue open the window keeps room for the detail column
/// and the panel at their minimums, so the panel is never cut off at its edge (#413).
///
/// This modifier is the only thing in the scene that watches the queue flag (the View menu
/// watches it on its own). When ``SpotiglassApp`` read the flag itself, every ⌥⌘Q re-ran the
/// whole scene, the menu bar and each window's root view: about 20 of the toggle's 75 ms (#673).
struct QueuePanelWindowMinSize: ViewModifier {
    @ObservedObject var queuePanel = StoredFlag.queuePanelVisible

    static func minWidth(isQueueVisible: Bool) -> CGFloat {
        isQueueVisible
            ? max(SpotiglassApp.windowMinWidth, SpotiglassDesign.detailAndQueueMinWidth)
            : SpotiglassApp.windowMinWidth
    }

    func body(content: Content) -> some View {
        content.frame(
            minWidth: Self.minWidth(isQueueVisible: queuePanel.isOn),
            minHeight: SpotiglassApp.windowMinHeight
        )
    }
}

/// After the menu bar changes, the first shortcut looked up in it pays for bringing SwiftUI's menu
/// items up to date. Right after launch that took 50 ms of the first shortcut's 70-110 ms, where
/// later lookups take 1 ms, or 25-35 ms right after a command changed the menu (#862), and selecting
/// a song (which turns Pin and Add to Queue on) made the next ⌥⌘P take 53-75 ms instead of 30-44
/// (#997). So each time the menu bar has settled, this looks up a shortcut nothing uses, and that
/// work is done while nobody waits for it.
///
/// From launch until the first key or click it waits for the menu bar to be quiet for 0.3 s, since
/// SwiftUI builds it in several bursts then. After that someone is using the app: it looks up a
/// moment after each change, once neither the menu bar nor a key, click, drag or scroll has come for
/// `quietSecondsInUse`. A selection changes the menu bar about 50 ms after the click, so the lookup
/// lands well before anyone gets a hand to ⌥⌘P, and input puts it off until the input stops. Such a
/// lookup takes 8-15 ms (about 1 ms with nothing to bring up to date). A burst of changes closer
/// together than `quietSecondsInUse` gets one lookup, once the burst is over.
@MainActor
final class MenuBarWarmUp {
    static let shared = MenuBarWarmUp()

    /// How long the menu bar stays unchanged before the launch warm-up runs: SwiftUI changes it in
    /// bursts (several at launch, one after a command), and one lookup after a burst covers it.
    static let quietSeconds = 0.3
    /// Launch is over by then. Media keys and Now Playing don't reach the app as key events, so
    /// someone who only uses those would otherwise stay in the launch warm-up.
    static let longestSeconds = 60.0
    /// Once someone uses the app: how long after the last menu change, key, click or scroll the
    /// lookup runs. Long enough for one burst of changes after a command or a selection, short
    /// enough to be done before the next shortcut someone presses on purpose.
    static let quietSecondsInUse = 0.06

    private let lookUp: @MainActor () -> Bool
    private let after: @MainActor (Double, DispatchWorkItem) -> Void
    private let quietSeconds: Double
    private let quietSecondsInUse: Double
    private let longestSeconds: Double
    private var observers: [NSObjectProtocol] = []
    private var inputMonitor: Any?
    private var pending: DispatchWorkItem?
    private var warming = false
    private var hasLookedUp = false
    private(set) var isRunning = false
    /// Whether launch is over: the first key or click after a lookup, or `longestSeconds`.
    private(set) var isInUse = false

    /// `lookUp` returns whether it looked; the tests count the lookups with it. `after` runs a
    /// lookup that many seconds later; the tests run them by hand.
    init(
        quietSeconds: Double = MenuBarWarmUp.quietSeconds,
        quietSecondsInUse: Double = MenuBarWarmUp.quietSecondsInUse,
        longestSeconds: Double = MenuBarWarmUp.longestSeconds,
        after: @escaping @MainActor (Double, DispatchWorkItem) -> Void = { seconds, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
        },
        lookUp: @escaping @MainActor () -> Bool = {
            NSApp.mainMenu.map { SpotiglassApplicationDelegate.warmUpShortcuts(in: $0) } ?? false
        }
    ) {
        self.after = after
        self.quietSeconds = quietSeconds
        self.quietSecondsInUse = quietSecondsInUse
        self.longestSeconds = longestSeconds
        self.lookUp = lookUp
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        let names: [Notification.Name] = [
            NSMenu.didAddItemNotification, NSMenu.didChangeItemNotification, NSMenu.didRemoveItemNotification,
        ]
        observers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let menu = note.object as? NSMenu
                MainActor.assumeIsolated { self?.menuChanged(menu) }
            }
        }
        inputMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [
                .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged, .rightMouseDragged,
                .otherMouseDragged, .scrollWheel,
            ]
        ) { [weak self] event in
            MainActor.assumeIsolated { self?.inputArrived() }
            return event
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + longestSeconds) { [weak self] in
            MainActor.assumeIsolated { self?.launchEnded() }
        }
        schedule()
    }

    /// A key, click, drag or scroll. The first one after a lookup ends the launch warm-up: from then on
    /// someone is using the app. One that comes before the first lookup (a click while the window
    /// appears) doesn't: one lookup at launch isn't enough while the menu bar is still changing.
    /// Once in use, input puts off a lookup that's waiting, so it doesn't stall a key or a frame of
    /// a drag or scroll that's still coming.
    func inputArrived() {
        if !isInUse, hasLookedUp { launchEnded() }
        if isInUse, pending != nil { schedule() }
    }

    /// The app's warm-up runs for as long as the app does; a test's ends with its test.
    // periphery:ignore - only the test bundle calls it, and the scan doesn't build the tests.
    func stop() {
        isRunning = false
        pending?.cancel()
        pending = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
        inputMonitor = nil
    }

    private func launchEnded() {
        guard isRunning, !isInUse else { return }
        isInUse = true
        // A launch lookup still waiting for its 0.3 s goes now on the shorter wait.
        if pending != nil { schedule() }
    }

    private func menuChanged(_ menu: NSMenu?) {
        // The lookup brings the items up to date, which changes them too.
        guard isRunning, !warming, let menu, Self.isInMenuBar(menu) else { return }
        schedule()
    }

    private func schedule() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isRunning else { return }
                self.pending = nil
                self.warming = true
                let looked = self.lookUp()
                self.warming = false
                self.hasLookedUp = self.hasLookedUp || looked
            }
        }
        pending = work
        after(isInUse ? quietSecondsInUse : quietSeconds, work)
    }

    static func isInMenuBar(_ menu: NSMenu) -> Bool {
        var current: NSMenu? = menu
        while let item = current {
            if item === NSApp.mainMenu { return true }
            current = item.supermenu
        }
        return false
    }
}
