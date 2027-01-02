import Foundation
import Testing

@testable import ShelfCore

/// The promise ADR 0021 makes about the file somebody already had: it goes to
/// the Trash, and where the Trash will not have it, it stays. Whatever happens
/// in between – a refusing Trash, a second write, a process that dies between
/// the two renames, another program writing the same file – the original's bytes
/// are still somewhere afterwards.
@Suite("An EPUB's original is never lost")
struct EPUBOriginalSafetyTests {

    /// One book in a library, with whatever EPUBs it is given.
    private struct Fixture {
        let folder: TemporaryFolder
        let library: Library
        let index: LibraryIndex
        let entry: LibraryEntry
        var bookFolder: URL { library.root.appendingPathComponent(entry.folder, isDirectory: true) }
        func file(_ name: String = "book.epub") -> URL { bookFolder.appendingPathComponent(name) }

        /// The contents of every file below the book's folder, hidden or not.
        func everything() -> [Data] {
            let walker = FileManager.default.enumerator(at: bookFolder, includingPropertiesForKeys: nil, options: [])
            return (walker?.allObjects as? [URL] ?? []).compactMap { try? Data(contentsOf: $0) }
        }
    }

    private static func fixture(
        _ files: [String: Data], wanting title: String = "New Title"
    ) async throws -> Fixture {
        let folder = try TemporaryFolder()
        let root = try folder.folder("library")
        let id = UUID()
        var formats: [BookFormat] = []
        for (name, data) in files.sorted(by: { $0.key < $1.key }) {
            _ = try folder.write("library/Author/Book (1)/\(name)", data: data)
            formats.append(
                BookFormat(
                    bookID: id, format: .epub, fileName: name, byteSize: Int64(data.count), sha256: "old-\(name)",
                    modifiedAt: Date()))
        }
        let entry = LibraryEntry(
            book: Book(id: id, title: title, authors: ["Author"]), number: 1, folder: "Author/Book (1)",
            formats: formats)
        let index = try LibraryIndex(inMemory: "original-safety-\(UUID().uuidString)")
        try await index.save(entry)
        return Fixture(folder: folder, library: Library(root: root), index: index, entry: entry)
    }

    private static func original(_ title: String = "Old Title") -> Data {
        EPUBWriteTests.book(title: title, author: "Author")
    }

    // MARK: A Trash that refuses

    @Test("two writes with a Trash that refuses both times keep both originals")
    func refusingTrashTwice() async throws {
        let first = Self.original("First")
        let second = Self.original("Second")
        let fixture = try await Self.fixture(["book.epub": first])
        for content in [second, Self.original("Third")] {
            _ = try EPUBFileReplacement.replace(
                with: content, at: fixture.file(), bookID: fixture.entry.id, disposal: .none)
        }
        #expect(fixture.everything().contains(first))
        #expect(fixture.everything().contains(second))
    }

    // MARK: Dying between the two renames

    /// The folder as it is when the process ends after the original was set
    /// aside and before the new file took its place.
    private static func strand(_ fixture: Fixture, as aside: String) throws {
        let target = fixture.bookFolder.appendingPathComponent(aside)
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: fixture.file(), to: target)
        try Self.original("Half done").write(
            to: fixture.bookFolder.appendingPathComponent(".shelf-epub-write-11111111.part"))
    }

    /// The hidden folder this version uses, and the name an older one gave.
    private static let asides = [
        ".shelf-epub-original-22222222/book.epub", ".shelf-epub-write-22222222-original.part",
    ]

    @Test("a book a crash left without its EPUB has it back when the command is used again", arguments: asides)
    func strandedOriginalComesBack(_ aside: String) async throws {
        let original = Self.original()
        let fixture = try await Self.fixture(["book.epub": original])
        try Self.strand(fixture, as: aside)

        guard case .success = EPUBWrite.plan(for: fixture.entry, library: fixture.library) else {
            Issue.record("the book still has no EPUB")
            return
        }
        #expect(try Data(contentsOf: fixture.file()) == original)
    }

    @Test("opening the library, and rebuilding its index, bring it back as well", arguments: [true, false])
    func strandedOriginalComesBackOnItsOwn(_ byOpening: Bool) async throws {
        let original = Self.original()
        let fixture = try await Self.fixture(["book.epub": original])
        try Self.strand(fixture, as: Self.asides[0])
        if byOpening {
            #expect(
                EPUBFileReplacement.restoreStranded(root: fixture.library.root, entries: [fixture.entry])
                    == [fixture.entry.id])
        } else {
            let found = try IndexRebuilder(makeHasher: PortableSHA256Hasher.factory).rebuild(fixture.library)
            #expect(found.entries.first?.formats.map(\.fileName) == ["book.epub"])
        }
        #expect(try Data(contentsOf: fixture.file()) == original)
    }

    @Test("an original the Trash refused does not come back for an EPUB somebody has since removed")
    func aRemovedBookStaysRemoved() async throws {
        let fixture = try await Self.fixture(["book.epub": Self.original()])
        _ = try EPUBFileReplacement.replace(
            with: Self.original("New"), at: fixture.file(), bookID: fixture.entry.id, disposal: .none)
        try FileManager.default.removeItem(at: fixture.file())
        #expect(EPUBFileReplacement.restoreStranded(root: fixture.library.root, entries: [fixture.entry]).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.file().path))
    }

    @Test("of two originals set aside, the one the interrupted write displaced comes back")
    func theNewestOriginalComesBack() async throws {
        let fixture = try await Self.fixture(["book.epub": Self.original("First")])
        let second = Self.original("Second")
        _ = try EPUBFileReplacement.replace(
            with: second, at: fixture.file(), bookID: fixture.entry.id, disposal: .none)
        for name in try FileManager.default.contentsOfDirectory(atPath: fixture.bookFolder.path)
        where name.hasPrefix(EPUBFileReplacement.asidePrefix) {
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSinceNow: -60)],
                ofItemAtPath: fixture.bookFolder.appendingPathComponent(name).path)
        }
        try Self.strand(fixture, as: Self.asides[0])
        #expect(EPUBFileReplacement.restoreStranded(in: fixture.bookFolder))
        #expect(try Data(contentsOf: fixture.file()) == second)
    }

    // MARK: Changed since the plan

    @Test("a file another program changed after the plan was shown is not written over")
    func changedSincePlanned() async throws {
        let fixture = try await Self.fixture(["book.epub": Self.original()])
        let plan = EPUBWrite.plan(for: [fixture.entry], library: fixture.library)
        #expect(plan.books.first?.hasChange == true)

        let elsewhere = Self.original("Changed elsewhere")
        try elsewhere.write(to: fixture.file())
        let report = await EPUBWrite.run(
            plan.books, entries: [fixture.entry.id: fixture.entry], library: fixture.library, index: fixture.index,
            disposal: .none)

        #expect(report.failed == 1)
        #expect(report.succeeded == 0)
        #expect(try Data(contentsOf: fixture.file()) == elsewhere)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.bookFolder.path) == ["book.epub"])
    }

    // MARK: Two EPUBs in one book

    @Test("of two EPUBs in one book the planned one is written, and the index says so about that one only")
    func twoEPUBs() async throws {
        let fixture = try await Self.fixture(["a.epub": Self.original(), "b.epub": Self.original()])
        let other = try Data(contentsOf: fixture.file("b.epub"))
        let plan = EPUBWrite.plan(for: [fixture.entry], library: fixture.library)
        #expect(plan.books.first?.fileName == "a.epub")

        let report = await EPUBWrite.run(
            plan.books, entries: [fixture.entry.id: fixture.entry], library: fixture.library, index: fixture.index,
            disposal: .none)
        #expect(report.succeeded == 1)
        #expect(report.failed == 0)
        #expect(try Data(contentsOf: fixture.file("b.epub")) == other)

        let formats = try #require(try await fixture.index.entry(id: fixture.entry.id)).formats
        #expect(formats.map(\.fileName).sorted() == ["a.epub", "b.epub"])
        #expect(formats.first { $0.fileName == "b.epub" }?.sha256 == "old-b.epub")
        #expect(formats.first { $0.fileName == "a.epub" }?.sha256 != "old-a.epub")
    }

    @Test("a book that was written although the index refused it is not reported as unchanged")
    func writtenWithoutIndex() async throws {
        let fixture = try await Self.fixture(["book.epub": Self.original()])
        // The same file listed twice, which the index has a constraint against.
        var clashing = fixture.entry
        let pdf = BookFormat(
            bookID: clashing.id, format: .pdf, fileName: "x.pdf", byteSize: 1, sha256: "x", modifiedAt: Date())
        clashing.formats += [pdf, pdf]
        let plan = EPUBWrite.plan(for: [clashing], library: fixture.library)
        let report = await EPUBWrite.run(
            plan.books, entries: [clashing.id: clashing], library: fixture.library, index: fixture.index,
            disposal: .none)

        #expect(try EPUBMetadata.read(url: fixture.file()).book.title == "New Title")
        #expect(report.succeeded == 1)
        #expect(report.failed == 0)
        #expect(report.withoutIndex == ["New Title"])
        #expect(report.keptBeside.map(\.title) == ["New Title"])
        let record = try String(contentsOf: EPUBWriteManifest.url(in: fixture.library), encoding: .utf8)
        #expect(record.contains("New Title"))
    }
}
