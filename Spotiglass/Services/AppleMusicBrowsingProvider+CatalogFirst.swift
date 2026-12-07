import Foundation
import MusicKit
import os

/// What looking for a saved item's catalog copy found.
enum AppleMusicCatalogLookup: Equatable, Sendable {
    case found(String)
    /// Every read answered and none led to the saved item's catalog copy (an artist I only have
    /// uploads from): remembered for a while, so opening the page again doesn't look again.
    case confirmedMiss
    /// Nothing found, but a read failed (offline, say): the next open looks again.
    case unknown
}

/// The catalog copy of a saved artist or album, once found, by the ID the page was opened with.
/// Memory only and bounded: a page opened again doesn't look it up again, and the page's header,
/// releases and top songs, which ask at the same time, share one lookup. A confirmed miss is
/// remembered for ``missLifetime`` (#691).
final class AppleMusicCatalogMatches: @unchecked Sendable {
    /// The app's one set, which its providers are given: an album page's Play reads the match its
    /// page found (#658). Tests give each provider its own.
    static let shared = AppleMusicCatalogMatches()
    static let maxEntries = 500
    static let missLifetime: TimeInterval = 60 * 60

    private enum Entry {
        case match(String)
        case miss(until: Date)
    }

    private enum Start {
        case known(String?)
        case lookup(Task<AppleMusicCatalogLookup, Error>)
    }

    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var entries = LRUDictionary<String, Entry>(capacity: AppleMusicCatalogMatches.maxEntries)
    private var lookups: [String: Task<AppleMusicCatalogLookup, Error>] = [:]

    init(now: @escaping @Sendable () -> Date = Date.init) {
        self.now = now
    }

    func catalogID(for id: String) -> String? {
        lock.withLock {
            guard case .match(let catalogID) = entries.value(forKey: id) else { return nil }
            return catalogID
        }
    }

    /// The remembered match, else the one `find` gives, which a lookup already running for `id`
    /// gives every caller. A confirmed miss gives `nil` without looking until it expires; any
    /// other miss isn't remembered, so a later open looks again.
    func catalogID(
        for id: String, find: @escaping @Sendable () async throws -> AppleMusicCatalogLookup
    ) async throws -> String? {
        let start: Start = lock.withLock {
            switch entries.value(forKey: id) {
            case .match(let catalogID): return .known(catalogID)
            case .miss(let until) where until > now(): return .known(nil)
            default: break
            }
            if let running = lookups[id] { return .lookup(running) }
            let started = Task { try await find() }
            lookups[id] = started
            return .lookup(started)
        }
        let lookup: Task<AppleMusicCatalogLookup, Error>
        switch start {
        case .known(let catalogID): return catalogID
        case .lookup(let running): lookup = running
        }
        let found: AppleMusicCatalogLookup
        do {
            found = try await lookup.value
        } catch {
            finish(lookup, for: id, found: .unknown)
            throw error
        }
        finish(lookup, for: id, found: found)
        try Task.checkCancellation()
        guard case .found(let catalogID) = found else { return nil }
        return catalogID
    }

    private func finish(_ lookup: Task<AppleMusicCatalogLookup, Error>, for id: String, found: AppleMusicCatalogLookup)
    {
        lock.withLock {
            if lookups[id] == lookup { lookups[id] = nil }
            switch found {
            case .found(let catalogID): entries.setValue(.match(catalogID), forKey: id)
            case .confirmedMiss: entries.setValue(.miss(until: now() + Self.missLifetime), forKey: id)
            case .unknown: break
            }
        }
    }
}

/// Artist and album pages show Apple Music's catalog, whichever way they were opened (#658).
///
/// A saved artist or album has a library ID, and its library copy holds only what was saved:
/// Tainy's page listed the two saved songs and "DATA" with 2 tracks. The page opens the catalog
/// copy instead, found from the saved copy; only when Apple Music has none does it show the
/// library's. What was saved shows in the artist page's own section (`artistPageExtras`) and as
/// a mark on the album page's songs.
/// One saved album read for an artist's "In your library" section.
private enum LibraryAlbumRead {
    case read(Int, Album, [Track])
    /// Apple Music has no such album any more.
    case missing
    case failed(Int, Error)
}

extension AppleMusicBrowsingProvider {
    /// Saved songs a lookup reads to find a saved item's catalog copy.
    static let catalogMatchSongs = 5
    /// Releases of a catalog artist of the same name read to tell them from a namesake (#691).
    static let catalogMatchReleases = 100
    /// Saved albums an artist page's "In your library" section reads songs from at a time; its
    /// "Show more" reads the next ones (#690).
    static let librarySectionAlbumsPerRead = 20
    /// Reads of one saved album in the section before it is left out for good, so an album that
    /// keeps failing doesn't keep "Show more" there forever (#889).
    static let libraryAlbumReadAttempts = 3

    // MARK: - Artists

    /// The artist a page shows: the catalog's when Apple Music has them, else the saved copy.
    func pageArtist(id: String) async throws -> Artist {
        if MusicKitLibraryLookup.isCatalogID(id) {
            do {
                if let catalog = try await source.artist(id: id) { return catalog }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // The catalog didn't answer (offline): the saved copy, if there is one.
                if let saved = try await catalogItem({ try await source.libraryArtist(id: id) }) ?? nil { return saved }
                throw error
            }
            if let saved = try await source.libraryArtist(id: id) { return saved }
            throw AppleMusicBrowsingError.notFound
        }
        if let known = catalogMatches.catalogID(for: id),
            let catalog = try await catalogItem({ try await source.artist(id: known) }) ?? nil
        {
            return catalog
        }
        guard let saved = try await source.artist(id: id) else { throw AppleMusicBrowsingError.notFound }
        if let catalogID = try await catalogArtistID(of: saved, pageID: id),
            let catalog = try await catalogItem({ try await source.artist(id: catalogID) }) ?? nil
        {
            return catalog
        }
        return saved
    }

    /// The catalog ID of the artist a page was opened with, or `nil` when Apple Music has no
    /// catalog copy of a saved artist (an upload's artist, say).
    func catalogArtistID(forPageID id: String) async throws -> String? {
        if MusicKitLibraryLookup.isCatalogID(id) { return id }
        if let known = catalogMatches.catalogID(for: id) { return known }
        guard let saved = try await source.artist(id: id) else { return nil }
        return try await catalogArtistID(of: saved, pageID: id)
    }

    private func catalogArtistID(of saved: Artist, pageID: String) async throws -> String? {
        try await catalogMatches.catalogID(for: pageID) { try await catalogArtistID(of: saved) }
    }

    private func catalogArtistID(of saved: Artist) async throws -> AppleMusicCatalogLookup {
        if let catalogID = Self.catalogID(of: saved) { return .found(catalogID) }
        // Whether every read answered, so that finding nobody is certain.
        var answered = true
        // The catalog songs behind the artist's saved songs name the artist.
        let albums = try await source.albums(of: saved, limit: Self.catalogMatchSongs)
        var songIDs: [String] = []
        // Saved albums only, and one that can't be read is skipped: finding the match must never
        // cost the page more than the saved copy would.
        for album in albums
        where songIDs.count < Self.catalogMatchSongs && !MusicKitLibraryLookup.isCatalogID(album.id.rawValue) {
            // A saved album names its catalog album, whose songs are catalog songs; a saved
            // album's own songs, read through the album, name no catalog ID.
            if let catalogAlbumID = Self.catalogID(of: album),
                let catalogAlbum = try await catalogItem(&answered, { try await source.album(id: catalogAlbumID) })
                    ?? nil,
                let tracks = try await catalogItem(
                    &answered, { try await source.tracks(of: catalogAlbum, limit: Self.catalogMatchSongs) })
            {
                songIDs += Self.songCatalogIDs(tracks).filter { !songIDs.contains($0) }
                continue
            }
            guard
                let detailed = try await catalogItem(&answered, { try await source.album(id: album.id.rawValue) })
                    ?? nil,
                let tracks = try await catalogItem(
                    &answered, { try await source.tracks(of: detailed, limit: Self.catalogMatchSongs) })
            else { continue }
            songIDs += Self.songCatalogIDs(tracks).filter { !songIDs.contains($0) }
        }
        if !songIDs.isEmpty {
            let songs =
                try await catalogItem(
                    &answered, { try await source.catalogSongs(ids: Array(songIDs.prefix(Self.catalogMatchSongs))) })
                ?? []
            for song in songs {
                if let artist = song.artists?.first(where: { Self.sameName($0.name, saved.name) }) {
                    return .found(artist.id.rawValue)
                }
            }
        }
        // Nothing saved names them. A catalog artist of the same name may be someone else (#691),
        // so it is them only when their releases include one of the saved albums.
        let savedTitles = albums.map(\.title)
        guard !savedTitles.isEmpty,
            let found = try await catalogItem(
                &answered, { try await source.catalogSearch(term: saved.name, limit: 10, offset: 0) })
        else { return answered ? .confirmedMiss : .unknown }
        for candidate in found.artists where Self.sameName(candidate.name, saved.name) {
            guard
                let detailed = try await catalogItem(&answered, { try await source.artist(id: candidate.id.rawValue) })
                    ?? nil,
                let releases = try await catalogItem(
                    &answered, { try await source.albums(of: detailed, limit: Self.catalogMatchReleases) })
            else { continue }
            if releases.contains(where: { release in savedTitles.contains { Self.sameName($0, release.title) } }) {
                return .found(candidate.id.rawValue)
            }
        }
        return answered ? .confirmedMiss : .unknown
    }

    /// Never `nil` here: the page keeps Apple Music's newest-first release order also when a
    /// part can't be read, which then stays empty.
    func artistPageExtras(id: String) async throws -> MusicArtistPageExtras? {
        async let topTracks = catalogItem { try await artistPageTopTracks(id: id) }
        async let library = catalogItem { try await artistLibrarySection(id: id) }
        let (top, saved) = try await (topTracks, library)
        var extras = (saved ?? nil) ?? MusicArtistPageExtras()
        extras.topTracks = top ?? []
        return extras
    }

    func moreArtistLibrary(id: String, after continuation: MusicArtistLibraryContinuation) async throws
        -> MusicArtistPageExtras
    {
        // Songs already read go first, without reading anything.
        if continuation.hasUnshownTracks {
            let (shown, rest) = MusicArtistLibraryContinuation.split(
                continuation.unshownTracks, albumsRead: continuation.albumsRead,
                hasMoreAlbums: continuation.hasMoreAlbums, unreadAlbums: continuation.unreadAlbums)
            return MusicArtistPageExtras(libraryTracks: shown, libraryMore: rest)
        }
        guard continuation.hasAlbumsToRead else { return MusicArtistPageExtras() }
        return try await artistLibrarySection(
            id: id, albumsFrom: continuation.albumsRead, retrying: continuation.unreadAlbums)
            ?? MusicArtistPageExtras()
    }

    /// Apple Music's top songs of the artist, the page's Songs.
    private func artistPageTopTracks(id: String) async throws -> [MusicTrack] {
        guard let catalogID = try await catalogArtistID(forPageID: id) else { return [] }
        let songs = try await catalogItem({ try await source.artistTopSongs(artistID: catalogID) }) ?? []
        await lookUpRatings(songs)
        return songs.map(AppleMusicItemMapping.track)
    }

    /// The songs and albums saved from the artist, for the page's "In your library" section,
    /// read from the saved album at `albumsFrom` on, after the earlier ones in `retrying` whose
    /// read failed (with the reads tried so far); `nil` when nothing is saved.
    private func artistLibrarySection(
        id: String, albumsFrom: Int = 0, retrying: [String: Int] = [:]
    ) async throws -> MusicArtistPageExtras? {
        // A page that shows the saved artist itself (Apple Music has no copy) already lists what
        // was saved; the section would only repeat it.
        guard try await catalogArtistID(forPageID: id) != nil,
            let savedArtist = try await savedArtist(forPageID: id)
        else { return nil }
        // One album past the read tells whether there are more (#690).
        let listed = try await source.albums(
            of: savedArtist, limit: albumsFrom + Self.librarySectionAlbumsPerRead + 1)
        let part = listed.dropFirst(albumsFrom).prefix(Self.librarySectionAlbumsPerRead)
        // Earlier albums whose read failed are asked for again, in their place before the part
        // (#889). One no longer listed was taken out of the library.
        let albums = listed.prefix(albumsFrom).filter { retrying[$0.id.rawValue] != nil } + part
        let albumsRead = albumsFrom + part.count
        let hasMoreAlbums = listed.count > albumsRead
        // The saved albums' songs, read a few albums at a time and kept in the albums' order.
        var songsByAlbum = [(album: Album, tracks: [Track])?](repeating: nil, count: albums.count)
        var failedReads: [(index: Int, error: Error)] = []
        try await withThrowingTaskGroup(of: LibraryAlbumRead.self) { group in
            var next = 0
            func addNext() {
                guard next < albums.count else { return }
                let index = next
                next += 1
                group.addTask {
                    do {
                        guard let detailed = try await source.album(id: albums[index].id.rawValue) else {
                            return .missing
                        }
                        let tracks = try await source.tracks(of: detailed, limit: Self.maxLibraryAlbumTracks)
                        editor.songReferences.remember(tracks)
                        return .read(index, detailed, tracks)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        if AppleMusicFailure.from(error) == .notFound { return .missing }
                        // One saved album that can't be read is left out, not the whole section,
                        // and the next "Show more" asks for it again.
                        SpotiglassLog.info(
                            .api,
                            "Apple Music read of a saved album for an artist's library section failed (\(MusicKitContentSource.describe(error))); the section leaves it out for now"
                        )
                        return .failed(index, error)
                    }
                }
            }
            for _ in 0..<Self.libraryAlbumCountParallelism { addNext() }
            while let read = try await group.next() {
                switch read {
                case .read(let index, let album, let tracks): songsByAlbum[index] = (album, tracks)
                case .failed(let index, let error): failedReads.append((index, error))
                case .missing: break
                }
                addNext()
            }
        }
        // Albums that failed this time, for the next read; one tried too often is left out.
        var unreadAlbums: [String: Int] = [:]
        for failed in failedReads {
            let id = albums[failed.index].id.rawValue
            let attempts = (retrying[id] ?? 0) + 1
            if attempts < Self.libraryAlbumReadAttempts { unreadAlbums[id] = attempts }
        }
        // A "Show more" that could read none of its albums fails, so the section stays as it was
        // and the button asks for the same albums again instead of passing over them (#690). When
        // it only asked again for albums that failed before, it still fails but counts as one
        // more try, so the button doesn't stay for them forever (#889).
        if albumsFrom > 0, !albums.isEmpty, failedReads.count == albums.count, let error = failedReads.first?.error {
            guard failedReads.allSatisfy({ retrying[albums[$0.index].id.rawValue] != nil }) else { throw error }
            let next = MusicArtistLibraryContinuation(
                albumsRead: albumsFrom, hasMoreAlbums: hasMoreAlbums, unreadAlbums: unreadAlbums)
            throw MusicArtistLibraryRetryFailure(underlying: error, next: next.hasAlbumsToRead ? next : nil)
        }
        // Only songs in the library: a saved album also lists songs that are only in a playlist
        // (#401), and an album with none of them isn't saved. MusicKit files a whole saved
        // compilation or collab album under each of its artists, so only the songs that credit
        // this artist, in their credit or as a guest in their title, are theirs (#692).
        var shown: [(track: Track, album: Album)] = []
        var seen: Set<String> = []
        var savedAlbumIDs: Set<String> = []
        for case (let album, let albumTracks)? in songsByAlbum {
            let saved = Self.savedSongIDs(albumTracks, registry: editor.songReferences)
            if !saved.isEmpty { savedAlbumIDs.insert(album.id.rawValue) }
            for track in albumTracks
            where saved.contains(track.id.rawValue) && Self.credits(track, artist: savedArtist.name)
                && seen.insert(track.id.rawValue).inserted
            {
                shown.append((track, album))
            }
        }
        // One ratings lookup for the songs read, so the section waits for it once, not per album.
        await lookUpRatings(shown.map(\.track))
        let tracks = shown.map { AppleMusicItemMapping.track($0.track, album: $0.album) }
        let (listedTracks, more) = MusicArtistLibraryContinuation.split(
            tracks, albumsRead: albumsRead, hasMoreAlbums: hasMoreAlbums, unreadAlbums: unreadAlbums)
        let savedAlbums = albums.filter { savedAlbumIDs.contains($0.id.rawValue) }
        // A card gives the count its page shows (#400): the whole album for one that names its
        // catalog album, which its page opens, else the saved songs (an upload, say).
        let ratings = savedAlbums.isEmpty ? [:] : await savedAlbumRatings(savedAlbums).known
        let mapped = savedAlbums.map { AppleMusicItemMapping.artistAlbum($0, catalogExplicit: ratings[$0.id.rawValue]) }
        let withCatalogCopy = Set(savedAlbums.filter { Self.catalogID(of: $0) != nil }.map(\.id.rawValue))
        let counted = try await Self.libraryCounted(mapped.filter { !withCatalogCopy.contains($0.id) }, source: source)
        let countedByID = Dictionary(counted.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return MusicArtistPageExtras(
            libraryTracks: listedTracks,
            libraryAlbums: Self.newestFirst(mapped.map { countedByID[$0.id] ?? $0 }, dates: savedAlbums),
            libraryMore: more
        )
    }

    /// The saved copy of the artist a page was opened with, by either ID, else by name.
    private func savedArtist(forPageID id: String) async throws -> Artist? {
        if let saved = try await source.libraryArtist(id: id) { return saved }
        guard MusicKitLibraryLookup.isCatalogID(id),
            let catalog = try await catalogItem({ try await source.artist(id: id) }) ?? nil
        else { return nil }
        let found = try await source.librarySearch(term: catalog.name, limit: 10)
        guard let match = found.artists.first(where: { Self.sameName($0.name, catalog.name) }) else { return nil }
        return try await source.libraryArtist(id: match.id.rawValue)
    }

    // MARK: - Albums

    /// The album a page shows, the catalog's when Apple Music has it, and the saved copy of it
    /// when there is one, for the marks on its saved songs. `saved` is `nil` when the page shows
    /// the saved copy itself.
    func pageAlbum(id: String) async throws -> (album: Album, saved: Album?) {
        let saved: Album?
        let catalog: Album?
        if MusicKitLibraryLookup.isCatalogID(id) {
            // Both at once: every album opened from Home or search asks for its saved copy too.
            async let savedRead = catalogItem { try await source.libraryAlbum(id: id) }
            async let catalogRead = catalogItem { try await source.album(id: id) }
            let (savedResult, catalogResult) = try await (savedRead, catalogRead)
            saved = savedResult ?? nil
            catalog = catalogResult ?? nil
        } else {
            saved = try await source.album(id: id)
            let catalogID = try await saved.asyncFlatMap { try await catalogAlbumID(of: $0, pageID: id) }
            catalog = try await catalogID.asyncFlatMap { catalogID in
                try await catalogItem { try await source.album(id: catalogID) } ?? nil
            }
        }
        if let catalog { return (catalog, saved) }
        if let saved { return (saved, nil) }
        throw AppleMusicBrowsingError.notFound
    }

    /// The songs of a saved album, for the marks on the catalog album's page; none when it
    /// can't be read, which only leaves the marks off.
    func savedSongs(of saved: Album?) async throws -> [Track] {
        guard let saved else { return [] }
        return try await catalogItem { try await source.tracks(of: saved, limit: Self.maxLibraryAlbumTracks) } ?? []
    }

    /// The catalog album's songs that are saved, by their catalog ID. Each one's saved row is
    /// remembered under that ID too, so the song's menu offers Remove at once and the removal
    /// finds the saved copy. A song of the saved album that is only in a playlist isn't in the
    /// library (#401) and gets no mark.
    func savedCatalogSongIDs(_ catalogTracks: [Track], saved savedTracks: [Track]) -> Set<String> {
        editor.songReferences.remember(savedTracks)
        var ids: Set<String> = []
        for case .song(let savedSong) in savedTracks {
            guard let match = Self.catalogTrack(matching: savedSong, in: catalogTracks) else { continue }
            let reference = editor.songReferences.reference(for: savedSong.id.rawValue)
            if let reference { editor.songReferences.remember(reference.listed(as: match.id.rawValue)) }
            if reference?.isInLibrary ?? true { ids.insert(match.id.rawValue) }
        }
        return ids
    }

    /// The songs of a saved album the page shows itself that are in the library; one that is
    /// only in a playlist isn't (#401).
    static func savedSongIDs(_ tracks: [Track], registry: AppleMusicSongReferenceRegistry) -> Set<String> {
        Set(tracks.map(\.id.rawValue).filter { registry.reference(for: $0)?.isInLibrary ?? true })
    }

    /// A saved album's song read through the album names no catalog ID (only its persistent ID),
    /// so it matches its catalog song by title, and by disc and track number when the album has
    /// several songs of that title.
    static func catalogTrack(matching saved: Song, in catalogTracks: [Track]) -> Track? {
        if let catalogID = songCatalogIDs([.song(saved)]).first,
            let match = catalogTracks.first(where: { $0.id.rawValue == catalogID })
        {
            return match
        }
        let sameTitle = catalogTracks.filter { sameName($0.title, saved.title) }
        guard sameTitle.count > 1 else { return sameTitle.first }
        return sameTitle.first { $0.discNumber == saved.discNumber && $0.trackNumber == saved.trackNumber }
    }

    private func catalogAlbumID(of saved: Album, pageID: String) async throws -> String? {
        try await catalogMatches.catalogID(for: pageID) {
            try await findCatalogAlbumID(of: saved).map { .found($0) } ?? .unknown
        }
    }

    private func findCatalogAlbumID(of saved: Album) async throws -> String? {
        if let catalogID = Self.catalogID(of: saved) { return catalogID }
        let tracks = try await source.tracks(of: saved, limit: Self.catalogMatchSongs)
        let songIDs = Self.songCatalogIDs(tracks)
        if !songIDs.isEmpty {
            let songs = try await catalogItem({ try await source.catalogSongs(ids: songIDs) }) ?? []
            for song in songs {
                if let album = song.albums?.first(where: { Self.sameName($0.title, saved.title) }) {
                    return album.id.rawValue
                }
            }
        }
        let found = try await catalogItem({
            try await source.catalogSearch(term: "\(saved.title) \(saved.artistName)", limit: 10, offset: 0)
        })
        return found?.albums.first(where: {
            Self.sameName($0.title, saved.title) && Self.sameName($0.artistName, saved.artistName)
        })?.id.rawValue
    }

    // MARK: - Helpers

    /// A read for finding or showing the catalog copy that failed for a reason other than
    /// cancelling: the page falls back to the saved copy rather than failing.
    private func catalogItem<T>(_ read: () async throws -> T) async throws -> T? {
        var answered = true
        return try await catalogItem(&answered, read)
    }

    /// `catalogItem`, setting `answered` to false when the read failed.
    private func catalogItem<T>(_ answered: inout Bool, _ read: () async throws -> T) async throws -> T? {
        do {
            return try await read()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            answered = false
            SpotiglassLog.info(
                .api,
                "Apple Music read for a page's catalog copy failed (\(MusicKitContentSource.describe(error))); the page shows the saved copy"
            )
            return nil
        }
    }

    /// The catalog ID a saved item names, when MusicKit gives one.
    static func catalogID<Item: MusicItem & Encodable>(of item: Item) -> String? {
        guard let catalogID = AppleMusicSongIdentity(encoding: item).catalogID,
            catalogID != item.id.rawValue, MusicKitLibraryLookup.isCatalogID(catalogID)
        else { return nil }
        return catalogID
    }

    /// The catalog IDs saved songs name.
    static func songCatalogIDs(_ tracks: [Track]) -> [String] {
        tracks.compactMap { track -> String? in
            guard case .song(let song) = track else { return nil }
            if MusicKitLibraryLookup.isCatalogID(song.id.rawValue) { return song.id.rawValue }
            return catalogID(of: song)
        }
    }

    /// Whether a song's credit names `artist` as one of its artists, split the way lyrics matching
    /// splits them ("Bad Bunny & Tainy", "Tainy, Skrillex & Four Tet", "A + B"). An artist whose own
    /// name holds a join ("Simon & Garfunkel") matches its names in a row, and "Drake" doesn't
    /// match "Drake Bell".
    static func credits(_ credit: String, artist: String) -> Bool {
        let names = LrcLibMatch.artistList([artist])
        let credited = LrcLibMatch.artistList([credit])
        guard !names.isEmpty, credited.count >= names.count else { return false }
        return (0...(credited.count - names.count)).contains { start in
            Array(credited[start..<(start + names.count)]) == names
        }
    }

    /// Whether a song credits `artist`: in its credit, or as a guest in its title ("Song (feat.
    /// Tainy)"), which is where Apple Music puts featured artists.
    static func credits(_ track: Track, artist: String) -> Bool {
        credits(track.artistName, artist: artist)
            || LrcLibMatch.featuredArtists(in: track.title).contains { credits($0, artist: artist) }
    }

    static func sameName(_ lhs: String, _ rhs: String) -> Bool {
        lhs.compare(rhs, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) == .orderedSame
    }

    /// Releases newest first, as Apple Music lists them; the same day keeps the service's order.
    static func newestFirst(_ mapped: [MusicArtistAlbum], dates albums: [Album]) -> [MusicArtistAlbum] {
        let dates = Dictionary(
            albums.map { ($0.id.rawValue, $0.releaseDate ?? .distantPast) }, uniquingKeysWith: { first, _ in first })
        return mapped.enumerated().sorted { lhs, rhs in
            let left = dates[lhs.element.id] ?? .distantPast
            let right = dates[rhs.element.id] ?? .distantPast
            return left != right ? left > right : lhs.offset < rhs.offset
        }.map(\.element)
    }
}

extension Optional {
    fileprivate func asyncFlatMap<T>(_ transform: (Wrapped) async throws -> T?) async rethrows -> T? {
        guard let self else { return nil }
        return try await transform(self)
    }
}
