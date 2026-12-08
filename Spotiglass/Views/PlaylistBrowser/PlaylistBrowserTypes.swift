import SwiftUI

/// The browser's widths, kept outside `@State` on purpose. As `@State` each committed width
/// re-ran the whole browser body, its toolbar and the window scene on every resize step: about
/// 0.1 s per step when a window manager resizes the window from code (#473). The breakpoint rules
/// only act on the widths; the one thing on screen they decide, the sidebar's drag limit, lives in
/// ``sidebarDragLimit`` and redraws only the sidebar column's width. Not main-actor isolated, so a
/// view's `@State` can create it from its nonisolated initializer; the browser only touches it on
/// the main thread.
final class BrowserWidthSampler {
    /// The width last measured.
    var latestWidth: CGFloat = 2000
    /// The width the breakpoint rules last acted on.
    var committedWidth: CGFloat = 2000
    var lastCommitTime: CFAbsoluteTime = 0
    /// The playlist sidebar's measured width; the collapse breakpoints are worked out from it,
    /// not from its declared minimum (#459).
    var playlistSidebarWidth: CGFloat = SpotiglassDesign.sidebarWidth
    /// Commits the width a resize ends on when its last frames came inside the throttle and
    /// crossed nothing. Without it the committed width stayed at an older, wider one, and the
    /// sidebar's drag limit, worked out from it, let a drag push the split view past the window.
    var trailingCommit: Timer?
    let sidebarDragLimit = SidebarDragLimit()
    let playerBarPlacement = PlayerBarPlacement()

    /// Takes `width` as the committed one and moves the sidebar's drag limit and the player bar
    /// along.
    func commit(width: CGFloat, at time: CFAbsoluteTime) {
        committedWidth = width
        lastCommitTime = time
        sidebarDragLimit.update(browserWidth: width)
        playerBarPlacement.update(browserWidth: width)
    }

    /// Takes the latest measured width as the committed one (when a panel opens or closes).
    func commitLatestWidth(at time: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) {
        commit(width: latestWidth, at: time)
    }
}

/// The committed browser width the sidebar's drag limit (#459) is worked out from. Its own
/// object, so a new width redraws only the sidebar column's width and not the browser (#473).
final class SidebarDragLimit: ObservableObject {
    @Published private(set) var browserWidth: CGFloat = 2000

    func update(browserWidth width: CGFloat) {
        guard abs(width - browserWidth) >= 0.5 else { return }
        browserWidth = width
    }
}

/// Where the player bar floats (#976): beside the sidebar, over the page and the queue, when that
/// column is wide enough for the bar at its narrowest; across the whole window otherwise, over the
/// sidebar's bottom as it always was. Its own object, so a change moves the bar and the sidebar's
/// clearance and doesn't run the browser.
final class PlayerBarPlacement: ObservableObject {
    /// How far the bar starts from the window's leading edge: the sidebar's width, or 0.
    @Published private(set) var leadingInset: CGFloat = 0
    /// True while the bar runs under the sidebar, which then keeps its rows clear of it.
    @Published private(set) var coversSidebar = false

    private var sidebarWidth: CGFloat = SpotiglassDesign.sidebarWidth
    private var browserWidth: CGFloat = 2000
    private var isSidebarShown = true

    /// The column beside the sidebar needs this much room for the bar to float in it.
    static let minimumColumnWidth = PlaybackTransportLayoutPolicy.floatingBarMinimumWidth

    /// `animated`: the sidebar is sliding in or out, and the bar moves along with it.
    func update(
        sidebarWidth: CGFloat? = nil, browserWidth: CGFloat? = nil, isSidebarShown: Bool? = nil,
        animated: Bool = false
    ) {
        if let sidebarWidth { self.sidebarWidth = sidebarWidth }
        if let browserWidth { self.browserWidth = browserWidth }
        if let isSidebarShown { self.isSidebarShown = isSidebarShown }
        let placement = Self.placement(
            sidebarWidth: self.sidebarWidth, browserWidth: self.browserWidth, isSidebarShown: self.isSidebarShown)
        guard abs(placement.leadingInset - leadingInset) >= 0.5 || placement.coversSidebar != coversSidebar else {
            return
        }
        let apply = {
            self.leadingInset = placement.leadingInset
            self.coversSidebar = placement.coversSidebar
        }
        if animated {
            withAnimation(.smooth(duration: 0.25), apply)
        } else {
            apply()
        }
    }

    static func placement(
        sidebarWidth: CGFloat, browserWidth: CGFloat, isSidebarShown: Bool
    ) -> (leadingInset: CGFloat, coversSidebar: Bool) {
        guard isSidebarShown else { return (0, false) }
        return browserWidth - sidebarWidth >= minimumColumnWidth ? (sidebarWidth, false) : (0, true)
    }
}

/// The player bar where ``PlayerBarPlacement`` puts it. Only this runs again when it moves.
struct FloatingPlayerBarSlot<Bar: View>: View {
    @ObservedObject var placement: PlayerBarPlacement
    let bar: Bar

    var body: some View {
        bar.padding(.leading, placement.leadingInset)
    }
}

/// Keeps the sidebar's last rows clear of the player bar while the bar runs under it.
struct SidebarPlayerBarClearance: ViewModifier {
    @ObservedObject var placement: PlayerBarPlacement
    let barHeight: CGFloat

    func body(content: Content) -> some View {
        content.modifier(PlayerBarClearance(barHeight: placement.coversSidebar ? barHeight : 0))
    }
}

/// Gives the playlist sidebar its column width with the drag limit, so only this modifier runs
/// again when the committed width moves. It reads the queue flag itself, so the limit narrows in
/// the same update that brings the queue column in, not one update after it.
struct PlaylistSidebarColumnWidth: ViewModifier {
    @ObservedObject var limit: SidebarDragLimit
    @ObservedObject var queuePanel: StoredFlag

    func body(content: Content) -> some View {
        content.navigationSplitViewColumnWidth(
            min: SpotiglassDesign.playlistSidebarMinWidth,
            ideal: SpotiglassDesign.sidebarWidth,
            max: SpotiglassDesign.playlistSidebarMaxWidth(
                browserWidth: limit.browserWidth,
                isQueueVisible: queuePanel.isOn
            )
        )
    }
}

/// Which column owns ⌘R / toolbar refresh when the queue panel is visible.
enum UnifiedRefreshFocus: Hashable {
    case mainContent
    case queuePanel
}

/// Identifies which side panel a user just opened so the narrow-window mutual-exclusion rule
/// can keep the most-recently-opened side and close the other.
enum SidebarKind {
    case playlist
    case queue
}

enum LibrarySidebarRow: Equatable, Identifiable {
    case home
    case pinned(PinnedItem)

    var id: String {
        switch self {
        case .home:
            return LibrarySidebarOrder.homeToken
        case .pinned(let item):
            return LibrarySidebarOrder.pinnedToken(for: item.id)
        }
    }

    var sidebarSelectionTag: SidebarSelection {
        switch self {
        case .home:
            return .home
        case .pinned(let item):
            return .pinnedItem(item.id)
        }
    }
}
