import Combine
import Foundation

enum PlaylistMutationOperation: Equatable {
    case generic
    case addToPlaylist
    case moveBetweenPlaylists
    case addToLikedSongs
    case removeFromLikedSongs
    case createPlaylist
    case renamePlaylist
    case removeFromPlaylist
    case deletePlaylist
    case saveAlbum
    case reorderPlaylist
}

/// Track URIs a provider can put into playlists and Liked Songs: Spotify catalog tracks and
/// Apple Music songs. Episodes, local files and unavailable rows have neither.
enum LibraryEditableTrackURI {
    static let prefixes = ["spotify:track:", "applemusic:song:"]

    static func isEditable(_ uri: String?) -> Bool {
        trackID(uri) != nil
    }

    /// The track ID after the prefix, or `nil` for any other URI.
    static func trackID(_ uri: String?) -> String? {
        guard let uri, let prefix = prefixes.first(where: { uri.hasPrefix($0) }) else { return nil }
        let id = String(uri.dropFirst(prefix.count))
        return id.isEmpty ? nil : id
    }
}

extension PlaylistBrowserViewModel {
    /// Rows the menu actions should apply to: the active table selection, or just the row the
    /// menu was opened on when no selection includes it.
    ///
    /// For the rows that carry their own menu: an artist page's "In your library" songs, which
    /// sit under the track table rather than in it (#658). The table's own rows get theirs from
    /// the table (#689). The row the menu is for is used as it is, and a selection of several is
    /// `selectedRows`, worked out once per change of the selection and handed every row (#655).
    func effectiveTrackTargets(for row: TrackRowViewModel, selectedRows: [TrackRowViewModel]) -> [TrackRowViewModel] {
        let selection = selectedDetailTrackIDs
        if selection.count > 1, selection.contains(row.id), !selectedRows.isEmpty {
            return selectedRows
        }
        return [row]
    }

    /// The selected rows in list order when several are selected, which is when a row's menu
    /// needs them; empty otherwise, so a click on one row doesn't walk the list. The songs of an
    /// artist page's "In your library" section count too (#658).
    var selectedRowsForMenus: [TrackRowViewModel] {
        let selection = selectedDetailTrackIDs
        guard selection.count > 1, var tracks = selectableDetailTracks else { return [] }
        if case .artist(let detail)? = detailState.currentValue { tracks += detail.libraryTracks }
        return tracks.filter { selection.contains($0.id) }
    }

    /// Rows for the current table selection, in list order.
    ///
    /// The right-click menu gets its rows from the table, which falls back on the row it was
    /// opened on (#689). A menu bar item has no row, only the selection, so
    /// an empty selection means there is nothing to act on (#132).
    var selectedTrackRows: [TrackRowViewModel] {
        let selection = selectedDetailTrackIDs
        guard !selection.isEmpty,
            let tracks = selectableDetailTracks,
            !tracks.isEmpty
        else { return [] }
        return tracks.filter { selection.contains($0.id) }
    }

    /// Track URIs (`spotify:track:...`, `applemusic:song:...`) for playlist-mutation calls. Skips
    /// rows without a playable catalog URI (episodes, local files, unavailable).
    func playableURIs(for rows: [TrackRowViewModel]) -> [String] {
        rows.compactMap(\.playableURI).filter(LibraryEditableTrackURI.isEditable)
    }

    /// Unique catalog IDs (`spotify:track:<id>` → `<id>`) for Liked Songs
    /// save/remove calls. The Spotify endpoint treats IDs as a set.
    func catalogTrackIDs(for rows: [TrackRowViewModel]) -> [String] {
        var seen: Set<String> = []
        return rows.compactMap { row in
            guard let id = LibraryEditableTrackURI.trackID(row.playableURI), seen.insert(id).inserted else {
                return nil
            }
            return id
        }
    }

    /// Rows accepted by playlist Add and Move operations.
    func playlistMutationRows(for rows: [TrackRowViewModel]) -> [TrackRowViewModel] {
        rows.filter { !playableURIs(for: [$0]).isEmpty }
    }

    /// Unique rows accepted by Liked Songs save and remove operations.
    func likedSongsMutationRows(for rows: [TrackRowViewModel]) -> [TrackRowViewModel] {
        var seen: Set<String> = []
        return rows.filter { row in
            guard let id = LibraryEditableTrackURI.trackID(row.playableURI) else { return false }
            return seen.insert(id).inserted
        }
    }

    /// Returns the cached saved state for a catalog track, if the menu has
    /// already resolved it with `/v1/me/tracks/contains`.
    func savedTrackState(for id: String) -> Bool? {
        // A provider may know it before any request (#395: an Apple Music library song read as
        // unknown until the lookup came back, so the menu showed a disabled "Add").
        savedTrackStates[id] ?? api.knownSavedTrackStatus(id: id)
    }

    /// What a song menu's Liked Songs item does for `rows` (#784): from the answers already in,
    /// without waiting for the ones still on their way (see
    /// ``PlaylistBrowserView/trackSelectionLikedState(for:savedState:)``).
    func likedSongsMenuState(for rows: [TrackRowViewModel], sourcePlaylistID: String?) -> TrackSelectionLikedState {
        let rows = likedSongsMutationRows(for: rows)
        if sourcePlaylistID == SpotiglassSidebarLibrary.likedSongsVirtualPlaylistID {
            // Every catalog track displayed by Liked Songs is saved already;
            // do not turn a locally-known fact into a `/contains` request.
            return PlaylistBrowserView.trackSelectionLikedState(for: rows, savedState: { _ in true })
        }
        return PlaylistBrowserView.trackSelectionLikedState(for: rows, savedState: { savedTrackState(for: $0) })
    }

    /// A provider can know one song under several IDs (Apple Music: a playlist row's persistent
    /// ID, search's catalog ID). After a like or unlike, a cached answer the provider now answers
    /// differently is for another ID of the same song, so it goes and the row reads the
    /// provider's answer. Spotify answers nothing here, so its cache stays as it was.
    private func dropSavedTrackStatesTheProviderNowAnswers() {
        for (id, cached) in savedTrackStates {
            if let known = api.knownSavedTrackStatus(id: id), known != cached {
                savedTrackStates[id] = nil
            }
        }
    }

    static let menuPreparationSettle: Duration = .milliseconds(250)

    /// A list whose rows on screen ``prepareTrackMenus(for:on:)`` looks up. Each waits for its own
    /// rows to settle.
    enum TrackMenuSurface: Hashable {
        /// The page in the middle: a playlist, Home, an artist, the search results.
        case detail
        /// The queue panel beside it.
        case queue
    }

    /// Throws the saved states away, and with them the answers of lookups still on their way.
    func forgetSavedTrackStates() {
        savedTrackStates = [:]
        savedTrackLookupsInFlight = []
        savedTrackStateEdits = [:]
        savedTrackStatesGeneration &+= 1
    }

    /// A like or unlike writes what it did (`nil`: ask again). The menu can offer Add while a
    /// lookup for some of the songs is still on its way (#784), so that lookup's older answer
    /// must not overwrite it when it comes back.
    private func setSavedTrackStateFromEdit(_ id: String, _ isSaved: Bool?) {
        savedTrackStates[id] = isSaved
        savedTrackStateEdits[id, default: 0] &+= 1
    }

    /// Looks up whether `rows`, the rows on screen now, are in Liked Songs, for their menus to
    /// show (#689). Only once the rows on screen stop changing for a moment: a scroll of any
    /// kind (trackpad, mouse wheel, arrow keys) brings new rows nearly every frame, and asking
    /// each time would be a request per frame.
    func prepareTrackMenus(for rows: [TrackRowViewModel], on surface: TrackMenuSurface = .detail) {
        menuPreparationTasks[surface]?.cancel()
        let rows = likedSongsMutationRows(for: rows)
        guard !rows.isEmpty else { return }
        let clock = menuPreparationClock
        let deadline = clock.now.advanced(by: Self.menuPreparationSettle)
        menuPreparationTasks[surface] = Task { [weak self] in
            // try?: the wait only fails when it's cancelled, because newer rows came on screen and wait instead.
            try? await clock.sleep(until: deadline, tolerance: nil)
            guard let self, !Task.isCancelled else { return }
            // Its own task: rows that come on screen later don't cancel a lookup on its way.
            Task { await self.loadSavedTrackStates(for: rows) }
        }
    }

    /// Resolves the missing saved states for a menu's catalog rows. The Liked
    /// Songs surface skips this entirely because membership is known locally.
    /// IDs a lookup is already on its way for aren't asked for again.
    func loadSavedTrackStates(for rows: [TrackRowViewModel]) async {
        let ids = catalogTrackIDs(for: rows)
        // A cached answer the provider now answers differently is out of date (an album saved
        // meanwhile, a row read again): this menu asks again.
        for id in ids {
            if let cached = savedTrackStates[id], let known = api.knownSavedTrackStatus(id: id), known != cached {
                savedTrackStates[id] = nil
            }
        }
        let missing = ids.filter { savedTrackStates[$0] == nil && !savedTrackLookupsInFlight.contains($0) }
        guard !missing.isEmpty else { return }
        savedTrackLookupsInFlight.formUnion(missing)
        let generation = savedTrackStatesGeneration
        let editsBefore = missing.map { savedTrackStateEdits[$0, default: 0] }
        defer { if generation == savedTrackStatesGeneration { savedTrackLookupsInFlight.subtract(missing) } }
        do {
            let statuses = try await api.savedTrackStatuses(ids: missing)
            // Thrown away meanwhile (a sign-out, an album saved): the answer is for what was.
            guard !Task.isCancelled, statuses.count == missing.count, generation == savedTrackStatesGeneration else {
                return
            }
            // A like or unlike since the lookup left knows better than its answer.
            for ((id, status), edits) in zip(zip(missing, statuses), editsBefore)
            where savedTrackStateEdits[id, default: 0] == edits {
                savedTrackStates[id] = status
            }
        } catch is CancellationError {
            return
        } catch {
            // Leave an unresolved row unavailable rather than guessing and
            // offering the wrong mutation.
        }
    }

    /// Exact source playlist positions for a row-level Move operation. Duplicate
    /// catalog tracks stay grouped by URI while retaining every selected slot.
    func playlistTrackRemovals(for rows: [TrackRowViewModel]) -> [MusicPlaylistTrackRemoval] {
        var order: [String] = []
        var positionsByURI: [String: [Int]] = [:]
        for row in rows {
            guard let uri = row.playableURI,
                LibraryEditableTrackURI.isEditable(uri),
                row.listPosition > 0
            else { continue }
            if positionsByURI[uri] == nil {
                order.append(uri)
            }
            positionsByURI[uri, default: []].append(row.listPosition - 1)
        }
        return order.compactMap { uri in
            guard let positions = positionsByURI[uri], !positions.isEmpty else { return nil }
            return MusicPlaylistTrackRemoval(uri: uri, positions: positions)
        }
    }

    // MARK: - Selection

    /// The rows `selectedDetailTrackIDs` picks from: the playlist or artist tracks, or Home's top
    /// tracks. Home kept its own selection beside a hand-built stack of rows, so the menu bar's
    /// Add to Queue and Pin never saw a top track that was selected (#173).
    var selectableDetailTracks: [TrackRowViewModel]? {
        if case .home = detailState.currentValue { return homeTopTracks.value }
        return loadedContextTracksForPalette
    }

    /// Called when the detail surface changes. The `List` binding owns every
    /// other write to the selection.
    func clearTrackSelection() {
        selectedDetailTrackIDs = []
    }

    // MARK: - Spotify Web API round-trips

    /// `selectLeftOut` selects the rows whose songs didn't go in after an add stopped part way, on a
    /// surface with its own selection (search); it returns whether it did. Without it they are
    /// selected in the open page's list.
    func addRowsToPlaylist(
        _ rows: [TrackRowViewModel], playlistID: String, playlistName: String,
        selectLeftOut: (@MainActor ([TrackRowViewModel]) -> Bool)? = nil
    ) async {
        let uris = playableURIs(for: rows)
        guard !uris.isEmpty else {
            trackMutationToast = .done(LocalizedText(SpotiglassL10n.string("playlist.mutation.noEligibleTracks")))
            return
        }
        guard !playlistID.isEmpty else { return }
        guard await ensureEditAllowed(.addToPlaylist) else { return }
        let session = detailSession
        do {
            rememberSnapshotID(
                try await api.addTracksToPlaylist(playlistID: playlistID, uris: uris), playlistID: playlistID)
            invalidateTracksCache(playlistID: playlistID)
            adjustSidebarTrackCountAfterEdit(playlistID: playlistID, by: uris.count)
            let name = shownPlaylistName(playlistID: playlistID, given: playlistName)
            trackMutationToast = .done(
                LocalizedText(
                    SpotiglassL10n.format(
                        "playlist.mutation.addedToPlaylist",
                        Int64(uris.count),
                        name.string
                    )))
        } catch let partial as MusicLibraryPartialEditError {
            // The songs that went in stay in; the playlist shows them now (#596).
            logPartialEdit(partial, playlistID: playlistID)
            rememberSnapshotID(partial.snapshotID, playlistID: playlistID)
            invalidateTracksCache(playlistID: playlistID)
            adjustSidebarTrackCountAfterEdit(playlistID: playlistID, by: partial.completed)
            await refreshCurrentPlaylistMutationDetail(for: [playlistID])
            let name = shownPlaylistName(playlistID: playlistID, given: playlistName)
            // No "try again": sending the same songs again would add the first ones twice. The
            // ones that didn't go in stay selected instead, so adding again finishes it (#711).
            let leftOut = Array(playlistMutationRows(for: rows).dropFirst(partial.completed))
            let selected =
                selectLeftOut.map { $0(leftOut) }
                ?? selectRowsLeftOut(leftOut, removedPositions: [], session: session)
            trackMutationToast = Self.failureToast(
                partial, while: "adding songs to a playlist",
                SpotiglassL10n.format(
                    selected
                        ? "playlist.mutation.partialAddToPlaylist.selected" : "playlist.mutation.partialAddToPlaylist",
                    Int64(partial.completed),
                    Int64(partial.total),
                    name.string
                ))
        } catch {
            trackMutationToast = Self.failureToast(error, operation: .addToPlaylist)
        }
    }

    func moveRowsBetweenPlaylists(
        _ rows: [TrackRowViewModel],
        from sourcePlaylistID: String,
        to destinationPlaylistID: String,
        destinationName: String
    ) async {
        let uris = playableURIs(for: rows)
        let removals = playlistTrackRemovals(for: rows)
        let sourceIsLikedSongs = sourcePlaylistID == SpotiglassSidebarLibrary.likedSongsVirtualPlaylistID
        guard !uris.isEmpty,
            sourceIsLikedSongs || !removals.isEmpty
        else {
            trackMutationToast = .done(LocalizedText(SpotiglassL10n.string("playlist.mutation.noEligibleTracks")))
            return
        }
        guard !destinationPlaylistID.isEmpty else { return }
        guard await ensureEditAllowed(.moveBetweenPlaylists) else { return }
        let session = detailSession

        do {
            rememberSnapshotID(
                try await api.addTracksToPlaylist(playlistID: destinationPlaylistID, uris: uris),
                playlistID: destinationPlaylistID)
            // The songs are in the destination now, even if taking them out of the source fails.
            adjustSidebarTrackCountAfterEdit(playlistID: destinationPlaylistID, by: uris.count)
            guard
                await removeMovedRows(
                    removals, from: sourcePlaylistID, to: destinationPlaylistID, destinationName: destinationName)
            else { return }
            invalidateTracksCache(playlistID: destinationPlaylistID)
            await refreshCurrentPlaylistMutationDetail(
                for: [sourcePlaylistID, destinationPlaylistID]
            )
            let name = shownPlaylistName(playlistID: destinationPlaylistID, given: destinationName)
            trackMutationToast = .done(
                LocalizedText(
                    SpotiglassL10n.format(
                        "playlist.mutation.movedToPlaylist",
                        Int64(uris.count),
                        name.string
                    )))
        } catch let partial as MusicLibraryPartialEditError {
            // Some songs reached the destination (#596). Batches go in the order of the rows, so
            // those are the first `completed`: they leave the source now, and the rest stay
            // selected, so moving again finishes the move without adding any twice (#711).
            logPartialEdit(partial, playlistID: destinationPlaylistID)
            rememberSnapshotID(partial.snapshotID, playlistID: destinationPlaylistID)
            adjustSidebarTrackCountAfterEdit(playlistID: destinationPlaylistID, by: partial.completed)
            let movable = playlistMutationRows(for: rows)
            let moved = Array(movable.prefix(partial.completed))
            guard
                await removeMovedRows(
                    playlistTrackRemovals(for: moved), from: sourcePlaylistID, to: destinationPlaylistID,
                    destinationName: destinationName)
            else { return }
            invalidateTracksCache(playlistID: destinationPlaylistID)
            await refreshCurrentPlaylistMutationDetail(for: [sourcePlaylistID, destinationPlaylistID])
            let name = shownPlaylistName(playlistID: destinationPlaylistID, given: destinationName)
            let selected = selectRowsLeftOut(
                Array(movable.dropFirst(partial.completed)),
                removedPositions: sourceIsLikedSongs ? [] : moved.map(\.listPosition),
                session: session
            )
            // A move out of Liked Songs never removes anything, so it reads like an add.
            let key =
                switch (sourceIsLikedSongs, selected) {
                case (true, true): "playlist.mutation.partialAddToPlaylist.selected"
                case (true, false): "playlist.mutation.partialAddToPlaylist"
                case (false, true): "playlist.mutation.partialMoveAdd.selected"
                case (false, false): "playlist.mutation.partialMoveAdd"
                }
            trackMutationToast = Self.failureToast(
                partial, while: "moving songs between playlists (adding to the destination)",
                SpotiglassL10n.format(key, Int64(partial.completed), Int64(partial.total), name.string))
        } catch {
            trackMutationToast = Self.failureToast(error, operation: .moveBetweenPlaylists)
        }
    }

    /// Takes the songs a move put in the destination out of its source. When that fails, both
    /// playlists read again, the note says the songs may be in both, and this returns false.
    /// Liked Songs keeps its songs: a move out of it is an add.
    private func removeMovedRows(
        _ removals: [MusicPlaylistTrackRemoval],
        from sourcePlaylistID: String,
        to destinationPlaylistID: String,
        destinationName: String
    ) async -> Bool {
        guard !sourcePlaylistID.isEmpty, sourcePlaylistID != SpotiglassSidebarLibrary.likedSongsVirtualPlaylistID,
            !removals.isEmpty
        else { return true }
        let snapshotID =
            playlistsByID[sourcePlaylistID]?.snapshotID
            ?? knownPlaylistSummariesByID[sourcePlaylistID]?.snapshotID
        do {
            let newSnapshotID = try await api.removeTracksFromPlaylist(
                playlistID: sourcePlaylistID,
                items: removals,
                snapshotID: snapshotID
            )
            rememberSnapshotID(newSnapshotID, playlistID: sourcePlaylistID)
        } catch {
            // Songs a removal that stopped part way took out made a new snapshot too.
            rememberSnapshotID(
                (error as? MusicLibraryPartialEditError)?.snapshotID, playlistID: sourcePlaylistID)
            invalidateTracksCache(playlistID: sourcePlaylistID)
            invalidateTracksCache(playlistID: destinationPlaylistID)
            await refreshCurrentPlaylistMutationDetail(
                for: [sourcePlaylistID, destinationPlaylistID]
            )
            let service = MusicServiceSelection.current
            let name = shownPlaylistName(playlistID: destinationPlaylistID, given: destinationName)
            trackMutationToast = Self.failureToast(
                error, while: "moving songs between playlists (removing from the source)",
                Self.isScopeFailure(error)
                    ? Self.describeFailure(error, operation: .moveBetweenPlaylists, service: service)
                    : SpotiglassL10n.format(
                        "playlist.mutation.partialMove",
                        name.string
                    ))
            return false
        }
        invalidateTracksCache(playlistID: sourcePlaylistID)
        adjustSidebarTrackCountAfterEdit(
            playlistID: sourcePlaylistID,
            by: -removals.reduce(0) { $0 + $1.positions.count }
        )
        return true
    }

    /// Selects `rows` again in the list they were picked from, once an add or move stopped part
    /// way and they are the ones whose songs didn't go in (#711): the same menu item then
    /// finishes the edit. `removedPositions` are the list positions (1-based) the edit took out
    /// of that list, which moved the rows after them up. Only while the same page is open and
    /// every row is where it was counted to be, with the same song; returns whether it selected.
    func selectRowsLeftOut(_ rows: [TrackRowViewModel], removedPositions: [Int], session: Int) -> Bool {
        guard !rows.isEmpty, detailSession == session, let shown = selectableDetailTracks else { return false }
        var ids: Set<String> = []
        for row in rows {
            let index = row.listPosition - 1 - removedPositions.count { $0 < row.listPosition }
            guard row.listPosition > 0, shown.indices.contains(index),
                shown[index].playableURI == row.playableURI
            else { return false }
            ids.insert(shown[index].id)
        }
        selectedDetailTrackIDs = ids
        return true
    }

    func favoriteRows(_ rows: [TrackRowViewModel]) async {
        let ids = catalogTrackIDs(for: rows)
        guard !ids.isEmpty else {
            trackMutationToast = .done(LocalizedText(SpotiglassL10n.string("playlist.mutation.noEligibleTracks")))
            return
        }
        guard await ensureEditAllowed(.addToLikedSongs) else { return }
        let marks = markOpenAlbumRows(Set(ids), inLibrary: true)
        let shown = rows.compactMap(\.shownTrack)
        do {
            try await editLikedSongsInOrder(ids, isSaved: true, marks: marks) { [api] in
                try await api.saveTracks(ids: ids, shown: shown)
            }
            // Albums whose songs these are may have changed too; they load again when shown.
            savedAlbumStates = [:]
            invalidateLikedSongsCache()
            await refreshLikedSongsDetailAfterMutation()
            trackMutationToast = .done(
                LocalizedText(
                    SpotiglassL10n.format(
                        "playlist.mutation.addedToLikedSongs",
                        Int64(ids.count)
                    )))
        } catch let partial as MusicLibraryPartialEditError {
            logPartialEdit(partial, playlistID: SpotiglassSidebarLibrary.likedSongsVirtualPlaylistID)
            await showPartialLikedSongsEdit(partial, isSaved: true)
        } catch {
            trackMutationToast = Self.failureToast(error, operation: .addToLikedSongs)
        }
    }

    /// `confirmed` is false from the menu; a provider whose removal also empties playlists
    /// (`MusicLibraryEdits.confirmLibraryRemoval`) then asks first and calls back with true.
    func unfavoriteRows(_ rows: [TrackRowViewModel], confirmed: Bool = false) async {
        let ids = catalogTrackIDs(for: rows)
        guard !ids.isEmpty else {
            trackMutationToast = .done(LocalizedText(SpotiglassL10n.string("playlist.mutation.noEligibleTracks")))
            return
        }
        if !confirmed, supportedLibraryEdits.contains(.confirmLibraryRemoval) {
            pendingLibraryRemoval = .songs(rows)
            return
        }
        guard await ensureEditAllowed(.removeFromLikedSongs) else { return }
        let marks = markOpenAlbumRows(Set(ids), inLibrary: false)
        do {
            try await editLikedSongsInOrder(ids, isSaved: false, marks: marks) { [api] in
                try await api.removeSavedTracks(ids: ids)
            }
            // Albums whose songs these are may have changed too; they load again when shown.
            savedAlbumStates = [:]
            invalidateLikedSongsCache()
            recountPlaylistTracksAfterLibraryRemoval()
            await refreshLikedSongsDetailAfterMutation()
            trackMutationToast = .done(
                LocalizedText(
                    SpotiglassL10n.format(
                        "playlist.mutation.removedFromLikedSongs",
                        Int64(ids.count)
                    )))
        } catch let partial as MusicLibraryPartialEditError {
            logPartialEdit(partial, playlistID: SpotiglassSidebarLibrary.likedSongsVirtualPlaylistID)
            recountPlaylistTracksAfterLibraryRemoval()
            await showPartialLikedSongsEdit(partial, isSaved: false)
        } catch {
            trackMutationToast = Self.failureToast(error, operation: .removeFromLikedSongs)
        }
    }

    /// The "In your library" marks one edit moved on an album page, so a failed edit can put
    /// them back.
    struct OpenAlbumMarks {
        let albumID: String
        let ids: Set<String>
        let inLibrary: Bool
    }

    /// Moves the "In your library" mark on the open album page's rows whose songs are being saved
    /// or removed, before the request goes out; the marks came with the page's load and would
    /// otherwise stay as they were until the album opens again (#668). `ids` are catalog IDs
    /// (`catalogTrackIDs`); `nil` marks every row, for the album itself saved or removed.
    /// Returns what it moved, for `undoOpenAlbumMarks` when the edit fails.
    @discardableResult
    func markOpenAlbumRows(_ ids: Set<String>?, inLibrary: Bool, albumID: String? = nil) -> OpenAlbumMarks? {
        guard supportedLibraryEdits.contains(.markSavedSongs),
            case .playlist(let detail)? = detailState.currentValue,
            detail.playlist.isAlbumDetail,
            albumID == nil || detail.playlist.id == albumID
        else { return nil }
        var changed: Set<String> = []
        let tracks = detail.tracks.map { row in
            guard row.isInLibrary != inLibrary, let id = LibraryEditableTrackURI.trackID(row.playableURI),
                ids?.contains(id) ?? true
            else { return row }
            changed.insert(id)
            return row.marked(inLibrary: inLibrary)
        }
        guard !changed.isEmpty else { return nil }
        let marked = BrowsingDetailContent.playlist(PlaylistDetailViewModel(playlist: detail.playlist, tracks: tracks))
        switch detailState {
        case .loaded: detailState = .loaded(marked)
        case .refreshing: detailState = .refreshing(marked)
        case .staleCache(_, let error): detailState = .staleCache(marked, error)
        case .loading, .empty, .error: break
        }
        return OpenAlbumMarks(albumID: detail.playlist.id, ids: changed, inLibrary: inLibrary)
    }

    /// Puts back the marks an edit moved, except on the songs in `kept`, which went through.
    /// Only on the same album page, still open.
    func undoOpenAlbumMarks(_ marks: OpenAlbumMarks?, kept: Set<String> = []) {
        guard let marks else { return }
        let undone = marks.ids.subtracting(kept)
        guard !undone.isEmpty else { return }
        markOpenAlbumRows(undone, inLibrary: !marks.inLibrary, albumID: marks.albumID)
    }

    func logPartialEdit(_ partial: MusicLibraryPartialEditError, playlistID: String) {
        SpotiglassLog.info(
            .browsing,
            "Reloading \(playlistID) after \(partial.step) stopped at \(partial.completed) of \(partial.total)"
        )
    }

    /// Sends a song menu's like or unlike of `ids` in turn with the hearts' clicks for the same
    /// songs, which show it at once (#989), and writes what it did, here and for the rest of the
    /// app, before the next of them goes out: a heart click made while this one is on its way is the last word, in the
    /// library, at the heart and in every window's song menus. A failure puts back the album
    /// page's `marks` before then too, on the songs that didn't go through.
    private func editLikedSongsInOrder(
        _ ids: [String], isSaved: Bool, marks: OpenAlbumMarks?,
        _ request: @escaping @MainActor () async throws -> Void
    ) async throws {
        let edit: @MainActor () async -> Result<Void, any Error> = { [weak self] in
            do {
                // The account switched while this waited for a heart click before it: the edit
                // was the old account's, so it doesn't go out to the new one.
                if let self, let likedSongsHub = self.likedSongsHub, let service = self.likedSongsService,
                    likedSongsHub.account(service) != self.likedSongsAccount
                {
                    throw CancellationError()
                }
                try await request()
                self?.recordLikedSongsEdit(ids, isSaved: isSaved)
                return .success(())
            } catch let partial as MusicLibraryPartialEditError {
                self?.recordPartialLikedSongsEdit(partial, ids: ids, isSaved: isSaved, marks: marks)
                return .failure(partial)
            } catch {
                self?.undoOpenAlbumMarks(marks)
                return .failure(error)
            }
        }
        if let likedSongsHub, let likedSongsService, let likedSongsAccount {
            let keys = ids.map { LikedSongsHub.Key(service: likedSongsService, id: $0) }
            try await likedSongsHub.edit(keys, isSaved: isSaved, account: likedSongsAccount, edit).get()
        } else {
            try await edit().get()
        }
    }

    private func recordLikedSongsEdit(_ ids: [String], isSaved: Bool) {
        dropSavedTrackStatesTheProviderNowAnswers()
        for id in ids {
            setSavedTrackStateFromEdit(id, isSaved)
        }
        // A heart click or an earlier menu edit of these songs that came back while this one
        // waited may have moved the album page's checks since this edit moved them.
        markOpenAlbumRows(Set(ids), inLibrary: isSaved)
        shareLikedSongsEdit(ids: ids, isSaved: isSaved)
    }

    /// The songs sent before the failure changed, the rest are asked again. Batches go in the
    /// order of `ids` with repeats left out, so the first `completed` of those are the ones that
    /// changed. The album page's marks, moved before the request, go back on the rest.
    private func recordPartialLikedSongsEdit(
        _ partial: MusicLibraryPartialEditError, ids: [String], isSaved: Bool, marks: OpenAlbumMarks?
    ) {
        var seen: Set<String> = []
        let unique = ids.filter { seen.insert($0).inserted }
        dropSavedTrackStatesTheProviderNowAnswers()
        for id in unique.prefix(partial.completed) {
            setSavedTrackStateFromEdit(id, isSaved)
        }
        undoOpenAlbumMarks(marks, kept: Set(unique.prefix(partial.completed)))
        if partial.completed > 0 {
            markOpenAlbumRows(Set(unique.prefix(partial.completed)), inLibrary: isSaved)
        }
        for id in unique.dropFirst(partial.completed) {
            setSavedTrackStateFromEdit(id, nil)
        }
        if partial.completed > 0 {
            shareLikedSongsEdit(ids: Array(unique.prefix(partial.completed)), isSaved: isSaved)
        }
        if unique.count > partial.completed {
            shareLikedSongsEdit(ids: Array(unique.dropFirst(partial.completed)), isSaved: nil)
        }
    }

    /// A like or unlike that stopped part way (``recordPartialLikedSongsEdit(_:ids:isSaved:marks:)``
    /// wrote which songs changed): Liked Songs reloads (#596) and says how far it got.
    private func showPartialLikedSongsEdit(_ partial: MusicLibraryPartialEditError, isSaved: Bool) async {
        savedAlbumStates = [:]
        invalidateLikedSongsCache()
        await refreshLikedSongsDetailAfterMutation()
        let operation: PlaylistMutationOperation = isSaved ? .addToLikedSongs : .removeFromLikedSongs
        trackMutationToast = Self.failureToast(
            partial, while: "changing Liked Songs",
            SpotiglassL10n.format(
                isSaved ? "playlist.mutation.partialAddToLikedSongs" : "playlist.mutation.partialRemoveFromLikedSongs",
                Int64(partial.completed),
                Int64(partial.total),
                Self.describeFailure(partial.underlying, operation: operation)
            ))
    }

    /// Creates a new playlist under the signed-in user's account and adds
    /// `rows` to it. The created summary is inserted at the top of the
    /// sidebar so the user immediately sees it.
    func createPlaylistWithRows(name: String, rows: [TrackRowViewModel]) async {
        guard let userID = currentUserID, !userID.isEmpty else {
            let service = MusicServiceSelection.current
            trackMutationToast = Self.failureToast(
                nil, while: "creating a playlist while signed out", level: .info,
                SpotiglassL10n.format("playlist.mutation.signInToCreate", service.displayName))
            return
        }
        guard await ensureEditAllowed(.createPlaylist) else { return }
        do {
            let uris = playableURIs(for: rows)
            let created = try await api.createPlaylist(userID: userID, name: name, isPublic: false, trackURIs: uris)
            insertSidebarPlaylist(created, refreshedTrackCount: uris.count)
            trackMutationToast = .done(
                LocalizedText(
                    uris.isEmpty
                        ? SpotiglassL10n.format("playlist.mutation.createdPlaylist", created.name)
                        : SpotiglassL10n.format(
                            "playlist.mutation.createdPlaylistWithTracks",
                            created.name,
                            Int64(uris.count)
                        )))
        } catch let created as MusicPlaylistCreatedWithMissingTracksError {
            // The playlist exists, so it shows like any new one, with the songs it got (#596).
            insertSidebarPlaylist(created.playlist, refreshedTrackCount: created.added)
            // No "try again": creating it again would make a second playlist.
            trackMutationToast = Self.failureToast(
                created.underlying,
                while: "adding songs to a new playlist (\(created.added) of \(created.total) added)",
                context: [.private("playlist", created.playlist.id)],
                created.added == 0
                    ? SpotiglassL10n.format("playlist.mutation.createdPlaylistWithoutTracks", created.playlist.name)
                    : SpotiglassL10n.format(
                        "playlist.mutation.createdPlaylistWithMissingTracks",
                        created.playlist.name,
                        Int64(created.added),
                        Int64(created.total)
                    ))
        } catch {
            trackMutationToast = Self.failureToast(error, operation: .createPlaylist)
        }
    }

    /// Renames an owned playlist and updates the sidebar and detail surfaces before
    /// the Spotify request completes. A failed request restores the previous name.
    func renamePlaylist(id: String, name: String) async {
        guard let previous = playlistsByID[id] else { return }
        guard let currentUserID = currentUserID,
            !currentUserID.isEmpty,
            previous.ownerID == currentUserID
        else { return }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // Compared with what the editor showed: confirming a nameless playlist's stand-in unchanged
        // must not save the stand-in as its name (#547).
        guard !trimmedName.isEmpty, trimmedName != previous.name else { return }

        let renamed = MusicPlaylistSummary(
            id: previous.id,
            name: trimmedName,
            ownerID: previous.ownerID,
            ownerName: previous.ownerName,
            imageURL: previous.imageURL,
            trackCount: previous.trackCount,
            snapshotID: previous.snapshotID,
            isCollaborative: previous.isCollaborative
        )
        applyPlaylistName(renamed)

        guard await ensureEditAllowed(.renamePlaylist) else {
            applyPlaylistName((playlistsByID[id] ?? previous).renamed(previous.nameAsSent))
            return
        }

        do {
            try await api.updatePlaylist(playlistID: id, name: trimmedName)
        } catch {
            // Only the name goes back: a track count that arrived meanwhile stays.
            applyPlaylistName((playlistsByID[id] ?? previous).renamed(previous.nameAsSent))
            trackMutationToast = Self.failureToast(error, operation: .renamePlaylist)
        }
    }

    /// User-owned playlists (excluding the virtual liked-songs row) for menu listing.
    func userOwnedPlaylistsForMenu(excludingPlaylistID excluding: String?) -> [MusicPlaylistSummary] {
        let me = currentUserID ?? ""
        return playlistState.currentValue?.compactMap { row -> MusicPlaylistSummary? in
            guard let summary = playlistsByID[row.id], summary.ownerID == me else { return nil }
            if let excluding, summary.id == excluding { return nil }
            return summary
        } ?? []
    }

    // MARK: - Internal helpers

    /// Stops an edit the account may not make before the provider can issue the request. This
    /// is intentionally a redirecting toast rather than a silent no-op, so the service's own fix
    /// (Spotify: Settings ▸ Account ▸ Reconnect) is discoverable.
    func ensureEditAllowed(_ operation: PlaylistMutationOperation) async -> Bool {
        guard let editPermissions, let failure = await editPermissions.missingPermission(for: operation) else {
            return true
        }
        trackMutationToast = Self.failureToast(failure, operation: operation)
        return false
    }

    /// Converts a mutation failure into user copy without leaking Spotify's
    /// generic 403 reason phrase. The operation-specific variants name the
    /// capability and point at the existing reconnect control.
    /// A playlist's name for a note: a playlist without one says so in the language the note is
    /// read in, like its row; `given` is what the menu showed, for a playlist not in the sidebar (#571).
    func shownPlaylistName(playlistID: String, given: String) -> LocalizedText {
        guard let summary = playlistsByID[playlistID] ?? knownPlaylistSummariesByID[playlistID] else {
            return LocalizedText(verbatim: given)
        }
        return LocalizedText(summary.name)
    }

    /// The toast for a failed edit, reported once (#608) and looked up when shown so it follows
    /// a language switch (#571). The service is the one the edit failed on, even if another is
    /// picked while the toast shows.
    static func failureToast(_ error: Error, operation: PlaylistMutationOperation = .generic) -> ToastMessage {
        let service = MusicServiceSelection.current
        return failureToast(
            error,
            while: "editing the library (\(operation))",
            context: [.public("service", service.rawValue)],
            describeFailure(error, operation: operation, service: service)
        )
    }

    /// A toast for a failed library action with its own words, reported once (#608).
    static func failureToast(
        _ error: Error?,
        while operation: String,
        context: [LogField] = [],
        level: ErrorReporting.Level = .error,
        _ text: @autoclosure @escaping () -> String
    ) -> ToastMessage {
        .failed(
            ErrorReporting.report(
                error,
                while: operation,
                in: .browsing,
                context: context,
                level: level,
                showing: ErrorMessage(message: text())
            ))
    }

    static func describeFailure(
        _ error: Error,
        operation: PlaylistMutationOperation = .generic,
        service: MusicService = MusicServiceSelection.current
    ) -> String {
        if let partial = error as? MusicLibraryPartialEditError {
            return describeFailure(partial.underlying, operation: operation, service: service)
        }
        if let apiError = error as? SpotifyAPIError {
            switch apiError {
            case .insufficientScope, .forbidden:
                switch operation {
                case .addToLikedSongs, .removeFromLikedSongs:
                    return SpotiglassL10n.string("playlist.mutation.likedSongsRequiresReconnect")
                case .addToPlaylist, .moveBetweenPlaylists, .createPlaylist, .renamePlaylist,
                    .removeFromPlaylist, .deletePlaylist, .saveAlbum, .reorderPlaylist:
                    return SpotiglassL10n.string("playlist.mutation.playlistRequiresReconnect")
                case .generic:
                    break
                }
            default:
                break
            }
            return apiError.localizedDescription
        }
        // An Apple Music edit's failure reads as Apple Music's, never as Spotify's (#470).
        return ErrorMessage.appleMusic(for: error, service: service)?.message
            ?? MusicServiceErrorText.userMessage(for: error, service: service)
    }

    private static func isScopeFailure(_ error: Error) -> Bool {
        guard let apiError = error as? SpotifyAPIError else { return false }
        return switch apiError {
        case .insufficientScope, .forbidden:
            true
        default:
            false
        }
    }

    private func applyPlaylistName(_ playlist: MusicPlaylistSummary) {
        playlistsByID[playlist.id] = playlist
        // The window title is the breadcrumb trail; it kept the old name (#395).
        breadcrumbPath = breadcrumbPath.map { crumb in
            guard crumb.kind == .playlist(id: playlist.id), crumb.label != playlist.name else { return crumb }
            return BrowserBreadcrumb(
                id: crumb.id,
                label: playlist.name,
                systemImage: crumb.systemImage,
                kind: crumb.kind,
                fallbackKey: Self.playlistCrumbFallbackKey(for: playlist)
            )
        }

        if let rows = playlistState.currentValue {
            let renamedRows = rows.map { row in
                row.id == playlist.id ? PlaylistRowViewModel(playlist) : row
            }
            switch playlistState {
            case .loading, .empty, .error:
                break
            case .loaded:
                playlistState = .loaded(renamedRows)
            case .refreshing:
                playlistState = .refreshing(renamedRows)
            case .staleCache(_, let displayError):
                playlistState = .staleCache(renamedRows, displayError)
            }
        }

        if let content = detailState.currentValue,
            case .playlist(let detail) = content,
            detail.playlist.id == playlist.id
        {
            let renamedDetail = PlaylistDetailViewModel(
                playlist: PlaylistRowViewModel(playlist),
                tracks: detail.tracks
            )
            switch detailState {
            case .loading, .empty, .error:
                break
            case .loaded:
                detailState = .loaded(.playlist(renamedDetail))
            case .refreshing:
                detailState = .refreshing(.playlist(renamedDetail))
            case .staleCache(_, let displayError):
                detailState = .staleCache(.playlist(renamedDetail), displayError)
            }
        }

        try? cache.savePlaylists(playlistsInSidebarOrder(), cachedAt: now())
    }

    func invalidateTracksCache(playlistID: String) {
        guard !playlistID.isEmpty else { return }
        try? cache.invalidateTracks(playlistID: playlistID)
        invalidateLibraryContinuationCache()
        lastTracksRevalidationByID.removeValue(forKey: playlistID)
        if playlistID == SpotiglassSidebarLibrary.likedSongsVirtualPlaylistID {
            likedSongsMutationGeneration += 1
            likedSongsRevalidationTask?.cancel()
            likedSongsRevalidationTask = nil
            likedSongsRevalidationTaskGeneration = nil
            lastLikedSongsRevalidationAt = nil
        }
    }

    func invalidateLikedSongsCache() {
        invalidateTracksCache(playlistID: SpotiglassSidebarLibrary.likedSongsVirtualPlaylistID)
    }

    func refreshLikedSongsDetailAfterMutation() async {
        guard sidebarSelection == .likedSongs else { return }
        await revalidateLikedSongs(session: detailSession)
    }

    func refreshCurrentPlaylistMutationDetail(for playlistIDs: [String]) async {
        guard case .playlist(let currentPlaylistID) = sidebarSelection,
            playlistIDs.contains(currentPlaylistID),
            currentPlaylistID != SpotiglassSidebarLibrary.likedSongsVirtualPlaylistID,
            playlistsByID[currentPlaylistID] != nil || knownPlaylistSummariesByID[currentPlaylistID] != nil
        else { return }
        await loadTracks(for: currentPlaylistID, refreshCachedData: true, session: detailSession)
    }

    private func insertSidebarPlaylist(_ summary: MusicPlaylistSummary, refreshedTrackCount: Int) {
        let normalised = summary.with(trackCount: refreshedTrackCount)
        playlistsByID[summary.id] = normalised
        var rows = playlistState.currentValue ?? []
        if !rows.contains(where: { $0.id == summary.id }) {
            rows.insert(PlaylistRowViewModel(normalised), at: 0)
            switch playlistState {
            case .loading, .empty, .error:
                playlistState = .loaded(rows)
            case .loaded:
                playlistState = .loaded(rows)
            case .refreshing:
                playlistState = .refreshing(rows)
            case .staleCache(_, let displayError):
                playlistState = .staleCache(rows, displayError)
            }
        }
        try? cache.savePlaylists(playlistsInSidebarOrder(), cachedAt: now())
        invalidateLibraryContinuationCache()
    }
}

/// The heart in the player bar (#976): whether the song playing is in Liked Songs, and liking or
/// unliking it. A press shows at once and the service is asked after, through the same work as
/// the Liked Songs item of a song's menu, so the toasts, the confirmation Apple Music asks for and
/// the Liked Songs page follow it the same way.
@MainActor
final class NowPlayingLikeModel: ObservableObject {
    /// `nil` while the answer is on its way, or for a song that can't be liked (an episode, a
    /// local file): the heart shows empty then.
    @Published private(set) var isLiked: Bool?
    /// False for a song that can't go into Liked Songs, and while nothing plays.
    @Published private(set) var canLike = false

    /// Weak: the browser owns this.
    private weak var browser: PlaylistBrowserViewModel?
    private var row: TrackRowViewModel?
    private var trackID: String?
    /// What a like or unlike on its way makes it, shown until the service answered.
    private var pendingValue: Bool?
    /// True from a press until the service answered it.
    var isUpdating: Bool { pendingValue != nil }
    private var browserChanges: AnyCancellable?

    init(browser: PlaylistBrowserViewModel) {
        self.browser = browser
        // A like from a song's menu, or a removal confirmed in the alert later, changes it too.
        // Checked after the change: the saved states are written without a notice of their own.
        browserChanges = browser.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.show() }
    }

    /// Follows the song the bar shows; asks the service whether it is liked when nothing knows.
    func follow(_ nowPlaying: PlaybackNowPlaying?) {
        guard let browser else { return }
        let row = nowPlaying.map { TrackRowViewModel(queueItem: QueueItem.from(playback: $0)) }
        let id = row.flatMap { browser.catalogTrackIDs(for: [$0]).first }
        guard id != trackID || row?.playableURI != self.row?.playableURI else { return }
        trackID = id
        self.row = row
        pendingValue = nil
        show()
        guard let row, id != nil, isLiked == nil else { return }
        Task { [weak self, weak browser] in
            await browser?.loadSavedTrackStates(for: [row])
            self?.show()
        }
    }

    /// Likes the song, or unlikes it when it is liked. A press while the last one is still on its
    /// way does nothing: two requests at once could land in either order and leave the heart
    /// showing the wrong one.
    func toggle() {
        guard pendingValue == nil, let browser, let row, let id = trackID else { return }
        let liking = isLiked != true
        // Apple Music asks before an unlike, since the song leaves the library and its playlists.
        // The heart stays full while it asks and empties once the removal went through; emptied
        // at once, it filled again while the box was open and emptied a third time after it.
        if !liking, browser.supportedLibraryEdits.contains(.confirmLibraryRemoval) {
            Task { await browser.unfavoriteRows([row]) }
            return
        }
        pendingValue = liking
        show()
        Task { [weak self, browser] in
            if liking {
                await browser.favoriteRows([row])
            } else {
                await browser.unfavoriteRows([row])
            }
            guard let self, self.trackID == id else { return }
            self.pendingValue = nil
            self.show()
        }
    }

    private func show() {
        let liked = trackID.flatMap { pendingValue ?? browser?.savedTrackState(for: $0) }
        if isLiked != liked { isLiked = liked }
        let can = trackID != nil
        if canLike != can { canLike = can }
    }
}
