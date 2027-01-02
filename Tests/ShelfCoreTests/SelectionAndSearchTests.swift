import Foundation
import Testing

@testable import ShelfCore

@Suite("What a click, a key and the search field mean")
@MainActor
struct SelectionAndSearchTests {
    private let a = UUID()
    private let b = UUID()
    private let c = UUID()

    @Test("a context menu acts on the clicked book, or on the selection it is part of")
    func menuTarget() {
        #expect(SelectionRule.menuTarget(clicked: c, selection: [a]) == [c])
        #expect(SelectionRule.menuTarget(clicked: c, selection: [a, b]) == [c])
        #expect(SelectionRule.menuTarget(clicked: c, selection: []) == [c])
        #expect(SelectionRule.menuTarget(clicked: a, selection: [a, b]) == [a, b])
    }

    @Test("a row in the table is one book, a row in the grid as many as it has columns")
    func rowStep() {
        #expect(SelectionRule.rowStep(mode: .table, gridColumns: 6) == 1)
        #expect(SelectionRule.rowStep(mode: .grid, gridColumns: 6) == 6)
        #expect(SelectionRule.rowStep(mode: .grid, gridColumns: 0) == 1)
    }

    @Test("removing the selected book selects its neighbour, not the first book")
    func afterRemoving() {
        #expect(SelectionRule.afterRemoving(b, from: [a, b, c]) == c)
        #expect(SelectionRule.afterRemoving(c, from: [a, b, c]) == b)
        #expect(SelectionRule.afterRemoving(a, from: [a, b, c]) == b)
        #expect(SelectionRule.afterRemoving(a, from: [a]) == nil)
        #expect(SelectionRule.afterRemoving(c, from: [a, b]) == a)
    }

    /// Everything the search answered, as the window would have shown it.
    @MainActor private final class Shown {
        var answers: [String] = []

        /// A busy machine may take its time, so this waits for the answer and
        /// not for a number of milliseconds.
        func first() async {
            for _ in 0..<3_000 where answers.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
        }

        func take(_ answer: LibrarySearch.Answer) {
            switch answer {
            case .everything: answers.append("everything")
            case .found(let ids): answers.append("found \(ids.count)")
            case .failed: answers.append("failed")
            }
        }
    }

    @Test("emptying the field calls off the search that is under way")
    func emptied() async throws {
        let search = LibrarySearch(pause: .milliseconds(20))
        let shown = Shown()
        let hit = a
        search.look(for: "emma", with: { _ in [hit] }, then: { shown.take($0) })
        search.look(for: "  ", with: { _ in [hit] }, then: { shown.take($0) })
        try await Task.sleep(for: .milliseconds(200))
        #expect(shown.answers == ["everything"])
    }

    @Test("only the last question is asked and answered")
    func lastOne() async {
        let search = LibrarySearch(pause: .milliseconds(20))
        let shown = Shown()
        let hits = [a, b]
        search.look(for: "e", with: { _ in [] }, then: { shown.take($0) })
        search.look(for: "em", with: { _ in hits }, then: { shown.take($0) })
        await shown.first()
        #expect(shown.answers == ["found 2"])
    }

    @Test("an index that cannot answer is an error, not an empty result")
    func failure() async {
        struct Broken: Error {}
        let search = LibrarySearch(pause: .milliseconds(1))
        let shown = Shown()
        search.look(for: "emma", with: { _ in throw Broken() }, then: { shown.take($0) })
        await shown.first()
        #expect(shown.answers == ["failed"])
    }

    @Test("a cover that arrives late does not replace the next book's")
    func lateCover() async {
        var cover: String?
        let first = Task {
            await showInSteps(
                [
                    { "first, small" },
                    {
                        // A load does not hear of the cancelling.
                        await Task.detached { try? await Task.sleep(for: .milliseconds(80)) }.value
                        return "first, sharp"
                    },
                ], show: { cover = $0 })
        }
        while cover == nil { await Task.yield() }
        first.cancel()
        await showInSteps([{ "second, small" }, { "second, sharp" }], show: { cover = $0 })
        await first.value
        #expect(cover == "second, sharp")
    }
}
