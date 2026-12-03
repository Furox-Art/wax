import AppKit
import SwiftUI
import ViewInspector
import XCTest

@testable import Spotiglass

@MainActor
final class DetailSurfaceRegressionTests: XCTestCase {
    override func tearDown() {
        ViewBodyTally.counts = nil
        ViewTestHost.tearDownAll()
        super.tearDown()
    }

    func testArtistRowsUseSharedNativeSelectionAndFeedSelectionMenuState() throws {
        let artist = MusicArtistDetail(
            id: "artist-1",
            name: "Artist",
            imageURL: nil,
            followersTotal: nil,
            genres: [],
            uri: "spotify:artist:artist-1"
        )
        let track = PlaylistBrowsingTestFixtures.fallbackTrack(
            id: "artist-track",
            name: "Artist Track",
            artistId: artist.id
        )
        let detail = ArtistDetailViewModel(artist: artist, tracks: [track], albums: [])
        let browserViewModel = PlaylistBrowserViewModel(
            api: MockBrowsingAPI(playlistResults: [], trackResults: [:]),
            cache: MockBrowsingCache()
        )
        let view = ArtistDetailContent(
            detail: detail,
            browserViewModel: browserViewModel,
            playTrack: { _ in },
            openAlbum: { _ in },
            playAlbumContext: { _ in },
            playback: .nothingPlaying,
            togglePlayPause: {},
            hasPlaybackDevice: true,
            addToQueue: { _ in },
            openArtist: { _ in },
            loadMoreAlbums: {}
        )
        .pinnedItemsStore(pinnedStore())

        ViewTestHost.host(view, size: CGSize(width: 800, height: 700))
        XCTAssertNoThrow(
            try view.inspect().find(TrackListView<PlaybackValueReader<TrackRowPlaybackMark, TrackListRow>>.self))

        browserViewModel.detailState = .loaded(.artist(detail))
        browserViewModel.selectedDetailTrackIDs = [detail.tracks[0].id]
        let selectedRows = browserViewModel.selectedTrackRows

        XCTAssertEqual(selectedRows.map(\.id), [detail.tracks[0].id])
        XCTAssertTrue(
            PlaylistBrowserView.canEnqueueTrackSelection(
                rows: selectedRows,
                hasPlaybackDevice: true
            )
        )
        XCTAssertEqual(
            PlaylistBrowserView.trackSelectionPinState(
                for: selectedRows.compactMap { $0.pinnedTrackItem() },
                isPinned: { _ in false }
            ),
            .pin
        )
    }

    /// On an artist page the table handles the double-click and the song menu of its rows, with
    /// the page's own actions, and the "In your library" songs under the table keep their own
    /// menu: the table's doesn't reach them (#689, #658).
    func testTheArtistPageTableAndItsLibrarySongsEachHaveTheirSongMenu() throws {
        let artist = MusicArtistDetail(
            id: "artist-1", name: "Artist", imageURL: nil, followersTotal: nil, genres: [],
            uri: "spotify:artist:artist-1"
        )
        let top = PlaylistBrowsingTestFixtures.fallbackTrack(id: "top", name: "Top", artistId: artist.id)
        let saved = PlaylistBrowsingTestFixtures.fallbackTrack(id: "saved", name: "Saved", artistId: artist.id)
        let detail = ArtistDetailViewModel(
            artist: artist, tracks: [top], albums: [],
            extras: MusicArtistPageExtras(topTracks: [top], libraryTracks: [saved])
        )
        let browserViewModel = PlaylistBrowserViewModel(
            api: MockBrowsingAPI(playlistResults: [], trackResults: [:]), cache: MockBrowsingCache())
        var played: [String] = []
        let view = ArtistDetailContent(
            detail: detail,
            browserViewModel: browserViewModel,
            playTrack: { played.append($0) },
            openAlbum: { _ in },
            playAlbumContext: { _ in },
            playback: .nothingPlaying,
            togglePlayPause: {},
            hasPlaybackDevice: true,
            addToQueue: { _ in },
            openArtist: { _ in },
            loadMoreAlbums: {}
        )
        .pinnedItemsStore(pinnedStore())
        ViewTestHost.host(view, size: CGSize(width: 800, height: 700))

        let table = try view.inspect().find(TrackListView<PlaybackValueReader<TrackRowPlaybackMark, TrackListRow>>.self)
            .actualView()
        let actions = try XCTUnwrap(table.rowActions, "the artist page's table has no double-click or song menu")
        let topRow = detail.tracks[0]
        actions.activate(topRow)
        XCTAssertEqual(played, [topRow.playableURI].compactMap { $0 }, "a double-click didn't play the artist's song")
        let tableMenu = try actions.menuItems([topRow]).inspect().find(TrackOpsMenuItems.self).actualView()
        XCTAssertEqual(tableMenu.targets.map(\.id), [topRow.id], "the table's menu isn't for its row")

        let libraryRow = try view.inspect().find(
            TrackListRow.self, where: { try $0.actualView().track.id == detail.libraryTracks[0].id }
        ).actualView()
        XCTAssertTrue(libraryRow.handlesClicks, "a library song lost its own double-click and menu")
        let libraryMenu = try XCTUnwrap(libraryRow.trackOpsMenuItems, "a library song has no song menu")()
        XCTAssertEqual(
            try libraryMenu.inspect().find(TrackOpsMenuItems.self).actualView().targets.map(\.id),
            [detail.libraryTracks[0].id])

        // The library songs are rows of the list, so the arrow keys select them: Return plays the
        // selected one (#887), and a selected top song still comes first.
        let playSelection = try XCTUnwrap(table.playSelection, "the artist page's list has no Return")
        played = []
        playSelection([detail.libraryTracks[0].id])
        XCTAssertEqual(
            played, [detail.libraryTracks[0].playableURI].compactMap { $0 }, "Return didn't play the saved song")
        played = []
        playSelection([detail.libraryTracks[0].id, topRow.id])
        XCTAssertEqual(played, [topRow.playableURI].compactMap { $0 })
    }

    func testNativeTrackListWritesSelectionBinding() throws {
        let track = TrackRowViewModel.numberedTopTracks([
            PlaylistBrowsingTestFixtures.fallbackTrack(
                id: "selectable-track",
                name: "Selectable Track",
                artistId: "artist-1"
            )
        ])[0]
        var selection: Set<String> = []
        let view = TrackListView(
            tracks: [track],
            selection: Binding(
                get: { selection },
                set: { selection = $0 }
            ),
            rowBuilder: { row in
                TrackListRow(
                    trackNumber: row.listPosition,
                    track: row,
                    playURI: { _ in },
                    togglePlayPause: {},
                    isCurrent: false,
                    isPlaying: false,
                    openArtist: { _ in },
                    drawsRowHighlights: false,
                    isKeyboardFocusable: false
                )
            }
        )
        .pinnedItemsStore(pinnedStore())
        let controller = ViewTestHost.host(view, size: CGSize(width: 700, height: 300))
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: { (Self.firstTableView(in: controller.view)?.numberOfRows ?? 0) > 0 }),
            "the track list never showed its row"
        )
        let table = try XCTUnwrap(Self.firstTableView(in: controller.view))
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        table.displayIfNeeded()
        AppKitTestSupport.settle()

        XCTAssertEqual(selection, [track.id])
    }

    func testDetailHeaderPlaybackTargetsCoverPlaylistAlbumLikedSongsAndArtist() {
        let playlist = PlaylistDetailViewModel(
            playlist: PlaylistRowViewModel(
                PlaylistBrowsingTestFixtures.playlist(id: "playlist-1", name: "Playlist")
            ),
            tracks: []
        )
        let playlistTarget = DetailHeaderPlayback.target(for: playlist)
        XCTAssertEqual(playlistTarget, .context(uri: "spotify:playlist:playlist-1", playlistID: "playlist-1"))
        XCTAssertTrue(playlistTarget.isPlayable)

        let album = PlaylistDetailViewModel(
            playlist: PlaylistRowViewModel(
                albumDisplayName: "Album",
                artistsDisplay: "Artist",
                totalTrackCount: 1,
                artworkURL: nil,
                albumID: "album-1"
            ),
            tracks: []
        )
        XCTAssertEqual(
            DetailHeaderPlayback.target(for: album),
            .context(uri: "spotify:album:album-1", playlistID: "album-1")
        )

        let likedTrack = TrackRowViewModel.numberedTopTracks([
            PlaylistBrowsingTestFixtures.fallbackTrack(
                id: "liked-track",
                name: "Liked Track",
                artistId: "artist-1"
            )
        ])
        let likedSongs = PlaylistDetailViewModel(
            playlist: PlaylistRowViewModel(
                likedSongsOwnerDisplay: "You",
                totalTrackCount: 1,
                artworkURL: nil
            ),
            tracks: likedTrack
        )
        let likedSongsTarget = DetailHeaderPlayback.target(for: likedSongs)
        XCTAssertEqual(
            likedSongsTarget,
            .tracks(
                uris: ["spotify:track:liked-track"],
                playlistID: SpotiglassSidebarLibrary.likedSongsVirtualPlaylistID
            )
        )
        XCTAssertTrue(likedSongsTarget.isPlayable)
        XCTAssertFalse(
            DetailHeaderPlayback.target(
                for: PlaylistDetailViewModel(
                    playlist: PlaylistRowViewModel(
                        likedSongsOwnerDisplay: "You",
                        totalTrackCount: 0,
                        artworkURL: nil
                    ),
                    tracks: []
                )
            ).isPlayable
        )

        let artist = ArtistDetailViewModel(
            artist: MusicArtistDetail(
                id: "artist-1",
                name: "Artist",
                imageURL: nil,
                followersTotal: nil,
                genres: [],
                uri: "spotify:artist:artist-1"
            ),
            tracks: [],
            albums: []
        )
        XCTAssertEqual(
            DetailHeaderPlayback.target(for: artist),
            .context(uri: "spotify:artist:artist-1")
        )
    }

    /// With Apple Music on screen after Spotify's player started (#373), Play, Shuffle and a song's
    /// play button must not reach Spotify. They used to flip shuffle on the Spotify account and
    /// send it `spotify:playlist:<Apple Music id>` / `applemusic:song:` URIs it rejects.
    func testAppleMusicSpaceNeverStartsSpotifyPlayback() async {
        let playbackAPI = MockPlaybackAPI()
        let playbackViewModel = PlaybackSessionViewModel(
            provider: SpotifyPlaybackProvider(playbackAPI: playbackAPI, webCommander: MockWebPlaybackCommander()),
            postShuffleSyncDelay: .seconds(60)
        )
        // Spotify's player, started by the Spotify space before switching.
        playbackViewModel.deviceID = "device-1"
        playbackViewModel.hasTransferredPlaybackToCurrentDevice = true
        playbackViewModel.setTransportStateKnown(true)
        // What the window sets while Apple Music is on screen.
        playbackViewModel.refusesNewPlayback = true
        let appleMusicPlaylist = PlaylistDetailViewModel(
            playlist: PlaylistRowViewModel(PlaylistBrowsingTestFixtures.playlist(id: "p.AbCdEf123", name: "Road Trip")),
            tracks: []
        )
        let target = DetailHeaderPlayback.target(for: appleMusicPlaylist)

        await DetailHeaderPlayback.shuffleAndPlay(target: target, using: playbackViewModel)
        await DetailHeaderPlayback.play(target: target, using: playbackViewModel)
        await playbackViewModel.playFromPlaylist(
            clickedURI: "applemusic:song:1", playableURIs: ["applemusic:song:1"], playlistID: "p.AbCdEf123"
        )
        await playbackViewModel.play(uri: "applemusic:song:1")

        XCTAssertEqual(playbackAPI.actions, [])
    }

    func testShuffleHeaderEnablesShuffleBeforePlayingContext() async {
        let playbackAPI = MockPlaybackAPI()
        let playbackViewModel = PlaybackSessionViewModel(
            provider: SpotifyPlaybackProvider(playbackAPI: playbackAPI, webCommander: MockWebPlaybackCommander()),
            postShuffleSyncDelay: .seconds(60)
        )
        playbackViewModel.deviceID = "device-1"
        playbackViewModel.hasTransferredPlaybackToCurrentDevice = true
        playbackViewModel.setTransportStateKnown(true)

        await DetailHeaderPlayback.shuffleAndPlay(
            target: .context(uri: "spotify:playlist:playlist-1"),
            using: playbackViewModel
        )

        XCTAssertEqual(
            playbackAPI.actions.filter {
                $0.hasPrefix("setShuffle:") || $0.hasPrefix("play-context:")
            },
            [
                "setShuffle:device-1:true",
                "play-context:device-1:spotify:playlist:playlist-1",
            ]
        )
    }

    func testLikedSongsHeaderPlaysItsLoadedURIList() async {
        let playbackAPI = MockPlaybackAPI()
        let playbackViewModel = PlaybackSessionViewModel(
            provider: SpotifyPlaybackProvider(playbackAPI: playbackAPI, webCommander: MockWebPlaybackCommander()))
        playbackViewModel.deviceID = "device-1"
        playbackViewModel.hasTransferredPlaybackToCurrentDevice = true

        await DetailHeaderPlayback.play(
            target: .tracks(
                uris: ["spotify:track:first", "spotify:track:second"],
                playlistID: SpotiglassSidebarLibrary.likedSongsVirtualPlaylistID
            ),
            using: playbackViewModel
        )

        XCTAssertEqual(
            playbackAPI.actions,
            ["play-list:device-1:spotify:track:first,spotify:track:second"]
        )
    }

    func testEachDetailHeaderExposesPlayAndShuffleDisabledWithoutDevice() throws {
        let store = pinnedStore()
        let playlist = PlaylistDetailViewModel(
            playlist: PlaylistRowViewModel(
                PlaylistBrowsingTestFixtures.playlist(id: "playlist-1", name: "Playlist")
            ),
            tracks: []
        )
        let album = PlaylistDetailViewModel(
            playlist: PlaylistRowViewModel(
                albumDisplayName: "Album",
                artistsDisplay: "Artist",
                totalTrackCount: 0,
                artworkURL: nil,
                albumID: "album-1"
            ),
            tracks: []
        )
        let likedSongs = PlaylistDetailViewModel(
            playlist: PlaylistRowViewModel(
                likedSongsOwnerDisplay: "You",
                totalTrackCount: 0,
                artworkURL: nil
            ),
            tracks: []
        )
        let artist = ArtistDetailViewModel(
            artist: MusicArtistDetail(
                id: "artist-1",
                name: "Artist",
                imageURL: nil,
                followersTotal: nil,
                genres: [],
                uri: "spotify:artist:artist-1"
            ),
            tracks: [],
            albums: []
        )

        let views: [AnyView] = [
            AnyView(playlistView(detail: playlist).pinnedItemsStore(store)),
            AnyView(playlistView(detail: album).pinnedItemsStore(store)),
            AnyView(playlistView(detail: likedSongs).pinnedItemsStore(store)),
            AnyView(artistView(detail: artist).pinnedItemsStore(store)),
        ]
        for view in views {
            ViewTestHost.tearDownAll()
            ViewTestHost.host(view, size: CGSize(width: 800, height: 500))
            let inspected = try view.inspect()
            XCTAssertTrue(
                try inspected.find(button: SpotiglassL10n.string("playback.play")).isDisabled()
            )
            XCTAssertTrue(
                try inspected.find(button: SpotiglassL10n.string("menu.playback.shuffle")).isDisabled()
            )
        }
    }

    /// The track table handles the double-click and the song menu for all of its rows, and a
    /// new selection builds again only the rows whose selection it changed (#689). Each row used to carry
    /// its own double-click gesture and menu: the gesture took the click from the table, and the
    /// menu was built on every mouse-down. And the selection reached the rows through the list,
    /// so a click on a freshly opened 2,000-song playlist went through all of them.
    func testTheTableDoubleClicksAndOpensTheSongMenuForItsRows() async throws {
        let tracks = TrackRowViewModel.numberedTopTracks(
            (0..<6).map {
                PlaylistBrowsingTestFixtures.fallbackTrack(id: "t\($0)", name: "Track \($0)", artistId: "a")
            })
        final class Record {
            var selection: Set<String> = []
            var activated: [String] = []
            var builds: [String] = []
            var prepared: [String] = []
        }
        let record = Record()
        let view = TrackListSelectionHarness(record: { record.selection = $0 }) { selection in
            TrackListView(
                tracks: tracks,
                selection: selection,
                rowBuilder: { row in
                    record.builds.append(row.id)
                    return TrackListRow(
                        trackNumber: row.listPosition, track: row, playURI: { _ in }, togglePlayPause: {},
                        isCurrent: false, isPlaying: false, openArtist: { _ in },
                        drawsRowHighlights: false, isKeyboardFocusable: false, handlesClicks: false
                    )
                },
                rowActions: TrackListRowActions(
                    invocation: { .play(uri: $0.id) },
                    playURI: { record.activated.append($0) },
                    togglePlayPause: {},
                    menuItems: { targets in AnyView(Button("Rows \(targets.map(\.id).joined(separator: ","))") {}) },
                    prepareMenus: { record.prepared += $0.map(\.id) }
                ),
                rowContentKey: AnyHashable("list")
            )
        }
        .pinnedItemsStore(pinnedStore())
        let controller = ViewTestHost.host(view, size: CGSize(width: 700, height: 400), takesClicks: true)
        let window = try XCTUnwrap(controller.view.window)
        // Hosting sizes the window to the list, which wants next to no room.
        window.setContentSize(NSSize(width: 700, height: 400))
        window.orderFrontRegardless()
        var found: NSTableView?
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: {
                found = Self.firstTableView(in: controller.view)
                return found.map { $0.numberOfRows == tracks.count && $0.visibleRect.height > 0 } ?? false
            }), "the table never showed the songs")
        let table = try XCTUnwrap(found)
        await AppKitTestSupport.settle()
        XCTAssertGreaterThan(
            table.visibleRect.height, table.rect(ofRow: tracks.count - 1).maxY - 1, "not every row is on screen")
        let row = { (id: String) in try XCTUnwrap(tracks.firstIndex { $0.id == id }) }
        // What a menu shows from the network (whether a song is liked) is asked for as its row comes
        // on screen: built when it opens, a menu showed "Add to Liked Songs" greyed out the first time.
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: { Set(record.prepared) == Set(tracks.map(\.id)) }),
            "the menus of the rows on screen weren't prepared: \(record.prepared)"
        )

        /// A click as a mouse makes it: the button goes down and up before the app handles either,
        /// so the table, which waits for the mouse-up on a mouse-down (it may be a drag), finds it.
        func click(_ index: Int, clickCount: Int) {
            let rect = table.rect(ofRow: index)
            let point = table.convert(NSPoint(x: rect.minX + rect.width * 0.4, y: rect.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard
                    let event = NSEvent.mouseEvent(
                        with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clickCount,
                        pressure: type == .leftMouseUp ? 0 : 1
                    )
                else { return XCTFail("no \(type) event") }
                NSApp.postEvent(event, atStart: false)
            }
            while let next = NSApp.nextEvent(matching: .any, until: Date(), inMode: .default, dequeue: true) {
                NSApp.sendEvent(next)
            }
        }
        func doubleClick(_ index: Int) {
            click(index, clickCount: 1)
            click(index, clickCount: 2)
            AppKitTestSupport.settle()
        }
        func select(_ ids: Set<String>) throws {
            table.selectRowIndexes(IndexSet(try ids.map { try row($0) }), byExtendingSelection: false)
            XCTAssertTrue(
                AppKitTestSupport.pumpRunLoop(until: { record.selection == ids }),
                "the selection never reached the binding")
        }
        /// The titles of the menu a right-click on `index` opens.
        func menuTitles(_ index: Int) throws -> [String] {
            let rect = table.rect(ofRow: index)
            let point = table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
            let event = try XCTUnwrap(
                NSEvent.mouseEvent(
                    with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                ))
            var view = window.contentView?.hitTest(point)
            while let current = view {
                if let menu = current.menu(for: event) {
                    menu.delegate?.menuNeedsUpdate?(menu)
                    return menu.items.map(\.title)
                }
                view = current.superview
            }
            return []
        }

        // A selection change as the table makes it on a click (the clicks themselves are in
        // LongListScrollCostTests, on the real playlist page).
        try select(["t1"])
        XCTAssertTrue(window.firstResponder === table, "a new selection left the table without the keyboard")
        await AppKitTestSupport.settle()
        record.builds = []
        ViewBodyTally.counts = [:]
        try select(["t2"])
        // Only the selection look of the two rows changes: the rail leaves the one and comes to the
        // other. Building the rows again for it made ↓ after a range of songs slow (#837).
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: {
                ViewBodyTally.counts?["TrackRowSelectionLook:t1:not selected"] != nil
                    && ViewBodyTally.counts?["TrackRowSelectionLook:t2:selected"] != nil
            }),
            "the selection looks of the rows the selection changed didn't follow it: \(ViewBodyTally.counts ?? [:])"
        )
        await AppKitTestSupport.settle()
        XCTAssertEqual(record.builds, [], "a selection change built rows again")
        XCTAssertNil(ViewBodyTally.counts?["TrackListRow:t1"], "a selection change ran the row it left")
        XCTAssertNil(ViewBodyTally.counts?["TrackListRow:t2"], "a selection change ran the row it selected")
        ViewBodyTally.counts = nil
        // That the list of rows itself isn't built again on a selection is checked on the real
        // playlist page, for every click (LongListScrollCostTests): this small host sometimes draws
        // all its rows again depending on what ran before it.

        // The keyboard leaves through AppKit, which SwiftUI's own focus state didn't notice: it still
        // said the table had it, and the next selection never gave it back.
        window.makeFirstResponder(nil)
        try select(["t3"])
        XCTAssertTrue(window.firstResponder === table, "the table didn't get the keyboard back")
        // A click on the row that is selected already changes no selection; it gives the table the
        // keyboard back all the same.
        window.makeFirstResponder(nil)
        click(try row("t3"), clickCount: 1)
        let refocused = await AppKitTestSupport.settle(until: { window.firstResponder === table })
        XCTAssertTrue(refocused, "a click on the selected row left the table without the keyboard")

        // A double-click on a selected row plays it. The first click of the two selects the row; a
        // posted click doesn't always get that far in a test (GitHub's runners don't hand it to the
        // window at all), so the row is selected first. The table watches the mouse-downs as they
        // go by and leaves them alone: SwiftUI's own double-click held each one back until its
        // mouse-up, and the table then waited for a mouse-up that had already come (#689).
        try select(["t4"])
        doubleClick(try row("t4"))
        XCTAssertEqual(record.activated, ["t4"], "a double-click didn't play its row once")
        // Not through something lying over the table, such as a banner or a toast over that row.
        let contentView = try XCTUnwrap(window.contentView)
        let cover = NSView(frame: table.convert(table.rect(ofRow: try row("t4")), to: contentView))
        contentView.addSubview(cover)
        record.activated = []
        doubleClick(try row("t4"))
        cover.removeFromSuperview()
        XCTAssertEqual(record.activated, [], "a double-click on a view over the table played the row under it")

        // A right-click on a row of a selection acts on the selection, anywhere else on that row.
        try select(["t1", "t3"])
        XCTAssertTrue(
            try menuTitles(try row("t3")).contains("Rows t1,t3"), "the menu on a selected row isn't for the selection")
        XCTAssertTrue(try menuTitles(try row("t5")).contains("Rows t5"), "the menu on another row isn't for that row")
        XCTAssertTrue(
            try menuTitles(try row("t5")).contains(SpotiglassL10n.string("browser.track.play")), "the menu has no Play")
    }

    /// A shift-click on an artist's name in a song row opens the artist, and one on the row's play
    /// button plays the song, as a click on those buttons always did, and a click on them doesn't
    /// move where the next shift-click starts (#719). The list catches shift-clicks before the
    /// table sees them (#694) and looked only at the row.
    func testAShiftClickOnAnArtistInASongRowOpensTheArtist() async throws {
        let tracks = TrackRowViewModel.numberedTopTracks(
            (0..<6).map {
                PlaylistBrowsingTestFixtures.fallbackTrack(id: "t\($0)", name: "Track \($0)", artistId: "a\($0)")
            })
        final class Record {
            var selection: Set<String> = []
            var openedArtists: [String] = []
            var played: [String] = []
        }
        let record = Record()
        let view = TrackListSelectionHarness(record: { record.selection = $0 }) { selection in
            TrackListView(
                tracks: tracks,
                selection: selection,
                rowBuilder: { row in
                    TrackListRow(
                        trackNumber: row.listPosition, track: row, playURI: { record.played.append($0) },
                        togglePlayPause: {}, isCurrent: false, isPlaying: false,
                        openArtist: { record.openedArtists.append($0.id) },
                        drawsRowHighlights: false, isKeyboardFocusable: false, handlesClicks: false,
                        // As with the pointer on the rows the test clicks: hover follows the real
                        // pointer, and a row's play button and artist links show only under it.
                        showsHoverControls: ["t2", "t3", "t4"].contains(row.id)
                    )
                },
                rowActions: TrackListRowActions(
                    invocation: { .play(uri: $0.id) }, playURI: { _ in }, togglePlayPause: {},
                    menuItems: { _ in AnyView(EmptyView()) }
                ),
                rowContentKey: AnyHashable("list")
            )
        }
        .pinnedItemsStore(pinnedStore())
        let controller = ViewTestHost.host(view, size: CGSize(width: 700, height: 400), takesClicks: true)
        let window = try XCTUnwrap(controller.view.window)
        window.setContentSize(NSSize(width: 700, height: 400))
        window.orderFrontRegardless()
        var found: NSTableView?
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: {
                found = Self.firstTableView(in: controller.view)
                return found.map { $0.numberOfRows == tracks.count && $0.visibleRect.height > 0 } ?? false
            }), "the table never showed the songs")
        let table = try XCTUnwrap(found)
        await AppKitTestSupport.settle()

        func markers(in view: NSView) -> [NSView] {
            (view is TrackRowButtonArea.Marker ? [view] : []) + view.subviews.flatMap { markers(in: $0) }
        }
        /// The middle of the button `which` buttons from the left in row `index`, in the window: the
        /// artist's name, or the play button where it shows.
        func buttonPoint(_ index: Int, _ which: Int = 0) throws -> NSPoint {
            let rowView = try XCTUnwrap(
                table.rowView(atRow: index, makeIfNecessary: false), "row \(index) isn't on screen")
            let frames = markers(in: rowView).map { $0.convert($0.bounds, to: nil) }.sorted { $0.minX < $1.minX }
            XCTAssertGreaterThan(frames.count, which, "row \(index) carries \(frames.count) button areas")
            let frame = try XCTUnwrap(frames.dropFirst(which).first)
            XCTAssertGreaterThan(frame.width, 0, "row \(index)'s button area is empty")
            return NSPoint(x: frame.midX, y: frame.midY)
        }
        /// The artist's name: right of the row's play button.
        func artistPoint(_ index: Int) throws -> NSPoint { try buttonPoint(index, 1) }
        func titlePoint(_ index: Int) -> NSPoint {
            let rect = table.rect(ofRow: index)
            return table.convert(NSPoint(x: rect.minX + rect.width * 0.4, y: rect.minY + rect.height * 0.3), to: nil)
        }
        /// A click as a mouse makes it, posted and handed out by the app's event loop.
        func click(at point: NSPoint, modifiers: NSEvent.ModifierFlags = []) {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard
                    let event = NSEvent.mouseEvent(
                        with: type, location: point, modifierFlags: modifiers,
                        timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                        pressure: type == .leftMouseUp ? 0 : 1
                    )
                else { return XCTFail("no \(type) event") }
                NSApp.postEvent(event, atStart: false)
            }
            while let next = NSApp.nextEvent(matching: .any, until: Date(), inMode: .default, dequeue: true) {
                NSApp.sendEvent(next)
            }
            AppKitTestSupport.settle()
        }
        // Posted clicks reach the rows' own buttons only where they reach the window's views at all
        // (not on GitHub's runners, see LongListScrollCostTests).
        let postedClicksReachViews = ProcessInfo.processInfo.environment["WAX_POSTED_CLICKS_DONT_SELECT"] != "1"

        // t1 selected: shift-clicks start there.
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        XCTAssertTrue(AppKitTestSupport.pumpRunLoop(until: { record.selection == ["t1"] }))

        // A shift-click on t4's artist opens the artist and selects no range.
        click(at: try artistPoint(4), modifiers: .shift)
        XCTAssertEqual(record.selection, ["t1"], "a shift-click on an artist's name selected a range")
        if postedClicksReachViews {
            XCTAssertEqual(record.openedArtists, ["a4"], "a shift-click on an artist's name didn't open the artist")
        }

        // A plain click on t3's artist doesn't move where the next shift-click starts.
        click(at: try artistPoint(3))
        XCTAssertEqual(record.selection, ["t1"], "a click on an artist's name changed the selection")
        if postedClicksReachViews {
            XCTAssertEqual(record.openedArtists, ["a4", "a3"], "a click on an artist's name didn't open the artist")
        }

        // t2's play button: a shift-click and a click play the song, as before #710, and neither
        // selects a range nor moves where a shift-click starts.
        let playPoint = try buttonPoint(2)
        XCTAssertLessThan(playPoint.x, try buttonPoint(2, 1).x, "t2's play button isn't left of its artist")
        let uri = try XCTUnwrap(tracks[2].playableURI)
        click(at: playPoint, modifiers: .shift)
        XCTAssertEqual(record.selection, ["t1"], "a shift-click on the play button selected a range")
        if postedClicksReachViews {
            XCTAssertEqual(record.played, [uri], "a shift-click on the play button didn't play the song")
        }
        click(at: playPoint)
        XCTAssertEqual(record.selection, ["t1"], "a click on the play button changed the selection")
        if postedClicksReachViews {
            XCTAssertEqual(record.played, [uri, uri], "a click on the play button didn't play the song")
        }

        // A shift-click elsewhere on a row still selects the range, from t1.
        click(at: titlePoint(5), modifiers: .shift)
        XCTAssertEqual(
            record.selection, ["t1", "t2", "t3", "t4", "t5"],
            "a shift-click on a row after a click on an artist didn't select from the last clicked song")
    }

    /// A right-click on a selection that reaches past the screen acts on every selected song, not
    /// only on the selected rows the table has on screen (#902). SwiftUI hands the menu just the
    /// rows it realized: selecting all 150 songs of a playlist and adding them to another one added
    /// the 14 on screen and said it had added them.
    func testTheSongMenuOfASelectionPastTheScreenActsOnEverySelectedSong() async throws {
        let tracks = TrackRowViewModel.numberedTopTracks(
            (0..<150).map {
                PlaylistBrowsingTestFixtures.fallbackTrack(id: "t\($0)", name: "Track \($0)", artistId: "a")
            })
        final class Record { var selection: Set<String> = [] }
        let record = Record()
        let view = TrackListSelectionHarness(record: { record.selection = $0 }) { selection in
            TrackListView(
                tracks: tracks,
                selection: selection,
                rowBuilder: { row in
                    TrackListRow(
                        trackNumber: row.listPosition, track: row, playURI: { _ in }, togglePlayPause: {},
                        isCurrent: false, isPlaying: false, openArtist: { _ in },
                        drawsRowHighlights: false, isKeyboardFocusable: false, handlesClicks: false
                    )
                },
                rowActions: TrackListRowActions(
                    invocation: { .play(uri: $0.id) },
                    playURI: { _ in },
                    togglePlayPause: {},
                    menuItems: { targets in AnyView(Button("Rows \(targets.map(\.id).joined(separator: ","))") {}) }
                ),
                rowContentKey: AnyHashable("list")
            )
        }
        .pinnedItemsStore(pinnedStore())
        let controller = ViewTestHost.host(view, size: CGSize(width: 700, height: 300), takesClicks: true)
        let window = try XCTUnwrap(controller.view.window)
        window.setContentSize(NSSize(width: 700, height: 300))
        window.orderFrontRegardless()
        var found: NSTableView?
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: {
                found = Self.firstTableView(in: controller.view)
                return found.map { $0.numberOfRows == tracks.count && $0.visibleRect.height > 0 } ?? false
            }), "the table never showed the songs")
        let table = try XCTUnwrap(found)
        await AppKitTestSupport.settle()
        XCTAssertLessThan(
            table.rows(in: table.visibleRect).length, tracks.count / 2, "most songs are on screen, nothing to test")

        // Select every song with ⌘A, as someone does: it sets the selection itself rather than
        // through the table, which would build all 150 rows, so the table marks only the rows it has
        // built, and those were all SwiftUI handed the menu.
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: { record.selection == ["t0"] && window.firstResponder === table }),
            "the first song never got selected")
        let commandA = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: "a", charactersIgnoringModifiers: "a",
                isARepeat: false, keyCode: 0
            ))
        NSApp.postEvent(commandA, atStart: false)
        while let next = NSApp.nextEvent(matching: .any, until: Date(), inMode: .default, dequeue: true) {
            NSApp.sendEvent(next)
        }
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: { record.selection.count == tracks.count }),
            "⌘A didn't select every song: \(record.selection.count)")
        await AppKitTestSupport.settle()
        XCTAssertLessThan(table.selectedRowIndexes.count, tracks.count, "the table marked every row, nothing to test")

        let everySong = "Rows " + tracks.map(\.id).joined(separator: ",")
        for index in [0, table.rows(in: table.visibleRect).location + 1] {
            let rect = table.rect(ofRow: index)
            let point = table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
            let event = try XCTUnwrap(
                NSEvent.mouseEvent(
                    with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                ))
            var titles: [String] = []
            var hit = window.contentView?.hitTest(point)
            while let current = hit {
                if let menu = current.menu(for: event) {
                    menu.delegate?.menuNeedsUpdate?(menu)
                    titles = menu.items.map(\.title)
                    break
                }
                hit = current.superview
            }
            let rows = titles.first { $0.hasPrefix("Rows ") } ?? "no menu"
            XCTAssertEqual(
                rows, everySong,
                "the menu on row \(index) acts on \(rows.split(separator: ",").count) of \(tracks.count) selected songs"
            )
        }
    }

    /// Which rows a menu acts on, from the ids SwiftUI hands it (#902).
    func testMenuTargetsWidenToTheWholeSelectionOnlyFromASelectedRow() {
        let tracks = TrackRowViewModel.numberedTopTracks(
            (0..<5).map {
                PlaylistBrowsingTestFixtures.fallbackTrack(id: "t\($0)", name: "Track \($0)", artistId: "a")
            })
        let selection: Set<String> = ["t0", "t2", "t4"]
        func ids(_ handed: Set<String>) -> [String] {
            TrackListRowActions.menuTargets(handed: handed, selection: selection, tracks: tracks).map(\.id)
        }
        // The selected rows on screen stand for the whole selection, in list order.
        XCTAssertEqual(ids(["t2"]), ["t0", "t2", "t4"])
        XCTAssertEqual(ids(["t2", "t4"]), ["t0", "t2", "t4"])
        // A row outside the selection is a menu for that row alone.
        XCTAssertEqual(ids(["t1"]), ["t1"])
        XCTAssertEqual(ids([]), [])
    }

    /// VoiceOver opens a song's menu with VO-Shift-M, which is the row's show-menu action. A song
    /// row in a playlist, on an artist page and in Home's top tracks offers it, the way its
    /// right-click menu is there for the mouse (#729).
    func testSongRowsInEveryTrackListOfferVoiceOversShowMenuAction() throws {
        let fixture = PlaylistBrowsingTestFixtures.fallbackTrack(
            id: "menu-track", name: "Menu Reach Song", artistId: "artist-1")
        let artist = MusicArtistDetail(
            id: "artist-1", name: "Artist", imageURL: nil, followersTotal: nil, genres: [],
            uri: "spotify:artist:artist-1")
        let homeBrowser = browserViewModel()
        homeBrowser.homeTopTracks = .loaded(TrackRowViewModel.numberedTopTracks([fixture]))
        let playback = PlaybackSessionViewModel(
            provider: SpotifyPlaybackProvider(playbackAPI: MockPlaybackAPI(), webCommander: MockWebPlaybackCommander()))
        let surfaces: [(String, AnyView)] = [
            (
                "playlist",
                AnyView(
                    playlistView(
                        detail: PlaylistDetailViewModel(
                            playlist: PlaylistRowViewModel(
                                PlaylistBrowsingTestFixtures.playlist(id: "playlist-1", name: "Playlist")),
                            tracks: TrackRowViewModel.numberedTopTracks([fixture])
                        )))
            ),
            (
                "artist",
                AnyView(artistView(detail: ArtistDetailViewModel(artist: artist, tracks: [fixture], albums: [])))
            ),
            (
                "Home",
                AnyView(
                    HomeView(
                        viewModel: homeBrowser, playbackViewModel: playback,
                        queueViewModel: QueueViewModel(provider: playback.provider, playbackSession: playback),
                        hasPlaybackDevice: true))
            ),
        ]
        let application = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        guard AppKitTestSupport.axAttribute(application, kAXWindowsAttribute) != nil else {
            throw XCTSkip("The test host has no accessibility tree in this environment.")
        }

        for (surface, view) in surfaces {
            let controller = ViewTestHost.host(
                view.pinnedItemsStore(pinnedStore()), size: CGSize(width: 900, height: 700))
            let window = try XCTUnwrap(controller.view.window)
            defer { AppKitTestSupport.closeWindowSafely(window) }
            window.title = "AXTestSongMenu-\(surface)"
            window.makeKeyAndOrderFront(nil)
            var row: AXUIElement?
            XCTAssertTrue(
                AppKitTestSupport.pumpRunLoop(until: {
                    row = Self.songRowElement(titled: "Menu Reach Song", inWindowTitled: window.title)
                    return row != nil
                }),
                "the \(surface) song row never reached the accessibility tree"
            )
            guard let row else { continue }
            var names: CFArray?
            XCTAssertEqual(AXUIElementCopyActionNames(row, &names), .success, surface)
            let actions = (names as? [String]) ?? []
            XCTAssertTrue(
                actions.contains(kAXShowMenuAction),
                "the \(surface) song row offers \(actions), without VoiceOver's show-menu action"
            )
        }
    }

    /// Without the pointer on a row its artist names are plain text (#910), and VoiceOver still
    /// opens each artist from it: the row's element offers one action per artist, named after
    /// them, and each opens its own artist.
    func testASongRowNobodyPointsAtStillOpensEachArtistForVoiceOver() throws {
        let application = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        guard AppKitTestSupport.axAttribute(application, kAXWindowsAttribute) != nil else {
            throw XCTSkip("The test host has no accessibility tree in this environment.")
        }
        let track = MusicTrack(
            id: "duo", name: "Two Artists Song", artists: ["Bonobo", "Tycho"],
            artistRefs: [
                MusicArtistRef(id: "artist-bonobo", name: "Bonobo"),
                MusicArtistRef(id: "artist-tycho", name: "Tycho"),
            ],
            albumArtworkURL: nil, durationMilliseconds: 237_000, isExplicit: false, isPlayable: true,
            linkedFromID: nil, uri: "spotify:track:duo")
        var opened: [String] = []
        let row = TrackListRow(
            trackNumber: 1, track: TrackRowViewModel.numberedTopTracks([track])[0], playURI: { _ in },
            togglePlayPause: {}, isCurrent: false, isPlaying: false, openArtist: { opened.append($0.id) })
        let controller = ViewTestHost.host(row.pinnedItemsStore(pinnedStore()), size: CGSize(width: 520, height: 60))
        let window = try XCTUnwrap(controller.view.window)
        defer { AppKitTestSupport.closeWindowSafely(window) }
        window.title = "AXTestArtistActions"
        window.makeKeyAndOrderFront(nil)
        var element: AXUIElement?
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: {
                element = Self.songRowElementWithActions(titled: "Two Artists Song", inWindowTitled: window.title)
                return element != nil
            }),
            "the song row never reached the accessibility tree")
        let rowElement = try XCTUnwrap(element)
        var names: CFArray?
        XCTAssertEqual(AXUIElementCopyActionNames(rowElement, &names), .success)
        let actions = (names as? [String]) ?? []
        for artist in ["Tycho", "Bonobo"] {
            // A custom action's name is "Name:<its name>" followed by its target on further lines.
            let action = try XCTUnwrap(
                actions.first {
                    $0.split(separator: "\n").first?.caseInsensitiveCompare("Name:\(artist)") == .orderedSame
                },
                "the row offers \(actions), without an action for \(artist)")
            XCTAssertEqual(AXUIElementPerformAction(rowElement, action as CFString), .success, artist)
        }
        XCTAssertTrue(
            AppKitTestSupport.pumpRunLoop(until: { opened.count == 2 }), "VoiceOver's artist actions opened \(opened)")
        XCTAssertEqual(opened, ["artist-tycho", "artist-bonobo"])
    }

    /// The song's own element, found by any action rather than by press: a row whose artist
    /// actions went missing still offers Play, so the test can say what it lacks.
    private static func songRowElementWithActions(titled title: String, inWindowTitled windowTitle: String)
        -> AXUIElement?
    {
        let application = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        guard
            let windows = AppKitTestSupport.axAttribute(application, kAXWindowsAttribute) as? [AXUIElement],
            let window = windows.first(where: {
                AppKitTestSupport.axAttribute($0, kAXTitleAttribute) as? String == windowTitle
            })
        else { return nil }
        func find(_ element: AXUIElement) -> AXUIElement? {
            let description = AppKitTestSupport.axAttribute(element, kAXDescriptionAttribute) as? String ?? ""
            var names: CFArray?
            if description.contains(title), AXUIElementCopyActionNames(element, &names) == .success,
                !((names as? [String]) ?? []).isEmpty
            {
                return element
            }
            for child in AppKitTestSupport.axAttribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                if let found = find(child) { return found }
            }
            return nil
        }
        return find(window)
    }

    /// The song's own element: the first one, top down, that can be pressed and whose description
    /// names the song. That is the row VoiceOver reads, since the row combines its children into
    /// one element; a plain label with the same text can't be pressed, so it is never taken instead.
    private static func songRowElement(titled title: String, inWindowTitled windowTitle: String) -> AXUIElement? {
        let application = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        guard
            let windows = AppKitTestSupport.axAttribute(application, kAXWindowsAttribute) as? [AXUIElement],
            let window = windows.first(where: {
                AppKitTestSupport.axAttribute($0, kAXTitleAttribute) as? String == windowTitle
            })
        else { return nil }
        func find(_ element: AXUIElement) -> AXUIElement? {
            let description = AppKitTestSupport.axAttribute(element, kAXDescriptionAttribute) as? String ?? ""
            var names: CFArray?
            if description.contains(title), AXUIElementCopyActionNames(element, &names) == .success,
                ((names as? [String]) ?? []).contains(kAXPressAction)
            {
                return element
            }
            for child in AppKitTestSupport.axAttribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                if let found = find(child) { return found }
            }
            return nil
        }
        return find(window)
    }

    private static func firstTableView(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        for subview in view.subviews {
            if let found = firstTableView(in: subview) { return found }
        }
        return nil
    }

    private func pinnedStore() -> PinnedItemsStore {
        let store = PinnedItemsStore(cache: InMemoryPinnedItemsCache())
        store.bind(userID: "detail-surface-tests")
        return store
    }

    private func browserViewModel() -> PlaylistBrowserViewModel {
        PlaylistBrowserViewModel(
            api: MockBrowsingAPI(playlistResults: [], trackResults: [:]),
            cache: MockBrowsingCache()
        )
    }

    private func playlistView(detail: PlaylistDetailViewModel) -> PlaylistDetailContent {
        PlaylistDetailContent(
            detail: detail,
            playURI: { _ in },
            playback: .nothingPlaying,
            togglePlayPause: {},
            hasPlaybackDevice: false,
            addToQueue: { _ in },
            openArtist: { _ in },
            browserViewModel: browserViewModel()
        )
    }

    private func artistView(detail: ArtistDetailViewModel) -> ArtistDetailContent {
        ArtistDetailContent(
            detail: detail,
            browserViewModel: browserViewModel(),
            playTrack: { _ in },
            openAlbum: { _ in },
            playAlbumContext: { _ in },
            playback: .nothingPlaying,
            togglePlayPause: {},
            hasPlaybackDevice: false,
            addToQueue: { _ in },
            openArtist: { _ in },
            loadMoreAlbums: {}
        )
    }
}

/// A selection kept in view state, as the app's lists keep theirs, reported to the test.
private struct TrackListSelectionHarness<Content: View>: View {
    let record: (Set<String>) -> Void
    @ViewBuilder let content: (Binding<Set<String>>) -> Content
    @State private var selection: Set<String> = []

    var body: some View {
        content($selection)
            .onChange(of: selection) { record(selection) }
    }
}
