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
