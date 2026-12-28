import Foundation
import Testing

@testable import ShelfCore
@testable import ShelfFixtures

/// What must not happen at the same time, and what an undo pressed during a
/// rebuild leaves behind.
@Suite("Commands and undo steps that meet each other")
struct LibraryWorkTests {

    private let rebuilder = IndexRebuilder(makeHasher: PortableSHA256Hasher.factory)

    // MARK: Two commands

    @Test("of the commands that move folders only one is open at a time", arguments: LibraryWork.allCases)
    func oneAtATime(_ work: LibraryWork) {
        #expect(LibraryOccupancy().mayOpen)
        #expect(LibraryOccupancy().mayRun(work))
        for other in LibraryWork.allCases {
            #expect(!LibraryOccupancy(open: [other]).mayOpen)
            // Its own sheet is where the button is.
            #expect(LibraryOccupancy(open: [other]).mayRun(work) == (other == work))
            #expect(!LibraryOccupancy(open: [work, other], isRunning: true).mayRun(work))
        }
        #expect(!LibraryOccupancy(isRunning: true).mayOpen)
    }

    // MARK: Undo during a rebuild

    private func library(
        _ temporary: TemporaryFolder, books: [Book], shelves: ShelfTree
    ) throws -> (library: Library, descriptor: LibraryDescriptor) {
        var (library, descriptor) = try Library.create(at: try temporary.folder("Lib"))
        descriptor.shelves = shelves.shelves
        try library.write(descriptor)
        for (offset, book) in books.enumerated() {
            let folder = "Lib/A/\(book.title) (\(offset + 1))"
            try temporary.write("\(folder)/book.epub", data: SyntheticEPUB(book: book, cover: nil).data())
            try OPFDocument.write(book, to: temporary.url.appendingPathComponent(folder))
        }
        return (library, descriptor)
    }

    /// ⌘Z on a renamed shelf writes `library.json` at once; the books follow
    /// after the rebuild, and still name the new shelf while it reads them.
    @Test("a shelf changed back while the folders are read stays changed back")
    func shelfUndoneDuringARebuild() async throws {
        let temporary = try TemporaryFolder()
        let id = UUID()
        let made = try library(
            temporary, books: [Book(title: "Emma", authors: ["A"], shelves: ["New"])],
            shelves: ShelfTree([Shelf(id: id, name: "New")]))
        let index = try LibraryIndex(library: made.library)
        let result = try rebuilder.rebuild(made.library)

        var undone = made.descriptor
        undone.shelves = [Shelf(id: id, name: "Old")]
        try made.library.write(undone)

        let stored = try await IndexRebuilder.store(
            result, in: made.library, descriptor: made.descriptor, index: index)
        #expect(stored.shelves.map(\.name) == ["Old"])
        #expect(try made.library.readDescriptor().shelves.map(\.name) == ["Old"])
        #expect(try await index.shelfIDs() == [id])
    }

    @Test("a shelf only the books remember still comes back")
    func lostShelf() async throws {
        let temporary = try TemporaryFolder()
        let made = try library(
            temporary, books: [Book(title: "Emma", authors: ["A"], shelves: ["Lost"])], shelves: ShelfTree())
        let index = try LibraryIndex(library: made.library)
        let stored = try await IndexRebuilder.store(
            try rebuilder.rebuild(made.library), in: made.library, descriptor: made.descriptor, index: index)
        #expect(stored.shelves.map(\.name) == ["Lost"])
        #expect(try await index.shelfIDs() == Set(stored.shelves.map(\.id)))
    }

    /// The file is back in its folder at once and the entry follows after the
    /// rebuild, which may have found the file by then.
    @Test("a format brought back is in the entry once, whoever was first")
    func formatOnce() {
        let id = UUID()
        func format(_ name: String, _ kind: BookFileFormat) -> BookFormat {
            BookFormat(bookID: id, format: kind, fileName: name, byteSize: 1, sha256: name)
        }
        let epub = format("a.epub", .epub)
        let pdf = format("a.pdf", .pdf)
        let entry = LibraryEntry(
            book: Book(id: id, title: "Emma", authors: ["A"]), number: 1, folder: "A/Emma (1)", formats: [epub])
        let both = entry.adding(pdf)
        #expect(both.formats == [epub, pdf])
        #expect(both.adding(pdf).formats == [epub, pdf])
        #expect(both.removing(pdf).formats == [epub])
        #expect(entry.removing(pdf).formats == [epub])
    }

    // MARK: Orphaned folders

    @Test("a folder with a book in it is not ticked for the Trash, and a copy says so")
    func orphansThatAreBooks() throws {
        let temporary = try TemporaryFolder()
        let book = Book(title: "Emma", authors: ["A"])
        let made = try library(
            temporary, books: [book, Book(title: "Persuasion", authors: ["A"])], shelves: ShelfTree())
        let author = made.library.root.appendingPathComponent("A")
        try FileManager.default.copyItem(
            at: author.appendingPathComponent("Emma (1)"), to: author.appendingPathComponent("Emma (1) copy"))
        try temporary.write("Lib/A/Left (9)/cover.png", text: "x")

        let found = try OrphanedFolders.findForCleanup(
            in: made.library, knownFolders: ["A/Emma (1)"], knownBooks: [book.id: "A/Emma (1)"])
        #expect(found.map(\.path) == ["A/Emma (1) copy", "A/Left (9)", "A/Persuasion (2)"])
        #expect(found.map(\.startsTicked) == [false, true, false])
        #expect(found.map(\.copyOf) == ["A/Emma (1)", nil, nil])
    }

    /// The list can be older than the index: a rebuild behind the sheet turns
    /// an orphan into a book.
    @Test("a folder that has become a book's is no longer offered")
    func orphanThatBecameABook() {
        let list = ["A/Emma (1)", "A/Left (9)"].map { OrphanedFolder(path: $0) }
        #expect(
            OrphanedFolders.stillOrphaned(list, knownFolders: ["a/emma (1)"]).map(\.path) == ["A/Left (9)"])
    }
}
