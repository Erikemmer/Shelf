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

    // MARK: Several books

    private typealias Selection = SelectionRule.Selection

    private func click(
        _ book: UUID, shift: Bool = false, command: Bool = false, in visible: [UUID], from old: Selection
    ) -> Selection {
        SelectionRule.clicking(book, extending: shift, toggling: command, in: visible, from: old)
    }

    @Test("a plain click selects that one book, also when it is the current one of several")
    func plainClick() {
        let several = Selection(books: [a, b], current: a)
        #expect(click(c, in: [a, b, c], from: several) == Selection(only: c))
        #expect(click(a, in: [a, b, c], from: several) == Selection(only: a))
    }

    @Test("⇧ selects from the current book to the clicked one, in either direction")
    func shiftClick() {
        let visible = [a, b, c]
        #expect(
            click(c, shift: true, in: visible, from: Selection(only: a)) == Selection(books: [a, b, c], current: c))
        #expect(click(b, shift: true, in: visible, from: Selection(only: c)) == Selection(books: [b, c], current: b))
        #expect(click(b, shift: true, in: visible, from: Selection(only: nil)) == Selection(only: b))
        #expect(click(b, shift: true, in: visible, from: Selection(only: UUID())) == Selection(only: b))
    }

    @Test("⌘ adds a book and takes one out, but never the last one")
    func commandClick() {
        let visible = [a, b, c]
        let two = Selection(books: [a, b], current: b)
        #expect(click(b, command: true, in: visible, from: Selection(only: a)) == two)
        #expect(click(a, command: true, in: visible, from: two) == Selection(only: b))
        #expect(click(a, command: true, in: visible, from: Selection(only: a)) == Selection(only: a))
    }

    /// It was whichever book the set happened to name first, so the inspector
    /// jumped to a book somewhere in the library.
    @Test("⌘-clicking the current book away goes on to the next selected one on screen")
    func commandClickOnCurrent() {
        let visible = (0..<40).map { _ in UUID() }
        let selected = Set(stride(from: 0, to: 40, by: 2).map { visible[$0] })
        func after(_ place: Int) -> UUID? {
            click(visible[place], command: true, in: visible, from: Selection(books: selected, current: visible[place]))
                .current
        }
        #expect(after(0) == visible[2])
        #expect(after(20) == visible[22])
        #expect(after(38) == visible[36])
    }

    @Test("a selection set as a whole keeps the current book, or takes the first on screen")
    func replacing() {
        let old = Selection(only: b)
        #expect(
            SelectionRule.replacing(with: [b, c], in: [a, b, c], from: old) == Selection(books: [b, c], current: b))
        #expect(
            SelectionRule.replacing(with: [c, a], in: [a, b, c], from: old) == Selection(books: [a, c], current: a))
        #expect(SelectionRule.replacing(with: [], in: [a, b, c], from: old) == Selection(only: nil))
    }

    @Test("a removed book gives way to the next selected one, or to its neighbour")
    func removing() {
        let d = UUID()
        let visible = [a, b, c, d]
        #expect(SelectionRule.removing(b, from: visible, selected: Selection(only: b)) == Selection(only: c))
        #expect(
            SelectionRule.removing(c, from: visible, selected: Selection(books: [a, c, d], current: c))
                == Selection(books: [a, d], current: d))
        #expect(
            SelectionRule.removing(b, from: visible, selected: Selection(books: [a, b], current: a))
                == Selection(only: a))
        #expect(SelectionRule.removing(a, from: [a], selected: Selection(only: a)) == Selection(only: nil))
    }

    // MARK: The search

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
