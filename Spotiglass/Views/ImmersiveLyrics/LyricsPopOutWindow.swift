import AppKit
import Combine
import SwiftUI

/// The small lyrics window that pops out of the lyrics view and can stay above every other app
/// (#439). It is one SwiftUI `Window` scene, so opening it again brings the same window forward
/// instead of making a second one, and closing it only closes the window: playback is app-scoped.
@MainActor
enum LyricsPopOutWindow {
    static let sceneID = "lyrics-popout"
    /// Size and position are remembered under this name, the way AppKit remembers any window.
    static let frameAutosaveName = "Spotiglass Lyrics Pop-Out"
    /// The unit tests run inside the app and AppKit saves frames in the app's real preferences,
    /// so test windows never save or restore one: they can't move or resize the real pop-out.
    static let savesFrame = !AppMetadata.isRunningUnitTests
    /// Whether the window stays above other apps. On by default: that is what it is for.
    static let pinnedStorageKey = "lyrics.popOut.pinned"
    static let isPinnedByDefault = true
    /// The size it first opens at: the one with the lyrics, as before it had sizes.
    static let defaultSize = LyricsPopOutSize.lyrics.windowSize

    /// The live pop-out window, so key handling can tell it apart from the main windows.
    private static weak var window: NSWindow?

    static func isPopOut(_ candidate: NSWindow?) -> Bool {
        guard let candidate, let window else { return false }
        return candidate === window
    }

    /// Called once the content is in its window: names it for frame saving and restores the
    /// saved frame before it first shows.
    static func adopt(_ newWindow: NSWindow) {
        guard window !== newWindow else { return }
        let previous = window
        window = newWindow
        newWindow.isMovableByWindowBackground = true
        styleAsWidget(newWindow)
        guard savesFrame else { return }
        // AppKit lets one window at a time save under a name: a window that replaces an earlier
        // one still alive takes the name over, or it would silently stop saving its frame.
        previous?.setFrameAutosaveName("")
        newWindow.setFrameUsingName(frameAutosaveName)
        newWindow.setFrameAutosaveName(frameAutosaveName)
    }

    /// A piece of glass on the desktop (#977): no window buttons, no title bar, no system background
    /// behind the rounded glass, and no free resizing: it has three sizes, picked with a two-finger
    /// swipe or its menu. ⌘W still closes it.
    static func styleAsWidget(_ window: NSWindow) {
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.styleMask.remove(.resizable)
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(button)?.isHidden = true
        }
    }

    /// The tests host the content in windows of their own size; only the real pop-out is sized
    /// by its chosen size.
    static let followsChosenSize = !AppMetadata.isRunningUnitTests

    /// Where the window goes for `size`: its top edge stays where it is, so the glass grows and
    /// shrinks downward like a drawer, moved up only as far as it must to stay on the screen.
    static func frame(for size: LyricsPopOutSize, from current: NSRect, within visible: NSRect?) -> NSRect {
        let target = size.windowSize
        var frame = NSRect(
            x: current.minX,
            y: current.maxY - target.height,
            width: target.width,
            height: target.height
        )
        if let visible {
            if frame.minY < visible.minY { frame.origin.y = visible.minY }
            if frame.maxY > visible.maxY { frame.origin.y = visible.maxY - frame.height }
            if frame.maxX > visible.maxX { frame.origin.x = visible.maxX - frame.width }
            if frame.minX < visible.minX { frame.origin.x = visible.minX }
        }
        return frame
    }

    /// Moves `window` to `size` at once; ``LyricsPopOutResize`` animates it.
    static func resize(_ window: NSWindow, to size: LyricsPopOutSize) {
        let frame = frame(for: size, from: window.frame, within: window.screen?.visibleFrame)
        guard frame != window.frame else { return }
        window.setFrame(frame, display: true)
    }

    /// Menu commands that act right where you are when the pop-out has focus: they control the
    /// music it shows. Every other menu command belongs to a main window, so that window comes
    /// forward first instead of changing out of sight behind the pop-out.
    static let commandIDsRunInPlace: Set<String> = [
        CommandPaletteCommandID.togglePlayback,
        CommandPaletteCommandID.nextTrack,
        CommandPaletteCommandID.previousTrack,
        CommandPaletteCommandID.cycleRepeat,
        CommandPaletteCommandID.seekForward,
        CommandPaletteCommandID.seekBackward,
        CommandPaletteCommandID.popOutLyrics,
    ]

    /// Popping out from a main window moves the lyrics: that window's lyrics view closes. Asked
    /// for again while the pop-out itself is in front, it only brings the pop-out forward and
    /// leaves the lyrics view in the window behind it alone.
    static func popOutClosesLyricsView(keyWindow: NSWindow?) -> Bool {
        !isPopOut(keyWindow)
    }

    /// Whether a menu command chosen while the pop-out has focus first needs a main window in front.
    static func bringsMainWindowForward(for commandID: String, keyWindow: NSWindow?) -> Bool {
        isPopOut(keyWindow) && !commandIDsRunInPlace.contains(commandID)
    }

    /// The keys the pop-out answers itself (Play/Pause, Next, Previous, as bound in Settings ›
    /// Keyboard). It needs no main window for them: they work with every main window closed.
    static let keyCommandIDs: Set<String> = [
        CommandPaletteCommandID.togglePlayback,
        CommandPaletteCommandID.nextTrack,
        CommandPaletteCommandID.previousTrack,
    ]

    /// Pinned, the window floats above other apps' windows. It can also sit over Spotiglass's own
    /// full-screen window. It does not follow you onto another app's full-screen Space: tried with
    /// `.canJoinAllSpaces` too, a regular app window stays on its own desktop. Unpinned, it is an
    /// ordinary window again.
    static let pinnedCollectionBehavior: NSWindow.CollectionBehavior = [.fullScreenAuxiliary]

    static func apply(isPinned: Bool, to window: NSWindow) {
        window.level = isPinned ? .floating : .normal
        if isPinned {
            window.collectionBehavior.insert(pinnedCollectionBehavior)
        } else {
            window.collectionBehavior.remove(pinnedCollectionBehavior)
        }
    }
}

/// The pop-out's three sizes (#977), switched with a two-finger swipe (down grows it, up shrinks
/// it) or from its menu.
enum LyricsPopOutSize: String, CaseIterable, Equatable {
    /// Cover, title and artist (or the line being sung), Play/Pause and Next.
    case slim
    /// Adds the progress bar and the whole row of controls.
    case medium
    /// The medium size with the lyrics between the title and the controls.
    case lyrics

    static let width = SpotiglassDesign.Layout.lyricsPopOutWidth

    var windowSize: CGSize {
        switch self {
        case .slim: CGSize(width: Self.width, height: SpotiglassDesign.Layout.lyricsPopOutSlimHeight)
        case .medium: CGSize(width: Self.width, height: SpotiglassDesign.Layout.lyricsPopOutMediumHeight)
        case .lyrics: CGSize(width: Self.width, height: SpotiglassDesign.Layout.lyricsPopOutLyricsHeight)
        }
    }

    /// One size bigger or smaller; the ends stay where they are.
    func stepped(grow: Bool) -> LyricsPopOutSize {
        let all = Self.allCases
        guard let index = all.firstIndex(of: self) else { return self }
        let next = grow ? all.index(after: index) : all.index(before: index)
        return all.indices.contains(next) ? all[next] : self
    }

    var titleKey: String {
        switch self {
        case .slim: "lyrics.popOut.size.slim"
        case .medium: "lyrics.popOut.size.medium"
        case .lyrics: "lyrics.popOut.size.lyrics"
        }
    }

    /// How long the glass takes to grow or shrink; the content fades in step with it.
    static let resizeDuration: TimeInterval = 0.34
    /// Fast at first, settling softly.
    static let resizeAnimation = Animation.timingCurve(0.32, 0.72, 0, 1, duration: resizeDuration)
    static let storageKey = "lyrics.popOut.size"
}

/// The size you picked for the pop-out, remembered between launches (in memory only under the
/// unit tests, which share the app's defaults).
@MainActor
final class LyricsPopOutSizeStore: ObservableObject {
    static let shared = LyricsPopOutSizeStore(defaults: AppMetadata.isRunningUnitTests ? nil : .standard)

    private let defaults: UserDefaults?
    private var stored: LyricsPopOutSize
    /// Sends a new size before anyone else hears of it, SwiftUI included, so the window can make
    /// room first (#983).
    let willChange = PassthroughSubject<LyricsPopOutSize, Never>()
    /// Sent once the new size is stored, not before as `@Published` does. SwiftUI can redraw right
    /// inside that notice (a window just opened did, and so did a layout forced while the window
    /// made room): it then drew the old size, counted itself up to date and never drew the new one.
    let objectWillChange = ObservableObjectPublisher()

    var size: LyricsPopOutSize {
        get { stored }
        set {
            guard newValue != stored else { return }
            willChange.send(newValue)
            stored = newValue
            objectWillChange.send()
            defaults?.set(newValue.rawValue, forKey: LyricsPopOutSize.storageKey)
        }
    }

    init(defaults: UserDefaults?) {
        self.defaults = defaults
        stored =
            defaults?.string(forKey: LyricsPopOutSize.storageKey).flatMap(LyricsPopOutSize.init(rawValue:)) ?? .lyrics
    }
}

/// Turns a two-finger swipe on the trackpad into one size step: down grows the glass, up shrinks
/// it, one step per swipe however far it goes. A mouse wheel and the swipe's coasting after the
/// fingers lift don't count.
struct LyricsPopOutSwipe {
    /// Finger travel, in points, before a swipe counts.
    static let threshold: CGFloat = 18

    private var travel: CGFloat = 0
    private(set) var isTracking = false
    private var hasStepped = false

    /// `fingersDown`: how far the fingers moved down in this event (negative: up).
    /// Returns true to grow, false to shrink, nil while nothing is decided.
    mutating func handle(phase: NSEvent.Phase, fingersDown: CGFloat, sideways: CGFloat) -> Bool? {
        if phase.contains(.began) || phase.contains(.mayBegin) {
            travel = 0
            hasStepped = false
            isTracking = true
        }
        guard isTracking else { return nil }
        if phase.contains(.ended) || phase.contains(.cancelled) {
            isTracking = false
            return nil
        }
        guard !hasStepped, abs(fingersDown) >= abs(sideways) else { return nil }
        travel += fingersDown
        guard abs(travel) >= Self.threshold else { return nil }
        hasStepped = true
        return travel > 0
    }

    /// Where the fingers went in `event`, whichever way the trackpad scrolls (natural or not).
    static func fingersDown(_ event: NSEvent) -> CGFloat {
        event.isDirectionInvertedFromDevice ? event.scrollingDeltaY : -event.scrollingDeltaY
    }

    static func fingersSideways(_ event: NSEvent) -> CGFloat {
        abs(event.scrollingDeltaX)
    }
}

/// Hands the hosting `NSWindow` to ``LyricsPopOutWindow``, keeps its level in step with the pin
/// and its frame in step with the chosen size, and turns two-finger swipes on it into size steps.
struct LyricsPopOutWindowConfigurator: NSViewRepresentable {
    let isPinned: Bool
    let size: LyricsPopOutSize
    let reduceMotion: Bool
    /// A swipe asked for one size bigger (true) or smaller (false).
    let onSwipe: (Bool) -> Void

    func makeNSView(context: Context) -> ProbeView {
        ProbeView(isPinned: isPinned, size: size, reduceMotion: reduceMotion, onSwipe: onSwipe)
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.reduceMotion = reduceMotion
        nsView.onSwipe = onSwipe
        nsView.isPinned = isPinned
        nsView.size = size
    }

    static func dismantleNSView(_ nsView: ProbeView, coordinator: ()) {
        nsView.stopSwipes()
    }

    final class ProbeView: NSView {
        var isPinned: Bool {
            didSet { if isPinned != oldValue { applyPin() } }
        }
        var size: LyricsPopOutSize {
            didSet { if size != oldValue { applySize(animated: !reduceMotion) } }
        }
        var reduceMotion: Bool
        var onSwipe: (Bool) -> Void
        private var swipe = LyricsPopOutSwipe()
        private var monitor: Any?
        private let resize = LyricsPopOutResize()
        private var sizeChanges: AnyCancellable?

        init(isPinned: Bool, size: LyricsPopOutSize, reduceMotion: Bool, onSwipe: @escaping (Bool) -> Void) {
            self.isPinned = isPinned
            self.size = size
            self.reduceMotion = reduceMotion
            self.onSwipe = onSwipe
            super.init(frame: .zero)
            // Told before the view hears of it: a bigger glass gets its room, and the content its
            // place in that room, before the glass starts to grow. Grown in the same update, the old
            // glass first sat as far from the window's bottom as before (AppKit keeps layers there)
            // and slid up from there.
            sizeChanges = LyricsPopOutSizeStore.shared.willChange
                .sink { [weak self] next in
                    MainActor.assumeIsolated { self?.makeRoom(for: next) }
                }
        }

        private func makeRoom(for next: LyricsPopOutSize) {
            guard let window, LyricsPopOutWindow.followsChosenSize, next.windowSize.height > window.frame.height
            else { return }
            resize.run(window, to: next)
            window.contentView?.layoutSubtreeIfNeeded()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else {
                stopSwipes()
                return
            }
            LyricsPopOutWindow.adopt(window)
            applyPin()
            applySize(animated: false)
            startSwipes()
        }

        private func applyPin() {
            guard let window else { return }
            LyricsPopOutWindow.apply(isPinned: isPinned, to: window)
        }

        private func applySize(animated: Bool) {
            guard let window, LyricsPopOutWindow.followsChosenSize else { return }
            if animated {
                resize.run(window, to: size)
            } else {
                resize.stop()
                LyricsPopOutWindow.resize(window, to: size)
            }
        }

        private func startSwipes() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self else { return event }
                return MainActor.assumeIsolated { self.handleScroll(event) } ? nil : event
            }
        }

        func stopSwipes() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            resize.stop()
        }

        /// True when the scroll was a size swipe and nothing else should get it.
        func handleScroll(_ event: NSEvent) -> Bool {
            guard event.window === window, event.hasPreciseScrollingDeltas, event.momentumPhase.isEmpty else {
                return false
            }
            return handleSwipe(
                phase: event.phase,
                fingersDown: LyricsPopOutSwipe.fingersDown(event),
                sideways: LyricsPopOutSwipe.fingersSideways(event),
                at: event.locationInWindow
            )
        }

        /// One trackpad scroll event of a swipe at `point` (window coordinates); the latency probe
        /// hands its swipe in here.
        func handleSwipe(phase: NSEvent.Phase, fingersDown: CGFloat, sideways: CGFloat, at point: NSPoint) -> Bool {
            guard let window else { return false }
            let begins = phase.contains(.began) || phase.contains(.mayBegin)
            // With the lyrics showing, a swipe that starts on them scrolls them instead.
            if begins, !swipe.isTracking,
                !LyricsPopOutSwipeArea.resizes(size: size, at: point, in: window.contentView?.bounds ?? .zero)
            {
                return false
            }
            guard swipe.isTracking || begins else { return false }
            if let grow = swipe.handle(phase: phase, fingersDown: fingersDown, sideways: sideways) {
                onSwipe(grow)
            }
            return true
        }
    }
}

/// Gives the pop-out's window the room for a new size. The glass itself grows and shrinks inside
/// the window (SwiftUI animates it); the window only changes size twice: at once when the glass
/// will need more room, and once it has shrunk, around the smaller glass. Moving the window's
/// edge every frame instead cost 18 to 25 ms a frame (a new backing for the window each time).
@MainActor
final class LyricsPopOutResize {
    /// Waits out the glass's shrinking before the window follows; tests hand in their own wait.
    private let waitForGlass: () async -> Void
    private var trim: Task<Void, Never>?

    init(
        waitForGlass: @escaping () async -> Void = {
            // try?: only cancelled by a newer size, which then sets the window itself.
            try? await Task.sleep(for: .seconds(LyricsPopOutSize.resizeDuration))
        }
    ) {
        self.waitForGlass = waitForGlass
    }

    func run(_ window: NSWindow, to size: LyricsPopOutSize) {
        trim?.cancel()
        trim = nil
        let target = LyricsPopOutWindow.frame(for: size, from: window.frame, within: window.screen?.visibleFrame)
        guard target != window.frame else { return }
        guard target.height < window.frame.height else {
            Self.place(window, at: target)
            return
        }
        trim = Task { [weak window, waitForGlass] in
            await waitForGlass()
            guard !Task.isCancelled, let window else { return }
            // From where the window is now: dragged meanwhile, it stays where it was put.
            Self.place(
                window,
                at: LyricsPopOutWindow.frame(for: size, from: window.frame, within: window.screen?.visibleFrame)
            )
        }
    }

    func stop() {
        trim?.cancel()
        trim = nil
    }

    private static func place(_ window: NSWindow, at frame: NSRect) {
        window.setFrame(frame, display: true)
        window.invalidateShadow()
    }
}

/// Where on the pop-out a two-finger swipe changes its size: anywhere, except on the lyrics,
/// where it scrolls them.
enum LyricsPopOutSwipeArea {
    /// `point` in window coordinates (origin bottom left) of a window with `bounds`. The glass
    /// hangs from the window's top edge (the window can be taller for a moment while it shrinks).
    static func resizes(size: LyricsPopOutSize, at point: NSPoint, in bounds: NSRect) -> Bool {
        guard size == .lyrics else { return true }
        let fromTop = bounds.maxY - point.y
        let fromBottom = point.y - (bounds.maxY - size.windowSize.height)
        return fromTop <= SpotiglassDesign.Layout.lyricsPopOutHeaderHeight
            || fromBottom <= SpotiglassDesign.Layout.lyricsPopOutControlsHeight
    }
}

/// What the pop-out's Previous, Play/Pause and Next do and when they can, for its buttons and its
/// keys alike: the same rules as the player bar's.
@MainActor
enum LyricsPopOutTransport {
    static func canRun(_ commandID: String, on player: PlaybackSessionViewModel) -> Bool {
        switch commandID {
        case CommandPaletteCommandID.togglePlayback:
            player.isPlaybackToggleReady
        case CommandPaletteCommandID.previousTrack:
            player.connectionState.hasTrackToSkipFrom && !player.isSkipCommandPending
        case CommandPaletteCommandID.nextTrack:
            player.connectionState.hasTrackToSkipFrom
                && !player.isSkipCommandPending
                && !player.isNextCommandLockedOut
        default:
            false
        }
    }

    static func run(_ commandID: String, on player: PlaybackSessionViewModel) {
        guard canRun(commandID, on: player) else { return }
        switch commandID {
        case CommandPaletteCommandID.togglePlayback:
            player.requestTogglePlayPause()
        case CommandPaletteCommandID.previousTrack:
            Task { await player.previous() }
        case CommandPaletteCommandID.nextTrack:
            Task { await player.next() }
        default:
            break
        }
    }

    /// The pop-out command a key press in the pop-out stands for, if any.
    static func commandID(for event: NSEvent, keymapStore: CommandPaletteKeymapStore) -> String? {
        guard event.type == .keyDown, !event.isARepeat, LyricsPopOutWindow.isPopOut(event.window) else { return nil }
        return keymapStore.commandBindings(for: event, context: .signedIn)
            .map(\.command)
            .first(where: LyricsPopOutWindow.keyCommandIDs.contains)
    }
}

/// Answers the pop-out's own transport keys. Main windows' key handling leaves the pop-out alone,
/// so these keys keep working when every main window is closed.
struct LyricsPopOutKeyMonitor: NSViewRepresentable {
    let keymapStore: CommandPaletteKeymapStore
    let player: PlaybackSessionViewModel

    func makeCoordinator() -> Coordinator {
        Coordinator(keymapStore: keymapStore, player: player)
    }

    func makeNSView(context: Context) -> NSView {
        context.coordinator.start()
        return NSView(frame: .zero)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.keymapStore = keymapStore
        context.coordinator.player = player
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stop()
    }

    @MainActor
    final class Coordinator {
        var keymapStore: CommandPaletteKeymapStore
        var player: PlaybackSessionViewModel
        private var monitor: Any?

        init(keymapStore: CommandPaletteKeymapStore, player: PlaybackSessionViewModel) {
            self.keymapStore = keymapStore
            self.player = player
        }

        func start() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                return MainActor.assumeIsolated { self.handle(event) } ? nil : event
            }
        }

        func stop() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
            monitor = nil
        }

        /// True when the key was the pop-out's and it acted on it.
        func handle(_ event: NSEvent) -> Bool {
            guard let commandID = LyricsPopOutTransport.commandID(for: event, keymapStore: keymapStore),
                LyricsPopOutTransport.canRun(commandID, on: player)
            else { return false }
            LyricsPopOutTransport.run(commandID, on: player)
            return true
        }
    }
}

extension StoredFlag {
    /// Whether the pop-out lyrics window stays above other apps.
    static let lyricsPopOutPinned = StoredFlag.app(
        key: LyricsPopOutWindow.pinnedStorageKey,
        defaultValue: LyricsPopOutWindow.isPinnedByDefault
    )
}
