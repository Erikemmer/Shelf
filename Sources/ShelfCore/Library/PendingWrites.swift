import Foundation

/// The writes an edit has started and nobody is waiting for, one after another.
///
/// An edit reads `metadata.opf`, lays its fields over it and writes it back.
/// Undoing a group starts several of those at once, two of them for the same
/// book when a run filled in fields *and* a cover, and of two at once the last
/// one to write wins. In a line, each reads what the one before it wrote.
@MainActor
public final class PendingWrites {
    private var last: Task<Void, Never>?

    public init() {}

    /// Starts `write` when everything before it is done. The returned task is
    /// for a caller that has to wait for this one.
    @discardableResult
    public func enqueue(_ write: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = last
        let task = Task {
            await previous?.value
            await write()
        }
        last = task
        return task
    }

    /// Returns when nothing is left, writes that were added meanwhile included.
    public func finish() async {
        while let waitingFor = last {
            await waitingFor.value
            if last == waitingFor { last = nil }
        }
    }
}
