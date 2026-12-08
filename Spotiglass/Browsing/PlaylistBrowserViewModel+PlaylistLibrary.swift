import Foundation

extension PlaylistBrowserViewModel {
    func loadIfNeeded() async {
        guard !hasLoaded else { return }
        hasLoaded = true
        await load()
    }

    func load() async {
        if let bundle = try? cache.loadPlaylistsBundle(now: now()),
            !bundle.playlists.isEmpty,
            let cachedPlaylists = try? validatedPlaylistSummaries(bundle.playlists),
            !cachedPlaylists.isEmpty
        {
            // Counts saved with the list are shown, but counted again like any listing's, so
            // the provider's rules for how long a count holds still apply.
            let savedCounts =
                api.listsPlaylistsWithoutTrackCounts
                ? cachedPlaylists.compactMap { summary in
                    summary.trackCount.map { (summary.id, $0) }
                } : []
            let listed =
                api.listsPlaylistsWithoutTrackCounts
                ? cachedPlaylists.map { $0.with(trackCount: nil) } : cachedPlaylists
            apply(
                playlists: listed,
                state: .loaded(listed.map(PlaylistRowViewModel.init)),
                preserveSelection: true,
                shownCounts: Dictionary(savedCounts, uniquingKeysWith: { first, _ in first })
            )
            if bundle.age >= playlistListAutoRefreshMinInterval {
                await refreshPlaylists(trigger: .automatic)
            } else {
                // Learned alongside the detail load, not in front of it: the ID only decides
                // the owner line and the rename item.
                async let currentUser: Void = loadCurrentUserIfUnknown()
                if let sidebarSelection {
                    detailSession += 1
                    let session = detailSession
                    await scheduleDetailLoad(for: sidebarSelection, refreshCachedData: true, session: session)
                }
                await currentUser
            }
            return
        }

        playlistState = .loading
        await refreshPlaylists(trigger: .automatic)
    }

    func refreshPlaylists(trigger: PlaylistRefreshTrigger = .automatic) async {
        let existingRows = playlistState.currentValue
        if let existingRows, !existingRows.isEmpty {
            playlistState = .refreshing(existingRows)
        }

        do {
            let playlists = try validatedPlaylistSummaries(
                try await fetchPlaylistsForRefresh(trigger: trigger)
            )
            try? cache.savePlaylists(playlists, cachedAt: now())
            invalidateLibraryContinuationCache()
            let whyEmpty = playlists.isEmpty ? await whyReadEmpty(.playlists) : .empty
            if whyEmpty == .stillArriving {
                // Not "No playlists" for a library that is still on its way (#654).
                playlistsByID = [:]
                playlistState = .loading
                waitForLibraryToArrive(.playlists)
                await selectHomeIfNoDetailIsShown()
                return
            }
            if playlists.isEmpty {
                playlistsByID = [:]
                playlistState = .empty(
                    whyEmpty == .syncLibraryOff
                        ? LocalizedText.syncLibraryOff : LocalizedText.noPlaylists(on: MusicServiceSelection.current))
                if case .playlist(let id) = sidebarSelection,
                    knownPlaylistSummariesByID[id] != nil
                {
                    return
                }
                await selectHomeIfNoDetailIsShown()
                return
            }
            let selectionBefore = sidebarSelection
            let playlistIDBefore: String? = {
                if case .playlist(let id) = selectionBefore { return id }
                return nil
            }()
            let snapshotBeforeRefresh = playlistIDBefore.flatMap { playlistsByID[$0]?.snapshotID }

            apply(
                playlists: playlists, state: .loaded(playlists.map(PlaylistRowViewModel.init)), preserveSelection: true)

            guard let selectionAfter = sidebarSelection else { return }

            let shouldScheduleDetailReload: Bool = {
                switch selectionAfter {
                case .likedSongs:
                    return false
                case .home, .search, .pinnedItem:
                    return selectionBefore != selectionAfter
                case .playlist(let idAfter):
                    if case .playlist(let idBefore) = selectionBefore, idBefore == idAfter {
                        let newSnap = playlistsByID[idAfter]?.snapshotID
                        return newSnap != snapshotBeforeRefresh
                    }
                    return true
                }
            }()

            if shouldScheduleDetailReload {
                detailSession += 1
                let session = detailSession
                await scheduleDetailLoad(for: selectionAfter, refreshCachedData: true, session: session)
            }
        } catch {
            let displayError = Self.reportedError(
                error,
                while: "loading the playlist list",
                context: [.public("cachedRows", existingRows?.count ?? 0)]
            )
            if let existingRows, !existingRows.isEmpty {
                playlistState = .staleCache(existingRows, displayError)
            } else {
                playlistState = .error(displayError)
            }
            await selectHomeIfNoDetailIsShown()
        }
    }

    /// Reads between two looks at a library that is still arriving, and how many looks at most:
    /// Apple took about a minute in #654, so five minutes leave room for a big library. After
    /// that, an empty read is shown as empty.
    static let libraryArrivalInterval: Duration = .seconds(5)
    static let maxLibraryArrivalReads = 60

    /// Why this part read empty: still arriving only as long as the bound on looking again
    /// allows, and when Sync Library can't be read, rather than say to turn on a setting that
    /// may be on. Sync Library off is said at once and starts no looks (#661); coming back to
    /// Wax after turning it on reads again (``readAgainIfSyncLibraryWasOff()``).
    func whyReadEmpty(_ part: MusicLibraryPart) async -> MusicLibraryEmptyRead {
        let generation = libraryArrivalGeneration
        var changes = syncLibraryChanges
        var why = await api.whyLibraryReadEmpty(part)
        // Sync Library may have been turned on while it was asked: the answer is the setting from
        // before, and the change found this part still loading, so it is asked again (#866).
        while why == .syncLibraryOff, changes != syncLibraryChanges, generation == libraryArrivalGeneration {
            changes = syncLibraryChanges
            why = await api.whyLibraryReadEmpty(part)
            // Like turning it on afterwards: a new arrival, with its own bound on looking again.
            if why == .stillArriving { libraryArrivalReads = 0 }
        }
        // An answer about an account that left meanwhile starts no looks.
        guard generation == libraryArrivalGeneration else { return .empty }
        if why == .syncLibraryUnknown { why = .stillArriving }
        if why == .stillArriving, libraryArrivalReads >= Self.maxLibraryArrivalReads { why = .empty }
        return why
    }

    /// The user comes back to Wax, or the account changed, while it says Sync Library is off:
    /// it may be on now, so those parts are read again. Then the library is on its way, which
    /// shows as loading until it is here (#654).
    func readAgainIfSyncLibraryWasOff() async {
        // A read still in flight learns of the change from this (``whyReadEmpty(_:)``).
        syncLibraryChanges += 1
        let playlistsSayOff = playlistState == .empty(.syncLibraryOff)
        let likedSongsSayOff = showsLikedSongs && detailState == .empty(.syncLibraryOff)
        guard playlistsSayOff || likedSongsSayOff else { return }
        let session = detailSession
        let generation = libraryArrivalGeneration
        // A part is read again only once Sync Library is confirmed on: not while it is still off
        // (Liked Songs would flash a spinner on every switch back), and not when a check fails
        // offline, which would put loading or "No playlists" in place of the message.
        let playlistsArrive = playlistsSayOff ? await api.whyLibraryReadEmpty(.playlists) == .stillArriving : false
        let likedSongsArrive = likedSongsSayOff ? await api.whyLibraryReadEmpty(.songs) == .stillArriving : false
        guard generation == libraryArrivalGeneration, playlistsArrive || likedSongsArrive else { return }
        // Turning Sync Library on starts a new arrival, with its own bound on looking again.
        libraryArrivalReads = 0
        if playlistsArrive, playlistState == .empty(.syncLibraryOff) {
            await refreshPlaylists(trigger: .automatic)
        }
        if likedSongsArrive, session == detailSession, showsLikedSongs, detailState == .empty(.syncLibraryOff) {
            await refreshSelectedPlaylist()
        }
    }

    /// Coming back to Wax, or an account change: Sync Library may have been turned on or off in
    /// Music meanwhile.
    func readAgainIfSyncLibraryChanged() async {
        // A read still in flight learns of the change at once (#866).
        syncLibraryChanges += 1
        // The local check first: turned back on, the looks at a departing library stop before the
        // iCloud checks and reads below, which can take a while.
        await readAgainIfSyncLibraryTurnedOff()
        await readAgainIfSyncLibraryWasOff()
    }

    /// Looks at a library that is still listed after Sync Library was turned off. Music took it
    /// off this Mac at once when idle, but while it was busy syncing it stayed listed for several
    /// seconds (#882). A minute of looks; after that, what is read stays: the Mac's own music.
    static let maxLibraryDepartureLooks = 12

    /// The user turned Sync Library off in Music while Wax showed the library. Music takes the
    /// library off this Mac, and the sidebar kept the playlists that were gone (#882). When Sync
    /// Library went from on to off, the parts on screen are read again, and again a few times
    /// while Music still lists them; an empty read then says Sync Library is off (#661). Only on
    /// that change: a library that stays off isn't read on every switch back, and an unknown
    /// answer changes nothing. The first answer after launch or a sign-in is only noted: what is
    /// on screen was read with it, and a Mac that keeps music of its own with Sync Library off
    /// isn't read for a minute on the first switch back.
    private func readAgainIfSyncLibraryTurnedOff() async {
        let generation = libraryArrivalGeneration
        guard let on = await api.syncsLibraryToThisMac(), generation == libraryArrivalGeneration else { return }
        let wasOn = syncLibraryLastSeenOn
        syncLibraryLastSeenOn = on
        if on {
            // Turned back on: the library is here to stay, nothing more to look at.
            libraryDepartureTask?.cancel()
            libraryDepartureTask = nil
            // Its playlists are on their way back: their pins open them again.
            if !playlistsAwayFromThisMac.isEmpty {
                playlistsAwayFromThisMac = []
            }
        }
        guard !on, wasOn == true else { return }
        await lookAtDepartingLibrary(
            looksLeft: Self.maxLibraryDepartureLooks, listedWhileOn: Set(playlistsByID.keys))
    }

    /// `listedWhileOn`: the playlists the sidebar listed when Sync Library was turned off.
    private func lookAtDepartingLibrary(looksLeft: Int, listedWhileOn: Set<String>) async {
        let generation = libraryArrivalGeneration
        let session = detailSession
        let openPlaylist = shownLibraryPlaylistID
        if playlistState.currentValue != nil {
            await refreshPlaylists(trigger: .automatic)
        }
        // The open playlist left with the library: Home, like a playlist deleted in Wax, rather
        // than its songs, and Back doesn't open it again (#963). One the Mac keeps of its own is
        // still listed and stays.
        if let openPlaylist, session == detailSession, generation == libraryArrivalGeneration,
            syncLibraryLastSeenOn == false, sidebarSelection == .playlist(openPlaylist),
            playlistsByID[openPlaylist] == nil
        {
            await selectSidebar(.home)
            forgetDeletedPlaylist(id: openPlaylist)
        }
        forgetPlaylistsThatLeft(listedWhileOn: listedWhileOn, generation: generation)
        // Quietly, with the songs and the selection on screen: a look that finds them still
        // listed changes nothing, an empty one says Sync Library is off.
        if session == detailSession, showsLikedSongs, detailState.currentValue != nil {
            await revalidateLikedSongs(session: session)
        }
        let stillListed = playlistState.currentValue != nil || (showsLikedSongs && detailState.currentValue != nil)
        // Turned back on meanwhile: nothing more to look at.
        guard generation == libraryArrivalGeneration, syncLibraryLastSeenOn == false, stillListed, looksLeft > 1
        else { return }
        let clock = libraryArrivalClock
        // Off, on and off again while this look read: the newer set of looks gives way to this one.
        libraryDepartureTask?.cancel()
        libraryDepartureTask = Task { [weak self] in
            // try?: the wait only fails when cancelled (sign-out), which is checked right below.
            try? await clock.sleep(until: clock.now.advanced(by: Self.libraryArrivalInterval), tolerance: nil)
            guard let self, !Task.isCancelled, generation == self.libraryArrivalGeneration else { return }
            self.libraryDepartureTask = nil
            await self.lookAtDepartingLibrary(looksLeft: looksLeft - 1, listedWhileOn: listedWhileOn)
        }
    }

    /// Playlists opened earlier that left with the library stay off Back and the title's trail,
    /// like one deleted in Wax: Back would open a page Music no longer has (#1000). Only after a
    /// read that answered (a failed read or one still arriving says nothing about what left), and
    /// only the playlists that were listed: one opened from Home or search isn't the library's.
    /// One the Mac keeps of its own is still listed and stays.
    private func forgetPlaylistsThatLeft(listedWhileOn: Set<String>, generation: Int) {
        guard generation == libraryArrivalGeneration, syncLibraryLastSeenOn == false else { return }
        switch playlistState {
        case .loaded, .empty: break
        case .loading, .refreshing, .staleCache, .error: return
        }
        // Pinned ones too: a pin opens the playlist by itself, not from the list (#1016).
        let away = playlistsAwayFromThisMac.union(listedWhileOn).filter { playlistsByID[$0] == nil }
        if away != playlistsAwayFromThisMac {
            playlistsAwayFromThisMac = away
        }
        // Only those still on Back or the trail: forgetting republishes both, and every look
        // would otherwise do it again for each playlist that left.
        let onBackOrTrail =
            backNavigationStack.compactMap { target -> String? in
                guard case .sidebar(.playlist(let id)) = target else { return nil }
                return id
            }
            + breadcrumbPath.compactMap { crumb -> String? in
                guard case .playlist(let id) = crumb.kind else { return nil }
                return id
            }
        for id in Set(onBackOrTrail) where listedWhileOn.contains(id) && playlistsByID[id] == nil {
            forgetDeletedPlaylist(id: id)
        }
    }

    /// Reads the parts still arriving again after a short wait. Each read fills in what arrived
    /// since; a read that still finds the part missing calls this again. Only what is waiting is
    /// read: a list already on screen is not replaced by a spinner every few seconds.
    func waitForLibraryToArrive(_ part: MusicLibraryPart) {
        libraryPartsArriving.insert(part)
        scheduleLibraryArrivalLook()
    }

    private func scheduleLibraryArrivalLook() {
        guard libraryArrivalTask == nil else { return }
        let clock = libraryArrivalClock
        let generation = libraryArrivalGeneration
        libraryArrivalTask = Task { [weak self] in
            // try?: the wait only fails when cancelled (sign-out), which is checked right below.
            try? await clock.sleep(until: clock.now.advanced(by: Self.libraryArrivalInterval), tolerance: nil)
            guard let self, !Task.isCancelled, generation == self.libraryArrivalGeneration else { return }
            self.libraryArrivalTask = nil
            await self.lookAtArrivingLibrary(generation: generation)
        }
    }

    /// One look while the library arrives. Once every part is there, the covers can still be on
    /// their way (#654: playlists and covers came about a minute after the songs), so the
    /// playlists and the open Liked Songs are read again, quietly with their rows on screen, for
    /// as long as a look finds more covers than the one before.
    private func lookAtArrivingLibrary(generation: Int) async {
        libraryArrivalReads += 1
        let waiting = libraryPartsArriving
        libraryPartsArriving = []
        let coversBefore = libraryCoversSeen
        libraryCoversSeen = nil
        if waiting.contains(.playlists) || coversBefore != nil {
            await refreshPlaylists(trigger: .automatic)
        }
        // The account left while the playlists were read: nothing more for it.
        guard generation == libraryArrivalGeneration else { return }
        if showsLikedSongs {
            if waiting.contains(.songs) {
                await refreshSelectedPlaylist()
            } else if libraryPartsArriving.isEmpty, detailState.currentValue != nil {
                await revalidateLikedSongs(session: detailSession)
            }
        }
        // A part still arriving has already set up the next look.
        guard generation == libraryArrivalGeneration, libraryPartsArriving.isEmpty,
            libraryArrivalReads < Self.maxLibraryArrivalReads
        else { return }
        let covers = coversOnScreen
        if let coversBefore, covers <= coversBefore { return }
        libraryCoversSeen = covers
        scheduleLibraryArrivalLook()
    }

    /// Liked Songs is what the window shows: not an album or artist page opened from it, which
    /// keeps it selected and must not be replaced by it.
    var showsLikedSongs: Bool {
        switch currentNavigationTarget {
        case .artist, .album: return false
        case .sidebar, nil: return sidebarSelection == .likedSongs
        }
    }

    /// The library playlist the window shows: one listed in the sidebar, not an album or artist
    /// page opened from it, nor a playlist from Home or search that isn't in the library.
    private var shownLibraryPlaylistID: String? {
        guard case .playlist(let id) = sidebarSelection, playlistsByID[id] != nil else { return nil }
        switch currentNavigationTarget {
        case .artist, .album: return nil
        case .sidebar, nil: return id
        }
    }

    /// The covers of the library on screen: the sidebar's playlists and the open Liked Songs.
    private var coversOnScreen: Int {
        let playlistCovers = playlistsByID.values.filter { $0.imageURL != nil }.count
        guard showsLikedSongs, case .playlist(let detail)? = detailState.currentValue else { return playlistCovers }
        return playlistCovers + detail.tracks.filter { $0.artworkURL != nil }.count
    }

    /// A fresh playlist cache skips the `me/playlists` refresh, which is also where the current
    /// user is learned. Without it, own playlists read as someone else's (owner shown, no
    /// rename). That happened on every browser rebuilt within the refresh window, e.g. after
    /// a language switch (#400). Failing here only leaves the ID unknown, as before.
    private func loadCurrentUserIfUnknown() async {
        guard currentUserID?.isEmpty ?? true else { return }
        guard let profile = try? await api.currentUserProfile(), !profile.id.isEmpty else { return }
        currentUserID = profile.id
    }

    /// The Home feed is independent of the playlist library. On the initial
    /// route, keep it available even when the library has no usable response.
    private func selectHomeIfNoDetailIsShown() async {
        guard detailState.currentValue == nil,
            sidebarSelection == nil || sidebarSelection == .home
        else {
            return
        }
        await selectSidebar(.home)
    }

    private func fetchPlaylistsForRefresh(trigger: PlaylistRefreshTrigger) async throws -> [MusicPlaylistSummary] {
        if let inFlightPlaylistListRefreshTask {
            let (playlists, profile) = try await inFlightPlaylistListRefreshTask.value
            if let profile { currentUserID = profile.id }
            return playlists
        }

        if trigger == .userInitiated,
            let lastManualPlaylistRefreshAt,
            now().timeIntervalSince(lastManualPlaylistRefreshAt) < manualPlaylistRefreshCooldown,
            let cached = currentPlaylistSummariesFromLoadedState(),
            !cached.isEmpty
        {
            return cached
        }

        if trigger == .userInitiated {
            lastManualPlaylistRefreshAt = now()
        }

        playlistListRefreshGeneration += 1
        let generation = playlistListRefreshGeneration
        let task = Task { [api] () async throws -> ([MusicPlaylistSummary], MusicUserProfile?) in
            // The profile only decides the owner line and the rename item: when it fails, the
            // playlists that loaded still show (#595), and the ID stays what it was.
            async let profile = Self.optionalProfile(api)
            let playlists = try await api.currentUserPlaylists(limit: 50)
            return (playlists, await profile)
        }
        inFlightPlaylistListRefreshTask = task
        do {
            let (playlists, profile) = try await task.value
            noteProfile(profile)
            if generation == playlistListRefreshGeneration {
                inFlightPlaylistListRefreshTask = nil
            }
            return playlists
        } catch {
            if generation == playlistListRefreshGeneration {
                inFlightPlaylistListRefreshTask = nil
            }
            throw error
        }
    }

    /// Keeps the current user from a refresh. Without a profile and with no user known yet, own
    /// playlists read as someone else's and can't be renamed: that is said once, not hidden (#595).
    private func noteProfile(_ profile: MusicUserProfile?) {
        if let profile {
            currentUserID = profile.id
            profileFailureNoted = false
            return
        }
        guard currentUserID?.isEmpty ?? true, !profileFailureNoted else { return }
        profileFailureNoted = true
        trackMutationToast = Self.failureToast(
            nil, while: "loading the profile, so own playlists read as someone else's",
            SpotiglassL10n.string("library.profile.loadFailed"))
    }

    private nonisolated static func optionalProfile(_ api: any MusicBrowsingProvider) async -> MusicUserProfile? {
        do {
            return try await api.currentUserProfile()
        } catch {
            if !(error is CancellationError) {
                SpotiglassLog.error(
                    .browsing, "Profile didn't load with the playlists: \(SpotiglassLog.describe(error))")
            }
            return nil
        }
    }

    private func currentPlaylistSummariesFromLoadedState() -> [MusicPlaylistSummary]? {
        guard let rows = playlistState.currentValue, !rows.isEmpty else { return nil }
        let ordered = rows.compactMap { playlistsByID[$0.id] }
        return ordered.isEmpty ? nil : ordered
    }

    /// A transport failure must stay an error state, never become a synthetic
    /// playlist row. This also rejects error-shaped objects accepted by the
    /// permissive Spotify DTO fallback before they reach disk or SwiftUI.
    private func validatedPlaylistSummaries(_ playlists: [MusicPlaylistSummary]) throws -> [MusicPlaylistSummary] {
        let forbiddenMessage = SpotiglassL10n.string("error.spotify.forbidden")
        let accessDeniedMessage = SpotiglassL10n.string("error.browsing.accessDenied.message")
        let invalid = playlists.contains { playlist in
            let name = playlist.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty
                || playlist.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || playlist.id == "unknown-playlist"
                || name == forbiddenMessage
                || name == accessDeniedMessage
        }
        guard !invalid else {
            throw SpotifyAPIError.decoding("Playlist response contained an error item.")
        }
        return playlists
    }

    private func apply(
        playlists: [MusicPlaylistSummary],
        state: BrowsingLoadState<[PlaylistRowViewModel]>,
        preserveSelection: Bool,
        shownCounts savedCounts: [String: Int] = [:]
    ) {
        let shownCounts = playlistsByID.compactMapValues(\.trackCount).merging(savedCounts) { shown, _ in shown }
        playlistsByID = Dictionary(uniqueKeysWithValues: playlists.map { ($0.id, $0) })
        playlistTrackCountEdits = playlistTrackCountEdits.filter { playlistsByID[$0.key] != nil }
        playlistState = state
        loadMissingPlaylistTrackCounts(shownCounts: shownCounts)

        if preserveSelection, let selection = sidebarSelection {
            switch selection {
            case .playlist(let id) where playlistsByID[id] != nil || knownPlaylistSummariesByID[id] != nil:
                return
            case .likedSongs, .home, .search, .pinnedItem:
                return
            case .playlist:
                break
            }
        }

        if case .playlist(let missingID) = sidebarSelection,
            playlistsByID[missingID] == nil,
            knownPlaylistSummariesByID[missingID] == nil
        {
            detailState = .error(
                ErrorReporting.report(
                    nil,
                    while: "showing the selected playlist after a library refresh",
                    in: .browsing,
                    context: [.private("playlist", missingID)],
                    showing: ErrorMessage(
                        title: SpotiglassL10n.string("error.browsing.playlistUnavailable.title"),
                        message: SpotiglassL10n.string("error.browsing.playlistUnavailable.deleted"),
                        canRetry: true
                    )
                ))
        }
        // Default landing surface is Home, not the first playlist.
        sidebarSelection = .home
    }

    /// The sidebar's playlists in the order it shows them, for saving the list after an edit:
    /// the next launch shows the saved order, and a dictionary's order changes from run to run.
    func playlistsInSidebarOrder() -> [MusicPlaylistSummary] {
        let shown = (playlistState.currentValue ?? []).compactMap { playlistsByID[$0.id] }
        let shownIDs = Set(shown.map(\.id))
        return shown + playlistsByID.values.filter { !shownIDs.contains($0.id) }.sorted { $0.id < $1.id }
    }

    /// Playlists asked for per batch: the rows at the top fill in first, and one MusicKit
    /// library query stays small.
    static let playlistTrackCountBatchSize = 25

    /// Asks the provider for the counts the listing came without, after the sidebar is on
    /// screen, and patches each batch into the rows as it arrives. A newer listing cancels it.
    /// Rows that showed a count before this listing keep it until the fresh one arrives, so a
    /// refresh doesn't blank them; one the provider can't count any more goes back to none.
    private func loadMissingPlaylistTrackCounts(shownCounts: [String: Int]) {
        playlistTrackCountTask?.cancel()
        guard api.listsPlaylistsWithoutTrackCounts else {
            playlistTrackCountTask = nil
            playlistTrackCountStandIns = []
            return
        }
        let missing = (playlistState.currentValue ?? [])
            .filter { $0.trackCount == nil && $0.id != SpotiglassSidebarLibrary.likedSongsVirtualPlaylistID }
            .map(\.id)
        guard !missing.isEmpty else {
            playlistTrackCountTask = nil
            return
        }
        let awaiting = Set(missing)
        playlistTrackCountStandIns = awaiting
        applyPlaylistTrackCounts(shownCounts.filter { awaiting.contains($0.key) })
        startPlaylistTrackCountRun(missing)
    }

    /// Counts every playlist in the sidebar again after songs or an album left the library:
    /// Music takes them out of each playlist they were in. Rows keep their count until the new
    /// one arrives. Only for providers with their own library edits (Apple Music).
    func recountPlaylistTracksAfterLibraryRemoval() {
        guard api.listsPlaylistsWithoutTrackCounts else { return }
        playlistTrackCountTask?.cancel()
        let ids = (playlistState.currentValue ?? [])
            .map(\.id)
            .filter { $0 != SpotiglassSidebarLibrary.likedSongsVirtualPlaylistID }
        // The removed songs left every playlist they were in, so kept track lists are out of
        // date too (#442).
        for id in ids { invalidateTracksCache(playlistID: id) }
        guard !ids.isEmpty else { return }
        playlistTrackCountStandIns = Set(ids)
        startPlaylistTrackCountRun(ids)
    }

    /// Asks the provider for these playlists' counts a batch at a time; each one in
    /// `playlistTrackCountStandIns` gets the fresh count, or none when the provider has none.
    /// A count read while its playlist was edited is dropped: the edit counts it again
    /// (`countPlaylistTracks(of:)`).
    private func startPlaylistTrackCountRun(_ ids: [String]) {
        let awaiting = Set(ids)
        playlistTrackCountTask = Task { [weak self, api] in
            var answered = Set<String>()
            for start in stride(from: 0, to: ids.count, by: Self.playlistTrackCountBatchSize) {
                guard !Task.isCancelled, let editsBefore = self?.playlistTrackCountEdits else { return }
                let batch = Array(ids[start..<min(ids.count, start + Self.playlistTrackCountBatchSize)])
                var counts = await api.playlistTrackCounts(playlistIDs: batch)
                guard !Task.isCancelled, let self else { return }
                for id in batch where self.playlistTrackCountEdits[id] != editsBefore[id] {
                    counts[id] = nil
                    answered.insert(id)
                }
                answered.formUnion(counts.keys)
                self.applyPlaylistTrackCounts(counts)
            }
            guard !Task.isCancelled, let self else { return }
            let unanswered = Dictionary(uniqueKeysWithValues: awaiting.subtracting(answered).map { ($0, Int?.none) })
            self.applyPlaylistTrackCounts(unanswered)
            self.playlistTrackCountStandIns = []
        }
    }

    /// Counts one playlist again after an edit made from Spotiglass; the provider counts it with
    /// the edit. Its count replaces the row's, unless another edit came first (that one asks
    /// again).
    func countPlaylistTracks(of playlistID: String) {
        guard api.listsPlaylistsWithoutTrackCounts else { return }
        let edits = playlistTrackCountEdits[playlistID]
        Task { [weak self, api] in
            let counts = await api.playlistTrackCounts(playlistIDs: [playlistID])
            guard let self, self.playlistTrackCountEdits[playlistID] == edits, let count = counts[playlistID] else {
                return
            }
            self.applyPlaylistTrackCounts([playlistID: count], replacing: [playlistID])
        }
    }

    /// Writes `counts` into the rows and the open playlist's header. A row gets a count when it
    /// has none, when its count is a stand-in from before the listing
    /// (`playlistTrackCountStandIns`), or when it is in `replacing`; a `nil` count takes a
    /// stand-in away.
    private func applyPlaylistTrackCounts(_ counts: [String: Int?], replacing: Set<String> = []) {
        var patchedIDs = Set<String>()
        for (id, count) in counts {
            guard let summary = playlistsByID[id],
                summary.trackCount != count,
                summary.trackCount == nil || playlistTrackCountStandIns.contains(id) || replacing.contains(id)
            else { continue }
            playlistsByID[id] = summary.with(trackCount: count)
            patchedIDs.insert(id)
        }
        guard !patchedIDs.isEmpty else { return }
        if case .playlist(let detail)? = detailState.currentValue,
            patchedIDs.contains(detail.playlist.id),
            let summary = playlistsByID[detail.playlist.id]
        {
            let counted = PlaylistDetailViewModel(playlist: PlaylistRowViewModel(summary), tracks: detail.tracks)
            switch detailState {
            case .loading, .empty, .error:
                break
            case .loaded:
                detailState = .loaded(.playlist(counted))
            case .refreshing:
                detailState = .refreshing(.playlist(counted))
            case .staleCache(_, let displayError):
                detailState = .staleCache(.playlist(counted), displayError)
            }
        }
        guard let rows = playlistState.currentValue else { return }
        let patched = rows.map { row in
            guard patchedIDs.contains(row.id), let summary = playlistsByID[row.id] else { return row }
            return PlaylistRowViewModel(summary)
        }
        switch playlistState {
        case .loading, .empty, .error:
            return
        case .loaded:
            playlistState = .loaded(patched)
        case .refreshing:
            playlistState = .refreshing(patched)
        case .staleCache(_, let displayError):
            playlistState = .staleCache(patched, displayError)
        }
    }
}

extension LocalizedText {
    /// "No playlists on <service>", naming the service whose library came back empty rather than
    /// whichever is selected when it is shown, in the language of the moment (#548).
    static func noPlaylists(on service: MusicService) -> LocalizedText {
        LocalizedText(SpotiglassL10n.format("browser.empty.noPlaylists", service.displayName))
    }

    /// The library is in iCloud but Sync Library is off in Music, so it isn't on this Mac (#661).
    static var syncLibraryOff: LocalizedText {
        LocalizedText(
            SpotiglassL10n.string("browser.syncLibraryOff.message"), comparedByKey: "browser.syncLibraryOff.message")
    }
}
