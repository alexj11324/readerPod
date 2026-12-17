import ClerkKit
import SwiftUI

/// The existing session is the only source of this image. Never substitute a
/// writer portrait, email-derived avatar, or the last signed-in account.
struct QueueProfilePortrait: Hashable {
    let owner: String
    let url: URL

    init?(subject: String?, userID: String, hasImage: Bool, imageURL: String) {
        guard let subject, !subject.isEmpty, subject == userID, hasImage,
              let url = URL(string: imageURL), url.scheme?.lowercased() == "https",
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
        owner = subject
        self.url = url
    }

    @MainActor static var current: Self? {
        guard let lease = LiveServicesManager.productReadLease, let user = Clerk.shared.user else { return nil }
        return Self(subject: lease.subject, userID: user.id, hasImage: user.hasImage, imageURL: user.imageUrl)
    }
}

/// Profile photos are private display state, not publisher artwork. Avoid the
/// shared URL-keyed article cache (including when two accounts use the same URL).
private enum QueueProfileImageLoader {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 15
        return URLSession(configuration: config)
    }()

    static func load(_ portrait: QueueProfilePortrait) async -> UIImage? {
        guard let (bytes, response) = try? await session.data(from: portrait.url),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              http.mimeType?.hasPrefix("image/") == true, !Task.isCancelled else { return nil }
        return RemoteImageCache.decodeDownsampledImage(from: bytes, maxPixelSize: 96)
    }
}

struct QueueProfileLabel: View {
    let portrait: QueueProfilePortrait?
    private let load: @Sendable (QueueProfilePortrait) async -> UIImage?
    @State private var loaded: (portrait: QueueProfilePortrait, image: UIImage)?

    init(portrait: QueueProfilePortrait?,
         load: @escaping @Sendable (QueueProfilePortrait) async -> UIImage? = QueueProfileImageLoader.load) {
        self.portrait = portrait
        self.load = load
    }

    var body: some View {
        Label {
            Text("Profile")
        } icon: {
            if let loaded, loaded.portrait == portrait {
                Image(uiImage: loaded.image).renderingMode(.original)
                    .resizable().scaledToFill()
                    .frame(width: 28, height: 28)
                    .clipShape(Circle())
            } else {
                Image(systemName: "person")
            }
        }
        .task(id: portrait) {
            loaded = nil
            guard let portrait, let image = await load(portrait), !Task.isCancelled else { return }
            loaded = (portrait, image)
        }
    }
}
