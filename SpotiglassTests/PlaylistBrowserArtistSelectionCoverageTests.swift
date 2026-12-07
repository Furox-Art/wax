import XCTest

@testable import Spotiglass

@MainActor
final class PlaylistBrowserArtistSelectionCoverageTests: XCTestCase {
    func testSelectArtistUsesCachedSnapshotWithoutNetwork() async {
        let api = MockBrowsingAPI(
            playlistResults: [.success([PlaylistBrowsingTestFixtures.playlist(id: "one", name: "One")])],
            trackResults: ["one": [.success([PlaylistBrowsingTestFixtures.track(id: "t1")])]]
        )
        let vm = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        await vm.load()

        let artist = MusicArtistDetail(
            id: "artist-1",
            name: "Cached Artist",
            imageURL: nil,
            followersTotal: 10,
            genres: [],
            uri: "spotify:artist:artist-1"
        )
        let snapshot = PlaylistBrowserViewModel.ArtistDetailSnapshot(
            artistDetail: artist,
            albums: [],
            tracks: [],
            usedStaleCache: false,
            paging: nil
        )
        vm.cachedArtistSnapshots["artist-1"] = PlaylistBrowserViewModel.CachedArtistSnapshot(
            snapshot: snapshot,
            fetchedAt: Date()
        )

        await vm.selectArtist(id: "artist-1")
        guard case .loaded(.artist(let detail)) = vm.detailState else {
            return XCTFail("expected cached artist detail")
        }
        XCTAssertEqual(detail.artist.name, "Cached Artist")
    }

    func testCachedArtistNavigationClearsPreviousTrackSelection() async {
        let api = MockBrowsingAPI(
            playlistResults: [.success([PlaylistBrowsingTestFixtures.playlist(id: "one", name: "One")])],
            trackResults: [:]
        )
        let viewModel = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        let artist = MusicArtistDetail(
            id: "artist-cached-selection",
            name: "Cached Selection",
            imageURL: nil,
            followersTotal: nil,
            genres: [],
            uri: "spotify:artist:artist-cached-selection"
        )
        let matchingTrack = PlaylistBrowsingTestFixtures.fallbackTrack(
            id: "same-id",
            name: "Matching Track",
            artistId: artist.id
        )
        viewModel.cachedArtistSnapshots[artist.id] = PlaylistBrowserViewModel.CachedArtistSnapshot(
            snapshot: PlaylistBrowserViewModel.ArtistDetailSnapshot(
                artistDetail: artist,
                albums: [],
                tracks: [matchingTrack],
                usedStaleCache: false,
                paging: nil
            ),
            fetchedAt: Date()
        )
        viewModel.selectedDetailTrackIDs = [matchingTrack.id]

        await viewModel.selectArtist(id: artist.id)

        XCTAssertTrue(viewModel.selectedDetailTrackIDs.isEmpty)
        XCTAssertTrue(viewModel.selectedTrackRows.isEmpty)
    }

    /// A selection across the top songs and the "In your library" section acts on all of it (#658).
    func testASelectionIncludingLibrarySectionSongsTargetsThemToo() async {
        let api = MockBrowsingAPI(playlistResults: [.success([])], trackResults: [:])
        let viewModel = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        let artist = MusicArtistDetail(
            id: "artist-library-selection", name: "Library Selection", imageURL: nil,
            followersTotal: nil, genres: [], uri: "applemusic:artist:artist-library-selection"
        )
        let top = PlaylistBrowsingTestFixtures.fallbackTrack(id: "top-1", name: "Top", artistId: artist.id)
        let saved = PlaylistBrowsingTestFixtures.fallbackTrack(id: "saved-1", name: "Saved", artistId: artist.id)
        viewModel.cachedArtistSnapshots[artist.id] = PlaylistBrowserViewModel.CachedArtistSnapshot(
            snapshot: PlaylistBrowserViewModel.ArtistDetailSnapshot(
                artistDetail: artist, albums: [], tracks: [top], usedStaleCache: false, paging: nil,
                extras: MusicArtistPageExtras(topTracks: [top], libraryTracks: [saved])
            ),
            fetchedAt: Date()
        )
        await viewModel.selectArtist(id: artist.id)

        guard case .artist(let detail)? = viewModel.detailState.currentValue,
            let savedRow = detail.libraryTracks.first(where: { $0.id == saved.id })
        else { return XCTFail("the artist page has no library section with the saved song") }
        XCTAssertEqual(
            viewModel.effectiveTrackTargets(for: savedRow, selectedRows: viewModel.selectedRowsForMenus).map(\.id),
            [saved.id])
        viewModel.selectedDetailTrackIDs = [top.id, saved.id]
        XCTAssertEqual(
            viewModel.effectiveTrackTargets(for: savedRow, selectedRows: viewModel.selectedRowsForMenus).map(\.id),
            [top.id, saved.id])
    }

    private func apiWithOneAlbum(albumTracks: @escaping (String, String?, Int) async throws -> [MusicTrack])
        -> MockBrowsingAPI
    {
        MockBrowsingAPI(
            playlistResults: [.success([])],
            trackResults: [:],
            artistAlbumsPageHandler: { _, _, _, _, _ in
                MusicArtistAlbumsPage(
                    items: [
                        MusicArtistAlbum(
                            id: "al1", name: "Album", imageURL: nil, releaseYear: "2024", totalTracks: 3, group: .album,
                            uri: "applemusic:album:al1")
                    ],
                    next: nil
                )
            },
            albumTracksHandler: albumTracks
        )
    }

    /// Apple Music's top songs are the page's songs; nothing else is asked for them (#658).
    func testAnArtistPageUsesTheServicesTopSongs() async {
        let api = apiWithOneAlbum { _, _, _ in
            XCTFail("no stand-in songs needed")
            return []
        }
        let top = PlaylistBrowsingTestFixtures.fallbackTrack(id: "top-1", name: "Top", artistId: "a1")
        api.artistPageExtrasHandler = { _ in MusicArtistPageExtras(topTracks: [top]) }
        let vm = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())

        await vm.selectArtist(id: "a1")

        guard case .loaded(.artist(let detail)) = vm.detailState else { return XCTFail("the page opens") }
        XCTAssertEqual(detail.tracks.map(\.id), ["top-1"])
    }

    /// The service's extras failing leaves the page as it would be without them.
    func testAnArtistPageOpensWhenItsExtrasCantBeRead() async {
        let song = PlaylistBrowsingTestFixtures.fallbackTrack(id: "album-song", name: "Song", artistId: "a1")
        let api = apiWithOneAlbum { _, _, _ in [song] }
        api.artistPageExtrasHandler = { _ in throw URLError(.notConnectedToInternet) }
        let vm = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())

        await vm.selectArtist(id: "a1")

        // It opens with what loaded, under a banner that says a part didn't (#608).
        guard case .staleCache(.artist(let detail), let shown) = vm.detailState, shown != nil else {
            return XCTFail("the page opens with a banner, got \(vm.detailState)")
        }
        XCTAssertEqual(detail.tracks.map(\.id), ["album-song"])
        XCTAssertFalse(detail.hasLibrarySection)
    }

    /// "Show more" under "In your library" (#690): songs already read show at once without a
    /// request, then the next saved albums are read and added under what is listed, until
    /// everything saved is on the page and the button goes.
    func testShowMoreListsTheRestOfTheArtistsLibrarySection() async {
        let api = apiWithOneAlbum { _, _, _ in [] }
        let song: (Int) -> MusicTrack = {
            PlaylistBrowsingTestFixtures.fallbackTrack(id: "saved-\($0)", name: "Saved \($0)", artistId: "a1")
        }
        let album: (Int) -> MusicArtistAlbum = {
            MusicArtistAlbum(
                id: "lib-\($0)", name: "Saved album \($0)", imageURL: nil, releaseYear: "2024", totalTracks: 1,
                group: .album, uri: "applemusic:album:lib-\($0)")
        }
        let top = PlaylistBrowsingTestFixtures.fallbackTrack(id: "top-1", name: "Top", artistId: "a1")
        api.artistPageExtrasHandler = { _ in
            MusicArtistPageExtras(
                topTracks: [top],
                libraryTracks: (0..<50).map(song),
                libraryAlbums: (0..<20).map(album),
                libraryMore: MusicArtistLibraryContinuation(
                    albumsRead: 20, hasMoreAlbums: true, unshownTracks: (50..<60).map(song))
            )
        }
        var reads: [MusicArtistLibraryContinuation] = []
        api.moreArtistLibraryHandler = { _, after in
            reads.append(after)
            // The last saved album repeats a song already listed: it shows once.
            return MusicArtistPageExtras(libraryTracks: [song(59), song(60)], libraryAlbums: [album(20)])
        }
        let vm = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        await vm.selectArtist(id: "a1")
        guard case .loaded(.artist(let opened)) = vm.detailState else { return XCTFail("the page opens") }
        XCTAssertEqual(opened.libraryTracks.count, 50)
        XCTAssertTrue(opened.canShowMoreLibrary)

        await vm.showMoreArtistLibrary()
        guard case .loaded(.artist(let revealed)) = vm.detailState else { return XCTFail("the page stays") }
        XCTAssertTrue(reads.isEmpty, "songs already read show without a request")
        XCTAssertEqual(revealed.libraryTracks.count, 60)
        XCTAssertEqual(revealed.libraryTracks.last?.listPosition, 60)
        XCTAssertTrue(revealed.canShowMoreLibrary)

        await vm.showMoreArtistLibrary()
        guard case .loaded(.artist(let all)) = vm.detailState else { return XCTFail("the page stays") }
        XCTAssertEqual(reads.map(\.albumsRead), [20])
        XCTAssertEqual(all.libraryTracks.map(\.id).last, "saved-60")
        XCTAssertEqual(all.libraryTracks.count, 61)
        XCTAssertEqual(all.libraryAlbums.map(\.id).last, "lib-20")
        XCTAssertFalse(all.canShowMoreLibrary)
        XCTAssertEqual(all.tracks.map(\.id), ["top-1"])

        // Coming back to the artist keeps what was shown.
        XCTAssertEqual(vm.cachedArtistSnapshots["a1"]?.snapshot.extras?.libraryTracks.count, 61)
    }

    /// A part that can't be read keeps the section and its button, under a banner.
    func testShowMoreThatFailsKeepsTheLibrarySection() async {
        let api = apiWithOneAlbum { _, _, _ in [] }
        let saved = PlaylistBrowsingTestFixtures.fallbackTrack(id: "saved-1", name: "Saved", artistId: "a1")
        let top = PlaylistBrowsingTestFixtures.fallbackTrack(id: "top-1", name: "Top", artistId: "a1")
        api.artistPageExtrasHandler = { _ in
            MusicArtistPageExtras(
                topTracks: [top], libraryTracks: [saved],
                libraryMore: MusicArtistLibraryContinuation(albumsRead: 20, hasMoreAlbums: true))
        }
        api.moreArtistLibraryHandler = { _, _ in throw URLError(.notConnectedToInternet) }
        let vm = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        await vm.selectArtist(id: "a1")

        await vm.showMoreArtistLibrary()

        guard case .staleCache(.artist(let detail), let banner) = vm.detailState, banner != nil else {
            return XCTFail("the page stays under a banner, got \(vm.detailState)")
        }
        XCTAssertEqual(detail.libraryTracks.map(\.id), ["saved-1"])
        XCTAssertTrue(detail.canShowMoreLibrary)
        XCTAssertFalse(detail.isLoadingMoreLibrary)

        // Asked again and read: the banner of the failed read goes.
        let more = PlaylistBrowsingTestFixtures.fallbackTrack(id: "saved-2", name: "More", artistId: "a1")
        api.moreArtistLibraryHandler = { _, _ in MusicArtistPageExtras(libraryTracks: [more]) }
        await vm.showMoreArtistLibrary()
        guard case .loaded(.artist(let recovered)) = vm.detailState else {
            return XCTFail("the banner goes once the part is read, got \(vm.detailState)")
        }
        XCTAssertEqual(recovered.libraryTracks.map(\.id), ["saved-1", "saved-2"])
        XCTAssertFalse(recovered.canShowMoreLibrary)
    }

    /// A press that only asked again for a saved album that failed before, and failed again
    /// (#889): the banner says why nothing came, and the counted try is kept, so the button goes
    /// once the album was tried too often.
    func testShowMoreThatOnlyRetriedAndFailedShowsTheBannerAndCountsTheTry() async {
        let api = apiWithOneAlbum { _, _, _ in [] }
        let saved = PlaylistBrowsingTestFixtures.fallbackTrack(id: "saved-1", name: "Saved", artistId: "a1")
        api.artistPageExtrasHandler = { _ in
            MusicArtistPageExtras(
                libraryTracks: [saved],
                libraryMore: MusicArtistLibraryContinuation(
                    albumsRead: 25, hasMoreAlbums: false, unreadAlbums: ["lib-22": 1]))
        }
        var reads: [MusicArtistLibraryContinuation] = []
        api.moreArtistLibraryHandler = { _, after in
            reads.append(after)
            let attempts = (after.unreadAlbums["lib-22"] ?? 0) + 1
            throw MusicArtistLibraryRetryFailure(
                underlying: URLError(.timedOut),
                next: attempts < 3
                    ? MusicArtistLibraryContinuation(
                        albumsRead: 25, hasMoreAlbums: false, unreadAlbums: ["lib-22": attempts])
                    : nil)
        }
        let vm = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        await vm.selectArtist(id: "a1")

        await vm.showMoreArtistLibrary()
        guard case .staleCache(.artist(let retried), let banner) = vm.detailState, banner != nil else {
            return XCTFail("a press that read nothing shows the banner, got \(vm.detailState)")
        }
        XCTAssertEqual(retried.libraryTracks.map(\.id), ["saved-1"])
        XCTAssertEqual(retried.extras?.libraryMore?.unreadAlbums, ["lib-22": 2])
        XCTAssertFalse(retried.isLoadingMoreLibrary)

        await vm.showMoreArtistLibrary()
        guard case .staleCache(.artist(let given), let lastBanner) = vm.detailState, lastBanner != nil else {
            return XCTFail("the last try shows the banner too, got \(vm.detailState)")
        }
        XCTAssertEqual(reads.map(\.unreadAlbums), [["lib-22": 1], ["lib-22": 2]])
        XCTAssertEqual(given.libraryTracks.map(\.id), ["saved-1"])
        XCTAssertFalse(given.canShowMoreLibrary)
        XCTAssertNil(vm.cachedArtistSnapshots["a1"]?.snapshot.extras?.libraryMore)
    }

    /// Saved albums that so far hold only songs that are in a playlist (#690): nothing is listed
    /// yet, but the section shows its "Show more", the way to the albums after them.
    func testASectionWithNothingListedYetStillOffersShowMore() {
        let artist = MusicArtistDetail(
            id: "a1", name: "Artist", imageURL: nil, followersTotal: nil, genres: [], uri: "applemusic:artist:a1")
        let page = ArtistDetailViewModel(
            artist: artist, tracks: [], albums: [],
            extras: MusicArtistPageExtras(
                libraryMore: MusicArtistLibraryContinuation(albumsRead: 20, hasMoreAlbums: true)))
        XCTAssertTrue(page.hasLibrarySection)
        XCTAssertTrue(page.canShowMoreLibrary)

        let nothingSaved = ArtistDetailViewModel(
            artist: artist, tracks: [], albums: [], extras: MusicArtistPageExtras())
        XCTAssertFalse(nothingSaved.hasLibrarySection)
    }

    /// "Show more" that fails while "Load more releases" reads (#690): the releases still land
    /// and their button stops spinning.
    func testShowMoreThatFailsDuringLoadMoreReleasesLeavesTheReleasesWorking() async {
        let releasesStarted = LibraryEditsGate()
        let releasesAnswer = LibraryEditsGate()
        let nextURL = URL(string: "spotiglass-apple-music://artist-albums?offset=1")!
        let album: (String) -> MusicArtistAlbum = {
            MusicArtistAlbum(
                id: $0, name: "Album \($0)", imageURL: nil, releaseYear: "2024", totalTracks: 3, group: .album,
                uri: "applemusic:album:\($0)")
        }
        let api = MockBrowsingAPI(
            playlistResults: [.success([])],
            trackResults: [:],
            artistAlbumsPageHandler: { _, _, _, offset, _ in
                if offset == 0 { return MusicArtistAlbumsPage(items: [album("al1")], next: nextURL) }
                releasesStarted.open()
                await releasesAnswer.wait()
                return MusicArtistAlbumsPage(items: [album("al2")], next: nil)
            },
            albumTracksHandler: { _, _, _ in [] }
        )
        let saved = PlaylistBrowsingTestFixtures.fallbackTrack(id: "saved-1", name: "Saved", artistId: "a1")
        let top = PlaylistBrowsingTestFixtures.fallbackTrack(id: "top-1", name: "Top", artistId: "a1")
        api.artistPageExtrasHandler = { _ in
            MusicArtistPageExtras(
                topTracks: [top], libraryTracks: [saved],
                libraryMore: MusicArtistLibraryContinuation(albumsRead: 20, hasMoreAlbums: true))
        }
        api.moreArtistLibraryHandler = { _, _ in throw URLError(.notConnectedToInternet) }
        let vm = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache(), initialArtistAlbumPageCount: 1)
        await vm.selectArtist(id: "a1")

        let loadingReleases = Task { await vm.loadMoreArtistAlbums() }
        await releasesStarted.wait()
        await vm.showMoreArtistLibrary()
        guard case .staleCache(.artist(let failed), _) = vm.detailState else {
            return XCTFail("the failed Show more shows its banner, got \(vm.detailState)")
        }
        XCTAssertTrue(failed.isLoadingMoreAlbums)
        releasesAnswer.open()
        await loadingReleases.value

        guard case .staleCache(.artist(let shown), let banner) = vm.detailState, banner != nil else {
            return XCTFail("the failed Show more keeps its banner after the releases land, got \(vm.detailState)")
        }
        XCTAssertFalse(shown.isLoadingMoreAlbums, "the releases' button stops spinning")
        XCTAssertEqual(shown.albums.map(\.id), ["al1", "al2"])
        XCTAssertEqual(shown.libraryTracks.map(\.id), ["saved-1"])
        XCTAssertTrue(shown.canShowMoreLibrary)
    }

    /// "Load more releases" that fails while "Show more" reads (#690): the songs Show more read
    /// still land, and the releases' banner stays, since they still failed.
    func testLoadMoreReleasesThatFailsDuringShowMoreKeepsItsBanner() async {
        let libraryStarted = LibraryEditsGate()
        let libraryAnswer = LibraryEditsGate()
        let nextURL = URL(string: "spotiglass-apple-music://artist-albums?offset=1")!
        let api = MockBrowsingAPI(
            playlistResults: [.success([])],
            trackResults: [:],
            artistAlbumsPageHandler: { _, _, _, offset, _ in
                if offset == 0 {
                    return MusicArtistAlbumsPage(
                        items: [
                            MusicArtistAlbum(
                                id: "al1", name: "Album", imageURL: nil, releaseYear: "2024", totalTracks: 3,
                                group: .album, uri: "applemusic:album:al1")
                        ],
                        next: nextURL
                    )
                }
                throw URLError(.timedOut)
            },
            albumTracksHandler: { _, _, _ in [] }
        )
        let saved: (Int) -> MusicTrack = {
            PlaylistBrowsingTestFixtures.fallbackTrack(id: "saved-\($0)", name: "Saved \($0)", artistId: "a1")
        }
        let top = PlaylistBrowsingTestFixtures.fallbackTrack(id: "top-1", name: "Top", artistId: "a1")
        api.artistPageExtrasHandler = { _ in
            MusicArtistPageExtras(
                topTracks: [top], libraryTracks: [saved(1)],
                libraryMore: MusicArtistLibraryContinuation(albumsRead: 20, hasMoreAlbums: true))
        }
        api.moreArtistLibraryHandler = { _, _ in
            libraryStarted.open()
            await libraryAnswer.wait()
            return MusicArtistPageExtras(libraryTracks: [saved(2)])
        }
        let vm = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache(), initialArtistAlbumPageCount: 1)
        await vm.selectArtist(id: "a1")

        let showingMore = Task { await vm.showMoreArtistLibrary() }
        await libraryStarted.wait()
        await vm.loadMoreArtistAlbums()
        guard case .staleCache(_, let releasesBanner) = vm.detailState, releasesBanner != nil else {
            return XCTFail("the failed releases show their banner, got \(vm.detailState)")
        }
        libraryAnswer.open()
        await showingMore.value

        guard case .staleCache(.artist(let after), let banner) = vm.detailState else {
            return XCTFail("the releases' banner stays, got \(vm.detailState)")
        }
        XCTAssertEqual(banner?.id, releasesBanner?.id)
        XCTAssertEqual(after.libraryTracks.map(\.id), ["saved-1", "saved-2"])
        XCTAssertFalse(after.isLoadingMoreLibrary)
        XCTAssertTrue(after.canLoadMoreAlbums)
    }

    /// Each banner stays until its own read works (#690): releases that failed keep theirs
    /// through a "Show more" that works, and a "Show more" that failed keeps its through
    /// releases that are read.
    func testEachBannerStaysUntilItsOwnReadWorks() async {
        let nextURL = URL(string: "spotiglass-apple-music://artist-albums?offset=1")!
        var releasesFail = true
        let api = MockBrowsingAPI(
            playlistResults: [.success([])],
            trackResults: [:],
            artistAlbumsPageHandler: { _, _, _, offset, _ in
                let album = MusicArtistAlbum(
                    id: "al\(offset)", name: "Album", imageURL: nil, releaseYear: "2024", totalTracks: 3,
                    group: .album, uri: "applemusic:album:al\(offset)")
                if offset == 0 { return MusicArtistAlbumsPage(items: [album], next: nextURL) }
                if releasesFail { throw URLError(.timedOut) }
                return MusicArtistAlbumsPage(items: [album], next: nil)
            },
            albumTracksHandler: { _, _, _ in [] }
        )
        let saved: (Int) -> MusicTrack = {
            PlaylistBrowsingTestFixtures.fallbackTrack(id: "saved-\($0)", name: "Saved \($0)", artistId: "a1")
        }
        let top = PlaylistBrowsingTestFixtures.fallbackTrack(id: "top-1", name: "Top", artistId: "a1")
        api.artistPageExtrasHandler = { _ in
            MusicArtistPageExtras(
                topTracks: [top], libraryTracks: [saved(1)],
                libraryMore: MusicArtistLibraryContinuation(albumsRead: 20, hasMoreAlbums: true))
        }
        var libraryFails = false
        var libraryReads = 0
        api.moreArtistLibraryHandler = { _, _ in
            libraryReads += 1
            if libraryFails { throw URLError(.notConnectedToInternet) }
            return MusicArtistPageExtras(
                libraryTracks: [saved(libraryReads + 1)],
                libraryMore: MusicArtistLibraryContinuation(albumsRead: 20 + libraryReads * 20, hasMoreAlbums: true))
        }
        let vm = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache(), initialArtistAlbumPageCount: 1)
        await vm.selectArtist(id: "a1")

        await vm.loadMoreArtistAlbums()
        guard case .staleCache(_, let releasesBanner?) = vm.detailState else {
            return XCTFail("the failed releases show their banner, got \(vm.detailState)")
        }
        await vm.showMoreArtistLibrary()
        guard case .staleCache(.artist(let afterShowMore), let kept) = vm.detailState else {
            return XCTFail("the releases' banner stays through a Show more that works, got \(vm.detailState)")
        }
        XCTAssertEqual(kept?.id, releasesBanner.id)
        XCTAssertEqual(afterShowMore.libraryTracks.map(\.id), ["saved-1", "saved-2"])

        libraryFails = true
        await vm.showMoreArtistLibrary()
        guard case .staleCache(_, let libraryBanner?) = vm.detailState, libraryBanner.id != releasesBanner.id else {
            return XCTFail("the failed Show more shows its banner, got \(vm.detailState)")
        }
        releasesFail = false
        await vm.loadMoreArtistAlbums()
        guard case .staleCache(.artist(let afterReleases), let stillLibrary) = vm.detailState else {
            return XCTFail("the Show more banner stays through releases that are read, got \(vm.detailState)")
        }
        XCTAssertEqual(stillLibrary?.id, libraryBanner.id)
        XCTAssertFalse(afterReleases.canLoadMoreAlbums)

        libraryFails = false
        await vm.showMoreArtistLibrary()
        guard case .loaded(.artist(let done)) = vm.detailState else {
            return XCTFail("a Show more that works takes its banner down, got \(vm.detailState)")
        }
        XCTAssertEqual(done.libraryTracks.count, 3)
    }

    /// "Load more releases" pressed while "Show more" reads (#690): the section keeps its
    /// spinner, a second press of Show more doesn't read the same part again, and releases that
    /// fail don't take back the songs the section added meanwhile.
    func testLoadMoreReleasesWhileShowMoreReadsKeepsTheLibrarySection() async {
        let releasesStarted = LibraryEditsGate()
        let releasesAnswer = LibraryEditsGate()
        let libraryStarted = LibraryEditsGate()
        let libraryAnswer = LibraryEditsGate()
        let nextURL = URL(string: "spotiglass-apple-music://artist-albums?offset=1")!
        let api = MockBrowsingAPI(
            playlistResults: [.success([])],
            trackResults: [:],
            artistAlbumsPageHandler: { _, _, _, offset, _ in
                if offset == 0 {
                    return MusicArtistAlbumsPage(
                        items: [
                            MusicArtistAlbum(
                                id: "al1", name: "Album", imageURL: nil, releaseYear: "2024", totalTracks: 3,
                                group: .album, uri: "applemusic:album:al1")
                        ],
                        next: nextURL
                    )
                }
                releasesStarted.open()
                await releasesAnswer.wait()
                throw URLError(.timedOut)
            },
            albumTracksHandler: { _, _, _ in [] }
        )
        let saved: (Int) -> MusicTrack = {
            PlaylistBrowsingTestFixtures.fallbackTrack(id: "saved-\($0)", name: "Saved \($0)", artistId: "a1")
        }
        let top = PlaylistBrowsingTestFixtures.fallbackTrack(id: "top-1", name: "Top", artistId: "a1")
        api.artistPageExtrasHandler = { _ in
            MusicArtistPageExtras(
                topTracks: [top], libraryTracks: [saved(1)],
                libraryMore: MusicArtistLibraryContinuation(albumsRead: 20, hasMoreAlbums: true))
        }
        var reads = 0
        api.moreArtistLibraryHandler = { _, _ in
            reads += 1
            libraryStarted.open()
            await libraryAnswer.wait()
            return MusicArtistPageExtras(libraryTracks: [saved(2)])
        }
        let vm = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache(), initialArtistAlbumPageCount: 1)
        await vm.selectArtist(id: "a1")

        let showingMore = Task { await vm.showMoreArtistLibrary() }
        await libraryStarted.wait()
        let loadingReleases = Task { await vm.loadMoreArtistAlbums() }
        await releasesStarted.wait()
        guard case .loaded(.artist(let during)) = vm.detailState else {
            return XCTFail("the page stays while both read, got \(vm.detailState)")
        }
        XCTAssertTrue(during.isLoadingMoreAlbums)
        XCTAssertTrue(during.isLoadingMoreLibrary, "the section's spinner stays")
        await vm.showMoreArtistLibrary()
        XCTAssertEqual(reads, 1, "the part being read isn't asked for again")

        libraryAnswer.open()
        await showingMore.value
        releasesAnswer.open()
        await loadingReleases.value

        guard case .staleCache(.artist(let after), let banner) = vm.detailState, banner != nil else {
            return XCTFail("the failed releases show under a banner, got \(vm.detailState)")
        }
        XCTAssertEqual(after.libraryTracks.map(\.id), ["saved-1", "saved-2"])
        XCTAssertFalse(after.isLoadingMoreLibrary)
        XCTAssertFalse(after.canShowMoreLibrary)
        XCTAssertTrue(after.canLoadMoreAlbums, "the releases can be asked for again")
    }

    /// With no top songs and no stand-in songs either, an Apple Music page opens without songs,
    /// while Spotify's fails as before.
    func testAnAppleMusicArtistPageOpensWithoutSongsWhenNoneCanBeFound() async {
        let api = apiWithOneAlbum { _, _, _ in throw URLError(.timedOut) }
        let saved = PlaylistBrowsingTestFixtures.fallbackTrack(id: "saved-1", name: "Saved", artistId: "a1")
        api.artistPageExtrasHandler = { _ in MusicArtistPageExtras(libraryTracks: [saved]) }
        let vm = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())

        await vm.selectArtist(id: "a1")

        // Without songs, and with a banner: a failure isn't an artist with no songs (#608).
        guard case .staleCache(.artist(let detail), let shown) = vm.detailState, shown != nil else {
            return XCTFail("the page opens with a banner, got \(vm.detailState)")
        }
        XCTAssertTrue(detail.tracks.isEmpty)
        XCTAssertEqual(detail.libraryTracks.map(\.id), ["saved-1"])

        let spotify = PlaylistBrowserViewModel(
            api: apiWithOneAlbum { _, _, _ in throw URLError(.timedOut) }, cache: MockBrowsingCache())
        await spotify.selectArtist(id: "a1")
        guard case .error = spotify.detailState else { return XCTFail("Spotify's page fails as before") }
    }

    func testSelectArtistLoadsFromNetworkOnMiss() async {
        let api = MockBrowsingAPI(
            playlistResults: [.success([PlaylistBrowsingTestFixtures.playlist(id: "one", name: "One")])],
            trackResults: ["one": [.success([PlaylistBrowsingTestFixtures.track(id: "t1")])]],
            searchHandler: { _, _ in
                MusicSearchResults(
                    tracks: [
                        PlaylistBrowsingTestFixtures.fallbackTrack(id: "search", name: "Search", artistId: "artist-net")
                    ],
                    artists: [],
                    albums: [],
                    playlists: []
                )
            },
            artistAlbumsHandler: { id, _, _ in
                XCTAssertEqual(id, "artist-net")
                return []
            }
        )
        let vm = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        await vm.load()

        await vm.selectArtist(id: "artist-net")
        guard case .loaded(.artist(let detail)) = vm.detailState else {
            return XCTFail("expected loaded artist")
        }
        XCTAssertEqual(detail.artist.id, "artist-net")
        XCTAssertFalse(detail.tracks.isEmpty)
    }

    func testSelectArtistCoalescesRapidRepeatRequests() async {
        let searchStarted = AsyncSignal()
        let releaseSearch = AsyncSignal()
        let api = MockBrowsingAPI(
            playlistResults: [.success([PlaylistBrowsingTestFixtures.playlist(id: "one", name: "One")])],
            trackResults: [:],
            searchHandler: { _, _ in
                searchStarted.signal()
                await releaseSearch.wait()
                return MusicSearchResults(tracks: [], artists: [], albums: [], playlists: [])
            },
            artistAlbumsHandler: { _, _, _ in [] }
        )
        let vm = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        await vm.load()

        async let first: Void = vm.selectArtist(id: "coalesce")
        // the first artist request should be in flight before the duplicate
        await searchStarted.wait()
        await vm.selectArtist(id: "coalesce")
        releaseSearch.signal()
        await first
        XCTAssertGreaterThanOrEqual(vm.artistFetchMetrics.coalescedRequests, 1)
    }

    func testSelectArtistForceRefreshBypassesCache() async {
        let api = MockBrowsingAPI(
            playlistResults: [.success([PlaylistBrowsingTestFixtures.playlist(id: "one", name: "One")])],
            trackResults: [:],
            artistAlbumsHandler: { _, _, _ in [] }
        )
        let vm = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        await vm.load()

        let artist = MusicArtistDetail(
            id: "force-1",
            name: "Name From The Cache",
            imageURL: nil,
            followersTotal: 0,
            genres: [],
            uri: "spotify:artist:force-1"
        )
        let snapshot = PlaylistBrowserViewModel.ArtistDetailSnapshot(
            artistDetail: artist,
            albums: [],
            tracks: [],
            usedStaleCache: false,
            paging: nil
        )
        vm.cachedArtistSnapshots["force-1"] = PlaylistBrowserViewModel.CachedArtistSnapshot(
            snapshot: snapshot,
            fetchedAt: Date()
        )

        await vm.selectArtist(id: "force-1", forceRefresh: true)
        guard case .loaded(.artist(let detail)) = vm.detailState else {
            return XCTFail("expected loaded artist after force refresh")
        }
        XCTAssertEqual(detail.artist.id, "force-1")
        XCTAssertEqual(detail.artist.name, "Artist force-1", "a forced refresh showed the cached artist")
        XCTAssertEqual(api.artistAlbumsPageCallCount, 1, "a forced refresh must ask the network")
    }

    /// A snapshot older than the cache's lifetime isn't shown: opening the artist asks the
    /// network again and shows what it answers, then keeps that answer as the new snapshot.
    func testSelectArtistRefetchesOnceTheCachedSnapshotIsOlderThanItsLifetime() async {
        let api = MockBrowsingAPI(
            playlistResults: [.success([PlaylistBrowsingTestFixtures.playlist(id: "one", name: "One")])],
            trackResults: [:],
            artistAlbumsHandler: { _, _, _ in [] }
        )
        let opened = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let ttl: TimeInterval = 90
        let vm = PlaylistBrowserViewModel(
            api: api,
            cache: MockBrowsingCache(),
            now: { opened },
            artistDetailCacheTTL: ttl
        )
        await vm.load()

        let cachedArtist = MusicArtistDetail(
            id: "stale-art",
            name: "Name From The Old Snapshot",
            imageURL: nil,
            followersTotal: 0,
            genres: [],
            uri: "spotify:artist:stale-art"
        )
        vm.cachedArtistSnapshots["stale-art"] = PlaylistBrowserViewModel.CachedArtistSnapshot(
            snapshot: PlaylistBrowserViewModel.ArtistDetailSnapshot(
                artistDetail: cachedArtist,
                albums: [],
                tracks: [],
                usedStaleCache: false,
                paging: nil
            ),
            fetchedAt: opened.addingTimeInterval(-(ttl + 1))
        )

        await vm.selectArtist(id: "stale-art")

        guard case .loaded(.artist(let detail)) = vm.detailState else {
            return XCTFail("expected the refetched artist, got \(vm.detailState)")
        }
        XCTAssertEqual(detail.artist.name, "Artist stale-art", "the expired snapshot was shown instead of asking again")
        XCTAssertEqual(api.artistAlbumsPageCallCount, 1, "an expired snapshot must be fetched again")
        XCTAssertEqual(
            vm.cachedArtistSnapshots["stale-art"]?.fetchedAt, opened, "the new answer replaces the old snapshot")
        XCTAssertEqual(vm.cachedArtistSnapshots["stale-art"]?.snapshot.artistDetail.name, "Artist stale-art")
    }

    /// The same snapshot one second before it expires is still shown without asking.
    func testSelectArtistKeepsTheCachedSnapshotUntilItsLifetimeEnds() async {
        let api = MockBrowsingAPI(
            playlistResults: [.success([PlaylistBrowsingTestFixtures.playlist(id: "one", name: "One")])],
            trackResults: [:],
            artistAlbumsHandler: { _, _, _ in [] }
        )
        let opened = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let ttl: TimeInterval = 90
        let vm = PlaylistBrowserViewModel(
            api: api,
            cache: MockBrowsingCache(),
            now: { opened },
            artistDetailCacheTTL: ttl
        )
        await vm.load()
        vm.cachedArtistSnapshots["fresh-art"] = PlaylistBrowserViewModel.CachedArtistSnapshot(
            snapshot: PlaylistBrowserViewModel.ArtistDetailSnapshot(
                artistDetail: MusicArtistDetail(
                    id: "fresh-art", name: "Cached Name", imageURL: nil, followersTotal: 0, genres: [],
                    uri: "spotify:artist:fresh-art"
                ),
                albums: [],
                tracks: [],
                usedStaleCache: false,
                paging: nil
            ),
            fetchedAt: opened.addingTimeInterval(-(ttl - 1))
        )

        await vm.selectArtist(id: "fresh-art")

        guard case .loaded(.artist(let detail)) = vm.detailState else {
            return XCTFail("expected the cached artist, got \(vm.detailState)")
        }
        XCTAssertEqual(detail.artist.name, "Cached Name")
        XCTAssertEqual(api.artistAlbumsPageCallCount, 0, "a snapshot inside its lifetime needs no network")
    }

    func testSelectArtistWithDisplayNameUsesBreadcrumbLabel() async {
        let api = MockBrowsingAPI(
            playlistResults: [.success([PlaylistBrowsingTestFixtures.playlist(id: "one", name: "One")])],
            trackResults: [:],
            artistAlbumsHandler: { _, _, _ in [] }
        )
        let vm = PlaylistBrowserViewModel(api: api, cache: MockBrowsingCache())
        await vm.load()
        await vm.selectArtist(id: "named", displayName: "Display")
        guard case .loaded(.artist(let detail)) = vm.detailState else {
            return XCTFail("expected artist detail")
        }
        XCTAssertEqual(detail.artist.id, "named")
    }
}
