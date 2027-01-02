import Foundation

/// The search field's question to the index: asked a moment after the last key,
/// and answered only if it is still the question.
///
/// Its own type because the order matters and once was wrong: an emptied field
/// returned before the search under way was called off, and its hits came back
/// into the whole library a moment later.
@MainActor
public final class LibrarySearch {
    public enum Answer: Sendable {
        /// Nothing is being searched for.
        case everything
        case found(Set<UUID>)
        /// The index could not say, which is not the same as finding nothing.
        case failed(any Error)
    }

    private let pause: Duration
    private var running: Task<Void, Never>?

    /// The index is quick but not free, and the field asks on every key.
    public init(pause: Duration = .milliseconds(120)) {
        self.pause = pause
    }

    /// The library is being closed; nobody waits for the answer any more.
    public func stop() { running?.cancel() }

    /// Calls off the search before this one, always, and answers this one:
    /// at once when there is nothing to look for.
    public func look(
        for typed: String, with find: @escaping @Sendable (String) async throws -> [UUID],
        then answer: @escaping @MainActor (Answer) -> Void
    ) {
        running?.cancel()
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return answer(.everything) }
        running = Task { [pause] in
            try? await Task.sleep(for: pause)
            guard !Task.isCancelled else { return }
            let result: Answer
            do {
                result = .found(Set(try await find(text)))
            } catch {
                result = .failed(error)
            }
            guard !Task.isCancelled else { return }
            answer(result)
        }
    }
}
