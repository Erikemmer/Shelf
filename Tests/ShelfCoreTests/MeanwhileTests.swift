import Foundation
import Testing

@testable import ShelfCore
@testable import ShelfFixtures

/// What changes under a rebuild, an undo step or a saved setting while it runs
/// or between it and its opposite.
@Suite("What changed meanwhile")
struct MeanwhileTests {

    // MARK: library.json from a newer Shelf

    private func newerFile(in library: Library) throws -> Data {
        let data = Data(#"{"schemaVersion": 99, "name": "Lib", "shelves": {"new": true}}"#.utf8)
        try data.write(to: library.descriptorURL)
        return data
    }

    @Test("saving a setting does not write over a library.json from a newer Shelf")
    func updateRefusesNewer() throws {
        let temporary = try TemporaryFolder()
        let (library, remembered) = try Library.create(at: try temporary.folder("Lib"))
        let newer = try newerFile(in: library)
        let refusal = Library.Failure.newerSchema(
            found: 99, supported: LibraryDescriptor.currentSchemaVersion)
        #expect(throws: refusal) { try library.update(remembered) { $0.view.mode = .table } }
        #expect(try Data(contentsOf: library.descriptorURL) == newer)
    }

    @Test("nor does a rebuild, and the index stays as it was")
    func rebuildRefusesNewer() async throws {
        let temporary = try TemporaryFolder()
        let (library, remembered) = try Library.create(at: try temporary.folder("Lib"))
        let index = try LibraryIndex(library: library)
        try await index.save(
            LibraryEntry(book: Book(title: "Emma", authors: ["A"]), number: 1, folder: "A/Emma (1)"))
        let newer = try newerFile(in: library)
        await #expect(throws: Library.Failure.self) {
            _ = try await IndexRebuilder.store(.init(), in: library, descriptor: remembered, index: index)
        }
        #expect(try Data(contentsOf: library.descriptorURL) == newer)
        #expect(try await index.count() == 1)
    }

    // MARK: Shelves

    @Test("without anything in between, a step is what it was, both ways")
    func plainStep() {
        let fiction = Shelf(name: "Fiction")
        let poems = Shelf(name: "Poems", parentID: fiction.id)
        let before = ShelfTree([fiction, poems])
        let after = ShelfEdit.remove(fiction.id, from: before)
        #expect(ShelfEdit.carry(from: before, to: after, into: before) == after)
        #expect(ShelfEdit.carry(from: after, to: before, into: after) == before)
    }

    @Test("undoing a rename keeps the shelves an import has made since")
    func undoKeepsImported() {
        let old = Shelf(name: "Old")
        var renamed = old
        renamed.name = "New"
        let imported = Shelf(name: "Imported", position: 1)
        let inside = Shelf(name: "Inside", parentID: old.id)
        let undone = ShelfEdit.carry(
            from: ShelfTree([renamed]), to: ShelfTree([old]), into: ShelfTree([renamed, imported, inside]))
        #expect(undone == ShelfTree([old, imported, inside]))
    }

    @Test("a shelf that is taken away stays while an imported one stands in it")
    func removalKeepsParents() {
        let fiction = Shelf(name: "Fiction")
        let empty = Shelf(name: "Empty", parentID: fiction.id)
        let imported = Shelf(name: "Imported", parentID: fiction.id, position: 1)
        let result = ShelfEdit.carry(
            from: ShelfTree([fiction, empty]), to: ShelfTree(), into: ShelfTree([fiction, empty, imported]))
        #expect(result == ShelfTree([fiction, imported]))
    }

    /// Fiction deleted, an archive brings a Fiction of its own, ⌘Z.
    @Test("a shelf that comes back is one with the import's of the same name")
    func twinsBecomeOne() {
        let fiction = Shelf(name: "Fiction")
        let poems = Shelf(name: "Poems", parentID: fiction.id)
        let theirs = Shelf(name: "fiction")
        let theirPoems = Shelf(name: "Poems", parentID: theirs.id)
        let crime = Shelf(name: "Crime", parentID: theirs.id, position: 1)
        let result = ShelfEdit.carry(
            from: ShelfTree(), to: ShelfTree([fiction, poems]),
            into: ShelfTree([theirs, theirPoems, crime]))
        #expect(
            Set(result.shelves.map { result.path(of: $0.id) }) == ["Fiction", "Fiction ▸ Poems", "Fiction ▸ Crime"])
        #expect(result.shelves.count == 3)
        #expect(result.shelf(fiction.id) != nil)
        #expect(result.shelf(poems.id) != nil)
    }

    // MARK: Files that go away during a rebuild

    /// Takes something away the moment the first file is hashed.
    private func rebuilder(removing url: URL) -> IndexRebuilder {
        IndexRebuilder(makeHasher: {
            try? FileManager.default.removeItem(at: url)
            return PortableSHA256Hasher()
        })
    }

    private func library(_ temporary: TemporaryFolder) throws -> Library {
        let (library, _) = try Library.create(at: try temporary.folder("Lib"))
        for (number, title) in ["Emma", "Persuasion"].enumerated() {
            let book = Book(title: title, authors: ["A"])
            let folder = "Lib/A/\(title) (\(number + 1))"
            for name in ["a.epub", "b.epub"] {
                try temporary.write("\(folder)/\(name)", data: SyntheticEPUB(book: book, cover: nil).data())
            }
            try OPFDocument.write(book, to: temporary.url.appendingPathComponent(folder))
        }
        return library
    }

    /// A link that leads nowhere is listed, has a size and cannot be opened,
    /// which is how a file looks that goes away between the two.
    @Test("a file that is gone when it is to be hashed is left out and named")
    func vanishedFile() throws {
        let temporary = try TemporaryFolder()
        let library = try library(temporary)
        try FileManager.default.createSymbolicLink(
            at: library.root.appendingPathComponent("A/Emma (1)/c.epub"),
            withDestinationURL: temporary.url.appendingPathComponent("gone.epub"))
        let result = try IndexRebuilder(makeHasher: PortableSHA256Hasher.factory).rebuild(library)
        #expect(result.entries.count == 2)
        #expect(result.entries.first?.formats.map(\.fileName) == ["a.epub", "b.epub"])
        #expect(result.vanished == ["A/Emma (1)/c.epub"])
    }

    @Test("a folder that is gone when it is its turn is named, and not as one without a book")
    func vanishedFolder() throws {
        let temporary = try TemporaryFolder()
        let library = try library(temporary)
        let gone = library.root.appendingPathComponent("A/Persuasion (2)")
        let result = try rebuilder(removing: gone).rebuild(library)
        #expect(result.entries.map(\.folder) == ["A/Emma (1)"])
        #expect(result.vanished == ["A/Persuasion (2)"])
        #expect(result.unreadableFolders.isEmpty)
    }

    /// A disk pulled out: every book would be "gone", and the index with them.
    @Test("a library that is gone as a whole is still an error")
    func vanishedLibrary() throws {
        let temporary = try TemporaryFolder()
        let library = try library(temporary)
        #expect(throws: (any Error).self) { try rebuilder(removing: library.root).rebuild(library) }
    }
}
