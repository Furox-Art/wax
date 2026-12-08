import Combine
import Foundation

/// Liked Songs shared with the rest of the app (#982): a like made here reaches the hearts and the
/// other windows, and one made there reaches this browser's Liked Songs and song menus.
extension PlaylistBrowserViewModel {
    /// Shares this browser's likes for `service` through `hub` and follows everyone else's.
    func followLikedSongs(_ hub: LikedSongsHub, service: MusicService) {
        likedSongsHub = hub
        likedSongsService = service
        likedSongsAccount = hub.account(service)
        let me = ObjectIdentifier(self)
        likedSongsSubscription = hub.changes
            .filter { $0.service == service && $0.origin != me }
            .sink { [weak self] change in
                guard let self else { return }
                Task { await self.applyLikedSongsChange(change) }
            }
    }

    /// Tells the rest of the app about a like or unlike this browser made. No `ids`: songs changed
    /// but which isn't known (an album saved or removed), so everyone asks again.
    func shareLikedSongsEdit(ids: [String], isSaved: Bool?) {
        guard let likedSongsHub, let likedSongsService else { return }
        // An edit that finishes after the account switched was this browser's account's, not the
        // new one's: the hub drops it.
        likedSongsHub.record(
            LikedSongsChange(service: likedSongsService, ids: ids, isSaved: isSaved, origin: ObjectIdentifier(self)),
            account: likedSongsAccount)
    }

    /// Takes in a like or unlike made elsewhere: the song menus offer the other action, an open
    /// album page moves its marks, and Liked Songs reloads, as after an edit made here.
    func applyLikedSongsChange(_ change: LikedSongsChange) async {
        if change.ids.isEmpty {
            forgetSavedTrackStates()
        }
        // The same song under another ID (Apple Music) answers differently now.
        for (id, cached) in savedTrackStates {
            if let known = api.knownSavedTrackStatus(id: id), known != cached {
                savedTrackStates[id] = nil
            }
        }
        for id in change.ids {
            savedTrackStates[id] = change.isSaved
            savedTrackStateEdits[id, default: 0] &+= 1
        }
        savedAlbumStates = [:]
        if let isSaved = change.isSaved {
            markOpenAlbumRows(Set(change.ids), inLibrary: isSaved)
        }
        invalidateLikedSongsCache()
        if change.isSaved != true {
            recountPlaylistTracksAfterLibraryRemoval()
        }
        await refreshLikedSongsDetailAfterMutation()
    }
}
