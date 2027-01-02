import Foundation
import Testing

@testable import ShelfCore

/// Two libraries, one window. `LibraryModel` has no test target of its own, so
/// what it stands on when a library is changed is pinned here.
@MainActor
@Suite("Changing the library while the last one is still answering")
struct LibrarySessionTests {

    /// Suspends until `release()`; resumes at most once.
    @MainActor private final class Gate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var open = false
        func wait() async {
            if open { return }
            await withCheckedContinuation { continuation = $0 }
        }
        func release() {
            open = true
            continuation?.resume()
            continuation = nil
        }
    }

    private func index(_ name: String, title: String) async throws -> LibraryIndex {
        let index = try LibraryIndex(inMemory: "session-\(name)-\(UUID().uuidString)")
        try await index.save(
            LibraryEntry(book: Book(title: title, authors: ["A"]), number: 1, folder: "A/\(title) (1)"))
        return index
    }

    @Test("books of the first library do not turn up in the second")
    func lateResultIsDropped() async throws {
        let first = try await index("first", title: "Emma")
        let second = try await index("second", title: "Persuasion")
        let session = LibrarySession()
        let gate = Gate()
        let started = Gate()
        var shown: [String] = []

        session.begin()
        let late = Task { @MainActor in
            let read = try await session.result(of: {
                started.release()
                await gate.wait()
                return try await first.allEntries()
            })
            if let read { shown = read.map(\.book.title) }
        }
        await started.wait()

        session.begin()
        if let read = try await session.result(of: { try await second.allEntries() }) {
            shown = read.map(\.book.title)
        }
        gate.release()
        try await late.value
        #expect(shown == ["Persuasion"])
    }

    private struct Trouble: Error {}

    @Test("a failure counts while its library is open, and not afterwards")
    func lateFailureIsDropped() async throws {
        let session = LibrarySession()
        await #expect(throws: Trouble.self) {
            _ = try await session.result(of: { () async throws -> Int in throw Trouble() })
        }
        let late = try await session.result(of: { () async throws -> Int in
            session.begin()
            throw Trouble()
        })
        #expect(late == nil)
    }
}
