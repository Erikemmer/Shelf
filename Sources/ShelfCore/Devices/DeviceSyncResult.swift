import Foundation

/// What a sync did, counted from what happened rather than from what was
/// planned.
public struct DeviceSyncResult: Equatable, Sendable {
    public var sent: Int
    public var updated: Int
    public var removed: Int
    public var failures: [TransferReport.Failure]
    /// Digest per book that is verifiably on the device now.
    public var syncedDigests: [UUID: String]
    public var removedBookIDs: Set<UUID>

    /// - Parameters:
    ///   - sentPaths: the paths that were read back and agreed. Counting these,
    ///     not "everything that did not fail", is what keeps a book that was
    ///     never attempted from being called up to date for ever after.
    ///   - deletion: what was removed; empty when nothing was, or when the run
    ///     was stopped first.
    public init(
        plan: DeviceSyncPlan, sentPaths: Set<String>, failures: [TransferReport.Failure],
        deletion: DeviceDeletion.Outcome
    ) {
        let arrived = plan.uploads.filter { sentPaths.contains($0.operation.destinationPath) }
        sent = arrived.filter { !$0.isUpdate }.count
        updated = arrived.filter(\.isUpdate).count
        syncedDigests = Dictionary(
            arrived.map { ($0.operation.bookID, $0.operation.sourceDigest) }, uniquingKeysWith: { _, last in last })

        let gone = Set(deletion.deleted)
        removed = gone.count
        removedBookIDs = Set(plan.removals.filter { gone.contains($0.path) }.compactMap(\.bookID))
        self.failures =
            failures
            + deletion.failed.sorted { $0.key < $1.key }.map {
                TransferReport.Failure(title: $0.key, path: $0.key, message: $0.value)
            }
    }
}
