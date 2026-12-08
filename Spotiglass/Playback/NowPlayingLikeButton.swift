import SwiftUI

extension EnvironmentValues {
    /// The app-wide Liked Songs state the hearts show (#982). `nil` in previews and tests that
    /// don't hand one in: the hearts then don't show.
    @Entry var likedSongsHub: LikedSongsHub? = nil
}

/// The heart beside the playing song, in the player bar beside Next (#976) and in the pop-out
/// (#982): one view on the app-wide ``LikedSongsHub``, so both follow the same rules for quick
/// clicks, failures, Apple Music's confirmation and account switches (#1003). Filled while the
/// song is in Liked Songs, a click adds or removes it. Without the app's ``LikedSongsHub``
/// (previews, tests) nothing shows; for what can't be liked (an episode, a local file) the bar
/// keeps a greyed heart in its place and the pop-out shows none.
struct NowPlayingLikeButton: View {
    /// Where the heart sits, which only changes how it is drawn.
    enum Placement {
        /// Beside Next in the player bar: empty in the primary color, the accent when liked, grey
        /// in a background window, the replace animation between the two (#976).
        case playerBar
        /// On the pop-out's dimmed artwork: an empty heart in white.
        case artwork
    }

    let service: MusicService
    let uri: String?
    /// The song as the player knows it, for a provider whose library lists a new like only later:
    /// Apple Music's Liked Songs shows this row until the library has the song. Without the
    /// playing position, so the heart doesn't draw again on every tick.
    let shown: MusicTrack?
    let placement: Placement
    @Environment(\.likedSongsHub) private var hub

    init(service: MusicService, playing: PlaybackNowPlaying?, placement: Placement) {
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
        self.placement = placement
    }

    var body: some View {
        if let hub, hub.supports(service) {
            if let key = LikedSongsHub.Key(service: service, uri: uri) {
                NowPlayingLikeHeart(hub: hub, key: key, shown: shown, placement: placement)
            } else if placement == .playerBar {
                let label = Self.accessibilityLabel(isLiked: nil)
                PlaybackTransportButton(
                    accessibilityLabel: label, accessibilityHint: label, isEnabled: false, action: {}
                ) {
                    NowPlayingLikeHeartImage(isLiked: nil, placement: placement, isOff: true)
                }
                .frame(width: SpotiglassDesign.Layout.iconButtonSize, height: SpotiglassDesign.Layout.iconButtonSize)
            }
        }
    }

    static func accessibilityLabel(isLiked: Bool?) -> String {
        SpotiglassL10n.string(isLiked == true ? "nowPlaying.unlike" : "nowPlaying.like")
    }
}

/// The heart itself, as the bar or the pop-out draws it.
private struct NowPlayingLikeHeartImage: View {
    let isLiked: Bool?
    let placement: NowPlayingLikeButton.Placement
    /// Greyed: the song can't be liked, or (in the pop-out) the first answer isn't in yet.
    let isOff: Bool
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        let liked = isLiked == true
        let image = Image(systemName: liked ? "heart.fill" : "heart")
            .foregroundStyle(style(liked: liked))
            .opacity(isOff ? 0.45 : 1)
        switch placement {
        case .playerBar:
            image.contentTransition(.symbolEffect(.replace))
        case .artwork:
            image.font(.body.weight(.medium))
        }
    }

    private func style(liked: Bool) -> AnyShapeStyle {
        switch placement {
        case .playerBar:
            // The filled heart in the accent color, grey in a background window: the accent
            // drained of its color there is near white, and a white heart vanished on the light glass.
            guard liked else { return AnyShapeStyle(.primary) }
            return appearsActive ? AnyShapeStyle(SpotiglassAccentStyle()) : AnyShapeStyle(.secondary)
        case .artwork:
            return liked ? AnyShapeStyle(SpotiglassAccentStyle()) : AnyShapeStyle(.white.opacity(0.6))
        }
    }
}

private struct NowPlayingLikeHeart: View {
    @ObservedObject var hub: LikedSongsHub
    let key: LikedSongsHub.Key
    let shown: MusicTrack?
    let placement: NowPlayingLikeButton.Placement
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
            // The bar's heart stays bright while the first answer is on its way, as it does for
            // every song change; the pop-out's greys until then.
            NowPlayingLikeHeartImage(
                isLiked: isLiked, placement: placement, isOff: placement == .artwork && isLiked == nil)
        }
        .frame(width: SpotiglassDesign.Layout.iconButtonSize, height: SpotiglassDesign.Layout.iconButtonSize)
        .accessibilityAddTraits(isLiked == true ? .isSelected : [])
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
                // A removal, not a toggle: the song may have left Liked Songs from another
                // window's heart while this box was open (#1003).
                Task { await hub.set(key, isSaved: false, shown: shown, from: id) }
            }
            Button(SpotiglassL10n.string("playlist.detail.newPlaylist.cancel"), role: .cancel) {}
        } message: {
            Text(SpotiglassL10n.string("libraryRemoval.confirm.songs.message"))
        }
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
