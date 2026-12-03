import SwiftUI

@MainActor
final class AlbumCardTapRouter: ObservableObject {
    // Internal so tests can await the deferred single-tap completion without
    // substituting a wall-clock delay for the double-click window.
    var pendingSingleTapTask: Task<Void, Never>?
    private var pendingSingleTapID: String?
    private let doubleClickDelayNanoseconds: UInt64

    init(doubleClickDelayNanoseconds: UInt64 = 250_000_000) {
        self.doubleClickDelayNanoseconds = doubleClickDelayNanoseconds
    }

    func handleSingleTap(albumID: String, onOpen: @escaping () -> Void) {
        pendingSingleTapTask?.cancel()
        pendingSingleTapID = albumID
        let delayNanoseconds = doubleClickDelayNanoseconds
        pendingSingleTapTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNanoseconds)
            guard let self else { return }
            guard !Task.isCancelled, self.pendingSingleTapID == albumID else { return }
            onOpen()
            self.pendingSingleTapID = nil
            self.pendingSingleTapTask = nil
        }
    }

    func handleDoubleTap(onOpenAndPlay: () -> Void) {
        pendingSingleTapTask?.cancel()
        pendingSingleTapTask = nil
        pendingSingleTapID = nil
        onOpenAndPlay()
    }
}

struct ArtistDetailContent: View {
    let detail: ArtistDetailViewModel
    @ObservedObject var browserViewModel: PlaylistBrowserViewModel
    /// Starts playback of one track; caller supplies playlist-style queue of URIs.
    let playTrack: (String) -> Void
    let openAlbum: (ArtistAlbumRowViewModel) -> Void
    let playAlbumContext: (String) -> Void
    /// Each row reads from here whether it is the playing one (#422).
    let playback: TrackRowPlaybackSource
    let togglePlayPause: () -> Void
    let hasPlaybackDevice: Bool
    let addToQueue: (String) async -> Void
    let openArtist: (MusicArtistRef) -> Void
    let loadMoreAlbums: () -> Void
    /// Presented by the shared browser detail host so the same Add submenu can
    /// create a playlist from artist rows as it can from playlist rows.
    let onRequestCreatePlaylist: (([TrackRowViewModel]) -> Void)?
    /// Starts a continuation through the browser host's queue orchestration.
    let onRequestLibraryContinuation: ((TrackRowViewModel) -> Void)?
    /// Header playback actions are supplied by the browser host so this view
    /// does not own a second playback session.
    let playHeaderAction: () async -> Void
    let shuffleHeaderAction: () async -> Void
    let areHeaderActionsAvailable: Bool

    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var albumTapRouter = AlbumCardTapRouter()
    /// The playing marks of the "In your library" songs, kept while they stay the same: the rows
    /// the list keeps hold on to the marks they were built with (#683, #887).
    @State private var libraryMarksCache = TrackListPlaybackMarksCache()

    private var artistID: String { detail.artist.id }
    private var tracksSurfaceID: String { "ar:\(artistID)" }

    private var hasNothingToShow: Bool {
        detail.tracks.isEmpty
            && detail.albums.isEmpty
            && detail.singles.isEmpty
            && detail.compilations.isEmpty
            && detail.appearsOn.isEmpty
            && !detail.canLoadMoreAlbums
            && !detail.isLoadingMoreAlbums
            && !detail.hasLibrarySection
    }

    init(
        detail: ArtistDetailViewModel,
        browserViewModel: PlaylistBrowserViewModel,
        playTrack: @escaping (String) -> Void,
        openAlbum: @escaping (ArtistAlbumRowViewModel) -> Void,
        playAlbumContext: @escaping (String) -> Void,
        playback: TrackRowPlaybackSource,
        togglePlayPause: @escaping () -> Void,
        hasPlaybackDevice: Bool,
        addToQueue: @escaping (String) async -> Void,
        openArtist: @escaping (MusicArtistRef) -> Void,
        loadMoreAlbums: @escaping () -> Void,
        onRequestCreatePlaylist: (([TrackRowViewModel]) -> Void)? = nil,
        onRequestLibraryContinuation: ((TrackRowViewModel) -> Void)? = nil,
        playHeaderAction: @escaping () async -> Void = {},
        shuffleHeaderAction: @escaping () async -> Void = {},
        areHeaderActionsAvailable: Bool = true
    ) {
        self.detail = detail
        _browserViewModel = ObservedObject(wrappedValue: browserViewModel)
        self.playTrack = playTrack
        self.openAlbum = openAlbum
        self.playAlbumContext = playAlbumContext
        self.playback = playback
        self.togglePlayPause = togglePlayPause
        self.hasPlaybackDevice = hasPlaybackDevice
        self.addToQueue = addToQueue
        self.openArtist = openArtist
        self.loadMoreAlbums = loadMoreAlbums
        self.onRequestCreatePlaylist = onRequestCreatePlaylist
        self.onRequestLibraryContinuation = onRequestLibraryContinuation
        self.playHeaderAction = playHeaderAction
        self.shuffleHeaderAction = shuffleHeaderAction
        self.areHeaderActionsAvailable = areHeaderActionsAvailable
    }

    // Shows pins only through views that read whether their own item is pinned (the header's
    // badge, each release card), so a pin renders those and not the page (#852).
    var body: some View {
        #if DEBUG
            let _ = ViewBodyTally.record("ArtistDetailContent")
        #endif
        let marks = playback.marks(in: detail.tracks)
        DetailTrackSelectionReader(selection: browserViewModel.detailTrackSelection) { selection in
            TrackListView(
                tracks: detail.tracks,
                selection: selection,
                rowBuilder: { track in trackRow(for: track, marks: marks) },
                playSelection: { selectedIDs in
                    guard let uri = Self.trackToPlay(of: selectedIDs, in: detail)?.playableURI else { return }
                    playTrack(uri)
                },
                rowActions: TrackListRowActions(
                    invocation: { TrackListRow.playbackInvocation(of: $0, mark: marks.mark(of: $0)) },
                    playURI: playTrack,
                    togglePlayPause: togglePlayPause,
                    menuItems: trackMenu,
                    prepareMenus: { browserViewModel.prepareTrackMenus(for: $0) }
                ),
                headerContent: AnyView(listHeader),
                footerContent: hasFooterContent ? AnyView(listFooter) : nil,
                trailingSection: librarySection
            )
        }
    }

    private var listHeader: some View {
        VStack(alignment: .leading, spacing: SpotiglassDesign.Layout.sectionSpacing) {
            header
            if !detail.tracks.isEmpty {
                Text(SpotiglassL10n.string("browser.tracks"))
                    .font(.title3.weight(.semibold))
                    .padding(.horizontal, SpotiglassDesign.Layout.insetListContentInset)
            }
        }
        .padding(.vertical, SpotiglassDesign.spacingM)
    }

    /// The song Return plays: the first selected top song, else the first selected saved song.
    /// The saved songs are rows of the list too, so the arrow keys reach them (#887).
    static func trackToPlay(of selectedIDs: Set<String>, in detail: ArtistDetailViewModel) -> TrackRowViewModel? {
        detail.tracks.first { selectedIDs.contains($0.id) }
            ?? detail.libraryTracks.first { selectedIDs.contains($0.id) }
    }

    /// Whether any release shelf or the Load more button shows.
    private var hasReleaseContent: Bool {
        !detail.albums.isEmpty || !detail.singles.isEmpty || !detail.compilations.isEmpty
            || !detail.appearsOn.isEmpty || detail.canLoadMoreAlbums || detail.isLoadingMoreAlbums
    }

    /// An empty footer would still be a row of the list, as tall as a song.
    private var hasFooterContent: Bool { hasReleaseContent || hasNothingToShow }

    private var listFooter: some View {
        VStack(alignment: .leading, spacing: SpotiglassDesign.Layout.sectionSpacing) {
            albumStrip(title: SpotiglassL10n.string("browser.albums"), albums: detail.albums, group: .album)
            albumStrip(title: SpotiglassL10n.string("browser.singles"), albums: detail.singles, group: .single)
            albumStrip(
                title: SpotiglassL10n.string("browser.compilations"), albums: detail.compilations, group: .compilation)
            albumStrip(title: SpotiglassL10n.string("browser.appearsOn"), albums: detail.appearsOn, group: .appearsOn)
            if detail.canLoadMoreAlbums || detail.isLoadingMoreAlbums {
                loadMoreButton
                    .padding(.horizontal, SpotiglassDesign.Layout.insetListContentInset)
            }
            if hasNothingToShow {
                // Every section above is guarded and albumStrip returns
                // EmptyView for an empty array, so an artist with no tracks
                // and no releases used to render a header over a void, while
                // the sibling playlist screen explains itself (#135).
                EmptyStateView(
                    title: SpotiglassL10n.string("browser.artist.empty.title"),
                    message: SpotiglassL10n.format(
                        "browser.artist.empty.message", MusicServiceSelection.current.displayName)
                )
            }
        }
        .padding(.top, SpotiglassDesign.spacingM)
        // The library section goes on under it, a section's spacing away.
        .padding(.bottom, detail.hasLibrarySection ? 0 : SpotiglassDesign.spacingM)
    }

    /// What the listener saved from the artist, under the catalog's sections and never in place
    /// of them (#658). Its songs are rows of the list, so only the ones on screen are built, and a
    /// long section isn't laid out or drawn again as one block (#887).
    private var librarySection: TrackListTrailingSection<PlaybackValueReader<TrackRowPlaybackMark, TrackListRow>>? {
        guard detail.hasLibrarySection else { return nil }
        let marks = libraryMarksCache.marks(in: detail.libraryTracks, from: playback)
        return TrackListTrailingSection(
            header: AnyView(
                Text(SpotiglassL10n.string("browser.inYourLibrary"))
                    .font(.title3.weight(.semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, SpotiglassDesign.Layout.insetListContentInset)
                    .padding(
                        .top, hasFooterContent ? SpotiglassDesign.Layout.sectionSpacing : SpotiglassDesign.spacingM
                    )
                    .padding(.bottom, SpotiglassDesign.Layout.sectionTitleSpacing)
            ),
            tracks: detail.libraryTracks,
            rowBuilder: { track in
                marks.row(for: track) { mark in libraryTrackRow(for: track, mark: mark) }
            },
            rowContentKey: libraryRowContentKey,
            footer: detail.libraryAlbums.isEmpty && !detail.canShowMoreLibrary ? nil : AnyView(libraryFooter)
        )
    }

    /// The saved albums and the Show more button, a row of the list under the saved songs.
    private var libraryFooter: some View {
        VStack(alignment: .leading, spacing: SpotiglassDesign.Layout.sectionTitleSpacing) {
            albumStrip(title: nil, albums: detail.libraryAlbums, group: .album)
            if detail.canShowMoreLibrary {
                showMoreLibraryButton
                    .padding(.horizontal, SpotiglassDesign.Layout.insetListContentInset)
            }
        }
        .padding(.top, SpotiglassDesign.Layout.sectionTitleSpacing)
        .padding(.bottom, SpotiglassDesign.spacingM)
    }

    /// What a library song's row reads besides its own song (#887): the page's artist, whether
    /// there is a device to queue on (its menu), and the top songs, which playing a song checks
    /// it against. A row's text is looked up while its body runs, and the selection the menu
    /// acts on is read when the menu opens.
    private var libraryRowContentKey: AnyHashable {
        AnyHashable([artistID, hasPlaybackDevice ? "device" : "no-device"] + detail.tracks.map(\.id))
    }

    /// Lists the rest of what was saved from the artist, a part at a time (#690).
    private var showMoreLibraryButton: some View {
        Button {
            Task { await browserViewModel.showMoreArtistLibrary() }
        } label: {
            HStack(spacing: SpotiglassDesign.spacingS) {
                if detail.isLoadingMoreLibrary {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(
                    detail.isLoadingMoreLibrary
                        ? SpotiglassL10n.string("browser.artist.library.loadingMore")
                        : SpotiglassL10n.string("browser.artist.library.showMore"))
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .disabled(detail.isLoadingMoreLibrary)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: SpotiglassDesign.spacingL) {
            CircularArtworkView(url: detail.artist.imageURL, size: SpotiglassDesign.detailHeaderArtworkSize)
                .overlay(alignment: .topTrailing) {
                    HeaderPinnedBadge(itemID: PinnedItem.id(forKind: .artist, spotifyID: artistID))
                }

            VStack(alignment: .leading, spacing: SpotiglassDesign.spacingS) {
                Text(detail.artist.name)
                    .font(.largeTitle.weight(.semibold))
                    .lineLimit(2)

                if let followers = detail.artist.followersTotal {
                    // The count was localized and then had an English noun glued
                    // on with +, which also froze the word order (#152).
                    Text(
                        SpotiglassL10n.format(
                            "browser.artist.followers",
                            NumberFormatter.localizedString(
                                from: NSNumber(value: followers),
                                number: .decimal
                            )
                        )
                    )
                    .foregroundStyle(.secondary)
                }

                if !detail.artist.genres.isEmpty {
                    Text(detail.artist.genres.prefix(6).joined(separator: " • "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                DetailHeaderActions(
                    play: playHeaderAction,
                    shuffle: shuffleHeaderAction,
                    hasPlaybackDevice: hasPlaybackDevice,
                    isAvailable: areHeaderActionsAvailable
                )
            }

            Spacer()
        }
        .padding(.horizontal, SpotiglassDesign.Layout.insetListContentInset)
        .draggable(PinnedItemTransfer(item: .artist(detail.artist))) {
            PinnedItemDragPill(item: .artist(detail.artist))
        }
        .collectionContextMenu(.pinnable(.artist(detail.artist)), browserViewModel: browserViewModel)
    }

    private func trackRow(
        for track: TrackRowViewModel,
        marks: TrackListPlaybackMarks
    ) -> PlaybackValueReader<TrackRowPlaybackMark, TrackListRow> {
        marks.row(for: track) { mark in
            trackRow(for: track, mark: mark)
        }
    }

    private func trackRow(
        for track: TrackRowViewModel,
        mark: TrackRowPlaybackMark
    ) -> TrackListRow {
        TrackListRow(
            trackNumber: track.listPosition,
            track: track,
            playURI: playTrack,
            togglePlayPause: togglePlayPause,
            isCurrent: mark.isCurrent,
            isPlaying: mark.isPlaying,
            openArtist: openArtist,
            tracksSurfaceID: tracksSurfaceID,
            drawsRowHighlights: false,
            isKeyboardFocusable: false,
            handlesClicks: false
        )
    }

    /// A song of the "In your library" section. A row of the list, selected like the top songs,
    /// but not one of the table's songs, so it keeps its own double-click and menu (#658, #689).
    /// It shows whether it is selected from the list's selection (#887).
    private func libraryTrackRow(
        for track: TrackRowViewModel,
        mark: TrackRowPlaybackMark
    ) -> TrackListRow {
        TrackListRow(
            trackNumber: track.listPosition,
            track: track,
            playURI: playTrack,
            togglePlayPause: togglePlayPause,
            isCurrent: mark.isCurrent,
            isPlaying: mark.isPlaying,
            openArtist: openArtist,
            tracksSurfaceID: tracksSurfaceID,
            drawsRowHighlights: false,
            isKeyboardFocusable: false,
            trackOpsMenuItems: {
                // Read when the menu opens: the row isn't built again when the selection changes.
                trackMenu(
                    for: browserViewModel.effectiveTrackTargets(
                        for: track, selectedRows: browserViewModel.selectedRowsForMenus))
            }
        )
    }

    /// The song menu for `targets`, after its Play item: the table's rows and the library's.
    private func trackMenu(for targets: [TrackRowViewModel]) -> AnyView {
        AnyView(
            TrackOpsMenuItems(
                targets: targets,
                browserViewModel: browserViewModel,
                sourcePlaylistID: nil,
                onRequestCreatePlaylist: onRequestCreatePlaylist,
                onRequestLibraryContinuation: onRequestLibraryContinuation,
                openArtist: { target in
                    if let id = target.id { openArtist(MusicArtistRef(id: id, name: target.name)) }
                },
                addToQueue: addToQueue,
                hasPlaybackDevice: hasPlaybackDevice,
                copyableURI: targets.count == 1 ? targets.first?.playableURI : nil
            ))
    }

    @ViewBuilder
    private func albumStrip(title: String?, albums: [ArtistAlbumRowViewModel], group: MusicArtistAlbumGroup)
        -> some View
    {
        if albums.isEmpty {
            EmptyView()
        } else {
            VStack(alignment: .leading, spacing: SpotiglassDesign.Layout.sectionTitleSpacing) {
                if let title {
                    Text(title)
                        .font(.title3.weight(.semibold))
                        .padding(.horizontal, SpotiglassDesign.Layout.insetListContentInset)
                }

                // Keep the shelf discoverable and scroll it like the Home shelf:
                // a swipe settles on whole release cards (#232), a wheel moves freely (#475).
                // A plain stack, unlike Home's shelf: a release title can take two lines, and a
                // lazy stack sizes the shelf to the cards built so far, so a later two-line
                // title would lose its second line.
                ScrollView(.horizontal, showsIndicators: true) {
                    HStack(alignment: .top, spacing: SpotiglassDesign.spacingM) {
                        ForEach(albums) { album in
                            albumCardButton(album, group: group)
                        }
                    }
                    .scrollTargetLayout()
                    .padding(.horizontal, SpotiglassDesign.Layout.insetListContentInset)
                    .padding(.bottom, SpotiglassDesign.spacingS)
                }
                .shelfScrollBehavior()
            }
        }
    }

    private func albumCardButton(_ album: ArtistAlbumRowViewModel, group: MusicArtistAlbumGroup) -> some View {
        let pinnedItem = album.pinnedAlbum(group: group)
        // Only this card reads whether its release is pinned, so a pin renders the card it
        // changed and leaves the page and the other cards alone (#852).
        return PinnedValueReader(
            fallback: false,
            value: { [id = pinnedItem.id] in $0.isPinned(id: id) },
            content: { pinned in albumCardButton(album, pinnedItem: pinnedItem, pinned: pinned) }
        )
    }

    private func albumCardButton(
        _ album: ArtistAlbumRowViewModel,
        pinnedItem: PinnedItem,
        pinned: Bool
    ) -> some View {
        #if DEBUG
            let _ = ViewBodyTally.record("ArtistAlbumCard:\(album.id):\(pinned ? "pinned" : "not pinned")")
        #endif
        // A real Button, like the Home and Search cards, so the card is reachable
        // with Tab, activates on Return and reports the button trait (#111, #124).
        // The double click still opens and plays: it runs as a simultaneous
        // gesture and cancels the router's pending single-tap open, which is the
        // same arbitration the two tap gestures used to do between themselves.
        return Button {
            albumTapRouter.handleSingleTap(albumID: album.id) {
                openAlbum(album)
            }
        } label: {
            albumCard(album, showPinGlyph: pinned)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(
            TapGesture(count: 2).onEnded {
                albumTapRouter.handleDoubleTap {
                    openAlbum(album)
                    playAlbumContext(album.uri)
                }
            }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(albumAccessibilityLabel(album, pinned: pinned))
        .draggable(PinnedItemTransfer(item: pinnedItem)) {
            PinnedItemDragPill(item: pinnedItem)
        }
        .collectionContextMenu(.pinnable(pinnedItem), browserViewModel: browserViewModel)
    }

    /// One sentence per card. VoiceOver used to walk the artwork, title, year and
    /// track count as three or four separate fragments (#111).
    private func albumAccessibilityLabel(_ album: ArtistAlbumRowViewModel, pinned: Bool) -> String {
        var parts = [album.title]
        if album.isExplicit { parts.append(SpotiglassL10n.string("browser.trackBadge.explicit")) }
        if let year = album.yearText { parts.append(year) }
        parts.append(album.trackCountText)
        if pinned { parts.append(SpotiglassL10n.string("browser.pinned")) }
        return parts.joined(separator: SpotiglassL10n.string("common.comma"))
    }

    private func albumCard(_ album: ArtistAlbumRowViewModel, showPinGlyph: Bool) -> some View {
        VStack(alignment: .leading, spacing: SpotiglassDesign.spacingXS) {
            ArtworkView(url: album.artworkURL, size: SpotiglassDesign.Layout.cardWidth)
                .clipShape(RoundedRectangle(cornerRadius: SpotiglassDesign.cornerS, style: .continuous))
                .overlay(alignment: .topTrailing) {
                    if showPinGlyph {
                        PinnedBadge(scale: .prominent)
                    }
                }

            Text(album.title)
                .font(.subheadline.weight(.medium))
                .lineLimit(2)
                .frame(width: SpotiglassDesign.Layout.cardWidth, alignment: .leading)

            if album.isExplicit || album.yearText != nil {
                HStack(spacing: SpotiglassDesign.spacingXS) {
                    if album.isExplicit {
                        Text(SpotiglassL10n.string("browser.trackBadge.explicit"))
                            .font(.caption2.weight(.medium))
                            .padding(SpotiglassDesign.Layout.badgeInsets)
                            .background(.secondary.opacity(0.15), in: Capsule())
                    }
                    if let year = album.yearText {
                        Text(year)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Text(album.trackCountText)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(width: SpotiglassDesign.Layout.cardWidth)
    }

    private var loadMoreButton: some View {
        Button(action: loadMoreAlbums) {
            HStack(spacing: SpotiglassDesign.spacingS) {
                if detail.isLoadingMoreAlbums {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(
                    detail.isLoadingMoreAlbums
                        ? SpotiglassL10n.string("browser.artist.loadingMore")
                        : SpotiglassL10n.string("browser.artist.loadMore"))
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .disabled(detail.isLoadingMoreAlbums)
    }
}
