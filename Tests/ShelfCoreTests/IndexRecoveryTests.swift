import Foundation
import GRDB
import Testing

@testable import ShelfCore
@testable import ShelfFixtures

/// What happens when the index is damaged, gone, or cannot be written — and
/// when the folders themselves disagree about which book is which. The index is
/// a cache (ADR 0001), so none of it may cost a library more than a rebuild.
@Suite("Getting a library back when its index is not there")
struct IndexRecoveryTests {

    private let rebuilder = IndexRebuilder(makeHasher: PortableSHA256Hasher.factory)

    /// Book folders with a file and a `metadata.opf`, and no index.
    private func library(
        _ temporary: TemporaryFolder, titles: [String]
    ) throws -> (library: Library, descriptor: LibraryDescriptor) {
        let (library, descriptor) = try Library.create(at: try temporary.folder("Lib"))
        for (offset, title) in titles.enumerated() {
            let book = Book(title: title, authors: ["An Author"])
            let folder = "Lib/Author, An/\(title) (\(offset + 1))"
            try temporary.write("\(folder)/\(title).epub", data: SyntheticEPUB(book: book, cover: nil).data())
            try OPFDocument.write(book, to: temporary.url.appendingPathComponent(folder))
        }
        return (library, descriptor)
    }

    private func rebuild(
        _ library: Library, _ descriptor: LibraryDescriptor, _ index: LibraryIndex
    ) async throws -> LibraryDescriptor {
        try await IndexRebuilder.store(
            try rebuilder.rebuild(library), in: library, descriptor: descriptor, index: index)
    }

    /// Quitting stops the reading. What had been read by then would replace the
    /// whole index if it came back as a result.
    @Test("a rebuild that is stopped gives no result")
    func stoppedRebuild() async throws {
        let temporary = try TemporaryFolder()
        let (library, _) = try library(temporary, titles: ["One", "Two"])
        let reading = Task { [rebuilder] in
            withUnsafeCurrentTask { $0?.cancel() }
            return try rebuilder.rebuild(library)
        }
        await #expect(throws: CancellationError.self) { try await reading.value }
    }

    // MARK: Books without an OPF

    /// Most comics, PDFs and MOBIs carry no UUID, so without an OPF each reading
    /// made a new one, and a saved device no longer knew its book.
    @Test("a book without an OPF stays the same book, added when it was")
    func identityWithoutOPF() throws {
        let temporary = try TemporaryFolder()
        let (library, _) = try Library.create(at: try temporary.folder("Lib"))
        try temporary.write("Lib/Unknown/Größe (1)/Größe.cbz", data: SyntheticComic(seed: 1).data())
        var first = try #require(try rebuilder.rebuild(library).entries.first)
        first.book.addedAt = Date(timeIntervalSince1970: 1_000_000)

        // The index may spell an umlaut the other way round than the disk does.
        let again = try rebuilder.rebuild(
            library, knownFolders: [first.id: first.folder.decomposedStringWithCanonicalMapping],
            knownDates: [first.id: first.book.addedAt])
        let entry = try #require(again.entries.first)
        #expect(entry.id == first.id)
        #expect(entry.formats.map(\.bookID) == [first.id])
        #expect(entry.book.addedAt == first.book.addedAt)
    }

    /// The book was moved in the Finder, and a comic put where it had been.
    @Test("a book without an OPF does not take the identity of one that has moved")
    func identityElsewhere() throws {
        let temporary = try TemporaryFolder()
        let (library, _) = try library(temporary, titles: ["One"])
        let one = try #require(try rebuilder.rebuild(library).entries.first)
        let author = library.root.appendingPathComponent("Author, An")
        try FileManager.default.moveItem(
            at: author.appendingPathComponent("One (1)"), to: author.appendingPathComponent("Moved (1)"))
        try temporary.write("Lib/Author, An/One (1)/comic.cbz", data: SyntheticComic(seed: 2).data())

        let result = try rebuilder.rebuild(library, knownFolders: [one.id: one.folder])
        #expect(result.entries.count == 2)
        #expect(result.entries.first { $0.id == one.id }?.folder == "Author, An/Moved (1)")
        #expect(result.duplicateFolders.isEmpty)
    }

    // MARK: Shelves inside shelves

    /// The innermost shelf made first and hung in later is an ordinary way to
    /// arrive at a tree, and it leaves the list in child-before-parent order.
    @Test("three levels of shelves are written parents first, whatever order they come in")
    func threeLevels() async throws {
        let index = try LibraryIndex(inMemory: "three-levels")
        let top = Shelf(name: "Fiction")
        let middle = Shelf(name: "Sci-Fi", parentID: top.id)
        let bottom = Shelf(name: "Space Opera", parentID: middle.id)
        try await index.saveShelves([bottom, middle, top])
        #expect(try await index.shelfIDs() == [top.id, middle.id, bottom.id])
    }

    /// Only a file edited by hand can hold these; the index must not refuse the
    /// whole library over them.
    @Test("a shelf whose parent is missing, or that contains itself, is left out")
    func brokenTree() async throws {
        let index = try LibraryIndex(inMemory: "broken-tree")
        let good = Shelf(name: "Fiction")
        let lost = Shelf(name: "Lost", parentID: UUID())
        let loop = UUID()
        try await index.saveShelves([lost, Shelf(id: loop, name: "Loop", parentID: loop), good])
        #expect(try await index.shelfIDs() == [good.id])
    }

    // MARK: Writing the result

    @Test("a rebuild that cannot be written leaves the index and library.json as they were")
    func failedWriteKeepsTheOldIndex() async throws {
        let temporary = try TemporaryFolder()
        let made = try library(temporary, titles: ["Emma", "Persuasion"])
        let index = try LibraryIndex(library: made.library)
        let before = try await rebuild(made.library, made.descriptor, index)
        #expect(try await index.count() == 2)

        // A trigger that refuses one book, which is a disk that fills up
        // halfway through as far as the transaction is concerned.
        let queue = try DatabaseQueue(path: made.library.indexURL.path)
        try await queue.write {
            try $0.execute(
                sql: """
                    CREATE TRIGGER refuse BEFORE INSERT ON books WHEN NEW.title = 'Refused'
                    BEGIN SELECT RAISE(ABORT, 'no room'); END
                    """)
        }
        try queue.close()

        var result = try rebuilder.rebuild(made.library)
        result.shelfPathsSeen = ["Somewhere"]
        result.entries.append(
            LibraryEntry(book: Book(title: "Refused", authors: ["B"]), number: 9, folder: "B/Refused (9)"))
        await #expect(throws: (any Error).self) {
            _ = try await IndexRebuilder.store(
                result, in: made.library, descriptor: before, index: index)
        }
        #expect(try await index.count() == 2)
        #expect(try await index.shelfIDs().isEmpty)
        #expect(try made.library.readDescriptor().shelves.isEmpty)
    }

    /// What the window changed in `library.json` while the folders were being
    /// read must still be there afterwards.
    @Test("storing a rebuild keeps what was written to library.json meanwhile")
    func storeKeepsLaterChanges() async throws {
        let temporary = try TemporaryFolder()
        let made = try library(temporary, titles: ["Emma"])
        let index = try LibraryIndex(library: made.library)
        let result = try rebuilder.rebuild(made.library)

        var meanwhile = made.descriptor
        meanwhile.savedDevices = [SavedDevice(name: "Kindle")]
        try made.library.write(meanwhile)

        let stored = try await IndexRebuilder.store(
            result, in: made.library, descriptor: made.descriptor, index: index)
        #expect(stored.savedDevices.map(\.name) == ["Kindle"])
        #expect(stored.nextBookNumber == 2)
        #expect(try made.library.readDescriptor() == stored)
    }

    // MARK: Opening

    @Test("a damaged index is set aside, not deleted, and the books come back")
    func damagedIndex() async throws {
        let temporary = try TemporaryFolder()
        let made = try library(temporary, titles: ["Emma", "Persuasion"])
        let rubbish = Data(repeating: 0x2A, count: 9_000)
        try rubbish.write(to: made.library.indexURL)

        let opened = try await IndexOpening.open(made.library)
        #expect(opened.needsRebuild)
        let aside = try #require(opened.setAside)
        #expect(try Data(contentsOf: aside) == rubbish)

        _ = try await rebuild(made.library, made.descriptor, opened.index)
        #expect(try await opened.index.count() == 2)
    }

    /// The header is fine and a page further in is not: SQLite opens it, and
    /// only a query much later would have noticed.
    @Test("damage in the middle of the file is found on opening")
    func damageInside() async throws {
        let temporary = try TemporaryFolder()
        let made = try library(temporary, titles: ["Emma"])
        do {
            let index = try LibraryIndex(library: made.library)
            _ = try await rebuild(made.library, made.descriptor, index)
            // Everything into the one file the test is about to damage.
            try await index.vacuum()
        }
        let queue = try DatabaseQueue(path: made.library.indexURL.path)
        try await queue.writeWithoutTransaction { try $0.execute(sql: "PRAGMA journal_mode = DELETE") }
        try queue.close()
        var bytes = try Data(contentsOf: made.library.indexURL)
        // Past the schema, so the tables themselves are still found.
        let start = bytes.count / 2
        bytes.replaceSubrange(start..., with: Data(repeating: 0x2A, count: bytes.count - start))
        try bytes.write(to: made.library.indexURL)

        let opened = try await IndexOpening.open(made.library)
        #expect(opened.setAside != nil)
        #expect(opened.needsRebuild)
    }

    @Test("a second damaged index does not displace the first one set aside")
    func setAsideTwice() async throws {
        let temporary = try TemporaryFolder()
        let made = try library(temporary, titles: ["Emma"])
        var kept: Set<URL> = []
        for _ in 1...2 {
            try Data(repeating: 0x2A, count: 9_000).write(to: made.library.indexURL)
            kept.insert(try #require(try await IndexOpening.open(made.library).setAside))
        }
        #expect(kept.count == 2)
        #expect(kept.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    @Test("a missing index asks for a rebuild when there are books, and only then")
    func missingIndex() async throws {
        let temporary = try TemporaryFolder()
        let made = try library(temporary, titles: ["Emma"])
        let first = try await IndexOpening.open(made.library)
        #expect(first.needsRebuild)
        #expect(first.setAside == nil)
        _ = try await rebuild(made.library, made.descriptor, first.index)
        #expect(try await IndexOpening.open(made.library).needsRebuild == false)

        let (empty, _) = try Library.create(at: try temporary.folder("Empty"))
        #expect(try await IndexOpening.open(empty).needsRebuild == false)
    }

    /// An index that knows no book makes every book an orphan, and the sheet
    /// that lists orphans offers them to the Trash.
    @Test("nothing is offered for the Trash while the index is empty")
    func orphansRefusedOnAnEmptyIndex() throws {
        let temporary = try TemporaryFolder()
        let made = try library(temporary, titles: ["Emma", "Persuasion"])
        #expect(throws: OrphanedFolders.Failure.indexIsEmpty) {
            try OrphanedFolders.findForCleanup(in: made.library, knownFolders: [])
        }
        let known: Set<String> = ["Author, An/Emma (1)"]
        #expect(
            try OrphanedFolders.findForCleanup(in: made.library, knownFolders: known).map(\.path)
                == ["Author, An/Persuasion (2)"])

        // Folders with no book in them are debris whatever the index says.
        let (bare, _) = try Library.create(at: try temporary.folder("Bare"))
        try temporary.write("Bare/A/Left (1)/cover.png", text: "x")
        #expect(try OrphanedFolders.findForCleanup(in: bare, knownFolders: []).count == 1)
    }

    // MARK: Two folders, one identity

    @Test("a folder duplicated in the Finder is reported, and the original stays")
    func duplicatedFolder() throws {
        let temporary = try TemporaryFolder()
        let made = try library(temporary, titles: ["Emma"])
        let author = made.library.root.appendingPathComponent("Author, An")
        try FileManager.default.copyItem(
            at: author.appendingPathComponent("Emma (1)"), to: author.appendingPathComponent("Emma (1) Kopie"))

        let result = try rebuilder.rebuild(made.library)
        #expect(result.entries.map(\.folder) == ["Author, An/Emma (1)"])
        #expect(
            result.duplicateFolders == [
                .init(folder: "Author, An/Emma (1) Kopie", kept: "Author, An/Emma (1)")
            ])
    }

    @Test("the folder the index already knew is the one that is kept")
    func knownFolderWins() throws {
        let temporary = try TemporaryFolder()
        let made = try library(temporary, titles: ["Emma"])
        let author = made.library.root.appendingPathComponent("Author, An")
        try FileManager.default.copyItem(
            at: author.appendingPathComponent("Emma (1)"), to: author.appendingPathComponent("Emma (7)"))
        let id = try #require(try rebuilder.rebuild(made.library).entries.first?.id)

        // Lower case, as APFS may hand it back: the same folder.
        let result = try rebuilder.rebuild(made.library, knownFolders: [id: "author, an/Emma (7)"])
        #expect(result.entries.map(\.folder) == ["Author, An/Emma (7)"])
        #expect(result.duplicateFolders.map(\.folder) == ["Author, An/Emma (1)"])
    }
}
