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

struct QueueProfileLabel: View {
    let portrait: QueueProfilePortrait?

    var body: some View {
        Label {
            Text("Profile")
        } icon: {
            if let portrait {
                CachedRemoteImage(url: portrait.url, maxPixelSize: 96) { image in
                    image.renderingMode(.original)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 28, height: 28)
                        .clipShape(Circle())
                } placeholder: {
                    Image(systemName: "person")
                } failure: {
                    Image(systemName: "person")
                }
                .id(portrait)
            } else {
                Image(systemName: "person")
            }
        }
    }
}
