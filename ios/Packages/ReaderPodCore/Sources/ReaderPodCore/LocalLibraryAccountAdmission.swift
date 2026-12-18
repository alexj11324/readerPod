/// Authenticated identity and permission to reuse a device's single local library are separate.
public enum LocalLibraryAccountAdmission: Equatable, Sendable {
    case reuse, claimEmpty, differentAccount, unverifiedExistingData

    public static func resolve(
        subject: String,
        owner: String?,
        hasUnverifiedExistingData: @autoclosure () -> Bool
    ) -> Self {
        if let owner {
            return owner == subject ? .reuse : .differentAccount
        }
        return hasUnverifiedExistingData() ? .unverifiedExistingData : .claimEmpty
    }
}

/// The verification form remains the window's authentication surface as Clerk replaces its session.
public enum ReaderPodWindowAccess: Equatable, Sendable {
    case product, signIn, verifyAccount

    public init(hasOwnedSession: Bool, signInRequest: Bool?) {
        if let reauthenticate = signInRequest {
            self = reauthenticate ? .verifyAccount : .signIn
        } else {
            self = hasOwnedSession ? .product : .signIn
        }
    }
}

/// Identifies the one native session allowed to finish work started against the local library.
public struct LocalLibraryOperationScope: Equatable, Sendable {
    public let subject: String
    public let session: String
    public let generation: UInt64

    public init(subject: String, session: String, generation: UInt64) {
        self.subject = subject
        self.session = session
        self.generation = generation
    }

    public func permitsCompletion(in current: Self?) -> Bool {
        current == self
    }
}
