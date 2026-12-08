import AppKit
import Combine
import SwiftUI

/// Hosts the lyrics surface in an AppKit responder parent. This keeps the overlay
/// owner in the focused responder's chain even when a SwiftUI child button or
/// scroll view takes keyboard focus.
struct LyricsOverlayFocusContainer<Content: View>: NSViewRepresentable {
    let content: Content
    let isActive: Bool
    let keymapStore: CommandPaletteKeymapStore?
    let keyboardFocus: LyricsKeyboardFocusProbe?
    /// Fires when the song or the play state changes; the closed lyrics leave the window then (#704).
    let songChanges: AnyPublisher<Void, Never>?

    init(
        content: Content,
        isActive: Bool,
        keymapStore: CommandPaletteKeymapStore? = nil,
        keyboardFocus: LyricsKeyboardFocusProbe? = nil,
        songChanges: AnyPublisher<Void, Never>? = nil
    ) {
        self.content = content
        self.isActive = isActive
        self.keymapStore = keymapStore
        self.keyboardFocus = keyboardFocus
        self.songChanges = songChanges
    }

    func makeNSView(context: Context) -> LyricsOverlayFocusContainerView<Content> {
        let view = LyricsOverlayFocusContainerView(
            content: content,
            isActive: isActive,
            keymapStore: keymapStore ?? CommandPaletteKeymapStore()
        )
        keyboardFocus?.container = view
        if let songChanges { view.followSongChanges(songChanges) }
        return view
    }

    func updateNSView(_ nsView: LyricsOverlayFocusContainerView<Content>, context: Context) {
        nsView.updateContent(content)
        nsView.setActive(isActive)
    }

    static func dismantleNSView(
        _ nsView: LyricsOverlayFocusContainerView<Content>,
        coordinator: Coordinator
    ) {
        nsView.deactivate()
    }
}

private enum LyricsOverlayGlobalCommands {
    static let commandIDs: Set<String> = [
        CommandPaletteCommandID.toggleLyrics,
        CommandPaletteCommandID.popOutLyrics,
        CommandPaletteCommandID.togglePlayback,
        CommandPaletteCommandID.nextTrack,
        CommandPaletteCommandID.previousTrack,
        CommandPaletteCommandID.toggleQueue,
        CommandPaletteCommandID.toggleSidebar,
        CommandPaletteCommandID.openPalette,
        CommandPaletteCommandID.openSettings,
        // Switching service is app-wide (`.always`) and clears the lyrics on its way (#399).
        CommandPaletteCommandID.switchToAppleMusic,
        CommandPaletteCommandID.switchToSpotify,
    ]
}

/// Tells the lyrics whether the user moved the keyboard out of them, so focus placed once the
/// lyrics finish loading doesn't pull it back from the sidebar or the queue (#438).
@MainActor
final class LyricsKeyboardFocusProbe {
    weak var container: (any LyricsKeyboardFocusOwner)?

    var userMovedFocusAway: Bool {
        container?.keyboardFocusMovedAway ?? false
    }
}

@MainActor
protocol LyricsKeyboardFocusOwner: AnyObject {
    var keyboardFocusMovedAway: Bool { get }
}

private struct LyricsKeyboardFocusKey: EnvironmentKey {
    static var defaultValue: LyricsKeyboardFocusProbe? { nil }
}

extension EnvironmentValues {
    var lyricsKeyboardFocus: LyricsKeyboardFocusProbe? {
        get { self[LyricsKeyboardFocusKey.self] }
        set { self[LyricsKeyboardFocusKey.self] = newValue }
    }
}

/// Owns the keyboard focus while the lyrics overlay is presented and returns it
/// to the responder that was focused before the presentation opened.
@MainActor
final class LyricsOverlayFocusContainerView<Content: View>: NSView, FocusedKeyEventOwner, LyricsKeyboardFocusOwner {
    private let hostingView: NSHostingView<Content>
    private let keymapStore: CommandPaletteKeymapStore
    private var overlayIsActive: Bool
    private var capturedPreviousResponder = false
    private weak var previousWindow: NSWindow?
    private var previousResponder: NSResponder?
    private var focusRequestScheduled = false
    /// Set once the keyboard is in the lyrics, so a later move elsewhere reads as the user's.
    private var didHoldKeyboardFocus = false
    private var isHideScheduled = false
    private var songChangeSubscription: AnyCancellable?
    private var settleTimer: Timer?

    init(content: Content, isActive: Bool, keymapStore: CommandPaletteKeymapStore) {
        hostingView = NSHostingView(rootView: content)
        self.keymapStore = keymapStore
        overlayIsActive = isActive
        super.init(frame: .zero)
        isHidden = !isActive

        hostingView.translatesAutoresizingMaskIntoConstraints = false
        putLyricsBack()
    }

    convenience init(content: Content, isActive: Bool) {
        self.init(
            content: content,
            isActive: isActive,
            keymapStore: CommandPaletteKeymapStore()
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    func updateContent(_ content: Content) {
        hostingView.rootView = content
    }

    func setActive(_ active: Bool) {
        if active {
            putLyricsBack()
            isHidden = false
        } else {
            hideOnceFadedOut()
        }
        guard overlayIsActive != active else { return }
        overlayIsActive = active
        if active {
            capturePreviousResponderIfNeeded()
            requestFocusIfNeeded()
        } else {
            restorePreviousFocus()
        }
    }

    /// Closed, the container stays in the window (#674) but hidden, so it takes no clicks, keys
    /// or VoiceOver; after the lyrics' fade, which plays inside it.
    private func hideOnceFadedOut() {
        guard !isHidden, !isHideScheduled else { return }
        isHideScheduled = true
        let timer = Timer(timeInterval: Self.fadeOutSeconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isHideScheduled = false
                guard !self.overlayIsActive else { return }
                self.isHidden = true
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private static var fadeOutSeconds: TimeInterval { 0.3 }

    // MARK: Closed lyrics while songs change (#704)

    /// Closed, the lyrics stay built in the window so ⌥⌘L only shows them (#674). But hidden, they
    /// still follow the player: at the full window size every skip updated them (their cover, the
    /// song's details, Next in Queue) in the skip's own frame. With them not built at all, skips
    /// took 33-36 ms median against main's 39-41, measured, not traced (#704). So
    /// when the song or the play state changes while they are closed, they leave the window at
    /// once, before that frame is built, and come back once nothing has changed for
    /// ``settleSeconds``: catching up then happens in a quiet moment, and ⌥⌘L finds them in place.
    /// Opening sooner puts them back in its own frame.
    func followSongChanges(_ changes: AnyPublisher<Void, Never>) {
        songChangeSubscription = changes.sink { [weak self] in
            MainActor.assumeIsolated { self?.songDidChange() }
        }
    }

    /// How long songs must stay put before the closed lyrics come back. Longer than the gap
    /// between two skips of a held shortcut, so a run of them pays nothing; short enough that a
    /// ⌥⌘L a moment after a skip finds them back in place (at 2 s, opening often had to put them
    /// back in its own frame and took a few ms longer).
    static var settleSeconds: TimeInterval { 0.5 }

    /// Whether the lyrics' hosting view is in the window. Out of it, SwiftUI doesn't update or lay
    /// it out.
    var lyricsAreInWindow: Bool { hostingView.superview === self }

    /// Waits for the songs to settle; the tests run it themselves.
    var scheduleSettle: (TimeInterval, @escaping @MainActor () -> Void) -> Timer? = { seconds, work in
        let timer = Timer(timeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated { work() }
        }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    private func songDidChange() {
        // Open, or still fading out, the lyrics are on screen and follow the song.
        guard !overlayIsActive, isHidden else { return }
        if lyricsAreInWindow { hostingView.removeFromSuperview() }
        settleTimer?.invalidate()
        settleTimer = scheduleSettle(Self.settleSeconds) { [weak self] in
            self?.settleTimer = nil
            self?.putLyricsBack()
        }
    }

    private func putLyricsBack() {
        settleTimer?.invalidate()
        settleTimer = nil
        guard !lyricsAreInWindow else { return }
        addSubview(hostingView)
        NSLayoutConstraint.activate([
            hostingView.leadingAnchor.constraint(equalTo: leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: trailingAnchor),
            hostingView.topAnchor.constraint(equalTo: topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    func deactivate() {
        guard overlayIsActive || capturedPreviousResponder else { return }
        overlayIsActive = false
        restorePreviousFocus()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard overlayIsActive else { return }
        capturePreviousResponderIfNeeded()
        requestFocusIfNeeded()
    }

    override func removeFromSuperview() {
        deactivate()
        super.removeFromSuperview()
    }

    /// Escape remains available to ``CommandPaletteManager``'s existing lyrics
    /// dismissal hook. Transport and global commands also stay with the app-wide
    /// keymap; only events with no matching command remain in the overlay chain.
    func ownsKeyEvent(_ event: NSEvent) -> Bool {
        guard overlayIsActive, event.keyCode != 53 else { return false }
        return !matchesGlobalCommandBinding(event)
    }

    /// The local monitor has yielded to this focused owner, so other keys stop here. Tab and
    /// Shift-Tab move on to the sidebar, the queue and the player bar, which stay usable next
    /// to the lyrics (#438); without a lyrics list (loading, instrumental, no lyrics) this
    /// container is all that has the keyboard.
    override func keyDown(with event: NSEvent) {
        guard event.keyCode == 48, let window else { return }
        if event.modifierFlags.contains(.shift) {
            window.selectPreviousKeyView(self)
        } else {
            window.selectNextKeyView(self)
        }
    }

    /// AppKit offers key equivalents to every view in the window, not only the focused one,
    /// and before the menu bar. The lyrics only claim plain keys, and only while the keyboard
    /// is in them: with focus in the sidebar or the queue, shortcuts work as on every other
    /// screen, and ⌘ shortcuts always reach the menu bar, so Repeat (⌥⌘R, now only in the
    /// player bar), Shuffle and seeking work with the lyrics open (#438). Menu commands that
    /// act on the page under the lyrics are dimmed while they are open.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard hasKeyboardFocus,
            !event.modifierFlags.contains(.command),
            ownsKeyEvent(event)
        else {
            return super.performKeyEquivalent(with: event)
        }
        return true
    }

    /// Whether the keyboard is in the lyrics: this container or a view inside it.
    var hasKeyboardFocus: Bool {
        guard let window else { return false }
        return isInResponderChain(window.firstResponder)
    }

    var keyboardFocusMovedAway: Bool {
        if hasKeyboardFocus { didHoldKeyboardFocus = true }
        return didHoldKeyboardFocus && !hasKeyboardFocus
    }

    private func matchesGlobalCommandBinding(_ event: NSEvent) -> Bool {
        if CommandPaletteSidebarShortcut.isSystemChord(event) { return true }
        return
            keymapStore
            .commandBindings(for: event, context: .signedIn)
            .contains { LyricsOverlayGlobalCommands.commandIDs.contains($0.command) }
    }

    private func capturePreviousResponderIfNeeded() {
        guard !capturedPreviousResponder, let window else { return }
        capturedPreviousResponder = true
        previousWindow = window
        guard let responder = window.firstResponder, !isInResponderChain(responder) else { return }
        previousResponder = responder
    }

    private func requestFocusIfNeeded() {
        guard overlayIsActive,
            let window,
            !isInResponderChain(window.firstResponder),
            !focusRequestScheduled
        else { return }

        // Right after the frame that shows the lyrics, not in it: moving the keyboard updates the
        // focus of every view in the window, and that held back the lyrics' first frame (#674).
        focusRequestScheduled = true
        AfterThisFrame.run { [weak self, weak window] in
            guard let self else { return }
            self.focusRequestScheduled = false
            guard self.overlayIsActive,
                let window,
                self.window === window,
                !self.isInResponderChain(window.firstResponder)
            else { return }
            if window.makeFirstResponder(self) {
                self.didHoldKeyboardFocus = true
                return
            }
            // SwiftUI can leave the old responder in place until the next run-loop turn.
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, self.overlayIsActive, let window, self.window === window,
                    !self.isInResponderChain(window.firstResponder)
                else { return }
                if window.makeFirstResponder(self) { self.didHoldKeyboardFocus = true }
            }
        }
    }

    private func restorePreviousFocus() {
        let window = previousWindow
        let responder = previousResponder
        previousWindow = nil
        previousResponder = nil
        capturedPreviousResponder = false
        didHoldKeyboardFocus = false

        guard let window else { return }
        // The sidebar, the queue and the player bar stay usable next to the lyrics (#438). When
        // the keyboard already moved there (a click on a sidebar row that also closed the
        // lyrics, Escape from the queue), it stays where the user put it.
        if let current = window.firstResponder, current !== window, !isInResponderChain(current) {
            return
        }
        if let responder, responder !== self, isResponderInWindow(responder, window) {
            _ = window.makeFirstResponder(responder)
        } else {
            _ = window.makeFirstResponder(nil)
        }
    }

    private func isResponderInWindow(_ responder: NSResponder, _ window: NSWindow) -> Bool {
        if let view = responder as? NSView {
            return view.window === window
        }
        var current: NSResponder? = responder
        var visited = Set<ObjectIdentifier>()
        while let candidate = current {
            guard visited.insert(ObjectIdentifier(candidate)).inserted else { break }
            if candidate === window { return true }
            current = candidate.nextResponder
        }
        return false
    }

    private func isInResponderChain(_ responder: NSResponder?) -> Bool {
        var current = responder
        var visited = Set<ObjectIdentifier>()
        while let candidate = current {
            guard visited.insert(ObjectIdentifier(candidate)).inserted else { break }
            if candidate === self { return true }
            current = candidate.nextResponder
        }
        return false
    }
}

/// Whether the lyrics are open, published on its own: only what looks different with them open
/// observes it. When the whole browser observed it, each ⌥⌘L ran the browser's body again, with
/// the sidebar, the page under the lyrics and every song row on screen, about 140 ms where the
/// budget is 50 ms (#674).
@MainActor
final class LyricsPresentationState: ObservableObject {
    @Published fileprivate(set) var isPresented = false
}

/// Runs `work` right after a frame is committed (``MainRunLoop/afterThisFrame(_:)``), one piece of
/// work per frame, in the order they were asked for: opening the lyrics leaves the toolbar, the
/// keyboard and the lyrics following the song for after its first frame, and run together they
/// made the next frame about 37 ms, so the lyrics' fade skipped two steps (#752). Each of them
/// fits in a frame on its own.
@MainActor
enum AfterThisFrame {
    private static var queue: [@MainActor () -> Void] = []
    /// Counts ``discardPendingWorkForTesting()`` calls: a frame wait set up before the last one
    /// finds a different number when it fires and runs nothing.
    private static var generation = 0

    static func run(_ work: @escaping @MainActor () -> Void) {
        queue.append(work)
        guard queue.count == 1 else { return }
        runNextAfterThisFrame()
    }

    /// Drops the work still waiting for a frame. The queue lives as long as the process, and a
    /// unit test that opens or closes the lyrics leaves pieces in it that wait for frames that
    /// never come; the next test's work then waited behind them, one piece per frame, and its
    /// checks ran before it did (#953). The test bundle calls this before each test.
    // periphery:ignore - only the test bundle calls it, and the scan doesn't build the tests.
    static func discardPendingWorkForTesting() {
        queue.removeAll()
        generation += 1
    }

    private static func runNextAfterThisFrame() {
        let scheduledIn = generation
        // Not woken: woken, the pieces ran back to back, each right after the last one's commit,
        // and held the main thread as long as all of them in one frame. Each waits for the fade's
        // next frame instead.
        MainRunLoop.afterThisFrame(wakingTheRunLoop: false) {
            guard scheduledIn == generation else { return }
            let work = queue.removeFirst()
            // Set up before the work runs, so it runs after the frame this work changes.
            if !queue.isEmpty { runNextAfterThisFrame() }
            work()
        }
    }
}

/// Owns immersive lyrics presentation and holds references to the main-window playback session
/// so ``ImmersiveLyricsView`` can be hosted above ``NavigationSplitView`` (full-window compositing).
/// It publishes nothing itself, so the browser that holds it doesn't render again when the lyrics
/// open or close (#674); ``presentation`` is what to observe.
@MainActor
final class LyricsOverlayController: ObservableObject {
    /// Builds the lyrics, hidden, a second after the window shows, so even the first ⌥⌘L only
    /// shows them (#674). The app's window turns it on; a controller made without it builds them
    /// on the first open, which is all a view test that never opens them needs.
    let buildsLyricsAhead: Bool

    init(buildsLyricsAhead: Bool = false) {
        self.buildsLyricsAhead = buildsLyricsAhead
    }

    /// The lyrics themselves and the page under them: they change in the frame that answers ⌥⌘L.
    let presentation = LyricsPresentationState()
    /// The player bar's Lyrics buttons follow in a frame of their own while the lyrics fade (#674,
    /// #752).
    let chromePresentation = LyricsPresentationState()
    /// Whether the page under the lyrics is off for the keyboard and VoiceOver. Switching that
    /// reaches every view of the page, about 15 ms: closing, it comes back in a frame of its own
    /// while the page fades in, so it is usable as it shows; opening, it goes once the fade has
    /// played (the lyrics cover the page meanwhile).
    let coverPresentation = LyricsPresentationState()
    /// The toolbar's items (Close Lyrics and Pop Out for Refresh, Back and Disconnect, #438) and
    /// the window's name swap once the fade has played: the window's toolbar laying out its items
    /// again takes about 20 ms, which made the fade skip a step (#752). The name is in the
    /// toolbar too: changing it, and whether it shows (Home shows none), laid the toolbar out
    /// again during the fade (#933). They swap at once, as a Mac toolbar does: an animation of
    /// their own would be cut short by the cover and the menus after them.
    let toolbarPresentation = LyricsPresentationState()
    /// What the menu bar reads (Show/Hide Lyrics, the items dimmed while they are open, #438)
    /// follows last, once the fade has played: the app's scenes and the menu bar rebuilding took
    /// two frames of 20-35 ms each (#752).
    let menuPresentation = LyricsPresentationState()
    /// How long the lyrics take to fade in or out.
    static let fadeSeconds = 0.22
    private var afterFade: Timer?
    /// Counts toggles, so a toggle before the fade's first frame starts only its own wait.
    private var fadeGeneration = 0

    /// Whether what changes while the lyrics fade has caught up with them opening or closing.
    var duringFadeIsSettled: Bool {
        let presented = presentation.isPresented
        return chromePresentation.isPresented == presented && (presented || !coverPresentation.isPresented)
    }

    /// Opening and closing animate: the lyrics fade in while the page under them fades out.
    var isPresented: Bool {
        get { presentation.isPresented }
        set {
            guard newValue != presentation.isPresented else { return }
            withAnimation(.easeOut(duration: Self.fadeSeconds)) { presentation.isPresented = newValue }
            scheduleFollowUps()
        }
    }

    /// Everything that frames the lyrics follows them in the frames after, one piece per frame
    /// (``AfterThisFrame``), so no frame of the fade takes longer than the display's refresh.
    private func scheduleFollowUps() {
        if !presentation.isPresented { follow(coverPresentation) }
        // Animated as before #752: the bar's Lyrics buttons change their tint with the fade.
        follow(chromePresentation, animated: true)
        afterFade?.invalidate()
        afterFade = nil
        fadeGeneration += 1
        let generation = fadeGeneration
        // The fade starts with the frame that shows the lyrics, 30-40 ms after the press: counted
        // from the press, the toolbar swapped during the fade's last two frames.
        MainRunLoop.afterThisFrame { [weak self] in
            guard let self, fadeGeneration == generation else { return }
            let timer = Timer(timeInterval: Self.fadeSeconds, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.afterFade = nil
                    // Only for this toggle: if the lyrics toggle again before these frames,
                    // its own fade is playing and its own wait brings them up to date.
                    self.follow(self.toolbarPresentation, onlyFor: generation)
                    self.follow(self.coverPresentation, onlyFor: generation)
                    self.follow(self.menuPresentation, onlyFor: generation)
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            afterFade = timer
        }
    }

    /// Brings `state` up to date with the lyrics right after the next frame that can take it;
    /// with `generation`, only if the lyrics haven't toggled again since.
    private func follow(_ state: LyricsPresentationState, animated: Bool = false, onlyFor generation: Int? = nil) {
        AfterThisFrame.run { [weak self] in
            guard let self, generation.map({ $0 == self.fadeGeneration }) ?? true else { return }
            let presented = presentation.isPresented
            guard state.isPresented != presented else { return }
            if animated {
                withAnimation(.easeOut(duration: Self.fadeSeconds)) { state.isPresented = presented }
            } else {
                state.isPresented = presented
            }
        }
    }

    private(set) var playbackViewModel: PlaybackSessionViewModel?
    private(set) var queueViewModel: QueueViewModel?
    private(set) var lyricsModel: ImmersiveLyricsViewModel?
    private(set) var navigateToArtist: ((ArtistTapTarget) -> Void)?
    private(set) var navigateToAlbum: ((AlbumTapTarget, String, URL?) -> Void)?

    func attach(
        playback: PlaybackSessionViewModel,
        queue: QueueViewModel,
        lyrics: ImmersiveLyricsViewModel,
        navigateToArtist: @escaping (ArtistTapTarget) -> Void,
        navigateToAlbum: @escaping (AlbumTapTarget, String, URL?) -> Void
    ) {
        playbackViewModel = playback
        queueViewModel = queue
        lyricsModel = lyrics
        self.navigateToArtist = navigateToArtist
        self.navigateToAlbum = navigateToAlbum
    }

    func detach() {
        isPresented = false
        playbackViewModel = nil
        queueViewModel = nil
        lyricsModel = nil
        navigateToArtist = nil
        navigateToAlbum = nil
    }

    /// Every page change closes the lyrics, mostly while they are closed already. Setting the
    /// same value again still re-rendered the window and rebuilt the menus, which made ⌘F to
    /// Search the slowest page change (#675), so only a real change is published.
    func dismiss() {
        if isPresented { isPresented = false }
    }

    /// Opens the lyrics only when there is a song to show them for: the one in the player bar,
    /// whichever service is on screen (#486).
    func setPresented(_ presented: Bool) {
        guard !presented || hasLyricsToShow, isPresented != presented else { return }
        isPresented = presented
    }

    /// What the bar's Lyrics button and View › Show Lyrics toggle.
    var presentedBinding: Binding<Bool> {
        Binding(
            get: { self.isPresented },
            set: { self.setPresented($0) }
        )
    }

    var hasLyricsToShow: Bool {
        guard let playbackViewModel else { return false }
        return playbackViewModel.audiblePlayer.currentLyricTrack != nil
    }
}

/// Renders ``ImmersiveLyricsView`` in the browser's main column, in place of the page that was
/// showing. The sidebar, the queue panel and the player bar stay where they are on every other
/// screen (#438); the backdrop runs up under the toolbar so the bar reads as part of the lyrics.
struct LyricsOverlayLayer: View {
    let lyricsOverlay: LyricsOverlayController
    @ObservedObject private var presentation: LyricsPresentationState
    let keymapStore: CommandPaletteKeymapStore
    @EnvironmentObject private var settingsStore: SpotiglassSettingsStore
    @State private var keyboardFocus = LyricsKeyboardFocusProbe()
    /// Set a moment after the window shows (or when the lyrics first open, if sooner); from
    /// then on the lyrics stay built, so even the first ⌥⌘L only shows them (#674).
    @State private var isBuilt = false
    /// How much of the column's bottom the player bar covers. The lyrics run behind the bar
    /// (#474), and the column doesn't get the bar's safe area (the split view hosts it), so
    /// the browser measures the bar and hands its height in.
    let playerBarInset: CGFloat

    init(lyricsOverlay: LyricsOverlayController, keymapStore: CommandPaletteKeymapStore, playerBarInset: CGFloat = 0) {
        self.lyricsOverlay = lyricsOverlay
        _presentation = ObservedObject(wrappedValue: lyricsOverlay.presentation)
        self.keymapStore = keymapStore
        self.playerBarInset = playerBarInset
    }

    private static let buildDelay = Duration.seconds(1)

    /// The song and play-state changes the closed lyrics step out of the window for (#704): the
    /// on-screen player's, and the other service's, whose song they show while it is the one you
    /// hear (``LyricsOverlayPlayerResolver``). Position-only changes aren't in either.
    static func songChanges(of onScreenPlayer: PlaybackSessionViewModel) -> AnyPublisher<Void, Never> {
        let own = onScreenPlayer.connectionStatePublisher.dropFirst().map { _ in () }
        guard let other = onScreenPlayer.otherServicePlayer else { return own.eraseToAnyPublisher() }
        return own.merge(with: other.connectionStatePublisher.dropFirst().map { _ in () }).eraseToAnyPublisher()
    }

    /// Avoid blocking the column when `isPresented` is true before the browser has called `attach` (nil models).
    private var immersiveLyricsReady: Bool {
        presentation.isPresented && lyricsOverlay.lyricsModel != nil
    }

    var body: some View {
        ZStack {
            // The container, its hosting view and the lyrics in it are built once, closed, and
            // stay: building them on ⌥⌘L held back the lyrics' first frame (#674). Closed, the
            // lyrics are paused and the container is hidden, so it takes no clicks, keys or
            // VoiceOver.
            if isBuilt || presentation.isPresented,
                let playback = lyricsOverlay.playbackViewModel,
                let queue = lyricsOverlay.queueViewModel,
                let lyrics = lyricsOverlay.lyricsModel,
                let navigateArtist = lyricsOverlay.navigateToArtist,
                let navigateAlbum = lyricsOverlay.navigateToAlbum
            {
                LyricsOverlayFocusContainer(
                    content: LyricsOverlayContent(
                        isShowing: immersiveLyricsReady,
                        onScreenPlayer: playback,
                        queueViewModel: queue,
                        lyricsModel: lyrics,
                        navigateToArtist: navigateArtist,
                        navigateToAlbum: navigateAlbum,
                        onDismiss: { lyricsOverlay.dismiss() }
                    )
                    .environmentObject(settingsStore)
                    .environment(\.locale, settingsStore.appLocale)
                    .environment(\.spotiglassLocale, settingsStore.appLocale)
                    .environment(\.lyricsKeyboardFocus, keyboardFocus)
                    .safeAreaPadding(.bottom, playerBarInset),
                    isActive: immersiveLyricsReady,
                    keymapStore: keymapStore,
                    keyboardFocus: keyboardFocus,
                    songChanges: Self.songChanges(of: playback)
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The lines scroll unclipped for the edge fade; without this they would draw past the
        // column's edges (#438). The column runs behind the player bar, so the backdrop reaches
        // the window's bottom edge and the lines fade out above the bar (#474).
        .clipped()
        .ignoresSafeArea(.container, edges: .top)
        .allowsHitTesting(immersiveLyricsReady)
        .onChange(of: presentation.isPresented) { _, presented in
            if presented, !isBuilt { isBuilt = true }
        }
        // Built a moment after the window shows rather than with it, so the window's own first
        // frame doesn't wait for lyrics nobody asked for yet.
        .task {
            guard lyricsOverlay.buildsLyricsAhead else { return }
            // try?: it only throws when cancelled, because the layer left the window.
            try? await Task.sleep(for: Self.buildDelay)
            if !Task.isCancelled, !isBuilt { isBuilt = true }
        }
    }
}

/// What the lyrics' hosting view shows. Once built, the lyrics stay built: closed, they are
/// invisible and paused (``EnvironmentValues/lyricsAreShowing``), and opening only shows them
/// again. Building them, every line, their text and the views inside, was most of the lyrics'
/// first frame, 50-70 ms where the budget is 50 (#674). The hosting view has its own view
/// graph, so the fade is set here rather than taken from the change that opened them.
struct LyricsOverlayContent: View {
    let isShowing: Bool
    let onScreenPlayer: PlaybackSessionViewModel
    let queueViewModel: QueueViewModel
    let lyricsModel: ImmersiveLyricsViewModel
    let navigateToArtist: (ArtistTapTarget) -> Void
    let navigateToAlbum: (AlbumTapTarget, String, URL?) -> Void
    let onDismiss: () -> Void

    var body: some View {
        LyricsOverlayPlayerResolver(
            onScreenPlayer: onScreenPlayer,
            queueViewModel: queueViewModel,
            lyricsModel: lyricsModel,
            navigateToArtist: navigateToArtist,
            navigateToAlbum: navigateToAlbum,
            onDismiss: onDismiss
        )
        .modifier(LyricsFollowSongOnceShown(isShowing: isShowing))
        .allowsHitTesting(isShowing)
        .accessibilityHidden(!isShowing)
        // Only the opacity fades. They also grew from 98 %, but a scale reaches the lyrics' scroll
        // view, an AppKit scroll view under SwiftUI: each frame of the fade moved its scroll
        // offset and ran a second pass that laid its lines out again, about 5 ms a refresh, and
        // as a line left the scaled view, a pass of 12-15 ms (#987).
        .animation(.easeOut(duration: LyricsOverlayController.fadeSeconds)) { lyrics in
            lyrics.opacity(isShowing ? 1 : 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Sets ``EnvironmentValues/lyricsAreShowing``, whether the built lyrics follow the song.
/// Closing stops them at once. Opening starts them right after the frame that shows them: in
/// ⌥⌘L's own frame, catching up with the song (the current line, every line's style around it,
/// the scroll to it) took 20-30 ms at the full window size and pushed that frame past 50 ms
/// (#870). The lyrics fade in from nothing, so the frame they spend on their last position
/// can't be seen.
struct LyricsFollowSongOnceShown: ViewModifier {
    let isShowing: Bool

    @State private var followsSong = false
    /// Counts opens and closes, so a close before the frame after an open ends wins.
    @State private var change = 0

    func body(content: Content) -> some View {
        content
            .environment(\.lyricsAreShowing, followsSong && isShowing)
            // Appearing open (built by ⌥⌘L, or put back in the window by it after a skip, #704)
            // is an open too: the lyrics follow the song from the frame after it.
            .onAppear { follow(isShowing) }
            .onChange(of: isShowing) { _, showing in follow(showing) }
    }

    private func follow(_ showing: Bool) {
        change += 1
        guard showing else {
            followsSong = false
            return
        }
        let open = change
        AfterThisFrame.run {
            guard change == open else { return }
            followsSong = true
        }
    }
}

/// Shows the lyrics of the song in the player bar (``PlaybackSessionViewModel/audiblePlayer``,
/// #486): the on-screen player, or the other service's while its music is the one you hear,
/// playing or paused. The bar, View › Show Lyrics and the pop-out window follow the same player.
struct LyricsOverlayPlayerResolver: View {
    @ObservedObject var onScreenPlayer: PlaybackSessionViewModel
    let queueViewModel: QueueViewModel
    let lyricsModel: ImmersiveLyricsViewModel
    let navigateToArtist: (ArtistTapTarget) -> Void
    let navigateToAlbum: (AlbumTapTarget, String, URL?) -> Void
    let onDismiss: () -> Void

    var body: some View {
        let player = onScreenPlayer.audiblePlayer
        ImmersiveLyricsView(
            playbackViewModel: player,
            queueViewModel: queueViewModel,
            lyricsModel: lyricsModel,
            navigateToArtist: navigateToArtist,
            navigateToAlbum: navigateToAlbum,
            onDismiss: onDismiss,
            followsOtherService: player !== onScreenPlayer
        )
        .id(ObjectIdentifier(player))
    }
}
