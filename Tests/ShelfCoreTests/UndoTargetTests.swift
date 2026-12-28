import Foundation
import Testing

@testable import ShelfCore

/// ⌘Z acts on the book as it is **today**, in the library it was changed in.
///
/// The step used to carry the whole entry from the moment of the edit. After
/// an organise that named a folder that was gone, after a merge a format list
/// that was wrong, and after opening another library a book of the first one.
@Suite("What an undo step acts on")
struct UndoTargetTests {
    private func book(
        in library: Library, title: String = "Emma", folder: String = "Austen/Emma (1)"
    ) throws -> LibraryEntry {
        let entry = LibraryEntry(book: Book(title: title, authors: ["Jane Austen"]), number: 1, folder: folder)
        try OPFDocument.write(entry.book, to: library.root.appendingPathComponent(folder))
        return entry
    }

    private func contents(of folder: String, in library: Library) -> [String]? {
        try? FileManager.default.contentsOfDirectory(atPath: library.root.appendingPathComponent(folder).path)
    }

    @Test("a change never makes a book folder: a folder that is gone is an error, and the index stays")
    func noFolderIsMade() async throws {
        let temporary = try TemporaryFolder()
        let library = Library(root: try temporary.folder("library"))
        let index = try LibraryIndex(inMemory: "undo-\(UUID().uuidString)")
        let old = try book(in: library, folder: "Wrong/Emma (1)")
        let change = MetadataChange.make(from: old.book) { $0.stars = 4 }

        // What an organise does: the folder moves, and the index with it.
        try FileManager.default.createDirectory(
            at: library.root.appendingPathComponent("Austen"), withIntermediateDirectories: true)
        try FileManager.default.moveItem(
            at: library.root.appendingPathComponent("Wrong/Emma (1)"),
            to: library.root.appendingPathComponent("Austen/Emma (1)"))
        var moved = old
        moved.folder = "Austen/Emma (1)"
        try await index.save(moved)

        await #expect(throws: (any Error).self) {
            try await MetadataEditor(library: library).apply(change, to: old, in: index)
        }
        #expect(contents(of: "Wrong/Emma (1)", in: library) == nil)
        #expect(try await index.entry(id: old.id)?.folder == "Austen/Emma (1)")
    }

    @Test("a change to a book of one library writes nothing into another")
    func nothingLandsInTheOtherLibrary() async throws {
        let temporary = try TemporaryFolder()
        let first = Library(root: try temporary.folder("first"))
        let second = Library(root: try temporary.folder("second"))
        let entry = try book(in: first)
        let index = try LibraryIndex(inMemory: "undo-\(UUID().uuidString)")
        let change = MetadataChange.make(from: entry.book) { $0.stars = 4 }

        await #expect(throws: (any Error).self) {
            try await MetadataEditor(library: second).apply(change, to: entry, in: index)
        }
        #expect(try await index.allEntries().isEmpty)
        #expect(contents(of: "", in: second)?.isEmpty == true)
    }

    // MARK: Which entry

    @Test("a step finds today's folder and formats, by the book's id")
    func todaysEntry() throws {
        let library = Library(root: URL(fileURLWithPath: "/tmp/first"))
        let scope = UndoScope(library: library)
        let old = LibraryEntry(book: Book(title: "Emma", authors: []), number: 1, folder: "Wrong/Emma (1)")
        var today = old
        today.folder = "Austen/Emma (1)"
        today.formats = [
            BookFormat(
                bookID: old.id, format: .pdf, fileName: "Emma.pdf", byteSize: 1, sha256: "x", modifiedAt: Date())
        ]
        #expect(scope.entry(old.id, open: library, among: [today]) == today)

        let change = MetadataChange.make(from: old.book) { $0.stars = 2 }
        let gone = LibraryEntry(book: Book(title: "Gone", authors: []), number: 2, folder: "Gone (2)")
        let current = scope.current(
            [(entry: gone, change: change), (entry: old, change: change)], open: library, among: [today])
        #expect(current.map(\.entry) == [today])
        #expect(current.map(\.change) == [change])
    }

    @Test("a step does nothing in another library, with none open, and for a book that is gone")
    func nothingToActOn() {
        let library = Library(root: URL(fileURLWithPath: "/tmp/first"))
        let other = Library(root: URL(fileURLWithPath: "/tmp/second"))
        let scope = UndoScope(library: library)
        // The same id in both, as in a copy of a library.
        let entry = LibraryEntry(book: Book(title: "Emma", authors: []), number: 1, folder: "Emma (1)")
        let change = MetadataChange.make(from: entry.book) { $0.stars = 2 }

        #expect(scope.entry(entry.id, open: other, among: [entry]) == nil)
        #expect(scope.entry(entry.id, open: nil, among: [entry]) == nil)
        #expect(scope.entry(entry.id, open: library, among: []) == nil)
        #expect(scope.current([(entry: entry, change: change)], open: other, among: [entry]).isEmpty)
        #expect(!scope.covers(other))
        #expect(scope.covers(library))
    }

    /// The window's own undo manager reaches every sheet as a parameter: a
    /// sheet has none in its environment, and the edit was then not undoable
    /// at all. `FetchMetadataSheet` had it right, four others did not.
    @Test("no sheet reads the undo manager from its own environment")
    func sheetsAreHandedTheUndoManager() throws {
        let readers = try LocalisationTests.swiftSources()
            .filter { $0.lastPathComponent.hasSuffix("Sheet.swift") }
            .filter { url in
                try String(contentsOf: url, encoding: .utf8).split(separator: "\n").contains {
                    $0.contains("@Environment(\\.undoManager)")
                        && !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//")
                }
            }
            .map(\.lastPathComponent)
        #expect(readers.isEmpty, "\(readers)")
    }
}
