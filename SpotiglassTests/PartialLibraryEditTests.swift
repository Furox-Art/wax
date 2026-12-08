import MusicKit
import XCTest

@testable import Spotiglass

/// Edits sent as several requests, or followed by a read, that fail part way (#596). Each test
/// replays one failure from the issue: the part that went through must stay visible.
@MainActor
final class PartialLibraryEditTests: XCTestCase {
    // MARK: - Spotify

    /// `POST /v1/playlists/X/items` answers 201, then 503: 100 of 101 songs are in the playlist.
    func testAnAddThatFailsAfterTheFirstBatchSaysHowManyWentInAndReloadsThePlaylist() async throws {
        let http = RoutedHTTPClient()
        var posts = 0
        http.route = { request in
            if request.httpMethod == "POST" {
                posts += 1
                return posts == 1
                    ? .data(Data(), statusCode: 201)
                    : .json(#"{"error":{"status":503,"message":"Service unavailable"}}"#, statusCode: 503)
            }
            return Self.listing(request, ids: ["already-there"] + (0..<100).map { "t\($0)" })
        }
        let client = SpotifyAPIClient(tokenProvider: StaticSpotifyAccessTokenProvider(token: "token"), httpClient: http)
        let playlist = PlaylistBrowsingTestFixtures.playlist(id: "X", name: "Road Trip").with(trackCount: 1)
        let viewModel = PlaylistBrowserViewModel(api: client, cache: DisabledBrowsingCache())
        viewModel.playlistsByID = [playlist.id: playlist]
        viewModel.playlistState = .loaded([PlaylistRowViewModel(playlist)])
        viewModel.sidebarSelection = .playlist(playlist.id)
        viewModel.detailSession = 1
        let rows = TrackRowViewModel.numberedPlaylistRows(
            (0..<101).map { PlaylistBrowsingTestFixtures.track(id: "t\($0)") })

        await viewModel.addRowsToPlaylist(rows, playlistID: playlist.id, playlistName: playlist.name)

        XCTAssertEqual(posts, 2)
        XCTAssertEqual(
            viewModel.trackMutationToast?.text,
            "Added 100 of 101 tracks to Road Trip. Add only the missing ones again.",
            "no \"try again\": that would add the first 100 twice")
        XCTAssertEqual(
            PlaylistBrowsingTestFixtures.playlistTracks(viewModel.detailState).count, 101,
            "the open playlist was read again")
    }

    /// I pick 101 songs in an open playlist and add them to Road Trip: `POST` answers 201, then
    /// 503 (#711). The 101st stays selected, and adding the selection again sends only it.
    func testAddingAgainAfterAPartialAddSendsOnlyTheSongThatDidNotGoIn() async throws {
        let http = RoutedHTTPClient()
        var posts = 0
        var added: [String] = []
        http.route = { request in
            if request.httpMethod == "POST" {
                posts += 1
                if posts == 2 {
                    return .json(#"{"error":{"status":503,"message":"Service unavailable"}}"#, statusCode: 503)
                }
                added += Self.postedURIs(request)
                return .data(Data(), statusCode: 201)
            }
            return .json("[]")
        }
        let client = SpotifyAPIClient(tokenProvider: StaticSpotifyAccessTokenProvider(token: "token"), httpClient: http)
        let source = PlaylistBrowsingTestFixtures.playlist(id: "source", name: "Mix")
        let destination = PlaylistBrowsingTestFixtures.playlist(id: "X", name: "Road Trip")
        let viewModel = PlaylistBrowserViewModel(api: client, cache: DisabledBrowsingCache())
        viewModel.playlistsByID = [source.id: source, destination.id: destination]
        viewModel.sidebarSelection = .playlist(source.id)
        viewModel.detailSession = 1
        let rows = Self.openPlaylist(source, songs: 101, in: viewModel)
        viewModel.selectedDetailTrackIDs = Set(rows.map(\.id))

        await viewModel.addRowsToPlaylist(
            viewModel.selectedTrackRows, playlistID: destination.id, playlistName: destination.name)

        XCTAssertEqual(
            viewModel.trackMutationToast?.text,
            "Added 100 of 101 tracks to Road Trip. The ones that didn't go in are still selected, so add them again.")
        XCTAssertEqual(viewModel.selectedTrackRows.map(\.playableURI), ["spotify:track:t100"])

        await viewModel.addRowsToPlaylist(
            viewModel.selectedTrackRows, playlistID: destination.id, playlistName: destination.name)

        XCTAssertEqual(posts, 3)
        XCTAssertEqual(added, (0..<101).map { "spotify:track:t\($0)" }, "every song once, none twice")
        XCTAssertEqual(viewModel.trackMutationToast?.text, "Added 1 track to Road Trip")
    }

    /// A move of 101 songs whose add stops after the first batch (#711): the 100 that reached the
    /// destination leave the source, the 101st stays selected, and moving it again finishes the
    /// move with every song in the destination once and none left in the source. Spotify counts
    /// a removal's positions in the snapshot it names, so the second removal has to name the
    /// snapshot the first one made (#893).
    func testMovingAgainAfterAPartialMoveFinishesItWithoutDuplicates() async throws {
        let http = RoutedHTTPClient()
        var snapshots = ["source-1": (0..<101).map { "t\($0)" }]
        var currentSnapshot = "source-1"
        var sourceSongs: [String] { snapshots[currentSnapshot] ?? [] }
        var posts = 0
        var added: [String] = []
        var removedPositions: [[Int]] = []
        http.route = { request in
            switch request.httpMethod {
            case "POST":
                posts += 1
                if posts == 2 {
                    return .json(#"{"error":{"status":503,"message":"Service unavailable"}}"#, statusCode: 503)
                }
                added += Self.postedURIs(request)
                return .json(#"{"snapshot_id": "destination-\#(posts)"}"#, statusCode: 201)
            case "DELETE":
                let removal = Self.removal(request)
                let named = snapshots[removal.snapshotID ?? currentSnapshot] ?? []
                // Spotify refuses a removal whose songs aren't at those positions in the snapshot
                // it names. Applying one to a snapshot that changed since isn't needed here.
                guard removal.snapshotID ?? currentSnapshot == currentSnapshot,
                    removal.items.allSatisfy({ uri, positions in
                        positions.allSatisfy { named.indices.contains($0) && "spotify:track:\(named[$0])" == uri }
                    })
                else {
                    return .json(
                        #"{"error":{"status":400,"message":"Could not remove tracks, please check parameters."}}"#,
                        statusCode: 400)
                }
                let positions = removal.items.flatMap(\.positions).sorted()
                removedPositions.append(positions)
                currentSnapshot = "source-\(snapshots.count + 1)"
                snapshots[currentSnapshot] = named.enumerated().filter { !positions.contains($0.offset) }.map(\.element)
                return .json(#"{"snapshot_id": "\#(currentSnapshot)"}"#)
            default:
                return Self.listing(request, ids: sourceSongs)
            }
        }
        let client = SpotifyAPIClient(tokenProvider: StaticSpotifyAccessTokenProvider(token: "token"), httpClient: http)
        let source = PlaylistBrowsingTestFixtures.playlist(id: "source", name: "Source", snapshotID: "source-1")
        let destination = PlaylistBrowsingTestFixtures.playlist(id: "destination", name: "Destination")
        let viewModel = PlaylistBrowserViewModel(api: client, cache: DisabledBrowsingCache())
        viewModel.playlistsByID = [source.id: source, destination.id: destination]
        viewModel.sidebarSelection = .playlist(source.id)
        viewModel.detailSession = 1
        let rows = Self.openPlaylist(source, songs: 101, in: viewModel)
        viewModel.selectedDetailTrackIDs = Set(rows.map(\.id))

        await viewModel.moveRowsBetweenPlaylists(
            viewModel.selectedTrackRows, from: source.id, to: destination.id, destinationName: destination.name)

        XCTAssertEqual(removedPositions, [Array(0..<100)], "the songs that went in left the source")
        XCTAssertEqual(
            viewModel.trackMutationToast?.text,
            "Moved 100 of 101 tracks to Destination. The ones that didn't go in are still selected, so move them again."
        )
        XCTAssertEqual(
            PlaylistBrowsingTestFixtures.playlistTracks(viewModel.detailState).map(\.playableURI),
            ["spotify:track:t100"], "the open source was read again")
        XCTAssertEqual(viewModel.selectedTrackRows.map(\.playableURI), ["spotify:track:t100"])

        await viewModel.moveRowsBetweenPlaylists(
            viewModel.selectedTrackRows, from: source.id, to: destination.id, destinationName: destination.name)

        XCTAssertEqual(added, (0..<101).map { "spotify:track:t\($0)" }, "every song once, none twice")
        XCTAssertEqual(removedPositions, [Array(0..<100), [0]])
        XCTAssertEqual(sourceSongs, [], "nothing is left in the source")
        XCTAssertEqual(viewModel.trackMutationToast?.text, "Moved 1 track to Destination")
    }

    /// I search, load more than 100 songs, select 101 and add them to Road Trip: `POST` answers
    /// 201, then 503 (#711). Search keeps its own selection: the 101st is all that stays selected
    /// there, and adding the selection again sends only it.
    func testAddingAgainFromSearchAfterAPartialAddSendsOnlyTheSongThatDidNotGoIn() async {
        let http = RoutedHTTPClient()
        var posts = 0
        var added: [String] = []
        http.route = { request in
            guard request.httpMethod == "POST" else { return .json("[]") }
            posts += 1
            if posts == 2 {
                return .json(#"{"error":{"status":503,"message":"Service unavailable"}}"#, statusCode: 503)
            }
            added += Self.postedURIs(request)
            return .data(Data(), statusCode: 201)
        }
        let client = SpotifyAPIClient(tokenProvider: StaticSpotifyAccessTokenProvider(token: "token"), httpClient: http)
        let destination = PlaylistBrowsingTestFixtures.playlist(id: "X", name: "Road Trip")
        let viewModel = PlaylistBrowserViewModel(api: client, cache: DisabledBrowsingCache())
        viewModel.playlistsByID = [destination.id: destination]
        viewModel.sidebarSelection = .search
        let results = TrackRowViewModel.numberedPlaylistRows(
            (0..<101).map { PlaylistBrowsingTestFixtures.track(id: "t\($0)") })
        var selection = TrackStackSelection()
        selection.selectAll(in: results.map(\.id))

        await viewModel.addRowsToPlaylist(
            selection.menuTargets(for: results[0], in: results), playlistID: destination.id,
            playlistName: destination.name,
            selectLeftOut: { [changes = selection.listenerChanges] in selection.narrow(to: $0.map(\.id), since: changes)
            })

        XCTAssertEqual(
            viewModel.trackMutationToast?.text,
            "Added 100 of 101 tracks to Road Trip. The ones that didn't go in are still selected, so add them again.")
        XCTAssertEqual(selection.ids, [results[100].id])

        await viewModel.addRowsToPlaylist(
            selection.menuTargets(for: results[100], in: results), playlistID: destination.id,
            playlistName: destination.name,
            selectLeftOut: { [changes = selection.listenerChanges] in selection.narrow(to: $0.map(\.id), since: changes)
            })

        XCTAssertEqual(posts, 3)
        XCTAssertEqual(added, (0..<101).map { "spotify:track:t\($0)" }, "every song once, none twice")
    }

    /// When the open page no longer lists the songs where they were picked (another playlist
    /// opened meanwhile), nothing is selected there and the note says what to do.
    func testAPartialAddAfterThePageChangedSelectsNothing() async {
        let http = RoutedHTTPClient()
        var posts = 0
        http.route = { request in
            guard request.httpMethod == "POST" else { return .json("[]") }
            posts += 1
            return posts == 1
                ? .data(Data(), statusCode: 201)
                : .json(#"{"error":{"status":503,"message":"Service unavailable"}}"#, statusCode: 503)
        }
        let client = SpotifyAPIClient(tokenProvider: StaticSpotifyAccessTokenProvider(token: "token"), httpClient: http)
        let source = PlaylistBrowsingTestFixtures.playlist(id: "source", name: "Mix")
        let viewModel = PlaylistBrowserViewModel(api: client, cache: DisabledBrowsingCache())
        viewModel.sidebarSelection = .playlist(source.id)
        viewModel.detailSession = 1
        let picked = TrackRowViewModel.numberedPlaylistRows(
            (0..<101).map { PlaylistBrowsingTestFixtures.track(id: "picked\($0)") })
        _ = Self.openPlaylist(source, songs: 101, in: viewModel)

        await viewModel.addRowsToPlaylist(picked, playlistID: "X", playlistName: "Road Trip")

        XCTAssertEqual(viewModel.selectedDetailTrackIDs, [])
        XCTAssertEqual(
            viewModel.trackMutationToast?.text,
            "Added 100 of 101 tracks to Road Trip. Add only the missing ones again.")
    }

    /// A move out of Liked Songs never removes anything, so its partial note reads like an add.
    func testAMoveOutOfLikedSongsThatStopsPartWayReadsLikeAnAdd() async {
        let http = RoutedHTTPClient()
        var posts = 0
        http.route = { request in
            if request.httpMethod == "POST" {
                posts += 1
                return posts == 1
                    ? .data(Data(), statusCode: 201)
                    : .json(#"{"error":{"status":503,"message":"Service unavailable"}}"#, statusCode: 503)
            }
            return .json("[]")
        }
        let client = SpotifyAPIClient(tokenProvider: StaticSpotifyAccessTokenProvider(token: "token"), httpClient: http)
        let destination = PlaylistBrowsingTestFixtures.playlist(id: "destination", name: "Destination")
        let viewModel = PlaylistBrowserViewModel(api: client, cache: DisabledBrowsingCache())
        viewModel.playlistsByID = [destination.id: destination]
        let rows = TrackRowViewModel.numberedPlaylistRows(
            (0..<101).map { PlaylistBrowsingTestFixtures.track(id: "t\($0)") })

        await viewModel.moveRowsBetweenPlaylists(
            rows, from: SpotiglassSidebarLibrary.likedSongsVirtualPlaylistID, to: destination.id,
            destinationName: destination.name
        )

        XCTAssertEqual(
            viewModel.trackMutationToast?.text,
            "Added 100 of 101 tracks to Destination. Add only the missing ones again.")
    }

    /// `DELETE /v1/playlists/X/items` answers 200, then 503: 100 of 101 songs left the playlist.
    func testARemovalThatFailsAfterTheFirstBatchSaysHowManyWentAndReloadsThePlaylist() async {
        let http = RoutedHTTPClient()
        var deletes = 0
        http.route = { request in
            if request.httpMethod == "DELETE" {
                deletes += 1
                return deletes == 1
                    ? .json(#"{"snapshot_id": "s2"}"#)
                    : .json(#"{"error":{"status":503,"message":"Service unavailable"}}"#, statusCode: 503)
            }
            return Self.listing(request, ids: ["t100"])
        }
        let client = SpotifyAPIClient(tokenProvider: StaticSpotifyAccessTokenProvider(token: "token"), httpClient: http)
        let playlist = PlaylistBrowsingTestFixtures.playlist(id: "X", name: "Road Trip").with(trackCount: 101)
        let viewModel = PlaylistBrowserViewModel(api: client, cache: DisabledBrowsingCache())
        viewModel.playlistsByID = [playlist.id: playlist]
        viewModel.playlistState = .loaded([PlaylistRowViewModel(playlist)])
        viewModel.sidebarSelection = .playlist(playlist.id)
        viewModel.detailSession = 1
        let rows = TrackRowViewModel.numberedPlaylistRows(
            (0..<101).map { PlaylistBrowsingTestFixtures.track(id: "t\($0)") })

        await viewModel.removeRowsFromPlaylist(rows, playlistID: playlist.id, playlistName: playlist.name)

        XCTAssertEqual(deletes, 2)
        XCTAssertEqual(
            viewModel.trackMutationToast?.text.hasPrefix("Removed 100 of 101 tracks from Road Trip."), true,
            viewModel.trackMutationToast?.text ?? "no note")
        XCTAssertEqual(
            PlaylistBrowsingTestFixtures.playlistTracks(viewModel.detailState).count, 1,
            "the open playlist was read again")
    }

    /// `PUT /v1/me/tracks` in batches of 50: the first goes in, the second fails.
    func testALikeThatFailsAfterTheFirstBatchMarksOnlyThoseLiked() async {
        let http = RoutedHTTPClient()
        var puts = 0
        http.route = { request in
            if request.httpMethod == "PUT" {
                puts += 1
                return puts == 1
                    ? .data(Data(), statusCode: 200)
                    : .json(#"{"error":{"status":503,"message":"Service unavailable"}}"#, statusCode: 503)
            }
            return .json("[]")
        }
        let client = SpotifyAPIClient(tokenProvider: StaticSpotifyAccessTokenProvider(token: "token"), httpClient: http)
        let viewModel = PlaylistBrowserViewModel(api: client, cache: DisabledBrowsingCache())
        let rows = TrackRowViewModel.numberedPlaylistRows(
            (0..<51).map { PlaylistBrowsingTestFixtures.track(id: "t\($0)") })

        await viewModel.favoriteRows(rows)

        XCTAssertEqual(
            viewModel.trackMutationToast?.text.hasPrefix("Added 50 of 51 tracks to Liked Songs."), true,
            viewModel.trackMutationToast?.text ?? "no note")
        XCTAssertEqual(viewModel.savedTrackStates["t0"], true)
        XCTAssertEqual(viewModel.savedTrackStates["t49"], true)
        XCTAssertNil(viewModel.savedTrackStates["t50"], "the song whose request failed is asked again")
    }

    /// `DELETE /v1/me/tracks` in batches of 50: the first goes through, the second fails.
    func testAnUnlikeThatFailsAfterTheFirstBatchMarksOnlyThoseUnliked() async {
        let http = RoutedHTTPClient()
        var deletes = 0
        http.route = { request in
            if request.httpMethod == "DELETE" {
                deletes += 1
                return deletes == 1
                    ? .data(Data(), statusCode: 200)
                    : .json(#"{"error":{"status":503,"message":"Service unavailable"}}"#, statusCode: 503)
            }
            return .json("[]")
        }
        let client = SpotifyAPIClient(tokenProvider: StaticSpotifyAccessTokenProvider(token: "token"), httpClient: http)
        let viewModel = PlaylistBrowserViewModel(api: client, cache: DisabledBrowsingCache())
        let rows = TrackRowViewModel.numberedPlaylistRows(
            (0..<51).map { PlaylistBrowsingTestFixtures.track(id: "t\($0)") })
        for index in 0..<51 { viewModel.savedTrackStates["t\(index)"] = true }

        await viewModel.unfavoriteRows(rows)

        XCTAssertEqual(deletes, 2)
        XCTAssertEqual(
            viewModel.trackMutationToast?.text.hasPrefix("Removed 50 of 51 tracks from Liked Songs."), true,
            viewModel.trackMutationToast?.text ?? "no note")
        XCTAssertEqual(viewModel.savedTrackStates["t0"], false)
        XCTAssertEqual(viewModel.savedTrackStates["t49"], false)
        XCTAssertNil(viewModel.savedTrackStates["t50"], "the song whose request failed is asked again")
    }

    /// A new playlist with 101 songs: the first 100 go in, the second request answers 503.
    func testAPlaylistCreatedWithSomeOfItsSongsSaysHowManyWentIn() async {
        let http = RoutedHTTPClient()
        var itemPosts = 0
        http.route = { request in
            switch request.url?.path {
            case "/v1/me/playlists" where request.httpMethod == "POST":
                return .json(
                    """
                    {"id": "P", "name": "New Mix", "owner": {"id": "user-1", "display_name": "User"},
                     "images": [], "items": {"total": 0}, "snapshot_id": "s1"}
                    """, statusCode: 201)
            case "/v1/playlists/P/items" where request.httpMethod == "POST":
                itemPosts += 1
                return itemPosts == 1
                    ? .json(#"{"snapshot_id": "s2"}"#, statusCode: 201)
                    : .json(#"{"error":{"status":503,"message":"Service unavailable"}}"#, statusCode: 503)
            default:
                return .json(#"{"error":{"status":404,"message":"Not found"}}"#, statusCode: 404)
            }
        }
        let client = SpotifyAPIClient(tokenProvider: StaticSpotifyAccessTokenProvider(token: "token"), httpClient: http)
        let viewModel = PlaylistBrowserViewModel(api: client, cache: DisabledBrowsingCache())
        viewModel.currentUserID = "user-1"
        viewModel.playlistState = .loaded([])
        let rows = TrackRowViewModel.numberedPlaylistRows(
            (0..<101).map { PlaylistBrowsingTestFixtures.track(id: "t\($0)") })

        await viewModel.createPlaylistWithRows(name: "New Mix", rows: rows)

        XCTAssertEqual(itemPosts, 2)
        XCTAssertEqual(viewModel.playlistState.currentValue?.map(\.id), ["P"])
        XCTAssertEqual(viewModel.playlistsByID["P"]?.trackCount, 100)
        XCTAssertEqual(
            viewModel.playlistsByID["P"]?.snapshotID, "s2", "the next edit names the snapshot the songs made (#893)")
        XCTAssertEqual(
            viewModel.trackMutationToast?.text, "Created New Mix, but only 100 of 101 tracks could be added.",
            viewModel.trackMutationToast?.text ?? "no note")
    }

    /// `POST /v1/me/playlists` creates P, then `POST /v1/playlists/P/items` answers 503.
    func testAPlaylistCreatedWhoseSongsFailedStillShowsInTheSidebar() async {
        let http = RoutedHTTPClient()
        http.route = { request in
            switch request.url?.path {
            case "/v1/me/playlists" where request.httpMethod == "POST":
                return .json(
                    """
                    {"id": "P", "name": "New Mix", "owner": {"id": "user-1", "display_name": "User"},
                     "images": [], "items": {"total": 0}, "snapshot_id": "s1"}
                    """, statusCode: 201)
            default:
                return .json(#"{"error":{"status":503,"message":"Service unavailable"}}"#, statusCode: 503)
            }
        }
        let client = SpotifyAPIClient(tokenProvider: StaticSpotifyAccessTokenProvider(token: "token"), httpClient: http)
        let viewModel = PlaylistBrowserViewModel(api: client, cache: DisabledBrowsingCache())
        viewModel.currentUserID = "user-1"
        viewModel.playlistState = .loaded([])
        let rows = TrackRowViewModel.numberedPlaylistRows([PlaylistBrowsingTestFixtures.track(id: "t1")])

        await viewModel.createPlaylistWithRows(name: "New Mix", rows: rows)

        XCTAssertEqual(viewModel.playlistState.currentValue?.map(\.id), ["P"])
        XCTAssertEqual(viewModel.playlistsByID["P"]?.trackCount, 0)
        XCTAssertEqual(
            viewModel.trackMutationToast?.text.hasPrefix(
                "Created New Mix, but its tracks couldn't be added. Add them to it again."), true,
            viewModel.trackMutationToast?.text ?? "no note")
    }

    /// One failed batch out of one changed nothing: it fails like before, with no count.
    func testAFailureBeforeAnyBatchWentThroughIsAPlainFailure() async throws {
        do {
            try await MusicLibraryPartialEditError.sendingBatches([[1, 2], [3]], step: "test") { _ in
                throw URLError(.timedOut)
            }
            XCTFail("expected a failure")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
    }

    // MARK: - Apple Music

    private func appleMusicEditor() -> (AppleMusicLibraryEditor, MockLibraryLookup, MockCloudLibrary) {
        let lookup = MockLibraryLookup()
        let cloud = MockCloudLibrary()
        let editor = AppleMusicLibraryEditor(
            lookup: lookup,
            cloud: cloud,
            musicApp: MockMusicApp(),
            pending: AppleMusicPendingLibraryEdits(),
            songReferences: AppleMusicSongReferenceRegistry()
        )
        return (editor, lookup, cloud)
    }

    /// I have a "Mix"; the read of my playlists fails while a new "Mix" is created. The old one
    /// must not count as the new one arriving.
    func testANewPlaylistNamedLikeAnOldOneStaysWhenTheNameCheckFails() async throws {
        let (editor, _, cloud) = appleMusicEditor()
        cloud.createdPlaylistID = "p.new"
        let source = EditTestContentSource()
        source.playlists = [try AppleMusicFixtures.playlist(id: "-1", name: "Mix")]
        let provider = AppleMusicBrowsingProvider(source: source, editor: editor)
        _ = try await provider.libraryPlaylists(limit: 100)

        source.playlistsError = URLError(.notConnectedToInternet)
        _ = try await provider.createPlaylist(userID: "", name: "Mix", isPublic: false, trackURIs: [])
        source.playlistsError = nil

        let listed = try await provider.libraryPlaylists(limit: 100)
        XCTAssertEqual(listed.map(\.id), ["p.new", "-1"], "the new Mix stays until the library lists a second one")
    }

    /// With no read to fall back on, nothing is created: a retry can't make a second playlist.
    func testANewPlaylistIsNotCreatedWhenItsNameCannotBeCheckedAtAll() async throws {
        let (editor, _, cloud) = appleMusicEditor()
        let source = EditTestContentSource()
        source.playlistsError = URLError(.notConnectedToInternet)
        let provider = AppleMusicBrowsingProvider(source: source, editor: editor)

        do {
            _ = try await provider.createPlaylist(userID: "", name: "Mix", isPublic: false, trackURIs: [])
            XCTFail("expected a failure")
        } catch {}
        XCTAssertEqual(cloud.calls, [])
    }

    /// I sign out of Music and sign in with another Apple Account without quitting Wax. A create
    /// whose read fails must not lean on the old account's playlists: like with no read at all,
    /// nothing is created (#712).
    func testACreateAfterASignOutDoesNotUseTheOldAccountsPlaylists() async throws {
        let (editor, _, cloud) = appleMusicEditor()
        let source = EditTestContentSource()
        source.playlists = [try AppleMusicFixtures.playlist(id: "-1", name: "Mix")]
        let provider = AppleMusicBrowsingProvider(source: source, editor: editor)
        _ = try await provider.libraryPlaylists(limit: 100)

        let authorization = AccountMusicAuthorization()
        authorization.signedIn = false
        let session = AppleMusicSession(authorization: authorization, pendingEdits: editor.pending)
        await session.refresh()
        XCTAssertEqual(session.state, .signedOut)

        source.playlistsError = URLError(.notConnectedToInternet)
        do {
            _ = try await provider.createPlaylist(userID: "", name: "Mix", isPublic: false, trackURIs: [])
            XCTFail("expected a failure")
        } catch {}
        XCTAssertEqual(cloud.calls, [], "nothing created from the old account's playlists")
    }

    /// A playlists read still running when Music is signed out finishes after it: what it listed
    /// is the old account's, so a create whose read fails still creates nothing (#712).
    func testAReadRunningAcrossASignOutIsNotUsedByALaterCreate() async throws {
        let (editor, _, cloud) = appleMusicEditor()
        let source = EditTestContentSource()
        source.playlists = [try AppleMusicFixtures.playlist(id: "-1", name: "Mix")]
        let provider = AppleMusicBrowsingProvider(source: source, editor: editor)
        let gate = LibraryEditsGate()
        let started = LibraryEditsGate()
        source.libraryPlaylistsGate = gate
        source.onLibraryPlaylists = { started.open() }
        let reading = Task { try await provider.libraryPlaylists(limit: 100) }
        await started.wait()
        source.libraryPlaylistsGate = nil
        source.onLibraryPlaylists = nil

        let authorization = AccountMusicAuthorization()
        authorization.signedIn = false
        let session = AppleMusicSession(authorization: authorization, pendingEdits: editor.pending)
        await session.refresh()
        XCTAssertEqual(session.state, .signedOut)
        gate.open()
        _ = try await reading.value

        source.playlistsError = URLError(.notConnectedToInternet)
        do {
            _ = try await provider.createPlaylist(userID: "", name: "Mix", isPublic: false, trackURIs: [])
            XCTFail("expected a failure")
        } catch {}
        XCTAssertEqual(cloud.calls, [], "nothing created from a read of the old account")
    }

    /// The new account creates a "Mix" while a read from the old account, which had one, is still
    /// running. When that read finishes, its "Mix" must not count as the new playlist arriving.
    func testAReadRunningAcrossASignOutDoesNotEndTheNewAccountsPlaylist() async throws {
        let (editor, _, cloud) = appleMusicEditor()
        cloud.createdPlaylistID = "p.new"
        let source = EditTestContentSource()
        source.playlists = [try AppleMusicFixtures.playlist(id: "-1", name: "Mix")]
        let provider = AppleMusicBrowsingProvider(source: source, editor: editor)
        let gate = LibraryEditsGate()
        let started = LibraryEditsGate()
        source.libraryPlaylistsGate = gate
        source.onLibraryPlaylists = { started.open() }
        let reading = Task { try await provider.libraryPlaylists(limit: 100) }
        await started.wait()
        source.libraryPlaylistsGate = nil
        source.onLibraryPlaylists = nil

        let authorization = AccountMusicAuthorization()
        authorization.signedIn = false
        let session = AppleMusicSession(authorization: authorization, pendingEdits: editor.pending)
        await session.refresh()
        source.playlists = []
        _ = try await provider.createPlaylist(userID: "", name: "Mix", isPublic: false, trackURIs: [])
        gate.open()
        _ = try await reading.value

        let listed = try await provider.libraryPlaylists(limit: 100)
        XCTAssertEqual(listed.map(\.id), ["p.new"], "the new Mix stays until the new library lists it")
    }

    /// I create a "Mix" and Music switches to another Apple Account while the create reads my
    /// playlists for namesakes. The old account had a "Mix", the new one has its own: the new
    /// account's "Mix" must not count as the new playlist arriving (#896).
    func testACreateWhoseNameCheckRunsAcrossASignOutReadsTheNewAccountsPlaylists() async throws {
        let (editor, _, cloud) = appleMusicEditor()
        cloud.createdPlaylistID = "p.new"
        let source = EditTestContentSource()
        source.playlists = [try AppleMusicFixtures.playlist(id: "-1", name: "Mix")]
        let provider = AppleMusicBrowsingProvider(source: source, editor: editor)
        let gate = LibraryEditsGate()
        let started = LibraryEditsGate()
        source.libraryPlaylistsGate = gate
        source.onLibraryPlaylists = { started.open() }
        let creating = Task {
            try await provider.createPlaylist(userID: "", name: "Mix", isPublic: false, trackURIs: [])
        }
        await started.wait()
        source.libraryPlaylistsGate = nil
        source.onLibraryPlaylists = nil

        let authorization = AccountMusicAuthorization()
        authorization.signedIn = false
        let session = AppleMusicSession(authorization: authorization, pendingEdits: editor.pending)
        await session.refresh()
        XCTAssertEqual(session.state, .signedOut)
        source.playlists = [try AppleMusicFixtures.playlist(id: "-2", name: "Mix")]
        gate.open()
        _ = try await creating.value

        let listed = try await provider.libraryPlaylists(limit: 100)
        XCTAssertEqual(
            listed.map(\.id), ["p.new", "-2"], "the new Mix stays until the new library lists a second one")
    }

    /// Music changes Apple Accounts during the create's read and again during the read it does
    /// again. Both may list another account's playlists and no read since can stand in, so like
    /// with no read at all, nothing is created (#896).
    func testACreateWhoseNameCheckIsCutShortTwiceCreatesNothing() async throws {
        let (editor, _, cloud) = appleMusicEditor()
        let source = EditTestContentSource()
        source.playlists = [try AppleMusicFixtures.playlist(id: "-1", name: "Mix")]
        let provider = AppleMusicBrowsingProvider(source: source, editor: editor)
        _ = try await provider.libraryPlaylists(limit: 100)
        let pending = editor.pending
        source.onLibraryPlaylists = { pending.forgetListedPlaylists() }

        do {
            _ = try await provider.createPlaylist(userID: "", name: "Mix", isPublic: false, trackURIs: [])
            XCTFail("expected a failure")
        } catch {}
        XCTAssertEqual(cloud.calls, [], "nothing created from reads that may list another account's playlists")
    }

    /// Wax showed Spotify while Music switched to another Apple Account, so no account change
    /// reached Apple Music's window. Following changes again forgets the playlists read before.
    func testFollowingAccountChangesAgainForgetsTheEarlierRead() async throws {
        let (editor, _, cloud) = appleMusicEditor()
        let source = EditTestContentSource()
        source.playlists = [try AppleMusicFixtures.playlist(id: "-1", name: "Mix")]
        let provider = AppleMusicBrowsingProvider(source: source, editor: editor)
        _ = try await provider.libraryPlaylists(limit: 100)

        let session = AppleMusicSession(authorization: AccountMusicAuthorization(), pendingEdits: editor.pending)
        let following = Task { await session.followAccountChanges() }
        following.cancel()
        await following.value

        source.playlistsError = URLError(.notConnectedToInternet)
        do {
            _ = try await provider.createPlaylist(userID: "", name: "Mix", isPublic: false, trackURIs: [])
            XCTFail("expected a failure")
        } catch {}
        XCTAssertEqual(cloud.calls, [])
    }

    /// Removing Apple Music from Wax forgets the same way.
    func testACreateAfterRemovingAppleMusicDoesNotUseTheOldAccountsPlaylists() async throws {
        let (editor, _, cloud) = appleMusicEditor()
        let source = EditTestContentSource()
        source.playlists = [try AppleMusicFixtures.playlist(id: "-1", name: "Mix")]
        let provider = AppleMusicBrowsingProvider(source: source, editor: editor)
        _ = try await provider.libraryPlaylists(limit: 100)

        AppleMusicSession(authorization: AccountMusicAuthorization(), pendingEdits: editor.pending).forgetAccount()

        source.playlistsError = URLError(.notConnectedToInternet)
        do {
            _ = try await provider.createPlaylist(userID: "", name: "Mix", isPublic: false, trackURIs: [])
            XCTFail("expected a failure")
        } catch {}
        XCTAssertEqual(cloud.calls, [])
    }

    /// The account changed while Music stayed signed in (another Apple Account signed in right
    /// away): the playlists read before are forgotten too.
    func testACreateAfterAnAccountChangeDoesNotUseTheEarlierRead() async throws {
        let (editor, _, cloud) = appleMusicEditor()
        let source = EditTestContentSource()
        source.playlists = [try AppleMusicFixtures.playlist(id: "-1", name: "Mix")]
        let provider = AppleMusicBrowsingProvider(source: source, editor: editor)
        _ = try await provider.libraryPlaylists(limit: 100)

        let authorization = AccountMusicAuthorization()
        let session = AppleMusicSession(authorization: authorization, pendingEdits: editor.pending)
        await session.refresh()
        let following = Task { await session.followAccountChanges { authorization.handled.continuation.yield() } }
        authorization.changes.continuation.yield()
        for await _ in authorization.handled.stream { break }
        following.cancel()
        XCTAssertEqual(session.state, .authorized)

        source.playlistsError = URLError(.notConnectedToInternet)
        do {
            _ = try await provider.createPlaylist(userID: "", name: "Mix", isPublic: false, trackURIs: [])
            XCTFail("expected a failure")
        } catch {}
        XCTAssertEqual(cloud.calls, [])
    }

    /// Every kind of pending edit, made in the Apple Account `authorization` names now: a new
    /// "Mix", "Road Trip" renamed, "Gym" deleted, a song and an album saved, a song and an album
    /// removed.
    private func makeEditsOfEveryKind(
        _ provider: AppleMusicBrowsingProvider, _ editor: AppleMusicLibraryEditor, _ cloud: MockCloudLibrary,
        _ lookup: MockLibraryLookup
    ) async throws {
        cloud.createdPlaylistID = "p.new"
        lookup.catalogTracksError = URLError(.timedOut)
        _ = try await provider.createPlaylist(userID: "", name: "Mix", isPublic: false, trackURIs: [])
        editor.pending.recordRenamedPlaylist("-2", name: "Old account's name")
        editor.pending.recordDeletedPlaylist("-3")
        let saved = MusicTrack(
            id: "699902614", name: "Computer Love", artists: ["Kraftwerk"], albumArtworkURL: nil,
            durationMilliseconds: 1000, isExplicit: false, isPlayable: true, linkedFromID: nil,
            uri: "applemusic:song:699902614"
        )
        try await provider.saveTracks(ids: ["699902614"], shown: [saved])
        editor.pending.recordRemovedSong(["i.removed"])
        editor.pending.recordSavedAlbum("1440")
        editor.pending.recordRemovedAlbum("l.album")
    }

    /// Music switches to another Apple Account without ever showing signed out (#898). The new
    /// account's library has its own "Road Trip" and "Gym" under the same IDs, and its own song
    /// and album with the IDs I removed: none of my edits from the old account may show over it.
    func testAQuietSwitchToAnotherAppleAccountForgetsTheOldAccountsPendingEdits() async throws {
        let (editor, lookup, cloud) = appleMusicEditor()
        let source = EditTestContentSource()
        source.playlists = [
            try AppleMusicFixtures.playlist(id: "-2", name: "Road Trip"),
            try AppleMusicFixtures.playlist(id: "-3", name: "Gym"),
        ]
        let provider = AppleMusicBrowsingProvider(source: source, editor: editor)
        let authorization = AccountMusicAuthorization()
        authorization.account = "account A"
        let session = AppleMusicSession(authorization: authorization, pendingEdits: editor.pending)
        await session.refresh()
        try await makeEditsOfEveryKind(provider, editor, cloud, lookup)

        authorization.account = "account B"
        let following = Task { await session.followAccountChanges { authorization.handled.continuation.yield() } }
        authorization.changes.continuation.yield()
        for await _ in authorization.handled.stream { break }
        following.cancel()
        XCTAssertEqual(session.state, .authorized, "no sign-out on the way")

        let listed = try await provider.libraryPlaylists(limit: 100)
        XCTAssertEqual(listed.map(\.id), ["-2", "-3"], "no new Mix, and the new account's Gym isn't hidden")
        XCTAssertEqual(listed.map(\.name), ["Road Trip", "Gym"], "the new account's Road Trip keeps its name")
        let newSong = MusicTrack(
            id: "i.removed", name: "Their Song", artists: ["Someone"], albumArtworkURL: nil,
            durationMilliseconds: 1000, isExplicit: false, isPlayable: true, linkedFromID: nil,
            uri: "applemusic:song:i.removed"
        )
        let liked = editor.pending.applied(toLibrarySongs: [(newSong, ["i.removed"])], isComplete: true)
        XCTAssertEqual(
            liked.map(\.id), ["i.removed"],
            "the old account's saved song isn't listed, and its removal doesn't hide this one")
        XCTAssertFalse(editor.pending.isSavedAlbum("1440"))
        XCTAssertFalse(editor.pending.isRemovedAlbum("l.album"))
    }

    /// The subscription check can wait on Apple's servers for seconds. A library read meanwhile
    /// must not lay the old account's edits over the new account's library (#898).
    func testAQuietSwitchIsSettledBeforeTheSubscriptionCheckAnswers() async throws {
        let (editor, lookup, cloud) = appleMusicEditor()
        let source = EditTestContentSource()
        source.playlists = [try AppleMusicFixtures.playlist(id: "-2", name: "Road Trip")]
        let provider = AppleMusicBrowsingProvider(source: source, editor: editor)
        let authorization = AccountMusicAuthorization()
        authorization.account = "account A"
        let session = AppleMusicSession(authorization: authorization, pendingEdits: editor.pending)
        await session.refresh()
        try await makeEditsOfEveryKind(provider, editor, cloud, lookup)

        authorization.account = "account B"
        let asked = AsyncStream<Void>.makeStream()
        let answer = AsyncStream<Void>.makeStream()
        authorization.subscriptionAsked = asked.continuation
        authorization.subscriptionAnswer = answer.stream
        let refreshing = Task { await session.refresh() }
        for await _ in asked.stream { break }

        let listed = try await provider.libraryPlaylists(limit: 100)
        XCTAssertEqual(listed.map(\.name), ["Road Trip"], "no new Mix, and the old rename isn't laid over it")
        XCTAssertFalse(editor.pending.isSavedAlbum("1440"))
        answer.continuation.yield()
        await refreshing.value
    }

    /// An account change MusicKit announces for the same Apple Account (Sync Library turned on,
    /// the subscription renewed) keeps my edits: the new "Mix" stays until the library lists it.
    func testAnAccountChangeThatKeepsTheSameAppleAccountKeepsThePendingEdits() async throws {
        let (editor, lookup, cloud) = appleMusicEditor()
        let source = EditTestContentSource()
        source.playlists = [
            try AppleMusicFixtures.playlist(id: "-2", name: "Road Trip"),
            try AppleMusicFixtures.playlist(id: "-3", name: "Gym"),
        ]
        let provider = AppleMusicBrowsingProvider(source: source, editor: editor)
        let authorization = AccountMusicAuthorization()
        authorization.account = "account A"
        let session = AppleMusicSession(authorization: authorization, pendingEdits: editor.pending)
        await session.refresh()
        try await makeEditsOfEveryKind(provider, editor, cloud, lookup)

        let following = Task { await session.followAccountChanges { authorization.handled.continuation.yield() } }
        authorization.changes.continuation.yield()
        for await _ in authorization.handled.stream { break }
        following.cancel()

        let listed = try await provider.libraryPlaylists(limit: 100)
        XCTAssertEqual(listed.map(\.id), ["p.new", "-2"])
        XCTAssertEqual(listed.map(\.name), ["Mix", "Old account's name"])
        XCTAssertTrue(editor.pending.isSaved(["699902614"]))
        XCTAssertTrue(editor.pending.isRemoved(["i.removed"]))
        XCTAssertTrue(editor.pending.isSavedAlbum("1440"))
        XCTAssertTrue(editor.pending.isRemovedAlbum("l.album"))
    }

    /// When Music's account can't be named (the value is missing), an account change can't tell
    /// a switch from the same account, so the edits stay as before.
    func testAnAccountThatCannotBeNamedKeepsThePendingEdits() async throws {
        let (editor, lookup, cloud) = appleMusicEditor()
        let source = EditTestContentSource()
        let provider = AppleMusicBrowsingProvider(source: source, editor: editor)
        let authorization = AccountMusicAuthorization()
        authorization.account = "account A"
        let session = AppleMusicSession(authorization: authorization, pendingEdits: editor.pending)
        await session.refresh()
        try await makeEditsOfEveryKind(provider, editor, cloud, lookup)

        authorization.account = nil
        await session.refresh()

        XCTAssertTrue(editor.pending.isSavedAlbum("1440"))
    }

    /// The account is named by a digest of Music's account ID: the same ID gives the same name,
    /// another ID another one, and none when it is missing.
    func testMusicsAccountIDNamesTheAccount() {
        let named = SystemAppleMusicAuthorization.accountIdentity(fromSubscriptionStatus:)
        let a = named(["lastKnownActiveDSID": NSNumber(value: 12_345_678_901 as Int64)])
        XCTAssertNotNil(a)
        XCTAssertEqual(a, named(["lastKnownActiveDSID": NSNumber(value: 12_345_678_901 as Int64)]))
        XCTAssertNotEqual(a, named(["lastKnownActiveDSID": NSNumber(value: 12_345_678_902 as Int64)]))
        XCTAssertFalse(a?.contains("12345678901") ?? true, "the ID itself isn't kept")
        XCTAssertNil(named(nil))
        XCTAssertNil(named([:]))
        XCTAssertNil(named(["lastKnownActiveDSID": NSNumber(value: 0)]))
    }

    /// The save went through, then the catalog lookup of the song failed: Liked Songs still
    /// lists it, from the row I liked.
    func testASavedSongShowsInLikedSongsWhenItsLookupFails() async throws {
        let (editor, lookup, cloud) = appleMusicEditor()
        lookup.catalogTracksError = URLError(.timedOut)
        let provider = AppleMusicBrowsingProvider(source: EditTestContentSource(), editor: editor)
        let row = TrackRowViewModel(
            MusicPlaylistTrackItem(
                id: "699902614",
                content: .track(
                    MusicTrack(
                        id: "699902614", name: "Computer Love", artists: ["Kraftwerk"], albumArtworkURL: nil,
                        durationMilliseconds: 1000, isExplicit: false, isPlayable: true, linkedFromID: nil,
                        uri: "applemusic:song:699902614"
                    ))),
            listPosition: 1
        )

        try await provider.saveTracks(ids: ["699902614"], shown: [try XCTUnwrap(row.shownTrack)])

        XCTAssertEqual(cloud.calls.first, "addToLibrary(songs:699902614 albums:)")
        let liked = editor.pending.applied(toLibrarySongs: [], isComplete: false)
        XCTAssertEqual(liked.map(\.id), ["699902614"])
        XCTAssertEqual(liked.first?.name, "Computer Love")
    }

    /// I save an album; the save goes through, then reading its songs fails (#760). Liked Songs
    /// can't list them yet, and lists them once a later read of Liked Songs can read them.
    func testASavedAlbumsSongsShowInLikedSongsOnceTheirLookupWorksAgain() async throws {
        let (editor, lookup, cloud) = appleMusicEditor()
        lookup.catalogAlbumTracksByID["1440"] = [
            Self.albumTrack(id: "11", name: "Numbers"), Self.albumTrack(id: "12", name: "Computer World"),
        ]
        lookup.catalogAlbumTracksError = URLError(.timedOut)
        let provider = AppleMusicBrowsingProvider(source: EditTestContentSource(), editor: editor)

        try await editor.saveAlbums(ids: ["1440"])
        XCTAssertEqual(cloud.calls, ["addToLibrary(songs: albums:1440)"])
        let whileFailing = try await provider.currentUserSavedTracks(limit: 50, maxPages: nil)
        XCTAssertEqual(whileFailing.tracks.count, 0)

        lookup.catalogAlbumTracksError = nil
        let liked = try await provider.currentUserSavedTracks(limit: 50, maxPages: nil)
        let likedIDs = liked.tracks.compactMap { item -> String? in
            if case .track(let track) = item.content { return track.id }
            return nil
        }
        XCTAssertEqual(likedIDs, ["11", "12"], "in album order")
        let statuses = try await editor.songStatuses(ids: ["11", "12"])
        XCTAssertEqual(statuses, [true, true])
    }

    /// The album's songs are read again and that read hangs: Liked Songs waits for it no longer
    /// than for its ratings, in the same wait rather than one after the other, and the read
    /// carries on for the next one. The deadline only passes once both waits are in it.
    func testAHangingAlbumSongsReadDoesNotHoldUpLikedSongs() async throws {
        let (editor, lookup, _) = appleMusicEditor()
        lookup.catalogAlbumTracksByID["1440"] = [Self.albumTrack(id: "11", name: "Numbers")]
        lookup.catalogAlbumTracksError = URLError(.timedOut)
        try await editor.saveAlbums(ids: ["1440"])
        lookup.catalogAlbumTracksError = nil
        let (lookupReleased, releaseLookup) = AsyncStream<Void>.makeStream()
        lookup.catalogAlbumTracksGate = {
            for await _ in lookupReleased { break }
        }
        let (entered, enter) = AsyncStream<Void>.makeStream()
        let (deadlinePassed, passDeadline) = AsyncStream<Void>.makeStream()
        var provider = AppleMusicBrowsingProvider(source: EditTestContentSource(), editor: editor)
        provider.ratingsDeadline = {
            enter.yield()
            for await _ in deadlinePassed {}
        }

        let read = Task { try await provider.currentUserSavedTracks(limit: 50, maxPages: nil) }
        var waits = entered.makeAsyncIterator()
        _ = await waits.next()
        _ = await waits.next()
        passDeadline.finish()
        let whileHanging = try await read.value
        XCTAssertEqual(whileHanging.tracks.count, 0)
        releaseLookup.yield()
    }

    /// I save 250 albums while their songs can't be read (#923). The next Liked Songs read looks
    /// them up in batches the catalog accepts, not one request per album, and shows them all.
    func testManyAlbumsWaitingForTheirSongsAreReadInBatches() async throws {
        let (editor, lookup, _) = appleMusicEditor()
        let albumIDs = (1...250).map { String(1000 + $0) }
        for id in albumIDs {
            lookup.catalogAlbumTracksByID[id] = [Self.albumTrack(id: "9\(id)", name: "Song of \(id)")]
        }
        lookup.catalogAlbumTracksError = URLError(.timedOut)
        try await editor.saveAlbums(ids: albumIDs)
        XCTAssertEqual(lookup.catalogAlbumTracksCalls.count, 1, "the save's own read")
        lookup.catalogAlbumTracksError = nil

        await editor.showSongsOfSavedAlbums()

        let reads = lookup.catalogAlbumTracksCalls.dropFirst()
        XCTAssertEqual(reads.count, 3)
        XCTAssertEqual(reads.map(\.count).sorted(), [50, 100, 100])
        XCTAssertEqual(Set(reads.joined()), Set(albumIDs))
        let liked = editor.pending.applied(toLibrarySongs: [], isComplete: false)
        XCTAssertEqual(Set(liked.map(\.id)), Set(albumIDs.map { "9\($0)" }))

        await editor.showSongsOfSavedAlbums()
        XCTAssertEqual(lookup.catalogAlbumTracksCalls.count, 4, "nothing waits any more")
    }

    /// One batch of waiting albums can't be read: its albums wait for the next read, the other
    /// batch's songs show.
    func testAFailedBatchLeavesOnlyItsAlbumsWaiting() async throws {
        let lookup = FailingBatchLookup(failing: "1101")
        let pending = AppleMusicPendingLibraryEdits()
        let editor = AppleMusicLibraryEditor(
            lookup: lookup, cloud: MockCloudLibrary(), musicApp: MockMusicApp(), pending: pending,
            songReferences: AppleMusicSongReferenceRegistry())
        let albumIDs = (1...150).map { String(1000 + $0) }
        for id in albumIDs {
            pending.recordAlbumAwaitingSongs(catalogID: id, requestedAt: Date())
        }

        await editor.showSongsOfSavedAlbums()

        XCTAssertEqual(Set(pending.albumIDsAwaitingSongs), Set(albumIDs.dropFirst(100)))
        XCTAssertEqual(pending.applied(toLibrarySongs: [], isComplete: false).count, 100)
    }

    /// An album the catalog leaves out of a batch that was read (it's gone from the catalog) has
    /// no songs to show: it stops waiting instead of being asked for on every read.
    func testAnAlbumTheCatalogLeavesOutStopsWaiting() async throws {
        let (editor, lookup, _) = appleMusicEditor()
        lookup.catalogAlbumTracksByID["2001"] = [Self.albumTrack(id: "92001", name: "Still here")]
        lookup.catalogAlbumTracksError = URLError(.timedOut)
        try await editor.saveAlbums(ids: ["2001", "2002"])
        XCTAssertEqual(Set(editor.pending.albumIDsAwaitingSongs), ["2001", "2002"])
        lookup.catalogAlbumTracksError = nil

        await editor.showSongsOfSavedAlbums()

        XCTAssertEqual(editor.pending.albumIDsAwaitingSongs, [])
        XCTAssertEqual(editor.pending.applied(toLibrarySongs: [], isComplete: false).map(\.id), ["92001"])
        let reads = lookup.catalogAlbumTracksCalls.count
        await editor.showSongsOfSavedAlbums()
        XCTAssertEqual(lookup.catalogAlbumTracksCalls.count, reads, "nothing waits any more")
    }

    /// One waiting album's songs can't be read while the rest of its batch can (#923): only that
    /// album keeps waiting, and its songs show once they can be read.
    func testAnAlbumWhoseSongsCantBeReadDoesNotHoldUpItsBatch() async throws {
        let (editor, lookup, _) = appleMusicEditor()
        let albumIDs = (1...3).map { String(3000 + $0) }
        for id in albumIDs {
            lookup.catalogAlbumTracksByID[id] = [Self.albumTrack(id: "9\(id)", name: "Song of \(id)")]
        }
        lookup.catalogAlbumTracksError = URLError(.timedOut)
        try await editor.saveAlbums(ids: albumIDs)
        lookup.catalogAlbumTracksError = nil
        lookup.catalogAlbumTracksUnreadable = ["3002"]

        await editor.showSongsOfSavedAlbums()

        XCTAssertEqual(editor.pending.albumIDsAwaitingSongs, ["3002"])
        XCTAssertEqual(
            Set(editor.pending.applied(toLibrarySongs: [], isComplete: false).map(\.id)), ["93001", "93003"])

        lookup.catalogAlbumTracksUnreadable = []
        await editor.showSongsOfSavedAlbums()
        XCTAssertEqual(lookup.catalogAlbumTracksCalls.last, ["3002"])
        XCTAssertEqual(editor.pending.albumIDsAwaitingSongs, [])
        XCTAssertEqual(
            Set(editor.pending.applied(toLibrarySongs: [], isComplete: false).map(\.id)), ["93001", "93002", "93003"])
    }

    /// I save two albums and one's songs can't be read right after: the other's songs show at
    /// once, and only the one waits for the next Liked Songs read (#923).
    func testSavingAlbumsWhereOneAlbumsSongsCantBeReadShowsTheOthers() async throws {
        let (editor, lookup, _) = appleMusicEditor()
        lookup.catalogAlbumTracksByID["4001"] = [Self.albumTrack(id: "94001", name: "Shows")]
        lookup.catalogAlbumTracksByID["4002"] = [Self.albumTrack(id: "94002", name: "Waits")]
        lookup.catalogAlbumTracksUnreadable = ["4002"]

        try await editor.saveAlbums(ids: ["4001", "4002"])

        XCTAssertEqual(editor.pending.albumIDsAwaitingSongs, ["4002"])
        XCTAssertEqual(editor.pending.applied(toLibrarySongs: [], isComplete: false).map(\.id), ["94001"])
    }

    /// Songs removed while albums wait are kept once for all of them, and only as many as the
    /// other pending edits (#923). An album only leaves out the songs removed after its save.
    func testRemovalsKeptForWaitingAlbumsAreBoundedAndOnlyFromAfterTheirSave() {
        let pending = AppleMusicPendingLibraryEdits()
        pending.recordRemovedSong(["before"])
        pending.recordAlbumAwaitingSongs(catalogID: "1", requestedAt: Date())
        pending.recordRemovedSong(["between"])
        pending.recordAlbumAwaitingSongs(catalogID: "2", requestedAt: Date())
        for index in 0..<(AppleMusicPendingLibraryEdits.maxEntries + 100) {
            pending.recordRemovedSong(["song \(index)"])
        }

        let second = pending.takeAlbumAwaitingSongs(catalogID: "2")
        XCTAssertEqual(second?.removedSince.count, AppleMusicPendingLibraryEdits.maxEntries)
        XCTAssertEqual(second?.removedSince.last, ["song \(AppleMusicPendingLibraryEdits.maxEntries + 99)"])
        XCTAssertFalse(second?.removedSince.contains(["between"]) ?? true)
        let first = pending.takeAlbumAwaitingSongs(catalogID: "1")
        XCTAssertEqual(first?.removedSince.count, AppleMusicPendingLibraryEdits.maxEntries)
        XCTAssertFalse(first?.removedSince.contains(["before"]) ?? true)

        // No album waits: the removals are gone, a later save starts with none.
        pending.recordAlbumAwaitingSongs(catalogID: "3", requestedAt: Date())
        XCTAssertEqual(pending.takeAlbumAwaitingSongs(catalogID: "3")?.removedSince, [])
    }

    /// A song removed between two album saves stays out of the first album's songs, not the
    /// second's, whichever album's songs are read first (#923).
    func testARemovalBetweenTwoAlbumSavesOnlyCountsForTheFirstAlbum() {
        let pending = AppleMusicPendingLibraryEdits()
        pending.recordRemovedSong(["before"])
        pending.recordAlbumAwaitingSongs(catalogID: "1", requestedAt: Date())
        pending.recordRemovedSong(["between"])
        pending.recordAlbumAwaitingSongs(catalogID: "2", requestedAt: Date())
        pending.recordRemovedSong(["after"])

        XCTAssertEqual(pending.takeAlbumAwaitingSongs(catalogID: "2")?.removedSince, [["after"]])
        XCTAssertEqual(pending.takeAlbumAwaitingSongs(catalogID: "1")?.removedSince, [["between"], ["after"]])
    }

    /// I remove the album again before its songs could be read: they don't show up afterwards.
    func testASavedAlbumRemovedBeforeItsSongsWereReadDoesNotBringThemBack() async throws {
        let (editor, lookup, _) = appleMusicEditor()
        lookup.catalogAlbumTracksByID["1440"] = [Self.albumTrack(id: "11", name: "Numbers")]
        lookup.catalogAlbumTracksError = URLError(.timedOut)
        let provider = AppleMusicBrowsingProvider(source: EditTestContentSource(), editor: editor)
        try await editor.saveAlbums(ids: ["1440"])
        lookup.albumsByID["1440"] = AppleMusicAlbumReference(
            itemID: "1440", catalogID: "1440", isInLibrary: true,
            librarySongs: [
                AppleMusicSongReference(itemID: "-11", musicAppPersistentID: "000000000000000B", isInLibrary: true)
            ])
        try await editor.removeAlbums(ids: ["1440"])

        lookup.catalogAlbumTracksError = nil
        let liked = try await provider.currentUserSavedTracks(limit: 50, maxPages: nil)
        XCTAssertEqual(liked.tracks.count, 0)
    }

    /// I create "Mix", then a second "Mix" (#760). When the second create's read of my
    /// playlists fails, the read from before the first create is all there is, and it doesn't
    /// have the first "Mix"; when it works, it has the first only as a pending create. When the
    /// first one shows up in the library (under its library ID), only it ends: the second stays,
    /// read after read, until a second new "Mix" shows up.
    func testASecondSameNamePlaylistStaysUntilItShowsUp() async throws {
        for secondReadFails in [true, false] {
            let (editor, _, cloud) = appleMusicEditor()
            let source = EditTestContentSource()
            let provider = AppleMusicBrowsingProvider(source: source, editor: editor)
            _ = try await provider.libraryPlaylists(limit: 100)

            cloud.createdPlaylistID = "p.first"
            _ = try await provider.createPlaylist(userID: "", name: "Mix", isPublic: false, trackURIs: [])
            if secondReadFails { source.playlistsError = URLError(.notConnectedToInternet) }
            cloud.createdPlaylistID = "p.second"
            _ = try await provider.createPlaylist(userID: "", name: "Mix", isPublic: false, trackURIs: [])
            source.playlistsError = nil

            source.playlists = [try AppleMusicFixtures.playlist(id: "-2", name: "Mix")]
            let firstArrived = try await provider.libraryPlaylists(limit: 100)
            XCTAssertEqual(firstArrived.map(\.id), ["p.second", "-2"], "second read fails: \(secondReadFails)")
            let readAgain = try await provider.libraryPlaylists(limit: 100)
            XCTAssertEqual(readAgain.map(\.id), ["p.second", "-2"], "second read fails: \(secondReadFails)")

            source.playlists += [try AppleMusicFixtures.playlist(id: "-3", name: "Mix")]
            let bothArrived = try await provider.libraryPlaylists(limit: 100)
            XCTAssertEqual(bothArrived.map(\.id), ["-2", "-3"], "second read fails: \(secondReadFails)")
        }
    }

    /// I removed a song, then saved its whole album: saving the album adds the song back, so
    /// Liked Songs lists it with the rest, whether the album's songs could be read at once or
    /// only later.
    func testSavingAnAlbumBringsBackASongOfItIRemovedBefore() async throws {
        for lookupFailsAtFirst in [false, true] {
            let (editor, lookup, _) = appleMusicEditor()
            lookup.catalogAlbumTracksByID["1440"] = [
                Self.albumTrack(id: "11", name: "Numbers"), Self.albumTrack(id: "12", name: "Computer World"),
            ]
            let provider = AppleMusicBrowsingProvider(source: EditTestContentSource(), editor: editor)
            editor.pending.recordRemovedSong(["11"])

            if lookupFailsAtFirst { lookup.catalogAlbumTracksError = URLError(.timedOut) }
            try await editor.saveAlbums(ids: ["1440"])
            lookup.catalogAlbumTracksError = nil

            let liked = try await provider.currentUserSavedTracks(limit: 50, maxPages: nil)
            XCTAssertEqual(Self.trackIDs(liked), ["11", "12"], "lookup fails at first: \(lookupFailsAtFirst)")
        }
    }

    /// I save an album whose songs can't be read, then remove one of its songs before they
    /// could be. A read of Liked Songs that doesn't list the song ends its removal while the
    /// album's songs still can't be read; the song stays out once the rest show up.
    func testASongRemovedAfterItsAlbumWasSavedStaysOutOnceTheAlbumsSongsAreRead() async throws {
        let (editor, lookup, _) = appleMusicEditor()
        lookup.catalogAlbumTracksByID["1440"] = [
            Self.albumTrack(id: "11", name: "Numbers"), Self.albumTrack(id: "12", name: "Computer World"),
        ]
        lookup.catalogAlbumTracksError = URLError(.timedOut)
        let provider = AppleMusicBrowsingProvider(source: EditTestContentSource(), editor: editor)
        try await editor.saveAlbums(ids: ["1440"])
        editor.pending.recordRemovedSong(["11"])
        let stillFailing = try await provider.currentUserSavedTracks(limit: 50, maxPages: nil)
        XCTAssertEqual(stillFailing.tracks.count, 0)
        XCTAssertFalse(editor.pending.isRemoved(["11"]), "the complete read ended the removal")

        lookup.catalogAlbumTracksError = nil
        let liked = try await provider.currentUserSavedTracks(limit: 50, maxPages: nil)
        XCTAssertEqual(Self.trackIDs(liked), ["12"])
    }

    private static func trackIDs(_ result: MusicSavedTracksResult) -> [String] {
        result.tracks.compactMap { item in
            if case .track(let track) = item.content { return track.id }
            return nil
        }
    }

    private static func albumTrack(id: String, name: String) -> MusicTrack {
        MusicTrack(
            id: id, name: name, artists: ["Kraftwerk"], albumArtworkURL: nil, durationMilliseconds: 1000,
            isExplicit: false, isPlayable: true, linkedFromID: nil, uri: "applemusic:song:\(id)")
    }

    // MARK: - The snapshot after an edit (#893)

    /// Spotify counts a removal's positions in the snapshot it names. I remove a song, then the
    /// next one: the second request names the snapshot the first one returned.
    func testASecondRemovalNamesTheSnapshotTheFirstOneReturned() async {
        let (viewModel, requests) = Self.openedPlaylistAnsweringSnapshots()

        await viewModel.removeRowsFromPlaylist(
            [viewModel.selectableDetailTracks![0]], playlistID: "X", playlistName: "Road Trip")
        await viewModel.removeRowsFromPlaylist(
            [viewModel.selectableDetailTracks![0]], playlistID: "X", playlistName: "Road Trip")

        XCTAssertEqual(requests().map(\.snapshotID), ["x-1", "x-2"])
    }

    /// A removal of 101 songs whose second request fails: the songs the first one took out made a
    /// new snapshot, and the next removal names it.
    func testARemovalAfterOneThatStoppedPartWayNamesTheSnapshotItsFirstRequestReturned() async {
        let (viewModel, requests) = Self.openedPlaylistAnsweringSnapshots(songs: 102, failingRequest: 2)

        await viewModel.removeRowsFromPlaylist(
            Array(viewModel.selectableDetailTracks!.prefix(101)), playlistID: "X", playlistName: "Road Trip")
        XCTAssertEqual(viewModel.trackMutationToast?.text.hasPrefix("Removed 100 of 101 tracks"), true)
        await viewModel.removeRowsFromPlaylist(
            [viewModel.selectableDetailTracks![0]], playlistID: "X", playlistName: "Road Trip")

        XCTAssertEqual(requests().map(\.snapshotID), ["x-1", "x-2"], "the first request, then the next removal")
    }

    /// Adding a song makes a new snapshot too: a removal right after it names that one.
    func testARemovalAfterAnAddNamesTheSnapshotTheAddReturned() async {
        let (viewModel, requests) = Self.openedPlaylistAnsweringSnapshots()

        await viewModel.addRowsToPlaylist(
            [TrackRowViewModel(PlaylistBrowsingTestFixtures.track(id: "new"), listPosition: 1)],
            playlistID: "X", playlistName: "Road Trip")
        await viewModel.removeRowsFromPlaylist(
            [viewModel.selectableDetailTracks![0]], playlistID: "X", playlistName: "Road Trip")

        XCTAssertEqual(requests().map(\.snapshotID), ["x-2"])
    }

    /// Playlist X (snapshot `x-1`, songs `s0`, `s1`, ...) open, on a stand-in for Spotify where
    /// each add or removal makes the next snapshot (`x-2`, `x-3`, ...) and the `failingRequest`th
    /// write answers 503. Returns the removals it got.
    private static func openedPlaylistAnsweringSnapshots(songs count: Int = 2, failingRequest: Int? = nil) -> (
        PlaylistBrowserViewModel, () -> [(snapshotID: String?, items: [(uri: String, positions: [Int])])]
    ) {
        let http = RoutedHTTPClient()
        var songs = (0..<count).map { "s\($0)" }
        var snapshot = 1
        var writes = 0
        var removals: [(snapshotID: String?, items: [(uri: String, positions: [Int])])] = []
        http.route = { request in
            if request.httpMethod == "POST" || request.httpMethod == "DELETE" {
                writes += 1
                if writes == failingRequest {
                    return .json(#"{"error":{"status":503,"message":"Service unavailable"}}"#, statusCode: 503)
                }
            }
            switch request.httpMethod {
            case "POST":
                snapshot += 1
                songs += postedURIs(request).map { $0.replacingOccurrences(of: "spotify:track:", with: "") }
                return .json(#"{"snapshot_id": "x-\#(snapshot)"}"#, statusCode: 201)
            case "DELETE":
                let removal = removal(request)
                removals.append(removal)
                let positions = Set(removal.items.flatMap(\.positions))
                songs = songs.enumerated().filter { !positions.contains($0.offset) }.map(\.element)
                snapshot += 1
                return .json(#"{"snapshot_id": "x-\#(snapshot)"}"#)
            default:
                return listing(request, ids: songs)
            }
        }
        let client = SpotifyAPIClient(tokenProvider: StaticSpotifyAccessTokenProvider(token: "token"), httpClient: http)
        let playlist = PlaylistBrowsingTestFixtures.playlist(id: "X", name: "Road Trip", snapshotID: "x-1")
        let viewModel = PlaylistBrowserViewModel(api: client, cache: DisabledBrowsingCache())
        viewModel.playlistsByID = [playlist.id: playlist]
        viewModel.sidebarSelection = .playlist(playlist.id)
        viewModel.detailSession = 1
        viewModel.detailState = .loaded(
            .playlist(
                PlaylistDetailViewModel(
                    playlist: PlaylistRowViewModel(playlist),
                    tracks: TrackRowViewModel.numberedPlaylistRows(
                        songs.map { PlaylistBrowsingTestFixtures.track(id: $0) }))))
        return (viewModel, { removals })
    }

    // MARK: - Helpers

    /// Shows `playlist` with `songs` rows (`t0`, `t1`, ...) as the open page and returns them.
    private static func openPlaylist(
        _ playlist: MusicPlaylistSummary, songs: Int, in viewModel: PlaylistBrowserViewModel
    ) -> [TrackRowViewModel] {
        let rows = TrackRowViewModel.numberedPlaylistRows(
            (0..<songs).map { PlaylistBrowsingTestFixtures.track(id: "t\($0)") })
        viewModel.detailState = .loaded(
            .playlist(PlaylistDetailViewModel(playlist: PlaylistRowViewModel(playlist), tracks: rows)))
        return rows
    }

    /// The `uris` an add to a playlist sent.
    private static func postedURIs(_ request: URLRequest) -> [String] {
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        return body?["uris"] as? [String] ?? []
    }

    /// The snapshot a removal from a playlist named and the positions it sent for each song.
    private static func removal(_ request: URLRequest) -> (
        snapshotID: String?, items: [(uri: String, positions: [Int])]
    ) {
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let items = (body?["items"] as? [[String: Any]] ?? []).map {
            (uri: $0["uri"] as? String ?? "", positions: $0["positions"] as? [Int] ?? [])
        }
        return (body?["snapshot_id"] as? String, items)
    }

    /// A Spotify playlist items page with these track IDs, or the playlist itself.
    private static func listing(_ request: URLRequest, ids: [String]) -> QueueHTTPClient.Response {
        guard request.url?.path.hasSuffix("/items") == true else {
            return .json(
                #"{"id": "X", "name": "Road Trip", "owner": {"id": "user-1"}, "images": [], "items": {"total": \#(ids.count)}, "snapshot_id": "s2"}"#
            )
        }
        let items = ids.map { id in
            """
            {"is_local": false, "item": {"type": "track", "id": "\(id)", "name": "\(id)", "artists": [{"name": "Artist"}],
             "album": {"name": "Album", "images": []}, "duration_ms": 1000, "explicit": false, "is_playable": true,
             "uri": "spotify:track:\(id)"}}
            """
        }
        return .json(
            #"{"limit": 100, "next": null, "offset": 0, "total": \#(ids.count), "items": [\#(items.joined(separator: ","))]}"#
        )
    }
}

/// Answers each request from `route`, so a test can fail one request of an edit.
final class RoutedHTTPClient: HTTPClient, @unchecked Sendable {
    var route: (URLRequest) -> QueueHTTPClient.Response = { _ in .data(Data(), statusCode: 404) }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let response = route(request)
        let http = HTTPURLResponse(
            url: request.url ?? URL(fileURLWithPath: "/"),
            statusCode: response.statusCode,
            httpVersion: nil,
            headerFields: response.headers
        )!
        return (response.data, http)
    }
}

/// Apple Music access allowed, with the Music sign-in and account changes under the test's control.
private final class AccountMusicAuthorization: AppleMusicAuthorizing, @unchecked Sendable {
    var signedIn: Bool? = true
    /// The Apple Account signed in to Music, `nil` when it can't be named.
    var account: String?
    let changes = AsyncStream<Void>.makeStream()
    /// Yields after each account change was handled.
    let handled = AsyncStream<Void>.makeStream()
    /// Told when the subscription check starts.
    var subscriptionAsked: AsyncStream<Void>.Continuation?
    /// When set, the subscription check waits for it, like one still waiting on Apple's servers.
    var subscriptionAnswer: AsyncStream<Void>?

    func currentStatus() -> MusicAuthorization.Status { .authorized }
    func requestAuthorization() async -> MusicAuthorization.Status { .authorized }
    func canPlayCatalogContent() async -> Bool? {
        subscriptionAsked?.yield()
        if let subscriptionAnswer {
            for await _ in subscriptionAnswer { break }
        }
        return false
    }
    func isSignedInToMusic() async -> Bool? { signedIn }
    func accountChanges() -> AsyncStream<Void> { changes.stream }
    func accountIdentity() async -> String? { account }
}

/// Answers album songs reads with one song per album, except that a batch with `failing` in it
/// fails.
private final class FailingBatchLookup: AppleMusicLibraryLookup, @unchecked Sendable {
    let failing: String
    init(failing: String) { self.failing = failing }

    func songs(ids: [String]) async throws -> [AppleMusicSongReference] { [] }
    func catalogTracks(ids: [String]) async throws -> [MusicTrack] { [] }
    func catalogAlbumTracks(albumIDs: [String]) async throws -> [CatalogAlbumTracks] {
        if albumIDs.contains(failing) { throw URLError(.timedOut) }
        return albumIDs.map { id in
            CatalogAlbumTracks(
                albumID: id,
                tracks: [
                    MusicTrack(
                        id: "9\(id)", name: id, artists: ["Kraftwerk"], albumArtworkURL: nil,
                        durationMilliseconds: 1000, isExplicit: false, isPlayable: true, linkedFromID: nil,
                        uri: "applemusic:song:9\(id)")
                ])
        }
    }
    func albums(ids: [String]) async throws -> [AppleMusicAlbumReference] { [] }
    func playlist(id: String) async throws -> AppleMusicPlaylistReference? { nil }
    func libraryIdentity(of reference: AppleMusicSongReference) async throws -> AppleMusicSongIdentity? { nil }
}
