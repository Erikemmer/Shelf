import Foundation

/// A long run over many books – merging, organising, exporting, writing into
/// EPUBs – that a person can stop between two of them.
///
/// The runners have asked `Task.isCancelled` between two books all along.
/// Nobody ever cancelled them: the app started them in a task it forgot, and
/// "Cancel" only closed the sheet.
@MainActor
public final class BookRun {
    private struct Current {
        let number: Int
        let cancel: @Sendable () -> Void
        /// Progress travels to the main actor in tasks of its own, and one of
        /// those can arrive after the end.
        var takesProgress = true
    }

    private var current: Current?
    private var count = 0

    public private(set) var isStopping = false
    /// True until `finish` is through: what a run did has to reach the index
    /// before anybody may quit.
    public var isRunning: Bool { current != nil }

    public init() {}

    /// Runs `work` in the background. One run at a time; a second one while the
    /// first is still there is a programming error and does nothing.
    public func start<Outcome: Sendable, Progress: Sendable>(
        _ work: @escaping @Sendable (_ report: @escaping @Sendable (Progress) -> Void) async throws -> Outcome,
        progress: @escaping @MainActor (Progress) -> Void,
        finish: @escaping @MainActor (Result<Outcome, any Error>) async -> Void
    ) {
        guard current == nil else { return }
        count += 1
        let number = count
        let report: @Sendable (Progress) -> Void = { [weak self] value in
            Task { @MainActor in
                guard let current = self?.current, current.number == number, current.takesProgress else { return }
                progress(value)
            }
        }
        let inner = Task.detached(priority: .userInitiated) { try await work(report) }
        current = Current(number: number, cancel: { inner.cancel() })
        isStopping = false
        Task {
            let result = await inner.result
            self.current?.takesProgress = false
            await finish(result)
            self.current = nil
            self.isStopping = false
        }
    }

    /// Asks the run to end after the book in hand.
    public func stop() {
        guard let current else { return }
        isStopping = true
        current.cancel()
    }

    /// The same for quitting: waits until what is finished is also recorded.
    /// Answers `false` when that took longer than `limit`.
    public func stopAndWait(atMost limit: Duration) async -> Bool {
        stop()
        let deadline = ContinuousClock.now + limit
        while isRunning {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }
}

/// Finishes `work` even when the task asking for it has been cancelled.
///
/// Stopping means "after this book", and this book is only finished with its
/// row in the index. GRDB refuses to write for a cancelled task.
func finishingRegardless<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
    try await Task.detached { try await work() }.value
}
