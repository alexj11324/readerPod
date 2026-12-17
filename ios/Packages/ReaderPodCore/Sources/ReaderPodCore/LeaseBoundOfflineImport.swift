/// Submit through an already-pinned token. The caller must also recheck the
/// persisted active lease in the transaction that projects or clears the row.
public struct LeaseBoundOfflineImport<Lease: Equatable & Sendable>: Sendable {
    public struct StaleLease: Error, Sendable {}

    let lease: Lease
    let current: @Sendable () async -> Lease?
    let submitPinned: @Sendable (ImportContentRequest, String) async throws -> ImportResponseDTO

    public init(lease: Lease, current: @escaping @Sendable () async -> Lease?,
                submitPinned: @escaping @Sendable (ImportContentRequest, String) async throws -> ImportResponseDTO) {
        self.lease = lease
        self.current = current
        self.submitPinned = submitPinned
    }

    public func submit(_ payload: ImportContentRequest, idempotencyKey: String) async throws -> ImportResponseDTO {
        guard !Task.isCancelled, await current() == lease else { throw StaleLease() }
        let response: ImportResponseDTO
        do {
            response = try await submitPinned(payload, idempotencyKey)
        } catch {
            guard !Task.isCancelled, await current() == lease else { throw StaleLease() }
            throw error
        }
        guard !Task.isCancelled, await current() == lease else { throw StaleLease() }
        return response
    }
}
