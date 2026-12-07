import AppKit
import SwiftUI

struct PlaylistBrowserSidebar: View {
    @ObservedObject var viewModel: PlaylistBrowserViewModel
    /// The selection, which the browser doesn't announce itself: a page change runs the sidebar
    /// without running every other view of the browser first (#799).
    @ObservedObject var navigation: BrowserNavigationState
    /// Not observed: the rows read their own playing state, and the scroll to the playing
    /// playlist follows ``PlaybackSessionViewModel/activePlaylistID`` alone (#422).
    let playbackViewModel: PlaybackSessionViewModel

    /// The order the Library's pins and Home were dragged into. The rows themselves are read from
    /// the pins by the Library section alone, so a pin renders that section and not the sidebar
    /// with every playlist row (#797).
    let libraryRowOrder: [String]
    /// While the Spotify sign-in is paused the account lookup can't work, and the pins come
    /// back by themselves once it does: no failure line then (#623).
    var signInPaused: Bool = false
    var retryPinnedBinding: (() -> Void)? = nil

    let likedSongsStubRow: PlaylistRowViewModel
    let playlistSummaryFromRow: (PlaylistRowViewModel) -> MusicPlaylistSummary

    let onLibraryAppear: () -> Void
    let onSidebarListSelectionChange: (SidebarSelection?, SidebarSelection?) -> Void
    /// Native `List.onMove` reorder of the Library section rows.
    let moveLibraryRows: (IndexSet, Int) -> Void
    /// Drag-to-pin: a `PinnedItemTransfer` dropped anywhere on the sidebar
    /// pins the item (appended to the end of the pins group).
    let pinDroppedTransfers: ([PinnedItemTransfer]) -> Bool
    /// Pinned above the list, under the window buttons: the service switcher (#373).
    var header: AnyView? = nil
    /// Where Search reads the shortcut it shows beside it; without one it shows none.
    var keymapStore: CommandPaletteKeymapStore? = nil

    var body: some View {
        #if DEBUG
            let _ = ViewBodyTally.record("PlaylistBrowserSidebar")
        #endif
        ScrollViewReader { proxy in
            List(selection: $navigation.sidebarSelection) {
                Section {
                    // First in Library, like Spotify's Search at the top of its sidebar. Pins and
                    // Home follow in the order the user dragged them into (pins above Home by
                    // default). Outside the `ForEach` (and `LibrarySidebarOrder`), so it stays on
                    // top and never joins the drag-to-reorder group.
                    SearchSidebarRow(keymapStore: keymapStore)
                        .tag(SidebarSelection.search)
                    PinnedItemsReader { store in
                        libraryRows(store)
                    }
                } header: {
                    Text(SpotiglassL10n.string("browser.library"))
                }
                Section {
                    PlaylistsSidebarSectionContent(
                        playlistState: viewModel.playlistState,
                        likedSongsStubRow: likedSongsStubRow,
                        viewModel: viewModel,
                        navigation: navigation,
                        playbackViewModel: playbackViewModel,
                        playlistSummaryFromRow: playlistSummaryFromRow
                    )
                } header: {
                    PlaylistsSidebarSectionHeader(playlistState: viewModel.playlistState)
                }
            }
            .dropDestination(for: PinnedItemTransfer.self) { transfers, _ in
                pinDroppedTransfers(transfers)
            }
            .onChange(of: navigation.sidebarSelection) { oldValue, newValue in
                onSidebarListSelectionChange(oldValue, newValue)
            }
            // The first value is the playlist playing already: like `onChange`, only a new one scrolls.
            // An empty playlist renamed from its Home or Search tile edits in its row here, which
            // may be scrolled out of view (#478).
            // `initial`: a sidebar that comes back for it may be built anew with the request set.
            .onChange(of: viewModel.sidebarPlaylistNameEditRequestID, initial: true) { _, requestedID in
                guard let requestedID else { return }
                proxy.scrollTo(requestedID, anchor: .center)
            }
            .onReceive(playbackViewModel.$activePlaylistID.dropFirst()) { newActiveID in
                guard let newActiveID else { return }
                proxy.scrollTo(newActiveID, anchor: .center)
            }
            .onAppear {
                onLibraryAppear()
            }
            .overlay(alignment: .bottom) {
                if case .staleCache(_, let error) = viewModel.playlistState {
                    ErrorBanner(
                        error: error, style: .floating,
                        retry: error?.canRetry == false
                            ? nil
                            : {
                                Task { await viewModel.refreshPlaylists(trigger: .userInitiated) }
                            })
                } else if case .refreshing = viewModel.playlistState {
                    ProgressView(SpotiglassL10n.string("browser.refreshingPlaylists"))
                        .controlSize(.small)
                        .padding(SpotiglassDesign.spacingS)
                        .background(.background, in: Capsule())
                        .padding(SpotiglassDesign.spacingM)
                }
            }
            .listStyle(.sidebar)
            .tint(SpotiglassDesign.controlAccent)
            // The window's glass, a touch lighter, in place of the system's sidebar material (#976).
            .scrollContentBackground(.hidden)
            .background { WaxWindowGlass(region: .sidebar).ignoresSafeArea() }
            .safeAreaInset(edge: .top, spacing: 0) {
                if let header {
                    HStack(spacing: 0) {
                        header
                        Spacer(minLength: 0)
                    }
                    // With the switcher's own inset its logo lands on the rows' artwork edge.
                    .padding(.horizontal, SpotiglassDesign.spacingXS)
                    .padding(.bottom, SpotiglassDesign.spacingXS)
                }
            }
        }
    }

    /// The pins and Home in their order, and what the Library says when the pins couldn't load.
    @ViewBuilder
    private func libraryRows(_ store: PinnedItemsStore) -> some View {
        ForEach(PlaylistBrowserLibraryActions.libraryRows(order: libraryRowOrder, pinnedItems: store.items)) { row in
            libraryRow(row)
                .tag(row.sidebarSelectionTag)
        }
        .onMove { source, destination in
            moveLibraryRows(source, destination)
        }
        // The account lookup behind the pinned list failed: the empty Library section says so
        // and offers a retry instead of looking like an account with no pins (#133).
        if store.didFailToBind && !signInPaused {
            HStack(spacing: SpotiglassDesign.spacingXS) {
                Text(SpotiglassL10n.string("browser.pinned.loadFailed"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button(SpotiglassL10n.string("browser.retry")) {
                    retryPinnedBinding?()
                }
                .buttonStyle(.link)
                .font(.caption)
            }
        }
        // The pins file could not be fully read; this names the copy kept of it (#597), with
        // Reveal in Finder and a way to hide it, as in Settings (#619).
        if let notice = store.fileNotice {
            if let keptCopy = store.copyNamedInFileNotice {
                BannerLine(notice.message, actionsBelow: true) {
                    Button(SpotiglassL10n.string("settings.file.reveal")) {
                        NSWorkspace.shared.activateFileViewerSelecting([keptCopy])
                    }
                    Button(SpotiglassL10n.string("settings.file.dismiss")) {
                        store.dismissKeptCopyNotice()
                    }
                }
            } else {
                ErrorBanner(error: notice)
            }
        }
    }

    @ViewBuilder
    private func libraryRow(_ row: LibrarySidebarRow) -> some View {
        switch row {
        case .home:
            LibraryHomeSidebarRow()
        case .pinned(let item):
            PinnedSidebarLibraryRow(item: item, isSelected: navigation.sidebarSelection == .pinnedItem(item.id))
        }
    }
}
