import AppKit
import Combine
import SwiftUI

/// Native track collection used by playlist-like detail surfaces.
///
/// `List` on macOS is backed by `NSTableView`, so it virtualizes rows itself:
/// only the rows inside the clip view plus a small reuse margin are ever
/// realized, which is the property the previous hand written virtualizer
/// existed to provide. Handing the job back to the framework also brings the
/// table behaviors the custom scroll view had to fake or go without: click to
/// select, shift-click to extend a range, command-click to toggle, selection
/// that de-emphasizes when the window stops being key, arrow key navigation,
/// and a focus ring on the row a context menu was opened on.
///
/// Optional header and footer content lets a detail surface keep its metadata
/// and release shelves in the same native collection instead of nesting a
/// selectable table inside another scroll view.
struct TrackListView<Row: View>: View {
    let tracks: [TrackRowViewModel]
    /// The browser view model's selection set as the page handed it in, which stays the source
    /// of truth every context menu action reads, and how to change it. It isn't kept as a
    /// `Binding`: a binding into a view model tells
    /// SwiftUI it changed every time SwiftUI looks, and on macOS 26 opening or closing the queue
    /// makes SwiftUI look at this view, so the list ran every row it holds with each press
    /// though nothing in them changed (#751). The page builds this view again when it changes.
    private let selection: Set<String>
    /// The page's selection binding, handed to the list in the body: it reads the selection live,
    /// so a click the table makes is read back before the page has built this view again. It is
    /// kept inside a closure on purpose: kept as a `Binding` it would bring #751 back.
    private let liveSelection: () -> Binding<Set<String>>
    /// Builds a row from its track. A row isn't built again when its selection changes: only its
    /// ``TrackRowSelectionLook`` runs again, for the rows a click selects or leaves (#689, #837).
    let rowBuilder: (TrackRowViewModel) -> Row
    /// Optional content rendered above the track rows in the native list.
    let headerContent: AnyView?
    /// Optional content rendered below the track rows in the native list.
    let footerContent: AnyView?
    /// Plays the selected rows. Arrow keys already moved the selection, but
    /// nothing consumed Return, so a keyboard user could highlight a track and
    /// never start it (#122).
    var playSelection: ((Set<String>) -> Void)? = nil
    /// Drag-to-reorder (#543): the table's own move, with its insertion line and the selected
    /// rows moving together. `nil` offers no reordering at all (Liked Songs, albums, other
    /// people's playlists). Rows stay draggable to the sidebar either way.
    var moveRows: ((IndexSet, Int) -> Void)? = nil
    /// Double-click and the right-click menu of the rows (#689). `nil` offers neither.
    var rowActions: TrackListRowActions? = nil
    /// Everything the rows are built from besides their own track and selection: the list they
    /// belong to and what the row builder's closures read. While it stays the same, a row whose
    /// track and selection didn't change keeps the row it has instead of being built again.
    /// `nil` builds every row again on each update of the list.
    ///
    /// The Mac `List` runs the body of every row it was given, on screen or not, each time this
    /// view updates: the first scroll, a click that selects, any change in the browser. On a
    /// 2,000-song playlist that was 2,000 rows per click and a first scroll frame of over 200 ms
    /// (#655).
    var rowContentKey: AnyHashable? = nil
    /// Songs listed under the footer, each a row of the list (#887). The list selects them like its
    /// own songs (a click, the arrow keys), but they aren't in `tracks`: their rows keep their own
    /// double-click and menu.
    var trailingSection: TrackListTrailingSection<Row>? = nil

    init(
        tracks: [TrackRowViewModel],
        selection: Binding<Set<String>>,
        rowBuilder: @escaping (TrackRowViewModel) -> Row,
        playSelection: ((Set<String>) -> Void)? = nil,
        moveRows: ((IndexSet, Int) -> Void)? = nil,
        rowActions: TrackListRowActions? = nil,
        rowContentKey: AnyHashable? = nil,
        headerContent: AnyView? = nil,
        footerContent: AnyView? = nil,
        trailingSection: TrackListTrailingSection<Row>? = nil
    ) {
        self.tracks = tracks
        self.selection = selection.wrappedValue
        liveSelection = { selection }
        self.rowBuilder = rowBuilder
        self.headerContent = headerContent
        self.footerContent = footerContent
        self.playSelection = playSelection
        self.moveRows = moveRows
        self.rowActions = rowActions
        self.rowContentKey = rowContentKey
        self.trailingSection = trailingSection
    }

    /// A reference type rather than state: the counter moves on as the body runs, and the rows
    /// report as they come on screen and leave; keeping either in view state would run the body
    /// again for it. Nobody observes them.
    @State private var realizedRows = TrackListRealizedRows()
    /// Tells the trailing section's rows when its songs changed.
    @State private var trailingGeneration = TrackListTracksGeneration()
    /// The selection as the rows read it. A row's selection look follows it by itself, so a click
    /// runs again only the looks of the rows it selects or leaves, not the list of all of them
    /// (#689), nor those rows themselves (#837).
    @State private var selectionFeed = TrackListSelectionFeed()
    /// A click selects a row but left the table without keyboard focus, so the selection stayed
    /// grey (the inactive look) and the arrow keys, Delete and ⌘A never reached the table (#628).
    /// The list selects through its own click recognizer, which doesn't focus the table, even
    /// with no gesture on the rows. A new selection focuses it, from AppKit: SwiftUI's focus state
    /// still said "focused" after the keyboard had gone elsewhere through AppKit, and then the
    /// table never got it back (#689). Holding no SwiftUI focus state also keeps the keyboard's
    /// moves in the window (the lyrics taking it and giving it back) from running this view (#674).
    @State private var tableFocus = TrackListTableFocus()

    var body: some View {
        #if DEBUG
            let _ = ViewBodyTally.record("TrackListView")
        #endif
        let tracksGeneration = realizedRows.generation(of: tracks)
        let _ = selectionFeed.store(selection)
        // The table's double-click, from AppKit. SwiftUI's own (the primary action of
        // `contextMenu(forSelectionType:)`) held every mouse-down back until the mouse-up and then
        // handed the table both at once: the table waited for a mouse-up that had already come,
        // and the next click only ended that wait instead of selecting its row (#689).
        let _ = tableFocus.setDoubleClick(doubleClickAction)
        let _ = tableFocus.setRowOfTrack(rowOfTrack)
        List(selection: liveSelection()) {
            if let headerContent {
                headerContent
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
            }

            // Its own view, so an update of this one that leaves the rows as they were (the
            // table runs it on about every frame of a scroll) doesn't walk all of them.
            TrackListRows(
                tracks: tracks,
                tracksGeneration: tracksGeneration,
                selectionFeed: selectionFeed,
                rowContentKey: rowContentKey,
                rowBuilder: rowBuilder,
                moveRows: moveRows,
                setRowRealized: { setRowRealized($0, track: $1) }
            )

            if let footerContent {
                footerContent
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
            }

            if let trailingSection {
                trailingSection.header
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                TrackListTrailingRows(
                    section: trailingSection,
                    tracksGeneration: trailingGeneration.generation(of: trailingSection.tracks),
                    selectionFeed: selectionFeed
                )
                if let footer = trailingSection.footer {
                    footer
                        .listRowInsets(EdgeInsets())
                        .listRowSeparator(.hidden)
                }
            }
        }
        .listStyle(.inset)
        // On the window's glass (#976).
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, TrackListRow.listRowHeight)
        .background(TrackListTableFocus.Probe(focus: tableFocus))
        // VoiceOver's show-menu on a song row opens the table's menu for it (#729): the row has no
        // menu of its own any more. The same object for the list's whole life, so the rows that
        // read it don't run again for it.
        .environment(\.trackListTableMenus, rowActions == nil ? nil : tableFocus)
        .onChange(of: selection) {
            if !selection.isEmpty { tableFocus.focusTable() }
            selectionFeed.announce()
        }
        // The table's own menu, not each row's: a row's menu was built on every mouse-down to
        // find out whether the row wanted the click (#689).
        .modifier(TrackListRowActionsModifier(tracks: tracks, selection: liveSelection, actions: rowActions))
        .onKeyPress(.return) {
            guard let playSelection, !selection.isEmpty else { return .ignored }
            playSelection(selection)
            return .handled
        }
        .background(
            TrackListSelectionShortcuts(
                tracks: tracks,
                liveSelection: liveSelection,
                shownSelection: selection,
                // A row of the table is a song only once the rows above the songs are known:
                // with a header and a footer they aren't, and the table keeps its own ⌘A and
                // shift-click (artist pages, whose top tracks are few).
                rowsAboveTracks: headerContent == nil
                    ? .noRows : footerContent == nil && trailingSection == nil ? .allOtherRows : nil
            ))
    }

    /// The table's row of the song with an id: the header, when there is one, is the first row.
    private var rowOfTrack: (String) -> Int? {
        let tracks = tracks
        let rowsAbove = headerContent == nil ? 0 : 1
        return { id in tracks.firstIndex { $0.id == id }.map { $0 + rowsAbove } }
    }

    /// What a double-click on a selected row does: plays (or pauses) the first selected song.
    private var doubleClickAction: (() -> Void)? {
        guard let rowActions else { return nil }
        let tracks = tracks
        let selectionFeed = selectionFeed
        return {
            guard let first = tracks.first(where: { selectionFeed.isSelected($0.id) }) else { return }
            rowActions.activate(first)
        }
    }

    private func setRowRealized(_ isRealized: Bool, track: TrackRowViewModel) {
        realizedRows.setRow(track, onScreen: isRealized, prepareMenus: rowActions?.prepareMenus)
    }
}

/// Gives the table of a ``TrackListView`` the keyboard (#628, #689), and its double-click.
@MainActor
final class TrackListTableFocus {
    private weak var probe: NSView?
    private weak var table: NSTableView?
    /// Runs on a double-click on a selected row.
    private(set) var onDoubleClick: (() -> Void)?
    private var monitor: Any?
    /// The mouse-down last taken for a double-click. AppKit can hand a held-back mouse-down to
    /// the monitor a second time, and a second run would pause what the first one played.
    private var lastDoubleClick: TimeInterval?

    /// Where a song is in the table, handed in as the list's body runs.
    private var rowOfTrack: ((String) -> Int?)?

    func setRowOfTrack(_ rowOfTrack: @escaping (String) -> Int?) {
        self.rowOfTrack = rowOfTrack
    }

    /// Opens the table's menu for the song with `id`, as a right-click on its row does: VoiceOver's
    /// show-menu on the row (#729).
    func showMenu(forTrackID id: String) {
        guard let table = currentTable(), let window = table.window, let row = rowOfTrack?(id),
            row < table.numberOfRows
        else { return }
        table.scrollRowToVisible(row)
        let rect = table.rect(ofRow: row)
        let point = table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        guard
            let event = NSEvent.mouseEvent(
                with: .rightMouseDown, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1)
        else { return }
        var view = window.contentView?.hitTest(point)
        while let current = view {
            if let menu = current.menu(for: event) {
                NSMenu.popUpContextMenu(menu, with: event, for: current)
                return
            }
            view = current.superview
        }
    }

    /// What a double-click on a selected row does, handed in as the list's body runs.
    func setDoubleClick(_ action: (() -> Void)?) {
        onDoubleClick = action
    }

    /// Makes the list's table the first responder unless it already is.
    func focusTable() {
        guard let window = probe?.window else { return }
        if let table, table.window === window {
            if window.firstResponder !== table { window.makeFirstResponder(table) }
            return
        }
        guard let found = findTable() else { return }
        table = found
        if window.firstResponder !== found { window.makeFirstResponder(found) }
    }

    /// Watches the window's mouse-downs for a click on the table (the keyboard) and a double-click
    /// (playing the row), and leaves each one to the table as it is.
    func watchDoubleClicks() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            self?.handleMouseDown(event)
            return event
        }
    }

    func stopWatching() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    /// The list's table in the probe's window, looked up again when the list moved.
    private func currentTable() -> NSTableView? {
        guard let window = probe?.window else { return nil }
        if table?.window !== window { table = findTable() }
        return table
    }

    private func handleMouseDown(_ event: NSEvent) {
        guard let window = probe?.window, event.window === window,
            let table = currentTable(),
            // On the table itself, not on something over it (a banner, a toast) that covers a row.
            let hit = window.contentView?.hitTest(event.locationInWindow), hit.isDescendant(of: table)
        else { return }
        // A click on a row that was selected already changes no selection, so nothing else gives
        // the table the keyboard back when it went elsewhere.
        if window.firstResponder !== table {
            DispatchQueue.main.async { [weak self] in self?.focusTable() }
        }
        guard event.clickCount == 2,
            event.modifierFlags.isDisjoint(with: [.command, .shift]),
            let onDoubleClick,
            event.timestamp != lastDoubleClick
        else { return }
        let point = table.convert(event.locationInWindow, from: nil)
        let row = table.row(at: point)
        // The first click of the two selected the row; the list's header and footer can't be.
        guard row >= 0, table.visibleRect.contains(point), table.selectedRowIndexes.contains(row) else { return }
        lastDoubleClick = event.timestamp
        onDoubleClick()
    }

    private func findTable() -> NSTableView? {
        probe.flatMap(Self.table(around:))
    }

    /// A list's table: the nearest one around `probe` (a view in the list's background) whose
    /// scroll view covers the probe's middle. The sidebar's list is a table too, further away.
    static func table(around probe: NSView) -> NSTableView? {
        let frame = probe.convert(probe.bounds, to: nil)
        let middle = NSPoint(x: frame.midX, y: frame.midY)
        var ancestor = probe.superview
        while let current = ancestor {
            var stack: [NSView] = [current]
            while let view = stack.popLast() {
                if let table = view as? NSTableView, let scroll = table.enclosingScrollView,
                    scroll.convert(scroll.bounds, to: nil).contains(middle)
                {
                    return table
                }
                stack.append(contentsOf: view.subviews)
            }
            ancestor = current.superview
        }
        return nil
    }

    /// An empty view behind the list, so the list's table can be found from it.
    struct Probe: NSViewRepresentable {
        let focus: TrackListTableFocus

        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            focus.probe = view
            focus.watchDoubleClicks()
            return view
        }

        func updateNSView(_ nsView: NSView, context: Context) {
            focus.probe = nsView
        }

        func makeCoordinator() -> TrackListTableFocus {
            focus
        }

        static func dismantleNSView(_ nsView: NSView, coordinator: TrackListTableFocus) {
            coordinator.stopWatching()
        }
    }
}

/// Looks up what the menu of a row in a plain SwiftUI list shows (whether the song is in Liked
/// Songs) once it comes on screen, before a right-click opens it, as ``TrackListView`` does for
/// its table (#728). A menu is built when it opens, and an answer that arrives after that
/// doesn't reach it.
struct PreparesTrackMenu: ViewModifier {
    /// The row's song. A queue row is named by its place, so when another album starts the row
    /// stays on screen with a new song in it; that song is looked up too.
    let uri: String?
    /// Made only when the row comes on or goes off screen or gets a new song, not each time the
    /// list draws: the queue would otherwise build a row for each of its songs on every update.
    let track: () -> TrackRowViewModel
    let rowsOnScreen: TrackListRealizedRows
    let prepareMenus: (@MainActor ([TrackRowViewModel]) -> Void)?

    func body(content: Content) -> some View {
        content
            .onAppear { rowsOnScreen.setRow(track(), onScreen: true, prepareMenus: prepareMenus) }
            .onDisappear { rowsOnScreen.setRow(track(), onScreen: false, prepareMenus: prepareMenus) }
            .onChange(of: uri) { rowsOnScreen.setRow(track(), onScreen: true, prepareMenus: prepareMenus) }
    }
}

/// The rows the table currently has realized, for their menus (#689). A table only realizes
/// what it draws, so this stays about a viewport deep however long the playlist is.
@MainActor
final class TrackListRealizedRows {
    var rowsOnScreen: [String: TrackRowViewModel] = [:]
    /// Whether the rows on screen are about to be handed to the menu preparation.
    var isPreparingMenus = false

    private let tracksGeneration = TrackListTracksGeneration()

    /// Notes `track` coming on or off screen. When one came, hands the rows on screen to
    /// `prepareMenus` once per turn of the run loop, so a scroll that brings many rows at once
    /// asks once (#689). The queue and the search results use it too (#728).
    func setRow(
        _ track: TrackRowViewModel, onScreen: Bool, prepareMenus: (@MainActor ([TrackRowViewModel]) -> Void)?
    ) {
        guard onScreen else {
            rowsOnScreen[track.id] = nil
            return
        }
        rowsOnScreen[track.id] = track
        guard let prepareMenus, !isPreparingMenus else { return }
        isPreparingMenus = true
        DispatchQueue.main.async { [self] in
            isPreparingMenus = false
            prepareMenus(Array(rowsOnScreen.values))
        }
    }

    /// The counter for the list's songs, moved on if they are new.
    func generation(of tracks: [TrackRowViewModel]) -> Int {
        tracksGeneration.generation(of: tracks)
    }
}

/// A counter that moves on when a list's rows change, so a row can tell they did without
/// comparing all of them.
final class TrackListTracksGeneration {
    private var generation = 0
    private var lastTracks: [TrackRowViewModel] = []

    /// The counter for `tracks`, moved on if they are new.
    func generation(of tracks: [TrackRowViewModel]) -> Int {
        if tracks != lastTracks {
            lastTracks = tracks
            generation &+= 1
        }
        return generation
    }
}

/// The selection of a ``TrackListView`` as its rows read it (#689). Each row listens for its own
/// part, so a click builds again the row it selects and the one it leaves. Handed to the rows
/// through the list's own view, every click built the list of all rows again, and the table then
/// went through all 2,000 of them.
@MainActor
final class TrackListSelectionFeed {
    private(set) var ids: Set<String> = []
    private let changes = PassthroughSubject<Set<String>, Never>()

    /// Keeps the selection the list was built with, so a row built now reads it.
    func store(_ selection: Set<String>) {
        ids = selection
    }

    /// Tells the rows built earlier that the selection changed.
    func announce() {
        changes.send(ids)
    }

    func isSelected(_ id: String) -> Bool {
        ids.contains(id)
    }

    func selectedChanges(of id: String) -> AnyPublisher<Bool, Never> {
        changes.map { $0.contains(id) }.eraseToAnyPublisher()
    }
}

/// What double-clicking a row of a ``TrackListView`` and its right-click menu do (#689). The table
/// handles both for all of its rows.
struct TrackListRowActions {
    /// Whether the row plays, pauses or can't play: the menu's first item and the double-click.
    let invocation: (TrackRowViewModel) -> TrackRowPlaybackInvocation
    let playURI: (String) -> Void
    let togglePlayPause: () -> Void
    /// The rest of the menu, for the rows it acts on in list order: the selection when the
    /// right-click was on a selected row, else that row.
    let menuItems: ([TrackRowViewModel]) -> AnyView
    /// Fetches what the menus of these rows, the ones on screen, show from the network, such as
    /// whether a song is in Liked Songs. Called as new rows come on screen: a menu is built when
    /// it opens, and an answer that arrives after that doesn't reach the open menu (#689).
    var prepareMenus: (@MainActor ([TrackRowViewModel]) -> Void)? = nil

    /// The rows a right-click menu acts on, in list order. SwiftUI hands the menu only the
    /// selected rows the table has on screen, so a selection that reaches past the screen came to
    /// the menu cut down to them, and "Add to playlist" added 14 of 150 songs (#902). When the
    /// row clicked is part of the selection, the menu acts on the whole selection.
    static func menuTargets(
        handed ids: Set<String>, selection: Set<String>, tracks: [TrackRowViewModel]
    ) -> [TrackRowViewModel] {
        let acted = !ids.isEmpty && ids.isSubset(of: selection) ? selection : ids
        return tracks.filter { acted.contains($0.id) }
    }

    func activate(_ track: TrackRowViewModel) {
        TrackListRow.perform(invocation(track), playURI: playURI, togglePlayPause: togglePlayPause)
    }
}

/// Puts ``TrackListRowActions`` on the table.
private struct TrackListRowActionsModifier: ViewModifier {
    let tracks: [TrackRowViewModel]
    /// The page's selection, read when a menu opens.
    let selection: () -> Binding<Set<String>>
    let actions: TrackListRowActions?

    func body(content: Content) -> some View {
        if let actions {
            content.contextMenu(forSelectionType: String.self) { ids in
                menu(for: ids, actions: actions)
            }
        } else {
            content
        }
    }

    @ViewBuilder
    private func menu(for ids: Set<String>, actions: TrackListRowActions) -> some View {
        let targets = TrackListRowActions.menuTargets(
            handed: ids, selection: selection().wrappedValue, tracks: tracks)
        if let first = targets.first {
            TrackRowMenuContent(
                invocation: actions.invocation(first),
                activate: { actions.activate(first) },
                items: { actions.menuItems(targets) }
            )
        }
    }
}

/// The track rows of ``TrackListView``. Built again only when the rows or the list's
/// ``TrackListView/rowContentKey`` changed, and then each row only when its own
/// ``TrackListRowKey`` did (#655). A change of the selection doesn't build them again (#689).
private struct TrackListRows<Row: View>: View, Equatable {
    let tracks: [TrackRowViewModel]
    let tracksGeneration: Int
    let selectionFeed: TrackListSelectionFeed
    let rowContentKey: AnyHashable?
    let rowBuilder: (TrackRowViewModel) -> Row
    let moveRows: ((IndexSet, Int) -> Void)?
    let setRowRealized: (Bool, TrackRowViewModel) -> Void

    var body: some View {
        #if DEBUG
            let _ = ViewBodyTally.record("TrackListRows")
        #endif
        ForEach(tracks) { track in
            // One view per song, whatever the row builder returns: a builder's view
            // isn't known to be one view, so on every play / pause the table walked
            // every song of the list to collect the rows' ids, 20 ms with 2,543 songs (#645).
            HStack(spacing: 0) {
                TrackListRowSlot(
                    key: TrackListRowKey(trackID: track.id, tracks: tracksGeneration, list: rowContentKey),
                    track: track,
                    content: rowBuilder
                )
                .equatable()
                // Not handed to the row builder: a row built again for each selection change ran
                // its whole body and laid out its text, and ↓ after a range changes nine of them
                // (#837). The row's selection look reads it here instead.
                .environment(\.trackListRowSelection, TrackListRowSelection(feed: selectionFeed, trackID: track.id))
            }
            .frame(height: TrackListRow.listRowHeight)
            // With the list's own inset the row's edge lands on the
            // page margin, under the header's artwork and titles.
            .listRowInsets(
                EdgeInsets(
                    top: 0,
                    leading: SpotiglassDesign.Layout.insetListContentInset,
                    bottom: 0,
                    trailing: SpotiglassDesign.Layout.insetListContentInset
                )
            )
            .tag(track.id)
            // The table's realized rows, which run one row wide of the visible ones: their menus
            // get what they show from the network before one opens (#689).
            // onScrollVisibilityChange would be the precise answer but it never fires inside a
            // macOS List.
            .onAppear { setRowRealized(true, track) }
            .onDisappear { setRowRealized(false, track) }
        }
        .onMove(perform: moveRows)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.rowContentKey != nil
            && lhs.rowContentKey == rhs.rowContentKey
            && lhs.tracksGeneration == rhs.tracksGeneration
            && (lhs.moveRows == nil) == (rhs.moveRows == nil)
    }
}

/// Songs a ``TrackListView`` lists under its footer: a title row, a row per song and an optional
/// row after them (#887). An artist page's "In your library" songs sat in the footer, one
/// block the list laid out and drew again as a whole, all of its songs at once; as rows of the
/// list only the ones on screen are built.
struct TrackListTrailingSection<Row: View> {
    /// The row above the songs.
    let header: AnyView
    let tracks: [TrackRowViewModel]
    let rowBuilder: (TrackRowViewModel) -> Row
    /// Everything the rows are built from besides their own track, like
    /// ``TrackListView/rowContentKey``: while it stays the same, a row whose song didn't change
    /// keeps the row it has.
    let rowContentKey: AnyHashable
    /// The row under the songs, if any.
    var footer: AnyView? = nil
}

/// The songs of a ``TrackListTrailingSection``, a row of the list each. The `ForEach` over the
/// songs tags each row with its song's id, so the list's selection takes them. A row shows whether
/// it is selected as the table's rows do, from the list's selection, so a click doesn't build it
/// again.
private struct TrackListTrailingRows<Row: View>: View, Equatable {
    let section: TrackListTrailingSection<Row>
    let tracksGeneration: Int
    let selectionFeed: TrackListSelectionFeed

    var body: some View {
        ForEach(section.tracks) { track in
            HStack(spacing: 0) {
                TrackListRowSlot(
                    key: TrackListRowKey(trackID: track.id, tracks: tracksGeneration, list: section.rowContentKey),
                    track: track,
                    content: section.rowBuilder
                )
                .equatable()
                .environment(\.trackListRowSelection, TrackListRowSelection(feed: selectionFeed, trackID: track.id))
            }
            .frame(height: TrackListRow.listRowHeight)
            .listRowInsets(
                EdgeInsets(
                    top: 0,
                    leading: SpotiglassDesign.Layout.insetListContentInset,
                    bottom: 0,
                    trailing: SpotiglassDesign.Layout.insetListContentInset
                )
            )
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.section.rowContentKey == rhs.section.rowContentKey && lhs.tracksGeneration == rhs.tracksGeneration
    }
}

/// What a row of ``TrackListView`` is built from (#655). The row's id stands for its track:
/// within one generation of the list's rows an id always has the same track, and comparing
/// the whole track of every row on each update cost more than the rows it saved. Whether the row
/// is selected isn't part of it: the row's ``TrackRowSelectionLook`` follows that (#837).
struct TrackListRowKey: Equatable {
    var trackID: String
    var tracks: Int
    var list: AnyHashable?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.trackID == rhs.trackID
            && lhs.tracks == rhs.tracks
            && lhs.list == rhs.list
    }
}

/// One row of ``TrackListView``, built again only when its ``TrackListRowKey`` changes. A list
/// without a ``TrackListView/rowContentKey`` builds it every time.
private struct TrackListRowSlot<Row: View>: View, Equatable {
    let key: TrackListRowKey
    let track: TrackRowViewModel
    let content: (TrackRowViewModel) -> Row

    var body: some View {
        content(track)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.key.list != nil && lhs.key == rhs.key
    }
}

/// Shows `content` with a binding to the detail selection, and runs it again when the
/// selection changes (#655). The binding is to the selection itself: one through the browser
/// view model's property counted as changed every time the table read it, so the table's view
/// ran again on every frame of a scroll.
struct DetailTrackSelectionReader<Content: View>: View {
    @ObservedObject var selection: DetailTrackSelection
    @ViewBuilder let content: (Binding<Set<String>>) -> Content

    var body: some View {
        content($selection.ids)
    }
}

/// Marks a button inside a track row (an artist's name, the play button) for
/// ``TrackListSelectionShortcuts``, which catches shift-clicks on the table before the table and
/// its rows see them. A SwiftUI button in a row is no view AppKit can find at the click, so the
/// button carries this one behind it, which takes no clicks itself (#719).
struct TrackRowButtonArea: NSViewRepresentable {
    final class Marker: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> NSView { Marker() }

    func updateNSView(_ nsView: NSView, context: Context) {}

    /// Whether `point` (in the window) is on a marked button of the table's `row`.
    static func contains(_ point: NSPoint, inRow row: Int, of table: NSTableView) -> Bool {
        guard row >= 0, let rowView = table.rowView(atRow: row, makeIfNecessary: false) else { return false }
        return contains(point, in: rowView)
    }

    private static func contains(_ point: NSPoint, in view: NSView) -> Bool {
        if view is Marker, !view.isHiddenOrHasHiddenAncestor {
            return view.convert(view.bounds, to: nil).contains(point)
        }
        return view.subviews.contains { contains(point, in: $0) }
    }
}

extension View {
    /// See ``TrackRowButtonArea``.
    func trackRowButtonArea() -> some View {
        background(TrackRowButtonArea())
    }
}

/// ⌘A and shift-click on the track table, done in code instead of by the table (#694).
///
/// SwiftUI builds the row of every song a selection made by the table adds, on screen or not:
/// on the table's selection change it asks each newly selected row how it selects, and that
/// makes the row's view. ⌘A on a 2,000-song playlist built all 2,000 rows and froze the window
/// for seconds; a shift-click over 30 songs took over 100 ms. The same selection set through the
/// binding doesn't ask the rows. So these two are caught before the table sees them and the
/// selection is set here: ⌘A selects every song, a shift-click the songs from the last song
/// clicked without shift to the clicked one, keeping songs picked with ⌘-click before, as the
/// table does. A plain click and a ⌘-click are left to the table:
/// they add one row at most.
struct TrackListSelectionShortcuts: NSViewRepresentable {
    /// Where the songs start among the table's rows.
    enum RowsAboveTracks {
        /// The songs are the table's first rows.
        case noRows
        /// Every row that isn't a song is above the songs (a header and no footer).
        case allOtherRows
    }

    let tracks: [TrackRowViewModel]
    /// The page's selection binding, kept in a closure like ``TrackListView``'s so it doesn't
    /// bring #751 back.
    let liveSelection: () -> Binding<Set<String>>
    var selection: Set<String> {
        get { liveSelection().wrappedValue }
        nonmutating set { liveSelection().wrappedValue = newValue }
    }
    /// The selection as the page last handed it in: a change that isn't the last click's own
    /// (an arrow key) moves where the next shift-click starts.
    let shownSelection: Set<String>
    /// `nil` when the songs' rows aren't known: the table then keeps ⌘A and shift-click.
    let rowsAboveTracks: RowsAboveTracks?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = Marker()
        view.coordinator = context.coordinator
        context.coordinator.marker = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.shortcuts = self
        // A disabled list (the lyrics cover the page) takes no clicks or keys.
        context.coordinator.isEnabled = context.environment.isEnabled
        context.coordinator.selectionChanged(to: shownSelection)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stop()
    }

    /// Sits behind the list, over the same area, so the table under it is the one to act on.
    final class Marker: NSView {
        weak var coordinator: Coordinator?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { coordinator?.stop() } else { coordinator?.start() }
        }
    }

    @MainActor
    final class Coordinator {
        var shortcuts: TrackListSelectionShortcuts?
        var isEnabled = true
        weak var marker: NSView?
        private var monitor: Any?
        /// The window whose next mouse-up belongs to a shift-click handled here.
        private weak var swallowsMouseUpIn: NSWindow?
        /// Where a shift-click starts and what it keeps.
        private(set) var shiftClick = TrackListShiftClick()
        private var lastSelection: Set<String> = []

        func selectionChanged(to selection: Set<String>) {
            guard selection != lastSelection else { return }
            lastSelection = selection
            shiftClick.selectionChanged(to: selection)
        }

        func start() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .leftMouseUp]) {
                [weak self] event in
                MainActor.assumeIsolated {
                    // Not `self?.handle(event) ?? event`: that hands on an event `handle` kept.
                    guard let self else { return event }
                    return self.handle(event)
                }
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard isEnabled, let shortcuts, shortcuts.rowsAboveTracks != nil, let window = marker?.window,
                event.window === window
            else { return event }
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            switch event.type {
            case .keyDown:
                guard let table = window.firstResponder as? NSTableView, isOurs(table) else { return event }
                let keys = modifiers.subtracting([.capsLock, .numericPad, .function])
                if let down = TrackListSelectionShortcuts.arrowDirection(of: event), keys.isSubset(of: .shift) {
                    return arrow(down: down, extending: keys == .shift, in: table) ? nil : event
                }
                guard keys == .command, event.charactersIgnoringModifiers?.lowercased() == "a" else { return event }
                shortcuts.selection = Set(shortcuts.tracks.map(\.id))
                shiftClick.selectedAll(tracks: shortcuts.tracks)
                return nil
            case .leftMouseUp:
                // The table selects on a mouse-up too: given the shift-click's, it made the
                // selection again itself and built the rows this is here to spare.
                guard swallowsMouseUpIn === window else { return event }
                swallowsMouseUpIn = nil
                return nil
            case .leftMouseDown:
                swallowsMouseUpIn = nil
                // A control-click opens the row's menu: the table leaves the selection and the
                // song a shift-click starts from as they are.
                guard !modifiers.contains(.control), let table = table(at: event.locationInWindow, in: window)
                else { return event }
                let row = table.row(at: table.convert(event.locationInWindow, from: nil))
                // A button inside the row (an artist's name, the play button) gets its click, shift
                // or not, and leaves the selection and where a shift-click starts as they are (#719).
                guard let id = trackID(atRow: row, of: table),
                    !TrackRowButtonArea.contains(event.locationInWindow, inRow: row, of: table)
                else { return event }
                guard modifiers.subtracting([.capsLock, .numericPad, .function]) == .shift, event.clickCount == 1 else {
                    // A plain click, a ⌘-click, a ⌘-shift-click or a double-click: the table's,
                    // as before. The next shift-click extends from here.
                    shiftClick.clicked(
                        id, command: modifiers.contains(.command), shift: modifiers.contains(.shift),
                        selection: shortcuts.selection
                    )
                    return event
                }
                shortcuts.selection = shiftClick.shiftClicked(
                    id, positions: TrackListSelectionShortcuts.positions(of: shortcuts.tracks), tracks: shortcuts.tracks
                )
                // The table didn't get the click, so it takes the keyboard here, as a click gives it.
                if window.firstResponder !== table { window.makeFirstResponder(table) }
                swallowsMouseUpIn = window
                return nil
            default:
                return event
            }
        }

        /// Up or down, with or without shift, after a selection set here (#718). The table never
        /// saw that selection: its own selected rows and the row its arrow keys go on from are
        /// still those of the last click it got, so it would go on from there. Once a click
        /// reaches the table again, the arrow keys are the table's again.
        private func arrow(down: Bool, extending: Bool, in table: NSTableView) -> Bool {
            // Most arrow presses are the table's: they don't pay for looking up every song.
            guard shiftClick.leadID != nil, let shortcuts, let rowsAbove = shortcuts.rowsAboveTracks,
                let moved = shiftClick.arrow(
                    down: down, extending: extending,
                    positions: TrackListSelectionShortcuts.positions(of: shortcuts.tracks), tracks: shortcuts.tracks
                )
            else { return false }
            shortcuts.selection = moved.selection
            if let row = TrackListSelectionShortcuts.row(
                ofTrackAt: moved.leadIndex, rowsAbove: rowsAbove, rowCount: table.numberOfRows,
                trackCount: shortcuts.tracks.count
            ) {
                table.scrollRowToVisible(row)
            }
            return true
        }

        /// The table this list is: the one whose scroll view covers the marker.
        private func isOurs(_ table: NSTableView) -> Bool {
            guard let marker, let scrollView = table.enclosingScrollView else { return false }
            let area = marker.convert(marker.bounds, to: nil)
            return scrollView.convert(scrollView.bounds, to: nil).contains(NSPoint(x: area.midX, y: area.midY))
        }

        /// This list's table, looked up once rather than on every click in the window.
        private weak var table: NSTableView?

        private func table(at point: NSPoint, in window: NSWindow) -> NSTableView? {
            if table.map({ $0.window !== window || !isOurs($0) }) ?? true {
                table = Self.tables(in: window.contentView).first(where: isOurs)
            }
            // Only a click the table itself gets: not one on the scroll bar or on something drawn
            // over the list, like a toast.
            guard let table, table.visibleRect.contains(table.convert(point, from: nil)),
                window.contentView?.hitTest(point)?.isDescendant(of: table) == true
            else { return nil }
            return table
        }

        private static func tables(in view: NSView?) -> [NSTableView] {
            guard let view else { return [] }
            if let table = view as? NSTableView { return [table] }
            return view.subviews.flatMap { tables(in: $0) }
        }

        private func trackID(atRow row: Int, of table: NSTableView) -> String? {
            guard let shortcuts, let rowsAbove = shortcuts.rowsAboveTracks,
                let index = TrackListSelectionShortcuts.trackIndex(
                    atRow: row, rowsAbove: rowsAbove, rowCount: table.numberOfRows, trackCount: shortcuts.tracks.count
                )
            else { return nil }
            return shortcuts.tracks[index].id
        }
    }

    /// The song at a row of the table, or `nil` for a row that isn't one (the header above Home's
    /// top tracks, a footer below a playlist's songs).
    static func trackIndex(atRow row: Int, rowsAbove: RowsAboveTracks, rowCount: Int, trackCount: Int) -> Int? {
        let first = rowsAbove == .noRows ? 0 : rowCount - trackCount
        let index = row - first
        guard row >= 0, first >= 0, (0..<trackCount).contains(index) else { return nil }
        return index
    }

    /// The table's row of the song at `index`: ``trackIndex(atRow:rowsAbove:rowCount:trackCount:)`` the
    /// other way round.
    static func row(ofTrackAt index: Int, rowsAbove: RowsAboveTracks, rowCount: Int, trackCount: Int) -> Int? {
        let first = rowsAbove == .noRows ? 0 : rowCount - trackCount
        let row = first + index
        guard first >= 0, (0..<trackCount).contains(index), row < rowCount else { return nil }
        return row
    }

    /// `true` for the down arrow, `false` for the up arrow, `nil` for any other key.
    static func arrowDirection(of event: NSEvent) -> Bool? {
        guard event.type == .keyDown, let key = event.charactersIgnoringModifiers?.unicodeScalars.first else {
            return nil
        }
        switch Int(key.value) {
        case NSDownArrowFunctionKey: return true
        case NSUpArrowFunctionKey: return false
        default: return nil
        }
    }

    /// Each song's place in the list, worked out when a shift-click needs it.
    static func positions(of tracks: [TrackRowViewModel]) -> [String: Int] {
        Dictionary(tracks.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// The songs from `anchor` to `id`, added to the songs of `base` still in
    /// the list (those picked with ⌘-click before). Without an anchor still in the list, the song
    /// alone.
    static func extend(
        to id: String, from anchor: String?, keeping base: Set<String> = [],
        positions: [String: Int], tracks: [TrackRowViewModel]
    ) -> Set<String> {
        guard let to = positions[id], let from = anchor.flatMap({ positions[$0] }),
            tracks.indices.contains(to), tracks.indices.contains(from)
        else { return [id] }
        return base.filter { positions[$0] != nil }.union(tracks[min(from, to)...max(from, to)].map(\.id))
    }
}

/// Where a shift-click on the track table starts and what it keeps, the way the table itself
/// keeps them (#694): the song last clicked without shift, and the selection that click left.
/// So songs picked with ⌘-click stay, a second shift-click swaps only the range, and a selection
/// made since by ⌘A or shift-arrow is replaced by the range.
///
/// After a selection set here (a shift-click or ⌘A), it also keeps the song the arrow keys go on
/// from (#718), since the table never saw that selection.
struct TrackListShiftClick: Equatable {
    /// The song a shift-click extends from: the last one clicked without shift, or the song
    /// selected alone (an arrow key moves it).
    private(set) var anchorID: String?
    /// What a shift-click adds its range to.
    private(set) var base: Set<String> = []
    /// The song the arrow keys go on from while the selection is one set here: the song a
    /// shift-click clicked, the end shift-arrow moved, the song an arrow key selected. `nil` while
    /// the table's own selection is the shown one, and its arrow keys are right.
    private(set) var leadID: String?
    /// The selection last set here, to tell it from a change made elsewhere.
    private var selectionSetHere: Set<String>?
    /// Where shift-arrow extends from right after ⌘A: the first song, as with the table's own ⌘A,
    /// though a shift-click still extends from the song last clicked.
    private var arrowAnchorID: String?

    /// A click without shift on `id` (plain, ⌘ or ⌘-shift), which the table makes: the selection
    /// it leaves, worked out ahead, is what the next shift-clicks keep.
    mutating func clicked(_ id: String, command: Bool, shift: Bool, selection: Set<String>) {
        anchorID = id
        base = !command ? [id] : shift ? selection.union([id]) : selection.symmetricDifference([id])
        // The table selects this click itself, and its arrow keys go on from it.
        handBackToTable()
    }

    /// ⌘A: a shift-click after it selects the range alone, as the table's does. The arrow keys
    /// go on from the last song and shift-arrow extends from the first, as the table's do after
    /// its own ⌘A.
    mutating func selectedAll(tracks: [TrackRowViewModel]) {
        base = []
        leadID = tracks.last?.id
        arrowAnchorID = tracks.first?.id
        selectionSetHere = Set(tracks.map(\.id))
    }

    /// A song selected alone other than by the last click (an arrow key) is where the next
    /// shift-click starts. A change not made here (a song removed, the page's own code) hands the
    /// arrow keys back to the table.
    mutating func selectionChanged(to selection: Set<String>) {
        if selection != selectionSetHere { handBackToTable() }
        guard selection.count == 1, selection != base else { return }
        anchorID = selection.first
        base = selection
    }

    /// A shift-click on `id`: the selection it makes.
    mutating func shiftClicked(_ id: String, positions: [String: Int], tracks: [TrackRowViewModel]) -> Set<String> {
        guard let anchorID, positions[anchorID] != nil else {
            anchorID = id
            base = []
            return setHere([id], lead: id)
        }
        return setHere(
            TrackListSelectionShortcuts.extend(
                to: id, from: anchorID, keeping: base, positions: positions, tracks: tracks),
            lead: id)
    }

    /// Up or down (`extending` with shift) after a selection set here: the selection it makes and
    /// where the song it moved to is, the way a plain table moves from the song last clicked. Down
    /// selects the song below that one alone; shift-down moves that end of the range, so after a
    /// shift-click upwards it shrinks the range from the top. `nil` when the arrow keys are the
    /// table's.
    mutating func arrow(
        down: Bool, extending: Bool, positions: [String: Int], tracks: [TrackRowViewModel]
    ) -> (selection: Set<String>, leadIndex: Int)? {
        guard let leadID, let lead = positions[leadID], tracks.indices.contains(lead) else { return nil }
        let index = min(max(lead + (down ? 1 : -1), 0), tracks.count - 1)
        let id = tracks[index].id
        guard extending else {
            anchorID = id
            base = [id]
            return (setHere([id], lead: id), index)
        }
        let from = [arrowAnchorID, anchorID].compactMap { $0 }.first { positions[$0] != nil } ?? leadID
        anchorID = from
        return (
            setHere(
                TrackListSelectionShortcuts.extend(
                    to: id, from: from, keeping: base, positions: positions, tracks: tracks),
                lead: id),
            index
        )
    }

    private mutating func setHere(_ selection: Set<String>, lead: String) -> Set<String> {
        leadID = lead
        arrowAnchorID = nil
        selectionSetHere = selection
        return selection
    }

    private mutating func handBackToTable() {
        leadID = nil
        arrowAnchorID = nil
        selectionSetHere = nil
    }
}

/// The table whose menu a song row opens for VoiceOver's show-menu (#729), set by ``TrackListView``.
private struct TrackListTableMenusKey: EnvironmentKey {
    static let defaultValue: TrackListTableFocus? = nil
}

extension EnvironmentValues {
    var trackListTableMenus: TrackListTableFocus? {
        get { self[TrackListTableMenusKey.self] }
        set { self[TrackListTableMenusKey.self] = newValue }
    }
}

/// Where a row of a ``TrackListView`` reads whether it is selected (#837): the list's selection
/// feed and the row's song. The same for the row's whole life, so handing it in never runs the
/// row again; only the row's ``TrackRowSelectionLook`` follows the feed.
struct TrackListRowSelection: Equatable {
    let feed: TrackListSelectionFeed
    let trackID: String

    @MainActor var isSelected: Bool { feed.isSelected(trackID) }
    @MainActor var changes: AnyPublisher<Bool, Never> { feed.selectedChanges(of: trackID) }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.feed === rhs.feed && lhs.trackID == rhs.trackID
    }
}

private struct TrackListRowSelectionKey: EnvironmentKey {
    static let defaultValue: TrackListRowSelection? = nil
}

extension EnvironmentValues {
    /// Set on each row of a ``TrackListView``; `nil` for a row stacked outside one, which is told
    /// whether it is selected instead.
    var trackListRowSelection: TrackListRowSelection? {
        get { self[TrackListRowSelectionKey.self] }
        set { self[TrackListRowSelectionKey.self] = newValue }
    }
}
