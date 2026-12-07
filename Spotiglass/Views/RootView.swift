import AppKit
import Combine
import SwiftUI

/// Every main window the app has shown, so AppKit-level code (a Dock click) can tell them apart
/// from Settings, the pop-out lyrics window or Sparkle's windows (#439).
@MainActor
enum SpotiglassMainWindows {
    private static let windows = NSHashTable<NSWindow>.weakObjects()

    static func add(_ window: NSWindow) {
        windows.add(window)
    }

    static func contains(_ window: NSWindow) -> Bool {
        windows.contains(window)
    }
}

/// The transient controllers belong to one main-window scene together. Keeping
/// them in this scene host prevents one `WindowGroup` root from replacing or
/// tearing down another root's palette or lyrics state.
@MainActor
final class SpotiglassSceneHost: ObservableObject {
    let commandPaletteManager: CommandPaletteManager
    let lyricsOverlayController: LyricsOverlayController
    /// The main window this scene runs in, set when it becomes key. Show/Hide Sidebar
    /// compares it with the window in front (#436).
    weak var window: NSWindow?
    /// Each service's browser state, kept while another service is on screen, so switching back
    /// shows that library instantly at the place it was left (#373). Dropped when the service's
    /// session ends.
    private var browserViewModels: [MusicService: PlaylistBrowserViewModel] = [:]
    private var browserViewModelAccounts: [MusicService: Int] = [:]

    private var childCancellables: Set<AnyCancellable> = []

    init(commandPaletteManager: CommandPaletteManager) {
        self.commandPaletteManager = commandPaletteManager
        self.lyricsOverlayController = LyricsOverlayController(buildsLyricsAhead: true)

        commandPaletteManager.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &childCancellables)
        // The lyrics opening or closing is not passed on: this host is the root view's state
        // object, so passing it on ran the whole window's views again on every ⌥⌘L (#674). The
        // menus follow the lyrics through ``SpotiglassSceneRegistry``.
    }

    /// Clears all scene-local presentation state and callbacks before the scene
    /// is replaced by signed-out content or is torn down.
    func resetTransientState() {
        commandPaletteManager.detach()
        lyricsOverlayController.detach()
    }

    /// Runs a menu command in this scene. Chosen while the pop-out lyrics window has focus, a
    /// command that changes this window brings it forward first, so nothing changes out of sight
    /// behind the pop-out (#439).
    func performMenuCommand(_ commandID: String, keyWindow: NSWindow? = NSApp.keyWindow) {
        if LyricsPopOutWindow.bringsMainWindowForward(for: commandID, keyWindow: keyWindow) {
            window?.makeKeyAndOrderFront(nil)
        }
        commandPaletteManager.execute(commandID: commandID)
    }

    /// `account` names the sign-in the browser shows: a browser made for another one is replaced,
    /// so a reconnect to another account never shows the library from before (#629).
    func browserViewModel(
        for service: MusicService,
        account: Int = 0,
        make: () -> PlaylistBrowserViewModel
    ) -> PlaylistBrowserViewModel {
        if let existing = browserViewModels[service], browserViewModelAccounts[service, default: 0] == account {
            return existing
        }
        let created = make()
        browserViewModels[service] = created
        browserViewModelAccounts[service] = account
        return created
    }

    /// The browser state for `service` when this scene has shown it, without making one.
    func existingBrowserViewModel(for service: MusicService) -> PlaylistBrowserViewModel? {
        browserViewModels[service]
    }

    func discardBrowserViewModel(for service: MusicService) {
        browserViewModels[service] = nil
    }
}

/// Whether a main window is the key window: false while another window (Settings) is key, when
/// the View menu's Show/Hide Sidebar acts on that window and can't name the browser's sidebar
/// state (#436). Only the View menu reads it, so only the menu
/// observes it: as part of ``SpotiglassSceneRegistry`` every flip re-ran the whole app's scene
/// and menu tree, about 20 ms of each ⌘, (#676).
@MainActor
final class MainWindowFront: ObservableObject {
    @Published fileprivate(set) var isInFront = true
}

/// Tracks the current main-window scene for app-level menu commands. The menu
/// and both transient controllers use this same active-scene policy; the
/// registry never detaches an inactive scene while another scene is alive.
@MainActor
final class SpotiglassSceneRegistry: ObservableObject {
    @Published private(set) var activeScene: SpotiglassSceneHost? = nil
    /// Whether a main window is in front, kept apart from this registry so a flip doesn't re-run
    /// everything that observes the registry (#676).
    let mainWindowFront = MainWindowFront()

    private var scenes: [SpotiglassSceneHost] = []
    private var activeSceneCancellables: Set<AnyCancellable> = []

    /// Registers a live scene without changing which scene owns app-level
    /// commands. The activation probe promotes a scene only when its window is
    /// actually key; the first registered scene is the fallback until then.
    func register(_ scene: SpotiglassSceneHost) {
        if !scenes.contains(where: { $0 === scene }) {
            scenes.append(scene)
        }
        if activeScene == nil {
            setActiveScene(scene)
        }
    }

    /// Marks a scene as the current command host. This is called by the key
    /// window probe and is also useful to callers that explicitly select a
    /// scene (including tests).
    func activate(_ scene: SpotiglassSceneHost) {
        register(scene)
        setActiveScene(scene)
        if !mainWindowFront.isInFront { mainWindowFront.isInFront = true }
    }

    /// A main window stopped being key. Another main window becoming key calls `activate`
    /// right after, so this stays false only while some other window is in front.
    func mainWindowResignedKey() {
        if mainWindowFront.isInFront { mainWindowFront.isInFront = false }
    }

    /// Removes a scene from the live registry. Only the current host is
    /// detached: an inactive scene may disappear without tearing down the
    /// controller that still belongs to another live scene. Playback is
    /// app-scoped and intentionally is not reset here; its single WebKit view
    /// migrates independently to any surviving scene.
    func deactivate(_ scene: SpotiglassSceneHost) {
        let wasCurrentHost = activeScene === scene
        scenes.removeAll { $0 === scene }
        guard wasCurrentHost else { return }
        scene.resetTransientState()
        setActiveScene(scenes.last)
    }

    /// Auth loss can be initiated from the Settings scene, so every live main
    /// window is reset before the shared auth state replaces its browser.
    func resetTransientState() {
        for scene in scenes {
            scene.resetTransientState()
        }
    }

    /// Hotkey recording belongs to the Settings scene, but every main-window
    /// event monitor must yield while it is active.
    func setHotkeyRecording(_ isRecording: Bool) {
        for scene in scenes {
            scene.commandPaletteManager.isRecordingHotkey = isRecording
        }
    }

    private func setActiveScene(_ scene: SpotiglassSceneHost?) {
        if activeScene == nil, scene == nil { return }
        if let activeScene, let scene, activeScene === scene { return }

        activeSceneCancellables = []
        activeScene = scene
        guard let scene else { return }
        // The scene's palette, and the lyrics opening or closing: Show/Hide Lyrics and the items
        // dimmed while they are open (#438) read both.
        for publisher in [scene.objectWillChange, scene.lyricsOverlayController.menuPresentation.objectWillChange] {
            publisher
                .sink { [weak self] _ in
                    self?.forwardAfterThisFrame()
                }
                .store(in: &activeSceneCancellables)
        }
    }

    private var forwardIsScheduled = false

    /// The menu bar and the app's scenes follow the active scene, and rebuilding them is slow. Done
    /// in the frame that shows a change itself, it held that frame back: ⌥⌘S lit the shuffle button
    /// after 65 ms instead of 29 (#677). So they hear of it once, right after that frame is drawn.
    ///
    /// SwiftUI then brings the menu bar's items up to date only when they are next needed, which
    /// was the next shortcut: ⌥⌘S spent 25 ms on that before its action ran. Updating the menus
    /// once SwiftUI has rebuilt them leaves the next shortcut nothing to catch up on.
    private func forwardAfterThisFrame() {
        guard !forwardIsScheduled else { return }
        forwardIsScheduled = true
        MainRunLoop.afterThisFrame { [weak self] in
            guard let self else { return }
            forwardIsScheduled = false
            objectWillChange.send()
            MainRunLoop.afterThisFrame {
                func update(_ menu: NSMenu) {
                    menu.update()
                    for item in menu.items { item.submenu.map(update) }
                }
                NSApp?.mainMenu.map(update)
            }
        }
    }
}

/// A zero-sized AppKit probe makes menu routing follow the key main window,
/// rather than only the last window that happened to appear.
private struct SceneHostActivationView: NSViewRepresentable {
    let activate: (NSWindow) -> Void
    let resignKey: () -> Void

    func makeNSView(context: Context) -> SceneHostActivationProbeView {
        SceneHostActivationProbeView(activate: activate, resignKey: resignKey)
    }

    func updateNSView(_ nsView: SceneHostActivationProbeView, context: Context) {
        nsView.activate = activate
        nsView.resignKey = resignKey
        nsView.observeWindowIfNeeded()
    }
}

private final class SceneHostActivationProbeView: NSView {
    var activate: (NSWindow) -> Void
    var resignKey: () -> Void
    private weak var observedWindow: NSWindow?
    private var keyWindowObserver: NSObjectProtocol?
    private var resignKeyObserver: NSObjectProtocol?

    init(activate: @escaping (NSWindow) -> Void, resignKey: @escaping () -> Void) {
        self.activate = activate
        self.resignKey = resignKey
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observeWindowIfNeeded()
    }

    func observeWindowIfNeeded() {
        guard window !== observedWindow else { return }
        stopObservingWindow()
        guard let window else { return }

        observedWindow = window
        // Recorded as soon as it has a window, key or not: one restored minimised at launch
        // never becomes key, and a Dock click must still find it (#439).
        SpotiglassMainWindows.add(window)
        if window.isKeyWindow {
            activate(window)
        }
        keyWindowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: window,
            queue: .main
        ) { [weak self, weak window] _ in
            guard let window else { return }
            self?.activate(window)
        }
        resignKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            self?.resignKey()
        }
    }

    override func removeFromSuperview() {
        stopObservingWindow()
        super.removeFromSuperview()
    }

    deinit {
        stopObservingWindow()
    }

    private func stopObservingWindow() {
        if let keyWindowObserver {
            NotificationCenter.default.removeObserver(keyWindowObserver)
        }
        if let resignKeyObserver {
            NotificationCenter.default.removeObserver(resignKeyObserver)
        }
        keyWindowObserver = nil
        resignKeyObserver = nil
        observedWindow = nil
    }
}

/// Keeps a window's scene host as long as the window, without watching it. The scene host passes
/// on every change of the command palette manager, so the menu bar can follow shuffle, repeat and
/// whether Back is enabled. As the root view's own `@StateObject`, each of those changes also ran
/// the root view's body, and with it the whole browser's, in the frame that showed the change:
/// ⌥⌘S took 20 ms to draw where ⌘→ took 5 (#730). The root view reads nothing from the manager;
/// the views that show its state observe it themselves.
@MainActor
private final class SceneHostOwner: ObservableObject {
    let host: SpotiglassSceneHost

    init(_ host: SpotiglassSceneHost) {
        self.host = host
    }
}

@MainActor
struct RootView: View {
    @EnvironmentObject private var viewModel: AuthViewModel
    /// Not observed: the root acts on the pins but shows none of them, and observing them
    /// rendered the whole window on every pin (#797).
    @Environment(\.pinnedItemsStoreReference) private var pinnedStoreReference
    /// Owned for the window's life but not observed: see ``SceneHostOwner``.
    @StateObject private var sceneHostOwner: SceneHostOwner
    /// Counts the times a paused Spotify sign-in came back, so the library reloads what failed
    /// meanwhile (#593).
    @State private var spotifySignInResumptions = 0
    private let sceneRegistry: SpotiglassSceneRegistry?
    /// The app-scoped players, one per service (#373); Spotify's owns the single Web Playback SDK host.
    private let playbackHosts: SpotiglassPlaybackHosts
    /// The added services and the one on screen, app-wide (#373).
    @ObservedObject private var serviceStore: MusicServiceStore
    /// Apple Music permission state, shared app-wide with the menu bar and Settings.
    @ObservedObject private var appleMusicSession: AppleMusicSession
    /// Where Apple Music's library and catalog are read from: MusicKit, or a stand-in in tests.
    private let appleMusicCatalog: () -> any MusicBrowsingProvider
    @Environment(\.openWaxSettings) private var openSettingsAction
    @Environment(\.openWindow) private var openWindowAction
    /// The app-wide Liked Songs state the hearts show (#982). `nil` in previews and tests.
    @Environment(\.likedSongsHub) private var likedSongsHub

    private var sceneHost: SpotiglassSceneHost {
        sceneHostOwner.host
    }

    private var commandPaletteManager: CommandPaletteManager {
        sceneHost.commandPaletteManager
    }

    private var pinnedStore: PinnedItemsStore {
        guard let pinnedStoreReference else {
            preconditionFailure("RootView needs .pinnedItemsStore(_:) above it")
        }
        return pinnedStoreReference
    }

    private var lyricsOverlayController: LyricsOverlayController {
        sceneHost.lyricsOverlayController
    }

    /// Standalone host (previews and view tests): no registry, so this scene
    /// always considers itself current.
    init(
        commandPaletteManager: CommandPaletteManager,
        playbackHost: SpotiglassPlaybackHost
    ) {
        _sceneHostOwner = StateObject(
            wrappedValue: SceneHostOwner(SpotiglassSceneHost(commandPaletteManager: commandPaletteManager)))
        sceneRegistry = nil
        playbackHosts = Self.hosts(spotify: playbackHost)
        _serviceStore = ObservedObject(
            wrappedValue: MusicServiceStore(
                storage: InMemoryMusicServiceSelectionStorage(services: [.spotify], active: .spotify)
            ))
        _appleMusicSession = ObservedObject(wrappedValue: AppleMusicSession())
        appleMusicCatalog = { AppleMusicBrowsingProvider(catalogMatches: .shared) }
    }

    init(
        keymapStore: CommandPaletteKeymapStore,
        sceneRegistry: SpotiglassSceneRegistry,
        playbackHosts: SpotiglassPlaybackHosts,
        serviceStore: MusicServiceStore,
        appleMusicSession: AppleMusicSession,
        recentSearches: CommandPaletteRecentSearches = .inMemory(),
        appleMusicCatalog: @escaping () -> any MusicBrowsingProvider = {
            AppleMusicBrowsingProvider(catalogMatches: .shared)
        }
    ) {
        _sceneHostOwner = StateObject(
            wrappedValue: SceneHostOwner(
                SpotiglassSceneHost(
                    commandPaletteManager: CommandPaletteManager(
                        keymapStore: keymapStore, recentSearches: recentSearches)
                ))
        )
        self.sceneRegistry = sceneRegistry
        self.playbackHosts = playbackHosts
        _serviceStore = ObservedObject(wrappedValue: serviceStore)
        _appleMusicSession = ObservedObject(wrappedValue: appleMusicSession)
        self.appleMusicCatalog = appleMusicCatalog
    }

    private static func hosts(spotify: SpotiglassPlaybackHost) -> SpotiglassPlaybackHosts {
        SpotiglassPlaybackHosts(spotify: spotify) {
            SpotiglassPlaybackHost(provider: AppleMusicPlaybackProvider())
        }
    }

    /// Clears all scene-local state before the shared auth state can replace a
    /// browser. Settings and the welcome screen use this preparation callback
    /// before invoking `AuthViewModel.signOut()` themselves.
    private var authLossPreparationAction: () -> Void {
        let host = self.sceneHost
        let registry = self.sceneRegistry
        return { [weak registry, weak host] in
            if let registry {
                registry.resetTransientState()
            } else {
                host?.resetTransientState()
            }
        }
    }

    /// Shared by the palette and browser disconnect button. The auth view's
    /// disconnect button invokes ``authLossPreparationAction`` and performs
    /// its own sign-out, so it does not receive this callback (which would
    /// otherwise start the auth transition twice).
    private var signOutAction: () -> Void {
        let authViewModel = self.viewModel
        let prepareForAuthLoss = authLossPreparationAction
        let serviceStore = self.serviceStore
        // Under Apple Music the browser supplies its own disconnect; this fallback must never
        // sign the Spotify account out (and delete its Keychain item) behind the user's back.
        guard serviceStore.active == .spotify else { return prepareForAuthLoss }
        return {
            prepareForAuthLoss()
            serviceStore.signOutRemoving(.spotify)
            Task { await authViewModel.signOut() }
        }
    }

    /// Switches every window to another added service. Each window's palette and lyrics state is
    /// cleared first, so nothing from one library can act on the other; playback is app-scoped and
    /// keeps playing (#373).
    private var switchServiceAction: (MusicService) -> Void {
        let serviceStore = self.serviceStore
        let prepare = authLossPreparationAction
        return { service in
            guard serviceStore.isAdded(service),
                serviceStore.active != service || serviceStore.pendingAddition != nil
            else { return }
            prepare()
            serviceStore.activate(service)
        }
    }

    /// Opens the pop-out lyrics window, or brings the one that is open forward (#439). The lyrics
    /// move there: this window's lyrics view closes.
    private var popOutLyricsAction: () -> Void {
        let openWindow = openWindowAction
        let lyricsOverlay = lyricsOverlayController
        return {
            if LyricsPopOutWindow.popOutClosesLyricsView(keyWindow: NSApp.keyWindow) {
                lyricsOverlay.dismiss()
            }
            openWindow(id: LyricsPopOutWindow.sceneID)
        }
    }

    /// "Add a service…" and the welcome screen: show that service's sign-in.
    private var addServiceAction: (MusicService) -> Void {
        let serviceStore = self.serviceStore
        let prepare = authLossPreparationAction
        return { service in
            prepare()
            serviceStore.beginAddition(of: service)
        }
    }

    /// Callbacks this scene owns regardless of auth state. ``detach`` clears
    /// them, so every path that detaches has to be able to restore them.
    private func wireSceneCallbacks() {
        // Apple Music has no Disconnect: its access is a system permission.
        commandPaletteManager.signOut = serviceStore.active == .spotify ? signOutAction : nil
        commandPaletteManager.openSettings = {
            openSettingsAction()
        }
        commandPaletteManager.switchService = switchServiceAction
        commandPaletteManager.popOutLyrics = popOutLyricsAction
        commandPaletteManager.switchableServices = serviceStore.switchTargets
    }

    private var isSpotifySignedIn: Bool {
        spotifyState.hasSpotifySession
    }

    /// Spotify's state as the window shows it: a session that is being signed out already lost its
    /// saved sign-in, so it counts as signed out at once (no old browser, no adding Spotify with it).
    private var spotifyState: AppConnectionState {
        viewModel.isSigningOut ? .signedOut : viewModel.state
    }

    /// The sign-in a pins list belongs to is the account's, not the service's: Spotify pins are
    /// keyed by the Spotify user ID exactly as before, Apple Music's by its library ID. On a
    /// switch the list is cleared at once and, when the other space's ID is already known, bound
    /// to it straight away, so pins never show (or get added to) the wrong library.
    private func rebindPinsForActiveService() {
        pinnedStore.clearForSignOut()
        guard let active = serviceStore.active, serviceStore.pendingAddition == nil else { return }
        if let userID = serviceStore.lastPinnedUserID[active] {
            pinnedStore.bind(userID: userID)
        }
    }

    private func resetTransientStateForAuthLoss() {
        authLossPreparationAction()
    }

    var body: some View {
        #if DEBUG
            let _ = ViewBodyTally.record("RootView")
        #endif
        content
            // Every screen gives the window a toolbar, not only the libraries: a flexible space
            // is the least a screen can declare and still get one. Welcome and Spotify's sign-in
            // had none, so signing in, adding a service or disconnecting the last one made SwiftUI
            // add or remove the window's toolbar in the middle of a layout pass. That resized the
            // window, and AppKit laid the window out again inside the pass, which it may answer
            // with an exception that ends the app (#515). Now only the items change.
            .toolbar {
                ToolbarSpacer(.flexible)
            }
            // The lyrics surface lives in the browser's main column (`PlaylistBrowserView`), so the
            // sidebar, the toolbar and the player bar stay usable while it is open (#438).
            .environmentObject(lyricsOverlayController)
            // The palette over the page, and the page out of VoiceOver's reach while it is open
            // (#501). It watches the palette itself, so this body doesn't run again for it (#671).
            .commandPalettePresentation(commandPaletteManager.viewModel)
            .background {
                CommandPaletteEventMonitor(manager: commandPaletteManager)
                    .frame(width: 0, height: 0)
            }
            .background {
                SpotiglassPlaybackHostView(host: playbackHosts.spotify)
                    .frame(width: 1, height: 1)
                    .opacity(0.01)
                    .accessibilityHidden(true)
            }
            .background {
                if let sceneRegistry {
                    SceneHostActivationView(
                        activate: { window in
                            sceneHost.window = window
                            sceneRegistry.activate(sceneHost)
                        },
                        resignKey: { sceneRegistry.mainWindowResignedKey() }
                    )
                    .frame(width: 0, height: 0)
                }
            }
            .task {
                // A Spotify session is only restored when Spotify is added: an Apple Music-only
                // setup never reads the Spotify Keychain item.
                guard serviceStore.isAdded(.spotify) else { return }
                await viewModel.restoreSessionIfAvailable()
            }
            .onAppear {
                commandPaletteManager.sceneWindow = { [weak sceneHost] in sceneHost?.window }
                commandPaletteManager.isCurrentScene = { [weak sceneHost, weak sceneRegistry] in
                    guard let sceneRegistry else { return true }
                    guard let sceneHost else { return false }
                    return sceneRegistry.activeScene === sceneHost
                }
                sceneRegistry?.register(sceneHost)
                wireSceneCallbacks()
                // Only in screenshot mode with scripts/latency-test.sh asking for it (#656).
                InteractionLatencyProbe.startIfRequested(
                    scene: sceneHost, playbackHosts: playbackHosts, pinnedStore: pinnedStore,
                    serviceStore: serviceStore)
            }
            .onDisappear {
                if let sceneRegistry {
                    sceneRegistry.deactivate(sceneHost)
                } else {
                    // Preview/test roots have no registry, so their host is the
                    // only possible current scene.
                    sceneHost.resetTransientState()
                }
            }
            .onChange(of: viewModel.state) { oldState, newState in
                switch newState {
                case .signedIn, .refreshing(.some), .paused, .reconnecting:
                    // Signing in to Spotify (welcome screen, "Add a service…" or Settings) adds it.
                    serviceStore.completeAddition(of: .spotify)
                    // The player couldn't get a token while the sign-in was paused; now it can, whether
                    // the pause ended by itself or through a reconnect (#593).
                    if case .signedIn = newState, oldState.isPausedOrSigningIn {
                        playbackHosts.spotify.playbackViewModel.start(recoveryCause: .signInResumed)
                        spotifySignInResumptions += 1
                    }
                    guard serviceStore.active == .spotify else {
                        commandPaletteManager.switchableServices = serviceStore.switchTargets
                        return
                    }
                    // A previous sign-out cleared every closure on this scene's
                    // palette, and `onAppear` does not run again for a root that
                    // stayed mounted. Re-arm them before the browser returns.
                    wireSceneCallbacks()
                    commandPaletteManager.isSignedIn = true
                case .signedOut, .signingIn, .failed, .refreshing(.none):
                    sceneHost.discardBrowserViewModel(for: .spotify)
                    likedSongsHub?.forget(.spotify)
                    serviceStore.lastPinnedUserID[.spotify] = nil
                    // Another service on screen keeps its browser, palette and pins.
                    guard serviceStore.active == .spotify else { return }
                    resetTransientStateForAuthLoss()
                    commandPaletteManager.isSignedIn = false
                    pinnedStore.clearForSignOut()
                }
            }
            .onChange(of: viewModel.spotifyAccountSwitches) { _, _ in
                // A reconnect saved another account's sign-in: the browser shows the new library
                // (``spotifyContent`` already made it afresh for the new account), and nothing of
                // the old one stays (#629).
                serviceStore.lastPinnedUserID[.spotify] = nil
                likedSongsHub?.forget(.spotify)
                guard serviceStore.active == .spotify else { return }
                resetTransientStateForAuthLoss()
                pinnedStore.clearForSignOut()
                wireSceneCallbacks()
            }
            .onChange(of: serviceStore.active) { _, _ in
                rebindPinsForActiveService()
                wireSceneCallbacks()
                if serviceStore.active == .spotify {
                    commandPaletteManager.isSignedIn = isSpotifySignedIn
                }
            }
            .onChange(of: serviceStore.active, initial: true) { _, active in
                // The players are app-wide: each starts new music only while its service is on screen.
                playbackHosts.gate(activeService: active)
            }
            .onChange(of: serviceStore.services) { _, _ in
                commandPaletteManager.switchableServices = serviceStore.switchTargets
                // Signing out of Apple Music ends its space: adding it again starts fresh instead of
                // showing the library and place from before the sign-out.
                if !serviceStore.isAdded(.appleMusic), serviceStore.pendingAddition != .appleMusic {
                    sceneHost.discardBrowserViewModel(for: .appleMusic)
                    appleMusicSession.forgetAccount()
                    likedSongsHub?.forget(.appleMusic)
                }
            }
            .onChange(of: serviceStore.pendingAddition) { old, new in
                // Leaving an unfinished Spotify sign-in closes its browser round trip too.
                if old == .spotify, new == nil, !serviceStore.isAdded(.spotify) {
                    viewModel.cancelSignIn()
                }
                // Spotify was still signed in (Settings): nothing to sign in to.
                if new == .spotify, isSpotifySignedIn {
                    serviceStore.completeAddition(of: .spotify)
                    return
                }
                // An addition that finished on the space already on screen: that space's browser
                // is up and binds its own pins. Clearing them here would throw its lookup away and
                // leave the new library without pins, dropping every pin made until the next switch.
                if let old, new == nil, serviceStore.active == old, serviceStore.isAdded(old) {
                    return
                }
                rebindPinsForActiveService()
            }
            .background {
                PinnedItemsChangeObserver(onBoundUserIDChange: { userID in
                    guard let userID, let active = serviceStore.active, serviceStore.pendingAddition == nil else {
                        return
                    }
                    serviceStore.lastPinnedUserID[active] = userID
                })
            }
    }

    /// A new browser shares its likes with the hearts and the other windows (#982).
    private func sharingLikedSongs(_ browser: PlaylistBrowserViewModel, as service: MusicService)
        -> PlaylistBrowserViewModel
    {
        if let likedSongsHub {
            browser.followLikedSongs(likedSongsHub, service: service)
        }
        return browser
    }

    @ViewBuilder
    private var content: some View {
        switch serviceStore.active {
        case nil:
            MusicServiceWelcomeView(
                services: serviceStore.availableServices,
                choose: addServiceAction
            )
        case .spotify:
            spotifyContent
        case .appleMusic:
            AppleMusicBrowserRoot(
                session: appleMusicSession,
                playbackHost: playbackHosts.appleMusic,
                commandPaletteManager: commandPaletteManager,
                viewModel: sceneHost.browserViewModel(for: .appleMusic) {
                    sharingLikedSongs(AppleMusicBrowserRoot.makeViewModel(api: appleMusicCatalog()), as: .appleMusic)
                },
                catalog: appleMusicCatalog,
                isAdding: serviceStore.pendingAddition == .appleMusic,
                prepareForReset: authLossPreparationAction,
                rewireScene: { wireSceneCallbacks() },
                onAuthorized: { serviceStore.completeAddition(of: .appleMusic) },
                sidebarHeader: AnyView(serviceSwitcher),
                signInFooter: AnyView(signInFooter)
            )
        }
    }

    /// The service Disconnect hands the window to: ``MusicServiceStore/remove(_:)`` shows the
    /// first other added service. `nil` while Spotify is the only one (its sign-in comes back).
    private var spotifyDisconnectSwitchesTo: MusicService? {
        serviceStore.orderedServices.first { $0 != .spotify }
    }

    private var serviceSwitcher: some View {
        MusicServiceSwitcher(
            store: serviceStore,
            keymapStore: commandPaletteManager.keymapStore,
            switchTo: switchServiceAction,
            add: addServiceAction
        )
    }

    private var signInFooter: some View {
        MusicServiceSignInFooter(
            store: serviceStore,
            switchTo: switchServiceAction,
            add: addServiceAction
        )
    }

    @ViewBuilder
    private var spotifyContent: some View {
        switch spotifyState {
        // A reconnect keeps the library on screen until the new sign-in is saved (#629).
        case .signedIn, .refreshing(.some), .paused, .reconnecting:
            PlaylistBrowserView(
                viewModel: sceneHost.browserViewModel(for: .spotify, account: viewModel.spotifyAccountSwitches) {
                    sharingLikedSongs(.live(tokenProvider: viewModel), as: .spotify)
                },
                playbackHost: playbackHosts.spotify,
                catalogProvider: SpotifyAPIClient(tokenProvider: viewModel, getResponseCache: .shared),
                commandPaletteManager: commandPaletteManager,
                signOut: signOutAction,
                disconnectSwitchesTo: spotifyDisconnectSwitchesTo,
                sidebarHeader: AnyView(spotifySidebarHeader),
                signInResumptions: spotifySignInResumptions,
                signInPaused: isSpotifySignInPaused
            )
            // Another account's sign-in is a new browser, not the old one with its selection (#629).
            .id(viewModel.spotifyAccountSwitches)
        case .refreshing(.none):
            ZStack {
                ShellBackground()
                GlassPanel {
                    VStack(spacing: SpotiglassDesign.spacingM) {
                        ProgressView()
                            .controlSize(.large)
                        Text(viewModel.state.title)
                            .font(.title2.weight(.semibold))
                        Text(viewModel.state.message)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(SpotiglassDesign.spacingXL)
                }
                .padding(SpotiglassDesign.spacingL)
            }
        case .signedOut, .signingIn, .failed:
            authContent
        }
    }

    private var authContent: some View {
        ZStack {
            ShellBackground()

            GlassPanel {
                VStack(spacing: SpotiglassDesign.spacingM) {
                    Label {
                        Text(AppMetadata.displayName)
                    } icon: {
                        Image(systemName: "music.note")
                            .symbolRenderingMode(.hierarchical)
                    }
                    .font(.title2.weight(.semibold))
                    .labelStyle(.titleAndIcon)

                    authStatusMessage

                    SpotifyClientIDAndActionsView(
                        viewModel: viewModel,
                        layout: .welcome,
                        onSignOut: {
                            authLossPreparationAction()
                            serviceStore.signOutRemoving(.spotify)
                        },
                        disconnectRemovesService: serviceStore.signOutRemovesFromMenu(.spotify)
                    )

                    signInFooter
                }
                .padding(SpotiglassDesign.spacingL)
            }
            .frame(maxWidth: SpotiglassDesign.Layout.panelMaxWidth)
            .padding(SpotiglassDesign.spacingL)
        }
    }

    @ViewBuilder
    private var authStatusMessage: some View {
        switch viewModel.state {
        case .signedOut:
            EmptyView()
        case .signingIn:
            VStack(alignment: .center, spacing: SpotiglassDesign.spacingXS) {
                Label(viewModel.state.title, systemImage: "safari")
                    .font(.subheadline.weight(.medium))
                    .symbolRenderingMode(.hierarchical)
                Text(viewModel.state.message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: SpotiglassDesign.Layout.paragraphMaxWidth)
            }
        case .failed(let error):
            ErrorBanner(error: error, showsTitle: true)
                .frame(maxWidth: SpotiglassDesign.Layout.paragraphMaxWidth)
        case .signedIn, .refreshing, .paused, .reconnecting:
            EmptyView()
        }
    }

    /// True while the Spotify sign-in is paused (offline or Spotify busy, #593): the pins don't
    /// show a failure then, they load again once it's back (#623).
    private var isSpotifySignInPaused: Bool {
        if case .paused = spotifyState { return true }
        return false
    }

    /// The service switcher, and under it one calm line while the sign-in is paused (offline or
    /// Spotify busy): the library stays, and the line says it tries again by itself (#593).
    private var spotifySidebarHeader: some View {
        VStack(alignment: .leading, spacing: SpotiglassDesign.spacingXS) {
            serviceSwitcher
            if case .paused(let pause) = spotifyState {
                Label(pause.message, systemImage: pause.reason == .busy ? "clock" : "wifi.slash")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .symbolRenderingMode(.hierarchical)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, SpotiglassDesign.spacingXS)
            }
        }
    }
}

#Preview {
    let settingsURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("SpotiglassRootPreview-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent("settings.json", isDirectory: false)
    let auth = AuthViewModel.preview()
    return RootView(
        commandPaletteManager: CommandPaletteManager(),
        playbackHost: SpotiglassPlaybackHost(tokenProvider: auth)
    )
    .environmentObject(SpotiglassSettingsStore(fileURL: settingsURL))
    .environmentObject(auth)
    .pinnedItemsStore(PinnedItemsStore(cache: InMemoryPinnedItemsCache()))
}

extension AppConnectionState {
    fileprivate var isPausedOrSigningIn: Bool {
        switch self {
        case .paused, .signingIn, .reconnecting: true
        case .signedOut, .signedIn, .refreshing, .failed: false
        }
    }
}
