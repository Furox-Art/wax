import CryptoKit
import Foundation
import MusicKit

/// Items from one catalog or library search, in MusicKit's own types.
struct AppleMusicSearchItems {
    var songs: [Song] = []
    var albums: [Album] = []
    var artists: [Artist] = []
    var playlists: [Playlist] = []
    /// Which types the service reported more results for after this page. Each Search tab
    /// pages one type, so one shared flag would keep Load More on a tab that has run out.
    var moreSongs = false
    var moreAlbums = false
    var moreArtists = false
    var morePlaylists = false

    /// Every type reports more (tests and simple fixtures).
    var hasMore: Bool {
        get { moreSongs || moreAlbums || moreArtists || morePlaylists }
        set { (moreSongs, moreAlbums, moreArtists, morePlaylists) = (newValue, newValue, newValue, newValue) }
    }

    init(
        songs: [Song] = [],
        albums: [Album] = [],
        artists: [Artist] = [],
        playlists: [Playlist] = [],
        hasMore: Bool = false
    ) {
        self.songs = songs
        self.albums = albums
        self.artists = artists
        self.playlists = playlists
        self.hasMore = hasMore
    }
}

/// The MusicKit requests the Apple Music provider needs, as one seam.
///
/// `MusicKitContentSource` is the live implementation. It only runs MusicKit requests and
/// returns MusicKit items; everything the browser sees is mapped in `AppleMusicBrowsingProvider`
/// and `AppleMusicItemMapping`, which tests drive with items decoded from Apple Music API JSON.
///
/// IDs are MusicKit item IDs. Lookups accept both library IDs (from the user's library) and
/// catalog IDs (from search and recommendations).
protocol AppleMusicContentSource: Sendable {
    /// One page of the user's library playlists, in the library's own order.
    func libraryPlaylists(limit: Int, offset: Int) async throws -> [Playlist]
    /// The tracks of each of these library playlists, keyed by playlist ID, read in one go to
    /// count them. Playlists the library returns no tracks for are left out, so an unknown count
    /// never reads as zero.
    func libraryPlaylistTracks(playlistIDs: [String]) async throws -> [String: [Track]]
    /// The tracks of one playlist, or `nil` when no playlist has that ID.
    func playlistTracks(playlistID: String, limit: Int) async throws -> [Track]?
    /// One playlist of the user's library without its tracks, or `nil` when the library lists
    /// none with that ID. Cheap next to reading the tracks: it tells whether the playlist changed
    /// since its tracks were last read (`lastModifiedDate`).
    func libraryPlaylist(id: String) async throws -> Playlist?
    /// The songs MusicKit lists as the user's library, most recently added first. Songs that are
    /// only in a playlist come with them (#401); `isInLibrary` tells them apart.
    func librarySongs(limit: Int, offset: Int) async throws -> [Song]
    /// Whether a song from `librarySongs` is really in the library: only a library song has the
    /// date it was added. Separate because MusicKit can't decode that date from JSON.
    func isInLibrary(_ song: Song) -> Bool
    func recentlyPlayedSongs(limit: Int) async throws -> [Song]
    /// Playlists from the user's personal recommendations, in Apple's order.
    func recommendedPlaylists() async throws -> [Playlist]
    /// One album with its tracks loaded: the catalog's for a catalog ID, the library's for a
    /// library ID. A library request finds a saved album under its catalog ID too, so asking the
    /// library first gave a catalog ID the saved part of the album only (#658).
    func album(id: String) async throws -> Album?
    /// One artist with its albums loaded, from the catalog or the library as `album(id:)`.
    func artist(id: String) async throws -> Artist?
    /// The saved copy of an album, with its tracks: under its library ID or its catalog ID.
    func libraryAlbum(id: String) async throws -> Album?
    /// The saved copy of an artist, with their albums: under its library ID or its catalog ID.
    func libraryArtist(id: String) async throws -> Artist?
    /// Catalog songs with their artists and albums, to find a saved item's catalog copy.
    func catalogSongs(ids: [String]) async throws -> [Song]
    /// Every track of an album from `album(id:)`, following MusicKit's batches up to `limit`.
    func tracks(of album: Album, limit: Int) async throws -> [Track]
    /// Every album of an artist from `artist(id:)`, following MusicKit's batches up to `limit`.
    func albums(of artist: Artist, limit: Int) async throws -> [Album]
    func artistTopSongs(artistID: String) async throws -> [Song]
    func catalogSearch(term: String, limit: Int, offset: Int) async throws -> AppleMusicSearchItems
    /// The catalog's rating of each of these catalog songs, `true` for explicit (#518).
    /// The catalog's rating and cover of each of these catalog songs (#518, #737).
    func catalogSongReleases(catalogIDs: [String]) async throws -> [String: AppleMusicCatalogRelease]
    /// The catalog's rating of each of these catalog albums, `true` for explicit (#580).
    func catalogAlbumRatings(catalogIDs: [String]) async throws -> [String: Bool]
    func librarySearch(term: String, limit: Int) async throws -> AppleMusicSearchItems
    /// Two-letter storefront country code, e.g. `ch`.
    func storefrontCountryCode() async throws -> String
    /// Whether the user's iCloud Music Library on Apple's servers holds any item of this part.
    /// Right after a sign-in it does well before the library on this Mac does (#654).
    func cloudLibraryHasItems(_ part: MusicLibraryPart) async throws -> Bool
    /// Whether Sync Library is on in Music › Settings › General, so the iCloud Music Library
    /// comes to this Mac (#661).
    func syncsLibraryToThisMac() async throws -> Bool
}

extension AppleMusicContentSource {
    func cloudLibraryHasItems(_ part: MusicLibraryPart) async throws -> Bool { false }
    func syncsLibraryToThisMac() async throws -> Bool { true }
}

/// The fields of a MusicKit request error that say what failed, without its request or response.
/// MusicKit gives `MusicDataRequest.Error` no public initializer, so tests stand in for it here.
protocol MusicRequestErrorFields: Error {
    var status: Int { get }
    var code: Int { get }
    var id: String { get }
    var title: String { get }
    var detailText: String { get }
}

extension MusicDataRequest.Error: MusicRequestErrorFields {}

/// Live MusicKit requests. Library reads use `MusicLibraryRequest` (read-only on macOS),
/// catalog reads `MusicCatalogResourceRequest` / `MusicCatalogSearchRequest`.
struct MusicKitContentSource: AppleMusicContentSource {
    /// MusicKit caps a catalog search page at 25 items per type.
    static let catalogSearchPageLimit = 25

    /// Every read goes into the call log (#734): when it starts, how long it took, and MusicKit's
    /// whole error when it fails. A read made inside another one gets its own lines.
    static func logged<T>(_ read: @autoclosure () -> String, _ body: () async throws -> T) async throws -> T {
        try await CallLog.run(.musicKit, read(), describe: describe, body)
    }

    /// MusicKit's error for the log: a `MusicDataRequest.Error` prints its whole response with
    /// the request's headers, so its fields go in one by one instead.
    static func describe(_ error: Error) -> String {
        if let dataError = error as? MusicRequestErrorFields {
            return "MusicDataRequest.Error HTTP \(dataError.status) code \(dataError.code) id \(dataError.id): "
                + "\(dataError.title); \(dataError.detailText)"
        }
        return SpotiglassLog.describe(error)
    }

    func libraryPlaylists(limit: Int, offset: Int) async throws -> [Playlist] {
        try await Self.logged("library playlists read (offset \(offset))") { () async throws -> [Playlist] in
            var request = MusicLibraryRequest<Playlist>()
            request.limit = limit
            request.offset = offset
            // No `sort(by:)`: on macOS MusicKit's library backend aborts the process on sort
            // descriptors it does not support (seen on macOS 27 with `lastPlayedDate`).
            return Array(try await request.response().items)
        }
    }

    func libraryPlaylistTracks(playlistIDs: [String]) async throws -> [String: [Track]] {
        try await Self.logged("library playlist tracks read (\(playlistIDs.count) playlists)") {
            () async throws -> [String: [Track]] in
            guard !playlistIDs.isEmpty else { return [:] }
            // One local library query for the whole batch: each playlist comes back as a section
            // holding its tracks, which follow MusicKit's batches like every other read here, up to
            // the same bound as opening the playlist.
            var request = MusicLibrarySectionedRequest<Playlist, Track>()
            request.filterSections(matching: \.id, memberOf: playlistIDs.map { MusicItemID($0) })
            let sections = try await request.response().sections
            var tracks: [String: [Track]] = [:]
            for section in sections where !section.items.isEmpty {
                tracks[section.id.rawValue] = try await Self.collect(
                    section.items, limit: Self.maxCountedPlaylistTracks)
            }
            return tracks
        }
    }

    func libraryPlaylist(id: String) async throws -> Playlist? {
        try await Self.logged("library playlist lookup") { () async throws -> Playlist? in
            var request = MusicLibraryRequest<Playlist>()
            request.filter(matching: \.id, equalTo: MusicItemID(id))
            return try await request.response().items.first
        }
    }

    func playlistTracks(playlistID: String, limit: Int) async throws -> [Track]? {
        try await Self.logged("playlist tracks read") { () async throws -> [Track]? in
            let id = MusicItemID(playlistID)
            if let libraryPlaylist = try await libraryPlaylist(id: playlistID) {
                let detailed = try await libraryPlaylist.with([.tracks])
                return try await Self.collect(detailed.tracks, limit: limit)
            }
            if Self.isLibraryPlaylistID(playlistID) {
                // A library playlist this Mac doesn't list yet (created moments ago). The catalog
                // answers its ID with an error, which took over the whole page (#395).
                return nil
            }
            let catalog = try await MusicCatalogResourceRequest<Playlist>(matching: \.id, equalTo: id)
                .response().items.first
            guard let detailed = try await catalog?.with([.tracks]) else { return nil }
            return try await collectCatalog(
                detailed.tracks,
                limit: limit,
                relationship: AppleMusicCatalogRelationship(kind: "playlists", id: playlistID, name: "tracks")
            )
        }
    }

    /// Library playlists are `p.…` (cloud library) or a persistent ID; catalog ones are `pl.…`.
    static func isLibraryPlaylistID(_ id: String) -> Bool {
        AppleMusicLibraryEditor.isCloudPlaylistID(id) || Int64(id) != nil
    }

    func librarySongs(limit: Int, offset: Int) async throws -> [Song] {
        try await Self.logged("library songs read (offset \(offset))") { () async throws -> [Song] in
            var request = MusicLibraryRequest<Song>()
            request.limit = limit
            request.offset = offset
            request.sort(by: \.libraryAddedDate, ascending: false)
            return Array(try await request.response().items)
        }
    }

    func isInLibrary(_ song: Song) -> Bool {
        song.libraryAddedDate != nil
    }

    func recentlyPlayedSongs(limit: Int) async throws -> [Song] {
        try await Self.logged("recently played read") { () async throws -> [Song] in
            var request = MusicRecentlyPlayedRequest<Song>()
            request.limit = min(limit, 30)
            let songs = Array(try await request.response().items)
            return await Self.withAlbums(songs)
        }
    }

    /// Recently played songs arrive without their album and artists. Home groups them by album
    /// and links each artist under the card (#478), so one catalog request loads both for all
    /// of them; songs it can't resolve stay as they are.
    private static func withAlbums(_ songs: [Song]) async -> [Song] {
        guard !songs.isEmpty else { return songs }
        var request = MusicCatalogResourceRequest<Song>(matching: \.id, memberOf: songs.map(\.id))
        request.properties = [.albums, .artists]
        let detailed: MusicItemCollection<Song>
        do {
            detailed = try await logged("catalog songs with albums (\(songs.count))") {
                try await request.response().items
            }
        } catch {
            SpotiglassLog.info(
                .api,
                "Apple Music recently played album details failed (\(describe(error))); Home shows those songs without them"
            )
            return songs
        }
        let byID = Dictionary(detailed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return songs.map { byID[$0.id] ?? $0 }
    }

    /// Catalog search albums arrive without their artists. The search card links each artist
    /// under the cover (#478), so one catalog request loads them for the whole page; albums it
    /// can't resolve keep their plain artist name.
    private static func withArtists(_ albums: [Album]) async -> [Album] {
        guard !albums.isEmpty else { return albums }
        var request = MusicCatalogResourceRequest<Album>(matching: \.id, memberOf: albums.map(\.id))
        request.properties = [.artists]
        let detailed: MusicItemCollection<Album>
        do {
            detailed = try await logged("catalog albums with artists (\(albums.count))") {
                try await request.response().items
            }
        } catch {
            SpotiglassLog.info(
                .api,
                "Apple Music search album artists failed (\(describe(error))); those albums keep their plain artist name"
            )
            return albums
        }
        let byID = Dictionary(detailed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return albums.map { byID[$0.id] ?? $0 }
    }

    func recommendedPlaylists() async throws -> [Playlist] {
        try await Self.logged("recommendations read") { () async throws -> [Playlist] in
            let response = try await MusicPersonalRecommendationsRequest().response()
            return response.recommendations.flatMap { Array($0.playlists) }
        }
    }

    func album(id: String) async throws -> Album? {
        try await Self.logged("album read") { () async throws -> Album? in
            guard MusicKitLibraryLookup.isCatalogID(id) else { return try await libraryAlbum(id: id) }
            let catalog = try await MusicCatalogResourceRequest<Album>(matching: \.id, equalTo: MusicItemID(id))
                .response().items.first
            return try await catalog?.with([.tracks])
        }
    }

    func artist(id: String) async throws -> Artist? {
        try await Self.logged("artist read") { () async throws -> Artist? in
            guard MusicKitLibraryLookup.isCatalogID(id) else { return try await libraryArtist(id: id) }
            let catalog = try await MusicCatalogResourceRequest<Artist>(matching: \.id, equalTo: MusicItemID(id))
                .response().items.first
            return try await catalog?.with([.albums])
        }
    }

    func libraryAlbum(id: String) async throws -> Album? {
        try await Self.logged("library album read") { () async throws -> Album? in
            var request = MusicLibraryRequest<Album>()
            request.filter(matching: \.id, equalTo: MusicItemID(id))
            return try await request.response().items.first?.with([.tracks])
        }
    }

    func libraryArtist(id: String) async throws -> Artist? {
        try await Self.logged("library artist read") { () async throws -> Artist? in
            var request = MusicLibraryRequest<Artist>()
            request.filter(matching: \.id, equalTo: MusicItemID(id))
            return try await request.response().items.first?.with([.albums])
        }
    }

    func catalogSongs(ids: [String]) async throws -> [Song] {
        try await Self.logged("catalog songs read (\(ids.count) songs)") { () async throws -> [Song] in
            guard !ids.isEmpty else { return [] }
            var request = MusicCatalogResourceRequest<Song>(matching: \.id, memberOf: ids.map { MusicItemID($0) })
            request.properties = [.artists, .albums]
            return Array(try await request.response().items)
        }
    }

    /// `with([.tracks])` loads only the relationship's first batch; the rest is read the way
    /// its kind of album allows (see `collectCatalog`).
    func tracks(of album: Album, limit: Int) async throws -> [Track] {
        try await Self.logged("album tracks read") { () async throws -> [Track] in
            guard Self.needsMore(album.tracks, limit: limit), MusicKitLibraryLookup.isCatalogID(album.id.rawValue)
            else {
                return try await Self.collect(album.tracks, limit: limit)
            }
            return try await collectCatalog(
                album.tracks,
                limit: limit,
                relationship: AppleMusicCatalogRelationship(kind: "albums", id: album.id.rawValue, name: "tracks")
            )
        }
    }

    /// Like album tracks, an artist's albums arrive one batch at a time.
    func albums(of artist: Artist, limit: Int) async throws -> [Album] {
        try await Self.logged("artist albums read") { () async throws -> [Album] in
            guard Self.needsMore(artist.albums, limit: limit), MusicKitLibraryLookup.isCatalogID(artist.id.rawValue)
            else {
                return try await Self.collect(artist.albums, limit: limit)
            }
            return try await collectCatalog(
                artist.albums,
                limit: limit,
                relationship: AppleMusicCatalogRelationship(kind: "artists", id: artist.id.rawValue, name: "albums")
            )
        }
    }

    /// Whether a relationship has more to read than its first batch.
    private static func needsMore<Item>(_ collection: MusicItemCollection<Item>?, limit: Int) -> Bool {
        guard let collection else { return false }
        return collection.hasNextBatch && collection.count < limit
    }

    private func collectCatalog<Item: MusicItem & Decodable>(
        _ firstBatch: MusicItemCollection<Item>?,
        limit: Int,
        relationship: AppleMusicCatalogRelationship
    ) async throws -> [Item] {
        try await AppleMusicCatalogPages.collect(firstBatch, limit: limit, relationship: relationship) {
            try await storefrontCountryCode()
        }
    }

    func artistTopSongs(artistID: String) async throws -> [Song] {
        try await Self.logged("artist top songs read") { () async throws -> [Song] in
            // Top songs exist for catalog artists only; a library artist has none.
            let catalog = try await MusicCatalogResourceRequest<Artist>(
                matching: \.id,
                equalTo: MusicItemID(artistID)
            ).response().items.first
            guard let artist = try await catalog?.with([.topSongs]) else { return [] }
            return Array(artist.topSongs ?? [])
        }
    }

    func catalogSongReleases(catalogIDs: [String]) async throws -> [String: AppleMusicCatalogRelease] {
        try await Self.catalogSongReleases(catalogIDs: catalogIDs)
    }

    /// Also the player's rating lookup, so its failure is logged too.
    static func catalogSongReleases(catalogIDs: [String]) async throws -> [String: AppleMusicCatalogRelease] {
        try await logged("catalog song ratings read (\(catalogIDs.count) songs)") {
            () async throws -> [String: AppleMusicCatalogRelease] in
            let request = MusicCatalogResourceRequest<Song>(
                matching: \.id, memberOf: catalogIDs.map { MusicItemID($0) })
            return Dictionary(
                try await request.response().items.map {
                    (
                        $0.id.rawValue,
                        AppleMusicCatalogRelease(isExplicit: $0.contentRating == .explicit, artwork: $0.artwork)
                    )
                },
                uniquingKeysWith: { first, _ in first }
            )
        }
    }

    func catalogAlbumRatings(catalogIDs: [String]) async throws -> [String: Bool] {
        try await Self.logged("catalog album ratings read (\(catalogIDs.count) albums)") {
            () async throws -> [String: Bool] in
            let request = MusicCatalogResourceRequest<Album>(
                matching: \.id, memberOf: catalogIDs.map { MusicItemID($0) })
            return Dictionary(
                try await request.response().items.map { ($0.id.rawValue, $0.contentRating == .explicit) },
                uniquingKeysWith: { first, _ in first }
            )
        }
    }

    func catalogSearch(term: String, limit: Int, offset: Int) async throws -> AppleMusicSearchItems {
        try await Self.logged("catalog search (offset \(offset))") { () async throws -> AppleMusicSearchItems in
            var request = MusicCatalogSearchRequest(
                term: term,
                types: [Song.self, Album.self, Artist.self, Playlist.self]
            )
            request.limit = min(limit, Self.catalogSearchPageLimit)
            request.offset = offset
            let response = try await request.response()
            var items = AppleMusicSearchItems(
                songs: Array(response.songs),
                albums: await Self.withArtists(Array(response.albums)),
                artists: Array(response.artists),
                playlists: Array(response.playlists)
            )
            items.moreSongs = response.songs.hasNextBatch
            items.moreAlbums = response.albums.hasNextBatch
            items.moreArtists = response.artists.hasNextBatch
            items.morePlaylists = response.playlists.hasNextBatch
            return items
        }
    }

    /// MusicKit's library search has no offset, so it can't page like the catalog. This asks
    /// for MusicKit's page size and follows its batches up to `limit` per type.
    func librarySearch(term: String, limit: Int) async throws -> AppleMusicSearchItems {
        try await Self.logged("library search") { () async throws -> AppleMusicSearchItems in
            var request = MusicLibrarySearchRequest(
                term: term,
                types: [Song.self, Album.self, Artist.self, Playlist.self]
            )
            request.limit = min(limit, Self.catalogSearchPageLimit)
            let response = try await request.response()
            return AppleMusicSearchItems(
                songs: try await Self.collect(response.songs, limit: limit),
                albums: try await Self.collect(response.albums, limit: limit),
                artists: try await Self.collect(response.artists, limit: limit),
                playlists: try await Self.collect(response.playlists, limit: limit)
            )
        }
    }

    func storefrontCountryCode() async throws -> String {
        try await Self.logged("storefront read") { () async throws -> String in
            try await MusicDataRequest.currentCountryCode
        }
    }

    func cloudLibraryHasItems(_ part: MusicLibraryPart) async throws -> Bool {
        try await Self.logged("cloud library check") { () async throws -> Bool in
            let request = try AppleMusicCloudRequests.get(Self.cloudLibraryProbePath(part))
            let data = try await MusicDataRequest(urlRequest: request).response().data
            return try Self.cloudLibraryPageHasItems(data)
        }
    }

    func syncsLibraryToThisMac() async throws -> Bool {
        try await Self.logged("Sync Library check") { () async throws -> Bool in
            try await MusicSubscription.current.hasCloudLibraryEnabled
        }
    }

    /// One item is enough to tell an empty library from one still on its way.
    static func cloudLibraryProbePath(_ part: MusicLibraryPart) -> String {
        switch part {
        case .playlists: "/v1/me/library/playlists?limit=1"
        case .songs: "/v1/me/library/songs?limit=1"
        }
    }

    static func cloudLibraryPageHasItems(_ data: Data) throws -> Bool {
        struct Page: Decodable {
            struct Item: Decodable { let id: String }
            let data: [Item]
        }
        return try !JSONDecoder().decode(Page.self, from: data).data.isEmpty
    }

    /// Follows MusicKit batches until `limit` items are collected or the collection ends.
    /// The most tracks a playlist is counted to: what opening it reads (100 pages of 100).
    static let maxCountedPlaylistTracks = 10_000

    private static func collect<Item>(_ collection: MusicItemCollection<Item>?, limit: Int) async throws -> [Item] {
        guard var batch = collection else { return [] }
        var items = Array(batch)
        // An empty batch ends it: each batch then adds an item, so `limit` bounds the batches (#601).
        while items.count < limit, batch.hasNextBatch, let next = try await batch.nextBatch(), !next.isEmpty {
            try Task.checkCancellation()
            items.append(contentsOf: next)
            batch = next
        }
        return Array(items.prefix(limit))
    }
}

/// One relationship of a catalog item, e.g. the albums of an artist.
struct AppleMusicCatalogRelationship: Equatable {
    /// The API's resource type: `artists`, `albums`, `playlists`.
    let kind: String
    let id: String
    let name: String

    func path(storefront: String) -> String {
        "/v1/catalog/\(storefront)/\(kind)/\(AppleMusicCloudRequests.pathComponent(id))/\(name)"
            + "?limit=\(AppleMusicCatalogPages.pageSize)"
    }

    /// Whether an item the API sends again is dropped. Apple's pages of an artist's albums have
    /// repeated albums (#568); a playlist may hold the same song twice on purpose.
    var dropsRepeats: Bool { kind != "playlists" }
}

/// Reads a catalog relationship from the Apple Music API page by page, following each page's
/// `next` path, so MusicKit never has to load a next batch (#465).
enum AppleMusicCatalogPages {
    /// The API's largest page for an artist's albums.
    static let pageSize = 100
    /// Pages one relationship reads at most; only stops a runaway chain of `next` links. Twice
    /// what the longest read needs: a playlist opens with up to 10,000 tracks, 100 pages of 100.
    static let maxPages = 200

    private struct Next: Decodable {
        let next: String?
    }

    /// A catalog relationship past its first batch, read from the Apple Music API by offset.
    ///
    /// MusicKit can't follow a catalog relationship's batches: asking for the next one stops the
    /// whole app inside MusicKit ("Loading next batch of catalog resource collection of a non
    /// decodable music item type is not supported", macOS 27). An artist with more than 25 albums
    /// closed Spotiglass while its page loaded (#465). Library relationships page normally.
    static func collect<Item: MusicItem & Decodable>(
        _ firstBatch: MusicItemCollection<Item>?,
        limit: Int,
        relationship: AppleMusicCatalogRelationship,
        storefront: () async throws -> String = { try await MusicDataRequest.currentCountryCode },
        fetch: (String) async throws -> Data = Self.fetch
    ) async throws -> [Item] {
        guard let firstBatch, firstBatch.hasNextBatch, firstBatch.count < limit else {
            return Array((firstBatch ?? []).prefix(limit))
        }
        let path = relationship.path(storefront: try await storefront())
        return try await items(
            Item.self, from: path, limit: limit, dropsRepeats: relationship.dropsRepeats, fetch: fetch)
    }

    /// One API page. Its error stays MusicKit's or the network's, so a failed read shows as
    /// a failed read, not as a library change Apple Music refused.
    static func fetch(_ path: String) async throws -> Data {
        let request = try AppleMusicCloudRequests.get(path)
        return try await MusicKitContentSource.logged("API GET \(request.url?.absoluteString ?? path)") {
            try await MusicDataRequest(urlRequest: request).response().data
        }
    }

    static func items<Item: MusicItem & Decodable>(
        _ type: Item.Type,
        from firstPath: String,
        limit: Int,
        dropsRepeats: Bool = false,
        fetch: (String) async throws -> Data
    ) async throws -> [Item] {
        var items: [Item] = []
        var seenIDs: Set<MusicItemID> = []
        var seenPaths: Set<String> = []
        var next: String? = firstPath
        var pages = 0
        // `limit` alone doesn't bound the pages: with `dropsRepeats` a page can add nothing (#601).
        while let path = next, items.count < limit, pages < maxPages, seenPaths.insert(path).inserted {
            pages += 1
            try Task.checkCancellation()
            let data = try await fetch(path)
            let page = try JSONDecoder().decode(MusicItemCollection<Item>.self, from: data)
            guard !page.isEmpty else { break }
            items.append(contentsOf: dropsRepeats ? page.filter { seenIDs.insert($0.id).inserted } : Array(page))
            next = try JSONDecoder().decode(Next.self, from: data).next.map(withPageSize)
        }
        if next != nil, pages >= maxPages {
            SpotiglassLog.error(.api, "Apple Music \(firstPath) still had pages after \(maxPages); stopped there")
        }
        return Array(items.prefix(limit))
    }

    /// The API's `next` path keeps the offset but not the page size, which falls back to 25.
    static func withPageSize(_ path: String) -> String {
        guard var components = URLComponents(string: path) else { return path }
        var query = (components.queryItems ?? []).filter { $0.name != "limit" }
        query.append(URLQueryItem(name: "limit", value: String(pageSize)))
        components.queryItems = query
        return components.string ?? path
    }
}

/// The live permission and subscription answers, straight from MusicKit.
struct SystemAppleMusicAuthorization: AppleMusicAuthorizing {
    func currentStatus() -> MusicAuthorization.Status {
        MusicAuthorization.currentStatus
    }

    func requestAuthorization() async -> MusicAuthorization.Status {
        SpotiglassLog.info(.calls, "→ MusicKit authorization request")
        let status = await MusicAuthorization.request()
        SpotiglassLog.info(.calls, "← MusicKit authorization request: \(status)")
        return status
    }

    func canPlayCatalogContent() async -> Bool? {
        for await subscription in MusicSubscription.subscriptionUpdates {
            return subscription.canPlayCatalogContent
        }
        return nil
    }

    /// Asks MusicKit for a fresh user token: with no Apple Account signed in to Music it fails
    /// with `userNotSignedIn`. Any other failure (offline, Apple's servers) says nothing about
    /// the account.
    func isSignedInToMusic() async -> Bool? {
        let provider = DefaultMusicTokenProvider()
        do {
            // Only the call's name and outcome go into the log, never a token.
            try await MusicKitContentSource.logged("sign-in check (developer and user token)") {
                let developerToken = try await provider.developerToken(options: [])
                _ = try await provider.userToken(for: developerToken, options: .ignoreCache)
            }
            return true
        } catch let error as MusicTokenRequestError {
            SpotiglassLog.info(.api, "Apple Music sign-in check: \(MusicKitContentSource.describe(error))")
            return Self.signedIn(after: error)
        } catch {
            SpotiglassLog.info(
                .api, "Apple Music sign-in check failed, account unknown: \(MusicKitContentSource.describe(error))")
            return nil
        }
    }

    static func signedIn(after error: MusicTokenRequestError) -> Bool? {
        switch error {
        case .userNotSignedIn: false
        default: nil
        }
    }

    /// Every change of the account's subscription status, sign-in and sign-out included. The
    /// stream's first value is the current status, which is not a change, so it is skipped.
    func accountChanges() -> AsyncStream<Void> {
        AsyncStream { continuation in
            let task = Task {
                var isFirst = true
                for await _ in MusicSubscription.subscriptionUpdates {
                    if isFirst {
                        isFirst = false
                        continue
                    }
                    continuation.yield()
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// MusicKit doesn't name the Apple Account, so this reads the account ID Music's own
    /// subscription check last saw active (`com.apple.itunescloud`, shared by Music and MusicKit
    /// on this Mac). Only a digest of it is kept, never logged. `nil` when it isn't there.
    ///
    /// What is known about the value (#966), on macOS 26 with one Apple Account (one with a
    /// subscription) signed in to Music:
    /// - It sits next to Music's cached subscription answers, one per account ID, each holding
    ///   the subscription's state (`music.status`, `Enabled` here), so an account without one
    ///   most likely gets an answer too. Music's `ICUserIdentityStore` logs "checking for active
    ///   account change … lastKnownActiveAccountDSID": "active" most likely means the signed-in
    ///   account, not the subscribed one.
    /// - Not seen on a real Mac: Music switched to a second Apple Account, with or without a
    ///   subscription, and how soon after MusicKit's account change the value follows.
    /// If it keeps naming the old account, nothing gets worse than before #964: the old account's
    /// pending edits stay laid over the new library until they show up or expire (12 hours, see
    /// docs/apple-music.md "Not there yet"). If it follows a moment late, the next status check
    /// catches it.
    func accountIdentity() async -> String? {
        let domain = "com.apple.itunescloud" as CFString
        // Another process writes it: read what is on disk now, not this process's copy.
        CFPreferencesAppSynchronize(domain)
        let status = CFPreferencesCopyAppValue("ICDefaultsCachedSubscriptionStatus" as CFString, domain)
        return Self.accountIdentity(fromSubscriptionStatus: status as? [String: Any])
    }

    static func accountIdentity(fromSubscriptionStatus status: [String: Any]?) -> String? {
        guard let dsid = status?["lastKnownActiveDSID"] else { return nil }
        let text = "\(dsid)"
        guard !text.isEmpty, text != "0" else { return nil }
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Pin identity (#487)

/// The MusicKit reads behind ``AppleMusicPinAliases``: they need a real library and catalog, so
/// tests replace them.
extension MusicKitContentSource {
    /// Pinned albums by ID: library albums from the library, catalog albums from the catalog.
    static func pinnedAlbums(ids: [String]) async throws -> [Album] {
        try await logged("pinned albums read (\(ids.count) ids)") { () async throws -> [Album] in
            let library = ids.filter(AppleMusicPinAliasRegistry.isLibraryID).map { MusicItemID($0) }
            let catalog = ids.filter { !AppleMusicPinAliasRegistry.isLibraryID($0) }.map { MusicItemID($0) }
            var result: [Album] = []
            for batch in MusicKitLibraryLookup.batches(library.map(\.rawValue)) {
                var request = MusicLibraryRequest<Album>()
                request.filter(matching: \.id, memberOf: batch.map { MusicItemID($0) })
                result += try await request.response().items
            }
            for start in stride(from: 0, to: catalog.count, by: pinnedAlbumBatchSize) {
                let batch = Array(catalog[start..<min(start + pinnedAlbumBatchSize, catalog.count)])
                result += try await MusicCatalogResourceRequest<Album>(matching: \.id, memberOf: batch).response().items
            }
            return result
        }
    }

    /// Albums a search for a title and artist finds in the catalog and in the library, to tell
    /// whether one saved album and one catalog release share a key or several do. The library is
    /// searched by title only: it finds nothing for title and artist together.
    static func albums(matching query: AppleMusicAlbumQuery) async throws -> AppleMusicAlbumSearch {
        try await logged(
            "album search for a pin (\(SpotiglassLog.personal(query.title)) / \(SpotiglassLog.personal(query.artist)))"
        ) { () async throws -> AppleMusicAlbumSearch in
            var catalog = MusicCatalogSearchRequest(term: "\(query.title) \(query.artist)", types: [Album.self])
            catalog.limit = pinnedAlbumSearchLimit
            var library = MusicLibrarySearchRequest(term: query.title, types: [Album.self])
            library.limit = pinnedAlbumSearchLimit
            async let catalogAlbums = catalog.response().albums
            async let libraryAlbums = library.response().albums
            return AppleMusicAlbumSearch(
                catalog: Array(try await catalogAlbums), library: Array(try await libraryAlbums))
        }
    }

    /// How many albums that search reads: same-name releases of one artist sit near the top.
    static let pinnedAlbumSearchLimit = 25

    /// How many catalog albums one request asks for.
    static let pinnedAlbumBatchSize = 100

    /// The other ID of each song, artist or playlist in `itemIDs` the library has: a library
    /// item's catalog ID, or the library ID of a catalog item in the library (a library request
    /// by ID matches either). One request; callers keep it to ``MusicKitLibraryLookup/batchSize``.
    static func pinAliases(kind: PinnedItemKind, itemIDs: [String]) async throws -> [String: String] {
        try await logged("pin aliases read (\(kind), \(itemIDs.count) ids)") { () async throws -> [String: String] in
            let asked = Set(itemIDs)
            let ids = itemIDs.map { MusicItemID($0) }
            func pairs<Item>(_ items: some Sequence<Item>, id: (Item) -> String, other: (Item) -> String?) -> [String:
                String]
            {
                var result: [String: String] = [:]
                for item in items {
                    guard let otherID = other(item) else { continue }
                    let itemID = id(item)
                    if asked.contains(itemID) { result[itemID] = otherID }
                    if asked.contains(otherID) { result[otherID] = itemID }
                }
                return result
            }
            switch kind {
            case .playlist:
                var request = MusicLibraryRequest<Playlist>()
                request.filter(matching: \.id, memberOf: ids)
                return pairs(
                    try await request.response().items, id: \.id.rawValue, other: AppleMusicItemMapping.catalogID(of:))
            case .track:
                var request = MusicLibraryRequest<Song>()
                request.filter(matching: \.id, memberOf: ids)
                return pairs(try await request.response().items, id: \.id.rawValue) {
                    AppleMusicSongIdentity(encoding: $0).catalogID
                }
            case .artist:
                var request = MusicLibraryRequest<Artist>()
                request.filter(matching: \.id, memberOf: ids)
                return pairs(try await request.response().items, id: \.id.rawValue) {
                    AppleMusicSongIdentity(encoding: $0).catalogID
                }
            case .album, .likedSongs:
                // Albums are matched by their match key (see `pinnedAlbums(ids:)`).
                return [:]
            }
        }
    }
}

/// Autoplay's catalog reads (#613): an artist search, and artists by ID with their top songs
/// (`top-songs`) and similar artists (`similar-artists`).
extension MusicKitContentSource: AppleMusicAutoplayCatalog {
    func autoplayArtistMatches(named name: String, limit: Int) async throws -> [AppleMusicAutoplayArtistMatch] {
        try await Self.logged("autoplay artist search (\(SpotiglassLog.personal(name)))") {
            () async throws -> [AppleMusicAutoplayArtistMatch] in
            var request = MusicCatalogSearchRequest(term: name, types: [Artist.self])
            request.limit = limit
            return try await request.response().artists.map {
                AppleMusicAutoplayArtistMatch(id: $0.id.rawValue, name: $0.name)
            }
        }
    }

    func autoplayArtists(ids: [String], includeSimilar: Bool) async throws -> [AppleMusicAutoplayCatalogArtist] {
        try await Self.logged("autoplay artists read (\(ids.count) ids)") {
            () async throws -> [AppleMusicAutoplayCatalogArtist] in
            guard !ids.isEmpty else { return [] }
            var request = MusicCatalogResourceRequest<Artist>(matching: \.id, memberOf: ids.map { MusicItemID($0) })
            request.properties = includeSimilar ? [.similarArtists, .topSongs] : [.topSongs]
            return try await request.response().items.map { artist in
                AppleMusicAutoplayCatalogArtist(
                    id: artist.id.rawValue,
                    similarArtistIDs: Array(artist.similarArtists ?? []).map(\.id.rawValue),
                    topSongs: Array(artist.topSongs ?? []).map(AppleMusicItemMapping.track)
                )
            }
        }
    }
}
