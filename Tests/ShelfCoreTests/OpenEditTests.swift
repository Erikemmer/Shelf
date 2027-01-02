import Foundation
import Testing

@testable import ShelfCore

/// The text being typed belongs to the book it was typed for, and somebody
/// other than the field can see to it that it is saved.
@MainActor
@Suite("The text being typed")
struct OpenEditTests {
    private final class Saves {
        var all: [String] = []
    }

    private let title = UUID()
    private let series = UUID()

    @Test("finishing saves to the book named at the start, whatever is selected by then")
    func savesToItsOwnBook() {
        let edit = OpenEdit()
        let saves = Saves()
        var selected = "first"
        let book = selected
        edit.begin(title, value: "Alpha") { saves.all.append("\($0) -> \(book)") }
        edit.type("Alpha, revised", into: title, value: "Alpha") { _ in saves.all.append("wrong") }
        selected = "second"
        #expect(edit.isTouched)
        edit.finish()
        #expect(saves.all == ["Alpha, revised -> first"])
        #expect(selected == "second")
        // The field loses the keyboard afterwards and finishes too.
        edit.finish(title)
        #expect(saves.all.count == 1)
        #expect(!edit.isOpen)
    }

    @Test("a field that was only visited, or typed back to what it was, saves nothing")
    func untouched() {
        let edit = OpenEdit()
        let saves = Saves()
        edit.begin(title, value: "Alpha") { saves.all.append($0) }
        #expect(edit.isOpen && !edit.isTouched)
        edit.finish()
        edit.type("Alph", into: title, value: "Alpha") { saves.all.append($0) }
        edit.type("Alpha", into: title, value: "Alph") { saves.all.append($0) }
        edit.finish()
        #expect(saves.all.isEmpty)
    }

    @Test("Escape discards, and only the field that asks")
    func discards() {
        let edit = OpenEdit()
        let saves = Saves()
        edit.type("New", into: title, value: "Old") { saves.all.append($0) }
        edit.discard(series)
        edit.finish(series)
        #expect(edit.isTouched(title))
        edit.discard(title)
        edit.finish()
        #expect(saves.all.isEmpty)
    }

    @Test("the next field finishes the one before it, once")
    func nextField() {
        let edit = OpenEdit()
        let saves = Saves()
        edit.type("New", into: title, value: "Old") { saves.all.append("title \($0)") }
        edit.begin(series, value: "") { saves.all.append("series \($0)") }
        edit.finish(title)
        #expect(saves.all == ["title New"])
        #expect(edit.isOpen)
    }

    /// Nothing in the app may ask "which book is selected" when a field is
    /// saved, and no SlateKit field, which cannot be finished from outside, may
    /// come back into the inspector.
    @Test("the inspector's fields name their books")
    func inspectorNamesBooks() throws {
        let sources = try LocalisationTests.swiftSources()
        let inspector = try #require(sources.first { $0.lastPathComponent == "InspectorView.swift" })
        let text = try String(contentsOf: inspector, encoding: .utf8)
        #expect(!text.contains("SlateEditable"))
        let commits = text.components(separatedBy: "model.commit").dropFirst()
        #expect(!commits.isEmpty)
        #expect(commits.allSatisfy { $0.prefix(160).contains("for: ") })
    }
}
