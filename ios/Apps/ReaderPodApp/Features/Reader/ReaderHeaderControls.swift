import Foundation
import ReaderPodCore
import SwiftUI

/// A recycled Save ID alone cannot resume another edition or recording.
struct ReaderPlaybackButton: View {
    @Bindable var controller: AudioPlayerController
    let item: LibraryItemViewModel
    let onStart: () -> Void

    private var matches: Bool {
        guard let playing = controller.activeItem else { return false }
        return playing.textScope.isCurrent && AudioPlayerController.canContinue(playing, after: item)
    }

    var body: some View {
        let playing = matches && controller.isPlaying
        Button {
            if matches { controller.togglePlayPause() } else { onStart() }
        } label: {
            Image(systemName: playing ? "pause" : "play")
                .font(.subheadline.weight(.medium))
        }
        .accessibilityLabel(playing ? "Pause audio" : "Listen to article")
    }
}

@MainActor
enum ReaderHeaderIdentity {
    static func resolve(_ current: LibraryItemViewModel) -> (AuthorEntityProfile?, URL?) {
        let effectiveDomain = current.effectivePublisherDomain
        let nextProfile = AuthorDirectory.profile(forAuthorID: current.authorID, authorName: current.effectiveBylineDisplay, domain: effectiveDomain)
        let rawName = current.effectiveBylineDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName: String = {
            if let profile = nextProfile, rawName.isEmpty || rawName.contains(".") || rawName.caseInsensitiveCompare(effectiveDomain) == .orderedSame { return profile.displayName }
            return rawName.isEmpty ? current.effectivePublisherDisplayName : rawName
        }()
        let nextID = current.authorID ?? nextProfile?.authorID
        let nextAvatar = [
            current.authorAvatarURL.flatMap(URL.init(string:)),
            nextProfile?.avatarURL.flatMap(URL.init(string:)),
            AuthorAvatarCache.url(authorID: nextID, itemID: current.id, authorName: displayName, domain: effectiveDomain)
        ].compactMap { $0 }.first { !LiveWebArticleExtractor.isWrapperAppIconURL($0) }
        return (nextProfile, nextAvatar)
    }
}
