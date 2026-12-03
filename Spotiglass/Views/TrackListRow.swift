import SwiftUI

/// Geometry every row that renders a track shares.
///
/// The playlist row and the queue row had drifted into two designs of the same
/// thing: 40 against 44 point artwork, one against two title lines, different
/// padding, and hover tints a hundredth of an alpha apart, which reads as a
/// rendering bug rather than a state. The playlist row is the reference,
/// because it is the one backed by a real Mac table (#140).
enum TrackRowMetrics {
    static let artworkSize: CGFloat = SpotiglassDesign.Layout.trackRowArtworkSize
    static let verticalPadding: CGFloat = SpotiglassDesign.spacingXS
    static let horizontalPadding: CGFloat = SpotiglassDesign.spacingXS
    static let titleLineLimit: Int = 1
    /// The row that is playing right now.
    static let currentTintOpacity: Double = 0.10
    /// Pointer feedback, only on surfaces that draw their own highlights.
    static let hoverTintOpacity: Double = 0.05
    /// A selected row in a stack (search results, Home), where no table paints the selection.
    static let selectedTintOpacity: Double = 0.16
}

enum TrackRowVisualState: Equatable {
    case unselected
    case selected
    case current
    case selectedAndCurrent

    static func resolve(isSelected: Bool, isCurrent: Bool) -> Self {
        switch (isSelected, isCurrent) {
        case (true, true): .selectedAndCurrent
        case (true, false): .selected
        case (false, true): .current
        case (false, false): .unselected
        }
    }

    var showsSelectionIndicator: Bool {
        self == .selected || self == .selectedAndCurrent
    }
}

enum TrackRowPlaybackAction: Equatable {
    case play
    case pause

    var label: String {
        switch self {
        case .play:
            SpotiglassL10n.string("browser.track.play")
        case .pause:
            SpotiglassL10n.string("playback.pause")
        }
    }

    var iconSystemName: String {
        switch self {
        case .play:
            "play.fill"
        case .pause:
            "pause.fill"
        }
    }
}

enum TrackRowPlaybackInvocation: Equatable {
    case toggle(action: TrackRowPlaybackAction)
    case play(uri: String)
    case unavailable

    var isAvailable: Bool {
        self != .unavailable
    }

    var action: TrackRowPlaybackAction {
        switch self {
        case .toggle(let action):
            action
        case .play:
            .play
        case .unavailable:
            .play
        }
    }

    var label: String {
        action.label
    }

    var iconSystemName: String {
        action.iconSystemName
    }
}

struct TrackListRow: View {
    /// Width for `m:ss` / `mm:ss` monospaced durations so resize does not reflow every row’s trailing edge.
    private static let durationColumnWidth: CGFloat = SpotiglassDesign.Layout.durationColumnWidth
    /// Source-of-truth row height for the virtualized playlist track list:
    /// 40 pt artwork + 2 * spacingXS (8 pt) padding, so the artwork sits on the
    /// row's centre line with no slack left over.
    static let listRowHeight: CGFloat = SpotiglassDesign.Layout.trackRowHeight

    let trackNumber: Int
    let track: TrackRowViewModel
    let playURI: (String) -> Void
    let togglePlayPause: () -> Void
    let isCurrent: Bool
    let isPlaying: Bool
    /// The artist that was clicked, with the name this row shows for it.
    let openArtist: (MusicArtistRef) -> Void
    /// When set, the row participates in drag-to-pin for this surface (e.g. `pl:<playlistId>` or `ar:<artistID>`).
    var tracksSurfaceID: String? = nil
    /// Selection is normally painted by the enclosing native `List`. The value
    /// is also used for a small accent rail so selection cannot be mistaken for
    /// the current-track waveform. A row of a ``TrackListView`` reads it from the list instead
    /// (``TrackListRowSelection``), so a selection change doesn't build it again (#837).
    var isSelected: Bool = false
    /// Whether the row paints its own now-playing and hover tint. Inside a
    /// `List` the table owns the selected-row background, and drawing a second
    /// fill on top of it muddies selection. The playlist table passes `false`:
    /// an unselected current row may still get the neutral current tint, while
    /// a selected current row is identified by the waveform and selection rail.
    /// Surfaces that still stack rows in a plain stack keep it on.
    var drawsRowHighlights: Bool = true
    /// Whether the row takes keyboard focus itself. Inside the playlist table the
    /// `List` owns focus and arrow-key traversal, so it passes `false`. The
    /// surface that stacks rows in a plain stack (search results) keeps it on, or
    /// those rows cannot be reached without a mouse (#121).
    var isKeyboardFocusable: Bool = true
    /// Whether the row handles its own double-click and right-click menu. A ``TrackListView``
    /// handles both for all of its rows (``TrackListRowActions``), so its rows pass `false`: a
    /// row's own menu was built on each mouse-down, and its double-click gesture took the click
    /// from the table (#689). Rows in a plain stack (search results) keep both.
    var handlesClicks: Bool = true
    /// Spotify-side track-ops menu items appended after the existing menu.
    /// Built lazily so closures don't fire until the menu opens.
    var trackOpsMenuItems: (() -> AnyView)? = nil
    /// Shows the play button and the artists' links as when the pointer is on the row. Hover
    /// follows the real pointer, which a test can't move, so a test that clicks them sets this
    /// (#719, #910).
    var showsHoverControls: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    /// The table that opens this row's menu, for a row that has none of its own (#729).
    @Environment(\.trackListTableMenus) private var tableMenus
    @State private var isHovering: Bool = false

    static func playbackAction(isCurrent: Bool, isPlaying: Bool) -> TrackRowPlaybackAction {
        isCurrent && isPlaying ? .pause : .play
    }

    static func playbackInvocation(
        isCurrent: Bool,
        isPlaying: Bool,
        playableURI: String?
    ) -> TrackRowPlaybackInvocation {
        switch Self.playbackAction(isCurrent: isCurrent, isPlaying: isPlaying) {
        case .pause:
            return .toggle(action: .pause)
        case .play:
            if isCurrent {
                return .toggle(action: .play)
            }
            guard let playableURI = MusicPlayableURI.canonical(playableURI) else {
                return .unavailable
            }
            return .play(uri: playableURI)
        }
    }

    /// What double-clicking `track` with `mark` does, and the first item of its menu.
    static func playbackInvocation(of track: TrackRowViewModel, mark: TrackRowPlaybackMark)
        -> TrackRowPlaybackInvocation
    {
        playbackInvocation(isCurrent: mark.isCurrent, isPlaying: mark.isPlaying, playableURI: track.playableURI)
    }

    static func perform(
        _ invocation: TrackRowPlaybackInvocation,
        playURI: (String) -> Void,
        togglePlayPause: () -> Void
    ) {
        switch invocation {
        case .toggle:
            togglePlayPause()
        case .play(let uri):
            playURI(uri)
        case .unavailable:
            break
        }
    }

    private var rowPlaybackInvocation: TrackRowPlaybackInvocation {
        Self.playbackInvocation(
            isCurrent: isCurrent,
            isPlaying: isPlaying,
            playableURI: track.playableURI
        )
    }

    private static func isPinned(_ track: TrackRowViewModel, in store: PinnedItemsStore) -> Bool {
        guard let spotifyTrackID = track.spotifyTrackID else { return false }
        return store.isPinned(spotifyID: spotifyTrackID, kind: .track)
    }

    private func accessibilityStatusSuffix(isPinned: Bool) -> String {
        var suffix = isCurrent ? SpotiglassL10n.string("browser.trackRow.nowPlaying") : ""
        if isPinned {
            suffix += ", \(SpotiglassL10n.string("browser.pinned"))"
        }
        // The badge ("Explicit", "Unavailable", "Episode", "Local") was drawn as
        // a capsule and the unplayable state was carried by dimmed text alone,
        // and the explicit row label replaced the combined children, so both
        // were lost to VoiceOver: colour was the only carrier of "you cannot
        // play this" (#114).
        if let badge = track.badgeText, !badge.isEmpty {
            suffix += ", \(badge)"
        }
        if track.isInLibrary {
            suffix += ", \(SpotiglassL10n.string("browser.inYourLibrary"))"
        }
        return suffix
    }

    var body: some View {
        // Whether this song is pinned, read on its own: a pin of anything else leaves the row
        // alone, where observing the pins rendered every visible row on each one (#797).
        PinnedValueReader(
            fallback: false,
            value: { [track] store in Self.isPinned(track, in: store) },
            content: { isPinned in rowContent(isPinned: isPinned) }
        )
    }

    @ViewBuilder
    private func rowContent(isPinned: Bool) -> some View {
        #if DEBUG
            let _ = ViewBodyTally.record("TrackListRow:\(track.id)")
            // What the row shows of the player, so a test can tell a row came in with the current state.
            let _ = ViewBodyTally.record(
                "TrackListRowMark:\(track.id):\(isPlaying ? "playing" : isCurrent ? "paused" : "none")")
        #endif
        HStack(spacing: SpotiglassDesign.spacingS) {
            leadingColumn
                .frame(width: SpotiglassDesign.Layout.trackNumberColumnWidth, alignment: .trailing)

            ArtworkView(url: track.artworkURL, size: TrackRowMetrics.artworkSize)
                .overlay(alignment: .topTrailing) {
                    if isPinned {
                        PinnedBadge(scale: .compact)
                            .accessibilityElement()
                    }
                }

            VStack(alignment: .leading, spacing: SpotiglassDesign.spacingXXS) {
                HStack {
                    Text(track.title)
                        .font(.headline)
                        .foregroundStyle(track.isUnavailable ? .secondary : .primary)
                        .lineLimit(TrackRowMetrics.titleLineLimit)

                    if let badgeText = track.badgeText {
                        Text(badgeText)
                            .font(.caption2.weight(.medium))
                            .padding(SpotiglassDesign.Layout.badgeInsets)
                            .background(.secondary.opacity(0.15), in: Capsule())
                    }

                    if track.isInLibrary {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.spotiglassAccent)
                            .help(SpotiglassL10n.string("browser.inYourLibrary"))
                            .accessibilityHidden(true)
                    }
                }

                artistSubtitle
            }

            Spacer()

            Text(track.durationText)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: Self.durationColumnWidth, alignment: .trailing)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.vertical, TrackRowMetrics.verticalPadding)
        .padding(.horizontal, TrackRowMetrics.horizontalPadding)
        .background(selectionLook(.background))
        .overlay(alignment: .leading) { selectionLook(.rail) }
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovering = hovering
        }
        .modifier(
            TrackListPinningModifier(
                track: track,
                tracksSurfaceID: tracksSurfaceID
            )
        )
        .modifier(
            TrackListRowClickHandling(
                isOn: handlesClicks,
                invocation: rowPlaybackInvocation,
                activate: activate,
                menuItems: trackOpsMenuItems
            )
        )
        .modifier(TrackListRowKeyboardFocus(isOn: isKeyboardFocusable, activate: activateIfAvailable))
        .accessibilityElement(children: .combine)
        // VoiceOver's show-menu (VO-Shift-M) on a row of a track table, whose menu is the table's.
        .modifier(TrackListRowShowMenuAccessibility(tableMenus: handlesClicks ? nil : tableMenus, trackID: track.id))
        // The only activation used to be a raw double-tap gesture, which SwiftUI
        // never surfaces to assistive technology, and the play button existed
        // only while the pointer hovered. So VoiceOver could read a track but
        // never start one (#109).
        .modifier(
            TrackListRowActivationAccessibilityModifier(
                invocation: rowPlaybackInvocation,
                action: activate
            )
        )
        .accessibilityLabel(
            String(
                format: SpotiglassL10n.string("browser.trackRow.accessibility"),
                "\(trackNumber)",
                track.title,
                track.subtitle,
                track.durationText,
                accessibilityStatusSuffix(isPinned: isPinned)
            )
        )
    }

    @ViewBuilder
    private var artistSubtitle: some View {
        if track.artistRefs.isEmpty {
            Text(track.subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        } else {
            TrackArtistLinks(refs: track.artistRefs, areLinks: isHovering || showsHoverControls, openArtist: openArtist)
        }
    }

    /// Return on the focused row: activates it when it can be played.
    private func activateIfAvailable() -> Bool {
        guard rowPlaybackInvocation.isAvailable else { return false }
        activate()
        return true
    }

    /// Routes the same named action used by the context menu and hover control.
    private func activate() {
        Self.perform(rowPlaybackInvocation, playURI: playURI, togglePlayPause: togglePlayPause)
    }

    @ViewBuilder
    private var leadingColumn: some View {
        if isHovering || showsHoverControls, rowPlaybackInvocation.isAvailable {
            // A real button, so a single click still activates even though the
            // row itself now hands single clicks to the list for selection.
            Button(action: activate) {
                Image(systemName: rowPlaybackInvocation.iconSystemName)
                    .foregroundStyle(.spotiglassAccent)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(rowPlaybackInvocation.label)
            .accessibilityLabel(rowPlaybackInvocation.label)
            .trackRowButtonArea()
        } else if isCurrent {
            PlayingWaveformIcon(isPlaying: isPlaying)
                .frame(maxWidth: .infinity, alignment: .center)
        } else {
            // Verbatim: a string literal would make the number a key to look up in the app's
            // language, and macOS reads that language's whole strings file again for each
            // lookup. Every row a selection change touched paid for it, over a millisecond
            // each (#837).
            Text(verbatim: String(trackNumber))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func selectionLook(_ part: TrackRowSelectionLook.Part) -> TrackRowSelectionLook {
        TrackRowSelectionLook(
            part: part, trackID: track.id, isSelected: isSelected, isCurrent: isCurrent, isHovering: isHovering,
            drawsRowHighlights: drawsRowHighlights)
    }
}

/// A song row's artists, each name a link while the pointer is on the row (#910). Two or three
/// link buttons a row, each with its own hover and pointer, were most of what a song row cost to
/// build: about 5 of the 38 ms an artist page with its saved songs on screen took to open. A name
/// can only be clicked with the pointer on its row, so until then the row shows the same text, and
/// VoiceOver opens the artist from the name either way.
struct TrackArtistLinks: View {
    let refs: [MusicArtistRef]
    /// Whether the names are link buttons: the pointer is on the row.
    let areLinks: Bool
    let openArtist: (MusicArtistRef) -> Void

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(refs.enumerated()), id: \.element.id) { index, ref in
                if index > 0 {
                    Text(SpotiglassL10n.string("common.comma"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                link(ref)
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private func link(_ ref: MusicArtistRef) -> some View {
        let name = Text(ref.name)
            .font(.caption)
            .foregroundStyle(.secondary)
        if areLinks {
            Button {
                openArtist(ref)
            } label: {
                name
            }
            .buttonStyle(.spotiglassTextLink)
            .trackRowButtonArea()
        } else {
            name
                .accessibilityAddTraits(.isButton)
                .accessibilityAction(.default) { openArtist(ref) }
        }
    }
}

/// What of a ``TrackListRow`` shows whether it is selected: its tint behind the row and the accent
/// rail at its edge. Its own view, so in a ``TrackListView`` a selection change runs only this for
/// the rows it selects or leaves, not their whole bodies (#837).
struct TrackRowSelectionLook: View {
    enum Part { case background, rail }

    let part: Part
    let trackID: String
    /// Whether the row is selected, for a row outside a ``TrackListView``.
    let isSelected: Bool
    let isCurrent: Bool
    let isHovering: Bool
    let drawsRowHighlights: Bool

    @Environment(\.trackListRowSelection) private var listSelection

    var body: some View {
        if let listSelection {
            PlaybackValueReader(
                value: { listSelection.isSelected }, changes: listSelection.changes,
                content: { look(isSelected: $0) })
        } else {
            look(isSelected: isSelected)
        }
    }

    @ViewBuilder
    private func look(isSelected: Bool) -> some View {
        #if DEBUG
            let _ = ViewBodyTally.record("TrackRowSelectionLook:\(trackID):\(isSelected ? "selected" : "not selected")")
        #endif
        let visualState = TrackRowVisualState.resolve(isSelected: isSelected, isCurrent: isCurrent)
        switch part {
        case .rail:
            if visualState.showsSelectionIndicator {
                Capsule(style: .continuous)
                    .fill(.spotiglassAccent)
                    .frame(width: SpotiglassDesign.trackSelectionIndicatorWidth)
                    .padding(.vertical, TrackRowMetrics.verticalPadding)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        case .background:
            // Do not tint a selected row a second time inside the native table. The
            // neutral tint remains on an unselected current row so playback is
            // visible even when the selected row is a different track (#211).
            if drawsRowHighlights || visualState == .current {
                ZStack {
                    if isCurrent {
                        RoundedRectangle(cornerRadius: SpotiglassDesign.cornerS, style: .continuous)
                            .fill(Color.primary.opacity(TrackRowMetrics.currentTintOpacity))
                    }
                    if drawsRowHighlights, isHovering {
                        RoundedRectangle(cornerRadius: SpotiglassDesign.cornerS, style: .continuous)
                            .fill(Color.primary.opacity(TrackRowMetrics.hoverTintOpacity))
                    }
                    // Stacked rows have no table to paint their selection (#628).
                    if drawsRowHighlights, isSelected {
                        RoundedRectangle(cornerRadius: SpotiglassDesign.cornerS, style: .continuous)
                            .fill(.spotiglassAccent.opacity(TrackRowMetrics.selectedTintOpacity))
                    }
                }
            }
        }
    }
}

private struct TrackListRowActivationAccessibilityModifier: ViewModifier {
    let invocation: TrackRowPlaybackInvocation
    let action: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if invocation.isAvailable {
            content
                .accessibilityAddTraits(.isButton)
                .accessibilityAction(named: Text(invocation.label), action)
        } else {
            content
        }
    }
}

/// Keyboard focus for a row that takes it itself (``TrackListRow/isKeyboardFocusable``). A row of
/// a song list, whose table holds the focus, gets neither the focus nor the key handler: a row
/// that can't be focused never sees a key, and both were built for every row coming on screen
/// (#910).
private struct TrackListRowKeyboardFocus: ViewModifier {
    let isOn: Bool
    /// Returns whether the row was activated.
    let activate: () -> Bool

    func body(content: Content) -> some View {
        if isOn {
            content
                .focusable()
                // Return activates the focused row. Space is deliberately left alone: it
                // is the global play/pause binding, and swallowing it here would change
                // what that key does depending on which row happens to hold focus.
                .onKeyPress(.return) { activate() ? .handled : .ignored }
        } else {
            content
        }
    }
}

/// Keeps `TrackListRow` itself a plain `View` for type-checker performance; pinning is optional via `tracksSurfaceID`.
private struct TrackListPinningModifier: ViewModifier {
    let track: TrackRowViewModel
    let tracksSurfaceID: String?

    func body(content: Content) -> some View {
        if tracksSurfaceID != nil, let pinned = track.pinnedTrackItem() {
            content
                .draggable(PinnedItemTransfer(item: pinned)) {
                    PinnedItemDragPill(item: pinned)
                }
        } else {
            content
        }
    }
}

/// The double-click and right-click menu of a row that handles its own clicks
/// (``TrackListRow/handlesClicks``).
private struct TrackListRowClickHandling: ViewModifier {
    let isOn: Bool
    let invocation: TrackRowPlaybackInvocation
    let activate: () -> Void
    let menuItems: (() -> AnyView)?

    func body(content: Content) -> some View {
        if isOn {
            content
                // Double-click activates, which is what a Mac table does: a single
                // click belongs to the enclosing view so it can select. Attached
                // simultaneously so the tap recognizer cannot swallow that click.
                .simultaneousGesture(
                    TapGesture(count: 2).onEnded {
                        guard invocation.isAvailable else { return }
                        activate()
                    }
                )
                .contextMenu {
                    TrackRowMenuContent(invocation: invocation, activate: activate) {
                        if let menuItems { menuItems() }
                    }
                }
        } else {
            content
        }
    }
}

/// A song's right-click menu: play or pause first, then the rest.
struct TrackRowMenuContent<Items: View>: View {
    let invocation: TrackRowPlaybackInvocation
    let activate: () -> Void
    @ViewBuilder let items: () -> Items

    var body: some View {
        if invocation.isAvailable {
            Button(invocation.label, action: activate)
            Divider()
        }
        items()
    }
}

/// VoiceOver's show-menu on a row of a ``TrackListView``: the row has no menu of its own, so the
/// table opens its menu for the row (#729). A row with its own menu has the action already.
private struct TrackListRowShowMenuAccessibility: ViewModifier {
    let tableMenus: TrackListTableFocus?
    let trackID: String

    func body(content: Content) -> some View {
        if let tableMenus {
            content.accessibilityAction(.showMenu) { tableMenus.showMenu(forTrackID: trackID) }
        } else {
            content
        }
    }
}
