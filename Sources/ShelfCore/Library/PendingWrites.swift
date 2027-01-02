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
    private var started = 0
    private var finished = 0

    public var isEmpty: Bool { started == finished }

    public init() {}

    /// Starts `write` when everything before it is done. The returned task is
    /// for a caller that has to wait for this one.
    @discardableResult
    public func enqueue(_ write: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = last
        started += 1
        let task = Task {
            await previous?.value
            await write()
            self.finished += 1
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

    /// The same for somebody who cannot wait for ever, which is quitting: gives
    /// up when no write has finished for `stall`, on a disk that stopped
    /// answering for one. Measured from the last write that did finish, so a
    /// long queue is never cut short. Answers whether everything is written.
    public func finish(givingUpAfter stall: Duration) async -> Bool {
        let clock = ContinuousClock()
        var seen = finished
        var deadline = clock.now.advanced(by: stall)
        while !isEmpty {
            if finished != seen {
                seen = finished
                deadline = clock.now.advanced(by: stall)
            }
            guard clock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }
}
