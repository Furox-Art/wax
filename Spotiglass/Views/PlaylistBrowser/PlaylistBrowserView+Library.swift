import SwiftUI

extension PlaylistBrowserView {
    var likedSongsStubRow: PlaylistRowViewModel {
        PlaylistRowViewModel(likedSongsOwnerName: nil, totalTrackCount: nil, artworkURL: nil)
    }

    var visiblePinnedLibraryItems: [PinnedItem] {
        PlaylistBrowserLibraryActions.visiblePinnedLibraryItems(from: pinnedStore.items)
    }

    var libraryRows: [LibrarySidebarRow] {
        PlaylistBrowserLibraryActions.libraryRows(order: libraryRowOrder, pinnedItems: pinnedStore.items)
    }

    /// Mirrors the track table's selection into the command palette manager so
    /// the menu bar can enable and re-title its selection items (#132).
    func syncTrackSelectionMenuState() {
        #if DEBUG
            ViewBodyTally.record("syncTrackSelectionMenuState")
        #endif
        let rows = viewModel.selectedTrackRows
        let canEnqueue = Self.canEnqueueTrackSelection(rows: rows, hasPlaybackDevice: hasPlaybackDevice)
        let pinState = Self.trackSelectionPinState(
            for: rows.compactMap { $0.pinnedTrackItem() },
            isPinned: { pinnedStore.isPinned(id: $0) }
        )
        // Runs on every page change: setting an unchanged value still re-renders the window and
        // rebuilds the menus (#675).
        if commandPaletteManager.canEnqueueTrackSelection != canEnqueue {
            commandPaletteManager.canEnqueueTrackSelection = canEnqueue
        }
        if commandPaletteManager.trackSelectionPinState != pinState {
            commandPaletteManager.trackSelectionPinState = pinState
        }
    }

    /// Queueing needs both a row that can be played and somewhere to play it.
    /// Episodes and local files have no playable URI, and with no active device
    /// there is nothing to queue onto, which is what the row context menu has
    /// always checked.
    static func canEnqueueTrackSelection(
        rows: [TrackRowViewModel],
        hasPlaybackDevice: Bool
    ) -> Bool {
        hasPlaybackDevice && rows.contains { $0.playableURI != nil }
    }

    /// Unpin only when every pinnable row is already pinned. A mixed selection
    /// offers Pin, so one command cannot both pin and unpin in a single press.
    ///
    /// Extracted as a static function because the rule is what matters and a
    /// SwiftUI view body is not a thing tests can ask questions of.
    static func trackSelectionPinState(
        for items: [PinnedItem],
        isPinned: (String) -> Bool
    ) -> TrackSelectionPinState {
        guard !items.isEmpty else { return .unavailable }
        return items.allSatisfy { isPinned($0.id) } ? .unpin : .pin
    }

    /// Unsave only when every catalog track in the selection is known to be saved.
    /// A mixed selection offers Add, so one command cannot both save and unsave
    /// tracks in a single press.
    ///
    /// `savedState` is `nil` for a song whose answer hasn't come in yet. The rows looked up ahead
    /// are the ones on screen, so a selection reaching past the screen (shift-click far down,
    /// ⌘A) has songs nobody asked about yet when the menu opens, and waiting for all of them
    /// greyed the item out the first time (#784). One known unsaved song already makes it Add.
    /// Otherwise a selection of several still offers Add: songs already in Liked Songs stay
    /// there, the way a mixed selection's Add saves them again. Only a single song whose answer
    /// is on its way stays unavailable, since Add could be the wrong item for it.
    static func trackSelectionLikedState(
        for rows: [TrackRowViewModel],
        savedState: (String) -> Bool?
    ) -> TrackSelectionLikedState {
        var seen: Set<String> = []
        let ids = rows.compactMap { LibraryEditableTrackURI.trackID($0.playableURI) }
            .filter { seen.insert($0).inserted }
        guard !ids.isEmpty else { return .unavailable }
        var allKnown = true
        for id in ids {
            switch savedState(id) {
            case false: return .add
            case nil: allKnown = false
            case true: continue
            }
        }
        if allKnown { return .remove }
        return ids.count > 1 ? .add : .unavailable
    }

    func syncLibraryRowOrder() {
        if pinnedStore.isPinned(id: PinnedItem.likedSongsID) {
            pinnedStore.unpin(id: PinnedItem.likedSongsID)
        }
        var existing = libraryRowOrder
        if let userID = pinnedStore.boundUserID, libraryRowOrderSeededUserID != userID {
            existing = LibraryRowOrderStore.load(userID: userID) ?? existing
            libraryRowOrderSeededUserID = userID
        }
        let synced = PlaylistBrowserLibraryActions.libraryRowOrderAfterSync(
            existing: existing,
            visiblePinnedItemIDs: visiblePinnedLibraryItems.map(\.id)
        )
        // A new pin shows already: `libraryRows` puts a pin the order doesn't know yet where this
        // puts it. Setting the state for it anyway rendered the whole browser a second time on
        // every pin (#797). Another account's order does change what shows, and an unpinned
        // item's place is dropped, so pinning it again puts it after the other pins, not back
        // where it was.
        if existing != libraryRowOrder || !libraryRowOrder.allSatisfy(synced.contains) {
            libraryRowOrder = synced
        }
        persistLibraryRowOrder(synced)
    }

    func persistLibraryRowOrder(_ order: [String]? = nil) {
        guard let userID = pinnedStore.boundUserID else { return }
        LibraryRowOrderStore.save(order ?? libraryRowOrder, userID: userID)
    }

    /// Applies a native `List.onMove` reorder of the Library section. The row
    /// order is rebuilt from the moved visible rows (never from raw indices
    /// into `libraryRowOrder`, which may contain stale tokens), and the
    /// pinned store is reconciled so its order matches the visible one.
    func moveLibraryRows(fromOffsets source: IndexSet, toOffset destination: Int) {
        libraryRowOrder = PlaylistBrowserLibraryActions.movedLibraryRowOrder(
            rows: libraryRows,
            fromOffsets: source,
            toOffset: destination
        )
        pinnedStore.applyOrder(libraryRowOrder.compactMap(LibrarySidebarOrder.pinnedItemID(from:)))
        persistLibraryRowOrder()
    }

    /// Drag-to-pin drop on the sidebar. New pins append to the store and show at
    /// the end of the pins group (above Home); after that frame the browser's
    /// pins observer runs `syncLibraryRowOrder()`, which stores them there.
    func pinDroppedTransfers(_ transfers: [PinnedItemTransfer]) -> Bool {
        var pinnedAny = false
        for transfer in transfers where pinnedStore.pin(transfer.item) {
            pinnedAny = true
        }
        return pinnedAny
    }

    func playlistSummaryFromRow(_ row: PlaylistRowViewModel) -> MusicPlaylistSummary {
        PlaylistBrowserLibraryActions.playlistSummaryFromRow(row)
    }
}

/// "Delete “Name”?" for the playlist the view model is about to delete. One confirmation serves
/// the sidebar row and the playlist header, which both ask through `requestPlaylistDeletion`.
/// It sits on the browser, not the sidebar, so it shows while the sidebar is hidden too.
struct PlaylistDeletionConfirmation: ViewModifier {
    @ObservedObject var viewModel: PlaylistBrowserViewModel

    private var isPresented: Binding<Bool> {
        Binding(
            get: { viewModel.playlistPendingDeletion != nil },
            set: { if !$0 { viewModel.playlistPendingDeletion = nil } }
        )
    }

    func body(content: Content) -> some View {
        content.alert(
            SpotiglassL10n.format("playlist.delete.confirm.title", viewModel.playlistPendingDeletion?.name ?? ""),
            isPresented: isPresented,
            presenting: viewModel.playlistPendingDeletion
        ) { summary in
            Button(SpotiglassL10n.string("playlist.delete.confirm.delete"), role: .destructive) {
                Task { await viewModel.deletePlaylist(summary) }
            }
            Button(SpotiglassL10n.string("playlist.detail.newPlaylist.cancel"), role: .cancel) {
                viewModel.playlistPendingDeletion = nil
            }
        } message: { _ in
            Text(SpotiglassL10n.string("playlist.delete.confirm.message"))
        }
    }
}

/// "Remove from your library?" before an unlike or album removal that also takes the songs out of
/// every playlist (`MusicLibraryEdits.confirmLibraryRemoval`, Apple Music). Spotify never asks.
struct LibraryRemovalConfirmation: ViewModifier {
    @ObservedObject var viewModel: PlaylistBrowserViewModel

    private var isPresented: Binding<Bool> {
        Binding(
            get: { viewModel.pendingLibraryRemoval != nil },
            set: { if !$0 { viewModel.pendingLibraryRemoval = nil } }
        )
    }

    private var title: String {
        switch viewModel.pendingLibraryRemoval {
        case .album(_, let name):
            SpotiglassL10n.format(
                "libraryRemoval.confirm.album.title", UnnamedMusicItem.displayName(name, kind: .album))
        case .songs, nil:
            SpotiglassL10n.string("libraryRemoval.confirm.songs.title")
        }
    }

    private var message: String {
        switch viewModel.pendingLibraryRemoval {
        case .album:
            SpotiglassL10n.string("libraryRemoval.confirm.album.message")
        case .songs, nil:
            SpotiglassL10n.string("libraryRemoval.confirm.songs.message")
        }
    }

    func body(content: Content) -> some View {
        // `presenting` hands the removal to the button: SwiftUI clears the binding (and with it
        // `pendingLibraryRemoval`) when it dismisses the alert, before the task below runs.
        content.alert(title, isPresented: isPresented, presenting: viewModel.pendingLibraryRemoval) { removal in
            Button(SpotiglassL10n.string("libraryRemoval.confirm.remove"), role: .destructive) {
                Task { await viewModel.confirmLibraryRemoval(removal) }
            }
            Button(SpotiglassL10n.string("playlist.detail.newPlaylist.cancel"), role: .cancel) {
                viewModel.pendingLibraryRemoval = nil
            }
        } message: { _ in
            Text(message)
        }
    }
}
