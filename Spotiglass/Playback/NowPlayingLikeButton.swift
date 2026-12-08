import SwiftUI

extension EnvironmentValues {
    /// The app-wide Liked Songs state the hearts show (#982). `nil` in previews and tests that
    /// don't hand one in: the hearts then don't show.
    @Entry var likedSongsHub: LikedSongsHub? = nil
}

/// The heart beside the playing song in the pop-out (#982): filled while the song is in Liked
/// Songs, a click adds or removes it. The player bar's is ``PlayerBarLikeButton`` (#976); both stay
/// in step through ``LikedSongsHub``. Nothing shows for what can't be liked (an
/// episode, a local file) or without the app's ``LikedSongsHub``.
struct NowPlayingLikeButton: View {
    let service: MusicService
    let uri: String?
    /// The song as the player knows it, for a provider whose library lists a new like only later:
    /// Apple Music's Liked Songs shows this row until the library has the song. Without the
    /// playing position, so the heart doesn't draw again on every tick.
    let shown: MusicTrack?
    /// The pop-out draws on dimmed artwork: an empty heart in white there, secondary elsewhere.
    var onArtwork = false
    @Environment(\.likedSongsHub) private var hub

    init(service: MusicService, playing: PlaybackNowPlaying?, onArtwork: Bool = false) {
        self.service = service
        self.uri = playing?.uri
        self.shown = playing.flatMap { playing in
            playing.uri.flatMap(LibraryEditableTrackURI.trackID).map { id in
                MusicTrack(
                    id: id, name: playing.name, artists: playing.artists, artistRefs: playing.artistRefs,
                    albumArtworkURL: playing.albumArtURL, albumName: playing.albumName, albumID: playing.albumID,
                    durationMilliseconds: playing.durationMilliseconds, isExplicit: false, isPlayable: true,
                    linkedFromID: nil, uri: playing.uri ?? "")
            }
        }
        self.onArtwork = onArtwork
    }

    var body: some View {
        if let hub, hub.supports(service), let key = LikedSongsHub.Key(service: service, uri: uri) {
            NowPlayingLikeHeart(hub: hub, key: key, shown: shown, onArtwork: onArtwork)
        }
    }

    static func accessibilityLabel(isLiked: Bool?) -> String {
        SpotiglassL10n.string(isLiked == true ? "nowPlaying.unlike" : "nowPlaying.like")
    }
}

private struct NowPlayingLikeHeart: View {
    @ObservedObject var hub: LikedSongsHub
    let key: LikedSongsHub.Key
    let shown: MusicTrack?
    let onArtwork: Bool
    @State private var confirmsRemoval = false
    /// Which heart this is, so a failed click's note shows here and not at the same song's heart
    /// in another window.
    @State private var id = UUID()

    private var isLiked: Bool? { hub.isLiked(key) }

    private var failure: LikedSongsHub.Failure? {
        hub.failure.flatMap { $0.key == key && ($0.source == nil || $0.source == id) ? $0 : nil }
    }

    private var showsFailure: Binding<Bool> {
        Binding(
            get: { failure != nil },
            set: { if !$0 { hub.dismissFailure() } }
        )
    }

    var body: some View {
        let isLiked = isLiked
        let label = NowPlayingLikeButton.accessibilityLabel(isLiked: isLiked)
        PlaybackTransportButton(
            accessibilityLabel: label,
            // Also the native button's tooltip on hover.
            accessibilityHint: label,
            size: SpotiglassDesign.Layout.iconButtonFrame,
            // Until the first answer is in, a click wouldn't know which way to go.
            isEnabled: isLiked != nil,
            action: click
        ) {
            Image(systemName: isLiked == true ? "heart.fill" : "heart")
                .font(.body.weight(.medium))
                .foregroundStyle(heartStyle(isLiked: isLiked))
                .opacity(isLiked == nil ? 0.45 : 1)
        }
        .frame(width: SpotiglassDesign.Layout.iconButtonSize, height: SpotiglassDesign.Layout.iconButtonSize)
        .help(label)
        .task(id: [AnyHashable(key), AnyHashable(hub.generation)]) {
            await hub.refresh(key)
        }
        .popover(isPresented: showsFailure, arrowEdge: .top) {
            if let failure {
                NowPlayingLikeFailureNote(failure: failure)
                    .task(id: failure.id) {
                        // try?: the wait only ends early when the popover closes first.
                        try? await Task.sleep(for: .seconds(6))
                        if hub.failure?.id == failure.id { hub.dismissFailure() }
                    }
            }
        }
        .alert(
            SpotiglassL10n.string("libraryRemoval.confirm.songs.title"),
            isPresented: $confirmsRemoval
        ) {
            Button(SpotiglassL10n.string("libraryRemoval.confirm.remove"), role: .destructive) {
                Task { await hub.toggle(key, shown: shown, from: id) }
            }
            Button(SpotiglassL10n.string("playlist.detail.newPlaylist.cancel"), role: .cancel) {}
        } message: {
            Text(SpotiglassL10n.string("libraryRemoval.confirm.songs.message"))
        }
    }

    private func heartStyle(isLiked: Bool?) -> AnyShapeStyle {
        if isLiked == true { return AnyShapeStyle(SpotiglassAccentStyle()) }
        return onArtwork ? AnyShapeStyle(.white.opacity(0.6)) : AnyShapeStyle(.secondary)
    }

    private func click() {
        guard let isLiked else { return }
        // Removing an Apple Music song deletes it from the library and every playlist: ask first,
        // as the song menu does.
        if isLiked, hub.removalNeedsConfirmation(key.service) {
            confirmsRemoval = true
            return
        }
        Task { await hub.toggle(key, shown: shown, from: id) }
    }
}

/// Why a like or unlike from the heart didn't go through, in a small note at the heart.
struct NowPlayingLikeFailureNote: View {
    let failure: LikedSongsHub.Failure

    var body: some View {
        VStack(alignment: .leading, spacing: SpotiglassDesign.spacingXS) {
            Text(failure.title).font(.headline)
            Text(failure.message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(SpotiglassDesign.spacingM)
        .frame(maxWidth: SpotiglassDesign.Layout.messageMaxWidth, alignment: .leading)
    }
}
