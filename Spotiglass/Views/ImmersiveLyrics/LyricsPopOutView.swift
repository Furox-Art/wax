import SwiftUI

/// The lyric position for "now", shared by the lyrics view and the pop-out: it follows the
/// player's progress every frame while music plays and holds still while paused. Only this
/// content re-renders on a new position (#409).
struct LyricsPositionReader<Content: View>: View {
    @ObservedObject var playbackViewModel: PlaybackSessionViewModel
    /// The song whose lyric timing shift (#640) the position follows.
    let songID: String?
    var timingStore: LyricsTimingStore = .shared
    @ViewBuilder let content: (_ positionMs: Int) -> Content
    /// Closed lyrics stay built (#674) but stop following the song: a frame each 1/60 s for
    /// nobody to see.
    @Environment(\.lyricsAreShowing) private var isShowing
    /// Counts the saved timing changing while the lyrics show. Only this view follows the store,
    /// not the window around it: letting go of a hold rebuilt the whole pop-out, its header and
    /// controls too, and the main window's closed lyrics with it (#867). Closed lyrics read the
    /// timing again when they open.
    @State private var timingRevision = 0

    private var offsetMs: Int {
        _ = timingRevision
        return timingStore.offsetMs(for: songID)
    }

    var body: some View {
        #if DEBUG
            let _ = ViewBodyTally.record("LyricsPositionReader:\(songID ?? "-")")
        #endif
        positionTimeline
            .onReceive(timingStore.objectWillChange) { _ in
                if isShowing { timingRevision &+= 1 }
            }
    }

    private var positionTimeline: some View {
        // Read here, in this view's own update, so a new timing updates it.
        let offsetMs = offsetMs
        return PlaybackProgressReader(progress: playbackViewModel.progress) { anchor in
            let advancing = anchor?.isAdvancing == true
            // One timeline, paused while the song is or the lyrics are closed, rather than a
            // timeline only while the song plays: switching between the two built everything
            // under it again, every line of the lyrics, on each play and pause, and the closed
            // lyrics in the main window too (#674).
            TimelineView(.animation(minimumInterval: nil, paused: !(advancing && isShowing))) { context in
                let positionMs =
                    if let anchor, advancing {
                        anchor.interpolatedPositionMs(at: context.date)
                    } else {
                        Self.staticPositionMs(anchor: anchor, connectionState: playbackViewModel.connectionState)
                    }
                content(LrcLineParser.effectivePositionMs(positionMs: positionMs, offsetMs: offsetMs))
            }
        }
    }

    /// Frozen position when paused or between anchors.
    static func staticPositionMs(
        anchor: PlaybackProgressAnchor?,
        connectionState: PlaybackConnectionState
    ) -> Int {
        if let anchor {
            return anchor.positionMilliseconds
        }
        switch connectionState {
        case .playing(let nowPlaying):
            return nowPlaying.positionMilliseconds
        case .paused(let nowPlaying):
            return nowPlaying?.positionMilliseconds ?? 0
        case .disconnected, .connecting, .ready, .transferring, .unavailable, .error:
            return 0
        }
    }
}

/// Where the playing song is right now.
@MainActor
enum LyricsPlaybackPosition {
    /// The song's position, without any lyric timing shift.
    static func rawMs(playbackViewModel: PlaybackSessionViewModel, now: Date = Date()) -> Int {
        let anchor = playbackViewModel.progress.anchor
        if let anchor, anchor.isAdvancing {
            return anchor.interpolatedPositionMs(at: now)
        }
        return LyricsPositionReader<EmptyView>.staticPositionMs(
            anchor: anchor,
            connectionState: playbackViewModel.connectionState
        )
    }
}

/// Content of the pop-out lyrics window (#439). It shows whatever the app is playing: the music
/// you hear, from the service on screen or the other one, through the same app-scoped players the
/// main window's player bar uses, so it never starts or owns a player of its own.
struct LyricsPopOutRoot: View {
    let playbackHosts: SpotiglassPlaybackHosts
    @ObservedObject var serviceStore: MusicServiceStore
    /// Space, Next and Previous as bound in Settings › Keyboard.
    let keymapStore: CommandPaletteKeymapStore
    /// Where the window's lyrics come from: LRCLIB through the app-wide cache, or a stand-in in tests.
    var makeLyricsModel: @MainActor () -> ImmersiveLyricsViewModel = { ImmersiveLyricsViewModel() }
    /// Counts Apple Music's player coming into being, so the window looks again once a main
    /// window has made it.
    @State private var appleMusicCreations = 0

    var body: some View {
        let _ = appleMusicCreations
        Group {
            if let service = serviceStore.active, let onScreenPlayer = player(for: service) {
                LyricsPopOutPlayerResolver(
                    onScreenPlayer: onScreenPlayer,
                    keymapStore: keymapStore,
                    makeLyricsModel: makeLyricsModel
                )
            } else {
                LyricsPopOutView(player: nil, keymapStore: keymapStore, makeLyricsModel: makeLyricsModel)
            }
        }
        // If every main window is closed, the Spotify player's page moves in here instead of
        // being torn down, so the music keeps playing. With a main window open this stays empty.
        .background {
            SpotiglassPlaybackHostView(host: playbackHosts.spotify)
                .frame(width: 1, height: 1)
                .opacity(0.01)
                .accessibilityHidden(true)
        }
        .onReceive(playbackHosts.appleMusicCreated) { appleMusicCreations += 1 }
    }

    private func player(for service: MusicService) -> PlaybackSessionViewModel? {
        switch service {
        case .spotify: playbackHosts.spotify.playbackViewModel
        // Only a player a main window made: this window never creates (or connects) one, so with
        // none made yet there is nothing to follow.
        case .appleMusic: playbackHosts.appleMusicIfCreated?.playbackViewModel
        }
    }
}

/// Follows the music you hear (``PlaybackSessionViewModel/audiblePlayer``): the on-screen player,
/// or the other service's while that one plays and this one doesn't (#396).
private struct LyricsPopOutPlayerResolver: View {
    @ObservedObject var onScreenPlayer: PlaybackSessionViewModel
    let keymapStore: CommandPaletteKeymapStore
    let makeLyricsModel: @MainActor () -> ImmersiveLyricsViewModel

    var body: some View {
        let player = onScreenPlayer.audiblePlayer
        LyricsPopOutView(player: player, keymapStore: keymapStore, makeLyricsModel: makeLyricsModel)
            .id(ObjectIdentifier(player))
    }
}

struct LyricsPopOutView: View {
    let player: PlaybackSessionViewModel?
    let keymapStore: CommandPaletteKeymapStore
    var makeLyricsModel: @MainActor () -> ImmersiveLyricsViewModel = { ImmersiveLyricsViewModel() }

    var body: some View {
        if let player {
            LyricsPopOutPlayerView(playbackViewModel: player, lyricsModel: makeLyricsModel())
                .background {
                    LyricsPopOutKeyMonitor(keymapStore: keymapStore, player: player)
                        .frame(width: 0, height: 0)
                }
        } else {
            LyricsPopOutChrome(track: nil) {
                LyricsPopOutEmptyState()
            }
        }
    }
}

private struct LyricsPopOutPlayerView: View {
    @ObservedObject var playbackViewModel: PlaybackSessionViewModel
    /// Its own phase, but the fetched lyrics are shared: the lyrics cache and in-flight requests
    /// are app-wide, so the main lyrics view and this window never fetch the same song twice.
    @StateObject private var lyricsModel: ImmersiveLyricsViewModel
    @EnvironmentObject private var settingsStore: SpotiglassSettingsStore
    /// Each song's own lyric timing, fixed by holding the lyrics (#640). Not observed here: only
    /// the lyrics' ``LyricsPositionReader`` follows it, so saving a timing leaves the rest of the
    /// window alone (#867).
    private let timingStore = LyricsTimingStore.shared
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        playbackViewModel: PlaybackSessionViewModel, lyricsModel: @autoclosure @escaping () -> ImmersiveLyricsViewModel
    ) {
        self.playbackViewModel = playbackViewModel
        // Made once for the life of this view, like any `@StateObject`.
        _lyricsModel = StateObject(wrappedValue: lyricsModel())
    }

    private var content: LyricsPopOutContent {
        .of(
            playbackViewModel.connectionState,
            playerPushesState: playbackViewModel.playerPushesState,
            service: playbackViewModel.service
        )
    }

    /// What plays, shown in the header whether or not it has lyrics.
    private var track: PlaybackNowPlaying? {
        content.track
    }

    /// What plays when it can have lyrics: a song, not a podcast episode or a local file.
    private var lyricTrack: PlaybackNowPlaying? {
        if case .lyrics(let track) = content { track } else { nil }
    }

    var body: some View {
        LyricsPopOutChrome(
            track: track,
            service: playbackViewModel.service,
            status: content.status,
            notice: playbackViewModel.refusedPlayPause,
            player: playbackViewModel
        ) {
            switch content {
            case .nothingPlaying:
                LyricsPopOutEmptyState()
            case .status(_, _, let invitesPlay):
                // The header says what's going on, as the player bar does; the hint to play
                // something only fits when nothing is loaded.
                if invitesPlay {
                    LyricsPopOutEmptyState()
                }
            case .noLyrics:
                LyricsPopOutEmptyState(message: SpotiglassL10n.string("lyrics.error.noLyrics"))
            case .lyrics:
                fullLyrics
            }
        } stripLine: {
            if let track {
                LyricsPositionReader(
                    playbackViewModel: playbackViewModel,
                    songID: lyricTrack?.uri,
                    timingStore: timingStore
                ) { positionMs in
                    LyricsPopOutStripLine(
                        // Without lyrics there's no line to show, whatever the last song left.
                        phase: lyricTrack == nil ? .idle : lyricsModel.phase,
                        track: track,
                        notice: playbackViewModel.refusedPlayPause,
                        positionMs: positionMs
                    )
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // The same hold as the full window (#643): the strip shows the held line in place
                // of the one being sung, and moves one line per `holdLinePitch` of drag.
                .lyricsTimingHold(
                    playbackViewModel: playbackViewModel,
                    songID: lyricTrack?.uri,
                    lyrics: loadedLyrics,
                    textSize: settingsStore.settings.appearance.lyricsTextMetrics,
                    linePitch: LyricsPopOutStripLine.holdLinePitch,
                    store: timingStore
                )
            }
        }
        .task(id: lyricTrack?.uri) {
            guard let lyricTrack else {
                // No song to show lyrics for (an episode, a local file, nothing playing): the song
                // that failed offline no longer waits for the connection, or it would load in the
                // background each time its wait ends (#724).
                lyricsModel.stopWaitingForConnection()
                return
            }
            await lyricsModel.load(track: lyricTrack)
        }
        // Window closed: the same, as the main window's lyrics do when they close.
        .onDisappear { lyricsModel.stopWaitingForConnection() }
    }

    private var loadedLyrics: FetchedLyrics? {
        if case .ready(let lyrics) = lyricsModel.phase { lyrics } else { nil }
    }

    private var fullLyrics: some View {
        GeometryReader { geo in
            LyricsPositionReader(
                playbackViewModel: playbackViewModel,
                songID: lyricTrack?.uri,
                timingStore: timingStore
            ) { positionMs in
                ImmersiveLyricsLyricsPhaseColumn(
                    lyricsModel: lyricsModel,
                    currentTrack: lyricTrack,
                    positionMs: positionMs,
                    reduceMotion: reduceMotion,
                    usesLyricsScrollEdgeFade: !reduceTransparency && !reduceMotion,
                    lyricsTextSize: settingsStore.settings.appearance.lyricsTextMetrics,
                    maxHeight: geo.size.height,
                    onSeek: { ms in
                        let target = LrcLineParser.songPositionMs(
                            lyricsPositionMs: ms,
                            offsetMs: timingStore.offsetMs(for: lyricTrack?.uri)
                        )
                        Task { await playbackViewModel.seek(to: target) }
                    }
                )
            }
        }
        // The lyrics scroll draws past its frame (for the active line's glow); in this small
        // window that put scrolled-away lines under the title row. Sideways the timing hold's
        // box around a line may reach past it (#640).
        .clipShape(HorizontalOverhangClip(overhang: LyricsTimingHighlight.boxOverhang))
        // Right-click and hold anywhere on the lyrics to fix the song's timing (#640).
        .lyricsTimingHold(
            playbackViewModel: playbackViewModel,
            songID: lyricTrack?.uri,
            lyrics: loadedLyrics,
            textSize: settingsStore.settings.appearance.lyricsTextMetrics,
            store: timingStore
        )
    }
}

/// The glass, header, controls and menu, shared by every state of the window (#977). Its size is
/// the one you picked: slim (one row), medium (adds the progress bar and every control) or with
/// the lyrics between the two. The heart ends the controls (#982); Keep on Top is in the menu.
private struct LyricsPopOutChrome<Body: View, StripLine: View>: View {
    let track: PlaybackNowPlaying?
    /// Whose song plays, for the heart.
    let service: MusicService?
    /// The player bar's two lines while no song is there to name them (connecting, an error).
    let status: (title: String, subtitle: String)?
    /// A refused play / pause (#437): its title replaces the artist line for a moment, as on the
    /// player bar, with the reason on hover.
    let notice: DisplayError?
    let player: PlaybackSessionViewModel?
    /// What shows under the header with the lyrics size: the lyrics, or why there are none.
    let content: () -> Body
    /// The slim size's text: the line being sung, or the title.
    let stripLine: () -> StripLine

    init(
        track: PlaybackNowPlaying?,
        service: MusicService?,
        status: (title: String, subtitle: String)?,
        notice: DisplayError?,
        player: PlaybackSessionViewModel?,
        @ViewBuilder content: @escaping () -> Body,
        @ViewBuilder stripLine: @escaping () -> StripLine
    ) {
        self.track = track
        self.service = service
        self.status = status
        self.notice = notice
        self.player = player
        self.content = content
        self.stripLine = stripLine
    }

    /// Not `@AppStorage`, which re-ran this view on every write to the defaults, a resize of any
    /// window included (#473).
    @ObservedObject private var pin = StoredFlag.lyricsPopOutPinned
    @ObservedObject private var sizes = LyricsPopOutSizeStore.shared
    private var isPinned: Bool {
        get { pin.isOn }
        nonmutating set { pin.isOn = newValue }
    }
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The system's (or the app's chosen) appearance: light is clear glass, dark is tinted glass.
    /// The content itself is always light on the glass.
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismissWindow) private var dismissWindow

    private var size: LyricsPopOutSize { sizes.size }

    var body: some View {
        #if DEBUG
            let _ = ViewBodyTally.record("LyricsPopOutChrome:\(track?.uri ?? "-")")
        #endif
        let size = size
        let shape = RoundedRectangle(cornerRadius: SpotiglassDesign.Layout.lyricsPopOutCornerRadius, style: .continuous)
        // Every part stays built at every size and only fades: a size change then builds nothing,
        // so the glass starts to move in the next frame. The hidden lyrics stand still meanwhile.
        let showsContent = size == .lyrics || (size == .medium && player == nil)
        let showsControls = size != .slim
        ZStack(alignment: .top) {
            VStack(alignment: .leading, spacing: SpotiglassDesign.spacingS) {
                header(size: size)
                // Laid out once at its full height; while the glass grows or shrinks only the part
                // above the controls shows, so the lyrics never run under them.
                content()
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .frame(height: Self.lyricsHeight, alignment: .top)
                    .frame(minHeight: 0, maxHeight: Self.lyricsHeight, alignment: .top)
                    .clipShape(HorizontalOverhangClip(overhang: LyricsTimingHighlight.boxOverhang))
                    .opacity(showsContent ? 1 : 0)
                    .allowsHitTesting(showsContent)
                    .accessibilityHidden(!showsContent)
                    .environment(\.lyricsAreShowing, showsContent)
            }
            .padding(.top, size == .slim ? Self.slimInset : Self.inset)
            .padding(.horizontal, Self.inset)
            // No minimum of its own: at the medium size the header, its spacing and the controls'
            // room add up to more than the glass, and a column that insisted on its height pushed
            // the controls 20 pt down, under the glass's bottom edge. The collapsed lyrics hang
            // into the controls' room instead, out of sight.
            .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
            .padding(.bottom, showsControls && player != nil ? SpotiglassDesign.Layout.lyricsPopOutControlsHeight : 0)

            if let player {
                LyricsPopOutControlsSection(playbackViewModel: player, heart: heart)
                    .padding(.horizontal, Self.inset)
                    .padding(.bottom, Self.inset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .opacity(showsControls ? 1 : 0)
                    .allowsHitTesting(showsControls)
                    .accessibilityHidden(!showsControls)
                    .disabled(!showsControls)
            }
        }
        // While the glass grows or shrinks, the header and the lyrics keep their place at the top
        // and the controls ride its bottom edge: nothing inside changes size on the way.
        .frame(width: LyricsPopOutSize.width, height: size.windowSize.height, alignment: .top)
        .background {
            LyricsPopOutGlass(isDark: colorScheme == .dark, reduceTransparency: reduceTransparency)
        }
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(.white.opacity(colorScheme == .dark ? 0.14 : 0.32), lineWidth: 1)
        }
        // Light text on the glass in light and dark mode alike, so the controls render for a dark
        // background.
        .environment(\.colorScheme, .dark)
        .animation(reduceMotion ? nil : LyricsPopOutSize.resizeAnimation, value: size)
        // The glass hangs from the window's top edge: the window is taller than the glass while
        // it shrinks, and that room is clear.
        .frame(maxHeight: .infinity, alignment: .top)
        // Right-click anywhere but on the lyrics, whose right-click holds their timing (#640).
        .contextMenu { menu }
        .accessibilityActions {
            ForEach(LyricsPopOutSize.allCases, id: \.self) { option in
                Button(SpotiglassL10n.string(option.titleKey)) { sizes.size = option }
            }
        }
        .ignoresSafeArea()
        // No minimum height of its own: SwiftUI adds the hidden title bar's height to whatever the
        // content asks for, which kept the slim glass 22 pt too tall. The sizes set the frame.
        .frame(minWidth: LyricsPopOutSize.width, minHeight: 0, maxHeight: .infinity)
        .background {
            LyricsPopOutWindowConfigurator(
                isPinned: isPinned,
                size: size,
                reduceMotion: reduceMotion,
                onSwipe: { grow in sizes.size = sizes.size.stepped(grow: grow) }
            )
            .frame(width: 0, height: 0)
        }
    }

    static var inset: CGFloat { SpotiglassDesign.spacingM }
    /// The slim size's row sits in the middle of its height.
    static var slimInset: CGFloat {
        (LyricsPopOutSize.slim.windowSize.height - SpotiglassDesign.Layout.lyricsPopOutSlimArtworkSize) / 2
    }
    /// The lyrics' room between the header and the controls.
    static var lyricsHeight: CGFloat {
        LyricsPopOutSize.lyrics.windowSize.height
            - SpotiglassDesign.Layout.lyricsPopOutHeaderHeight
            - SpotiglassDesign.Layout.lyricsPopOutControlsHeight
            - SpotiglassDesign.spacingS
    }

    private func header(size: LyricsPopOutSize) -> some View {
        HStack(spacing: SpotiglassDesign.spacingS) {
            ArtworkView(
                url: track?.albumArtURL,
                size: size == .slim
                    ? SpotiglassDesign.Layout.lyricsPopOutSlimArtworkSize
                    : SpotiglassDesign.Layout.lyricsPopOutArtworkSize
            )
            .accessibilityHidden(true)

            Group {
                if size == .slim, track != nil {
                    stripLine()
                } else {
                    LyricsPopOutTitleBlock(
                        title: track?.name ?? status?.title ?? SpotiglassL10n.string("lyrics.popOut.nothingPlaying"),
                        subtitle: notice?.title ?? track?.artistText ?? status?.subtitle,
                        isHeader: true
                    )
                    .help(notice?.message ?? "")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if size == .slim {
                if let player {
                    LyricsPopOutSlimControls(playbackViewModel: player)
                }
                heart
            } else if let player {
                LyricsPopOutPlayingGlyph(playbackViewModel: player)
            }
        }
    }

    /// Likes the playing song (#982), at the end of the slim row and of the row of controls.
    @ViewBuilder
    private var heart: some View {
        if let service {
            NowPlayingLikeButton(service: service, playing: track, onArtwork: true)
        }
    }

    @ViewBuilder
    private var menu: some View {
        Picker(SpotiglassL10n.string("lyrics.popOut.size"), selection: $sizes.size) {
            ForEach(LyricsPopOutSize.allCases, id: \.self) { option in
                Text(SpotiglassL10n.string(option.titleKey)).tag(option)
            }
        }
        .pickerStyle(.inline)
        Divider()
        Toggle(SpotiglassL10n.string("lyrics.popOut.pin"), isOn: $pin.isOn)
        Button(SpotiglassL10n.string("lyrics.popOut.close")) {
            dismissWindow(id: LyricsPopOutWindow.sceneID)
        }
    }
}

extension LyricsPopOutChrome where StripLine == EmptyView {
    init(
        track: PlaybackNowPlaying?,
        @ViewBuilder content: @escaping () -> Body
    ) {
        self.init(
            track: track, service: nil, status: nil, notice: nil, player: nil, content: content,
            stripLine: { EmptyView() })
    }
}

/// The pop-out's glass: clear in light mode, tinted and darkest at the top in dark mode. With
/// Reduce Transparency it is solid.
private struct LyricsPopOutGlass: View {
    let isDark: Bool
    let reduceTransparency: Bool

    var body: some View {
        if reduceTransparency {
            LinearGradient(
                colors: [Color(white: 0.10), Color(white: 0.18)],
                startPoint: .top,
                endPoint: .bottom
            )
        } else {
            ZStack {
                LyricsPopOutBlur()
                    // Clear glass lets most of the desktop through; tinted glass frosts it fully.
                    .opacity(isDark ? 1 : 0.55)
                LinearGradient(
                    colors: isDark
                        ? [.black.opacity(0.62), .black.opacity(0.34)]
                        : [.black.opacity(0.16), .black.opacity(0.26)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        }
    }
}

/// The desktop behind the window, blurred.
private struct LyricsPopOutBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.material = .hudWindow
        view.state = .active
        view.appearance = NSAppearance(named: .darkAqua)
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// The waveform in the corner of the bigger sizes: it moves while music plays.
private struct LyricsPopOutPlayingGlyph: View {
    @ObservedObject var playbackViewModel: PlaybackSessionViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isPlaying: Bool {
        if case .playing = playbackViewModel.connectionState { return true }
        return false
    }

    var body: some View {
        Image(systemName: "waveform")
            .font(.body.weight(.medium))
            .foregroundStyle(.white.opacity(0.8))
            .symbolEffect(.variableColor.iterative, isActive: isPlaying && !reduceMotion)
            // In the corner, level with the title rather than the middle of the cover.
            .frame(
                width: SpotiglassDesign.Layout.iconButtonSize,
                height: SpotiglassDesign.Layout.lyricsPopOutArtworkSize,
                alignment: .topTrailing
            )
            .accessibilityHidden(true)
    }
}

/// Previous, Play/Pause and Next, enabled by the same rules as the player bar's.
@MainActor
private struct LyricsPopOutTransportRules {
    let playbackViewModel: PlaybackSessionViewModel

    func canRun(_ commandID: String) -> Bool {
        LyricsPopOutTransport.canRun(commandID, on: playbackViewModel)
    }

    func run(_ commandID: String) {
        LyricsPopOutTransport.run(commandID, on: playbackViewModel)
    }

    var isPlaying: Bool {
        if case .playing = playbackViewModel.connectionState { return true }
        return false
    }

    var playPauseLabel: String {
        isPlaying ? SpotiglassL10n.string("playback.pause") : SpotiglassL10n.string("playback.play")
    }

    var service: MusicService { playbackViewModel.service }

    func button(_ commandID: String, font: Font) -> some View {
        let label: String
        let hint: String
        let icon: String
        let help: String
        switch commandID {
        case CommandPaletteCommandID.previousTrack:
            label = SpotiglassL10n.string("playback.controls.previous")
            hint = PlaybackControlsView.serviceString(
                "playback.controls.previous.hint", appleMusic: "playback.controls.previous.appleMusic.hint",
                service: service)
            icon = "backward.fill"
            help = SpotiglassL10n.string("tooltip.playback.previous")
        case CommandPaletteCommandID.nextTrack:
            label = SpotiglassL10n.string("playback.controls.next")
            hint = PlaybackControlsView.serviceString(
                "playback.controls.next.hint", appleMusic: "playback.controls.next.appleMusic.hint", service: service)
            icon = "forward.fill"
            help = SpotiglassL10n.string("tooltip.playback.next")
        default:
            label = playPauseLabel
            hint = PlaybackControlsView.serviceString(
                "playback.controls.playPause.hint", appleMusic: "playback.controls.playPause.appleMusic.hint",
                service: service)
            icon = isPlaying ? "pause.fill" : "play.fill"
            help = playPauseLabel
        }
        let enabled = canRun(commandID)
        return PlaybackTransportButton(
            accessibilityLabel: label,
            accessibilityHint: hint,
            isEnabled: enabled,
            action: { run(commandID) }
        ) {
            Image(systemName: icon)
                .font(font)
                .contentTransition(.symbolEffect(.replace))
                .opacity(enabled ? 1 : 0.45)
        }
        .help(help)
    }
}

/// The slim size's Play/Pause and Next.
private struct LyricsPopOutSlimControls: View {
    @ObservedObject var playbackViewModel: PlaybackSessionViewModel

    var body: some View {
        let rules = LyricsPopOutTransportRules(playbackViewModel: playbackViewModel)
        HStack(spacing: SpotiglassDesign.spacingHalf) {
            rules.button(CommandPaletteCommandID.togglePlayback, font: .title3)
            rules.button(CommandPaletteCommandID.nextTrack, font: .title3)
        }
        .foregroundStyle(.white)
    }
}

/// The bigger sizes' progress bar over Repeat, Previous, Play/Pause, Next and the heart.
private struct LyricsPopOutControlsSection<Heart: View>: View {
    @ObservedObject var playbackViewModel: PlaybackSessionViewModel
    let heart: Heart

    private var track: PlaybackNowPlaying? { playbackViewModel.connectionState.currentTrack }

    var body: some View {
        let rules = LyricsPopOutTransportRules(playbackViewModel: playbackViewModel)
        VStack(spacing: SpotiglassDesign.spacingXS) {
            // Only the bar follows each new position (#409).
            PlaybackProgressReader(progress: playbackViewModel.progress) { [playbackViewModel] anchor in
                PlaybackProgressScrubberGroup(
                    progressAnchor: anchor,
                    durationMilliseconds: track?.durationMilliseconds ?? 0,
                    isEnabled: track != nil,
                    onSeek: { milliseconds in
                        Task { await playbackViewModel.seek(to: milliseconds) }
                    }
                )
            }
            HStack(spacing: 0) {
                repeatButton
                Spacer(minLength: 0)
                rules.button(CommandPaletteCommandID.previousTrack, font: .title2)
                Spacer(minLength: 0)
                rules.button(CommandPaletteCommandID.togglePlayback, font: .title)
                Spacer(minLength: 0)
                rules.button(CommandPaletteCommandID.nextTrack, font: .title2)
                Spacer(minLength: 0)
                heart
            }
            .foregroundStyle(.white)
        }
    }

    private var repeatButton: some View {
        PlaybackTransportButton(
            accessibilityLabel: PlaybackControlsView.repeatAccessibilityLabel(playbackViewModel.repeatMode),
            accessibilityHint: SpotiglassL10n.string("playback.controls.repeat.hint"),
            isEnabled: playbackViewModel.isTransportMutationReady,
            action: { Task { await playbackViewModel.cycleRepeat() } }
        ) {
            Image(systemName: PlaybackControlsView.repeatIcon(playbackViewModel.repeatMode))
                .font(.body.weight(.medium))
                .foregroundStyle(
                    playbackViewModel.repeatMode == .off
                        ? AnyShapeStyle(.white.opacity(0.6)) : AnyShapeStyle(SpotiglassAccentStyle())
                )
        }
        .help(PlaybackTransportTooltips.repeatTooltip(currentMode: playbackViewModel.repeatMode))
    }
}

/// Title over artist: the header of the full window, and the strip while no line is being sung.
private struct LyricsPopOutTitleBlock: View {
    let title: String
    let subtitle: String?
    /// A song's title (not a lyric line) is set in small capitals, spaced a little, as in #977.
    var isHeader = false

    var body: some View {
        VStack(alignment: .leading, spacing: SpotiglassDesign.spacingHalf) {
            Text(title)
                .font(isHeader ? .system(size: 14, weight: .semibold) : .headline)
                .textCase(isHeader ? .uppercase : nil)
                .tracking(isHeader ? 0.6 : 0)
                .foregroundStyle(.white)
                .lineLimit(1)
            if let subtitle {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.72))
                    .lineLimit(1)
            }
        }
    }
}

/// The strip's text: the line being sung over "title · artist", or, with no line to show, the
/// usual title over artist (never the title twice).
struct LyricsPopOutStripLine: View {
    let phase: ImmersiveLyricsViewModel.Phase
    let track: PlaybackNowPlaying
    let notice: DisplayError?
    let positionMs: Int
    /// The hold to show; by default the one the strip's `lyricsTimingHold` modifier offers.
    var hold: LyricsTimingHold?
    @Environment(\.lyricsTimingHold) private var offeredHold

    private var timingHold: LyricsTimingHold? { hold ?? offeredHold }

    /// Drag that moves a timing hold in the strip by one line: about the height of its line.
    static let holdLinePitch: CGFloat = 24

    var body: some View {
        if let session = timingHold?.session {
            let held = LyricsPopOutStripText.held(
                session: session,
                rawPositionMs: timingHold?.rawPositionMs() ?? positionMs
            )
            // The box reaches a little past the text without moving it: less than the gap to
            // the artwork, so it never touches it.
            LyricsPopOutTitleBlock(title: held.line ?? track.name, subtitle: held.label)
                .background {
                    LyricsTimingHighlight.box
                        .padding(.horizontal, -SpotiglassDesign.spacingXS)
                        .padding(.vertical, -SpotiglassDesign.spacingXS)
                }
                .accessibilityValue(Text(held.label))
        } else {
            liveLine
        }
    }

    private var liveLine: some View {
        let lyric = LyricsPopOutStripText.lyric(
            phase: phase,
            trackDurationMs: track.durationMilliseconds,
            positionMs: positionMs
        )
        return LyricsPopOutTitleBlock(
            title: lyric ?? track.name,
            subtitle: LyricsPopOutStripText.subtitle(track: track, lyric: lyric, notice: notice),
            isHeader: lyric == nil
        )
        .help(notice?.message ?? "")
        .contentTransition(.opacity)
        .animation(.smooth(duration: 0.25), value: lyric)
    }
}

/// What the strip says, kept apart from the view so it can be tested. It runs on every frame while
/// music plays, so it finds the one line it needs instead of laying out the whole song.
enum LyricsPopOutStripText {
    /// Under the line: title · artist under a lyric, the artist under the title, and a refused
    /// play / pause's title in place of either for a moment (#437).
    static func subtitle(track: PlaybackNowPlaying, lyric: String?, notice: DisplayError?) -> String {
        if let notice { return notice.title }
        return lyric == nil ? track.artistText : "\(track.name) · \(track.artistText)"
    }

    /// While the strip's lyrics are held to fix their timing (#643): the held line and what letting
    /// go now would save, as the full window's highlight says it.
    @MainActor
    static func held(session: LyricsTimingHold.Session, rawPositionMs: Int) -> (line: String?, label: String) {
        let line = session.lines[session.heldIndex]
        let trimmed = line.words.trimmingCharacters(in: .whitespacesAndNewlines)
        return (
            trimmed.isEmpty ? nil : trimmed,
            LyricsTimingHold.label(forShiftMs: line.startTimeMs - rawPositionMs)
        )
    }

    /// The line to show for this moment, or nil when there is none (loading, no lyrics, an intro).
    static func lyric(
        phase: ImmersiveLyricsViewModel.Phase,
        trackDurationMs: Int?,
        positionMs: Int
    ) -> String? {
        guard case .ready(let lyrics) = phase else { return nil }
        let line: String
        switch lyrics {
        case .instrumental:
            return SpotiglassL10n.string("lyrics.instrumental")
        case .synced(let lines):
            // Before the first line is sung (an intro), the title shows, not a line still to come.
            guard let first = lines.first, positionMs >= first.startTimeMs else { return nil }
            line = lines[LrcLineParser.activeTimedLineIndex(positionMs: positionMs, lines: lines)].words
        case .unsyncedPlain(let lines):
            guard !lines.isEmpty else { return nil }
            line =
                lines[
                    LrcLineParser.activePlainLineIndex(
                        positionMs: positionMs,
                        durationMs: trackDurationMs ?? 1,
                        lineCount: lines.count
                    )
                ]
        }
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

private struct LyricsPopOutEmptyState: View {
    var message = SpotiglassL10n.string("lyrics.popOut.nothingPlaying.message")

    var body: some View {
        Text(message)
            .font(.body)
            .foregroundStyle(.white.opacity(0.72))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .multilineTextAlignment(.center)
            .padding(.bottom, SpotiglassDesign.spacingL)
    }
}

/// What the window has to show for the player's state.
enum LyricsPopOutContent: Equatable {
    /// No player to follow: no service is signed in.
    case nothingPlaying
    /// No song to name: connecting, nothing loaded, an error. The player bar's two lines; the hint
    /// to play something only when nothing is loaded.
    case status(title: String, subtitle: String, invitesPlay: Bool)
    /// Something plays that has no lyrics to look up: a podcast episode, a local file.
    case noLyrics(PlaybackNowPlaying)
    case lyrics(PlaybackNowPlaying)

    static func of(
        _ state: PlaybackConnectionState,
        playerPushesState: Bool = true,
        service: MusicService = .spotify
    ) -> Self {
        if let track = state.currentLyricTrack { return .lyrics(track) }
        if let track = state.currentTrack { return .noLyrics(track) }
        guard
            let lines = PlaybackControlsView.statusLines(
                for: state, playerPushesState: playerPushesState, service: service)
        else {
            return .nothingPlaying
        }
        let invitesPlay: Bool =
            switch state {
            case .ready, .paused: true
            case .disconnected, .connecting, .transferring, .playing, .unavailable, .error: false
            }
        return .status(title: lines.title, subtitle: lines.subtitle, invitesPlay: invitesPlay)
    }

    var track: PlaybackNowPlaying? {
        switch self {
        case .nothingPlaying, .status: nil
        case .noLyrics(let track), .lyrics(let track): track
        }
    }

    var status: (title: String, subtitle: String)? {
        if case .status(let title, let subtitle, _) = self { (title, subtitle) } else { nil }
    }
}

/// Clips above and below, and only `overhang` past the sides.
struct HorizontalOverhangClip: Shape {
    let overhang: CGFloat

    func path(in rect: CGRect) -> Path {
        Path(rect.insetBy(dx: -overhang, dy: 0))
    }
}
