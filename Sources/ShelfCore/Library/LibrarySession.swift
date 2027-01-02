import Foundation

/// A number for what is open now, so that an answer that comes late can be
/// told from one that is still wanted.
///
/// Reading a library takes several `await`s, and another library can be opened
/// at each of them. What the first one then returns is right, and about the
/// wrong books. So every opening counts up, and work goes through `result(of:)`,
/// which hands its answer on only when nothing was opened meanwhile.
@MainActor
public final class LibrarySession {
    private var number = 0

    public init() {}

    /// Something else is open from here on. Answers still on their way are for
    /// what was open before. The number is for `isCurrent`.
    @discardableResult
    public func begin() -> Int {
        number += 1
        return number
    }

    public func isCurrent(_ started: Int) -> Bool { started == number }

    /// What `work` returned, or `nil` when it no longer matters. A failure that
    /// no longer matters is dropped as well: an error about a library that is
    /// closed is a message nobody can act on.
    public func result<Value>(of work: @MainActor () async throws -> Value) async rethrows -> Value? {
        let started = number
        do {
            let value = try await work()
            return isCurrent(started) ? value : nil
        } catch {
            guard isCurrent(started) else { return nil }
            throw error
        }
    }
}
