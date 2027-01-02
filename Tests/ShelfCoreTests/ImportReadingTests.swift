import Foundation
import Testing

@testable import ShelfCore
@testable import ShelfFixtures

/// What an import takes from beside a book file, and what it says about a file
/// it could not read. The window and `shelf-tool` both read through this.
@Suite("Reading the files of an import")
struct ImportReadingTests {

    private static func reading() -> ImportReading {
        ImportReading(
            makeHasher: PortableSHA256Hasher.factory,
            readFile: { BookFileReader.read(url: $0, format: $1) })
    }

    private static func read(_ urls: [URL]) -> ImportReading {
        var reading = Self.reading()
        for url in urls.sorted(by: { $0.path < $1.path }) { reading.add(url) }
        return reading
    }

    private static func epub(_ title: String, coverSeed: UInt8 = 1) -> Data {
        SyntheticEPUB(
            book: Book(title: title, authors: ["Jane Austen"]),
            cover: MinimalPNG.cover(width: 8, height: 12, seed: coverSeed)
        ).data()
    }

    /// The picture a run would write.
    private static func cover(of candidate: ImportCandidate) -> Data? {
        candidate.cover?.data(
            bookFile: candidate.source, format: candidate.format,
            readBook: { BookFileReader.read(url: $0, format: $1) })
    }

    // MARK: Whose metadata.opf it is

    @Test("one metadata.opf in a folder of several books names none of them")
    func aPile() throws {
        let folder = try TemporaryFolder()
        try OPFDocument.write(Book(title: "Stray", authors: []), to: folder.url)
        let files = try ["Emma", "Persuasion", "Dune"].map {
            try folder.write("\($0).epub", data: Self.epub($0))
        }

        let all = Self.read(files).candidates
        #expect(all.map(\.book.title) == ["Dune", "Emma", "Persuasion"])
        #expect(Set(all.map(\.book.id)).count == 3)
        #expect(ImportPlanner.plan(candidates: all).newBookCount == 3)

        // The neighbours on the disk decide, not the ones that were chosen.
        let one = Self.read([files[0]]).candidates
        #expect(one.map(\.book.title) == ["Emma"])
    }

    @Test("a flat export's OPF describes the file of the same name")
    func flatExport() throws {
        let folder = try TemporaryFolder()
        var record = Book(title: "Emma, my copy", authors: ["Jane Austen"], rating: 8)
        record.shelves = ["Classics/English"]
        let opf = OPFDocument.render(record)
        try folder.write("Emma.opf", text: opf)
        let chosen = MinimalPNG.cover(width: 9, height: 9, seed: 7)
        try folder.write("Emma.png", data: chosen)
        let files = [
            try folder.write("Emma.epub", data: Self.epub("Emma")),
            try folder.write("Dune.epub", data: Self.epub("Dune")),
        ]

        let read = Self.read(files).candidates
        #expect(read.map(\.book.title) == ["Dune", "Emma, my copy"])
        let emma = try #require(read.last)
        #expect(emma.book.id == record.id)
        #expect(emma.book.rating == 8)
        #expect(emma.book.shelves == ["Classics/English"])
        #expect(Self.cover(of: emma) == chosen)
        #expect(read.first?.cover == .bookFile)
    }

    @Test("a book's own folder: the record and the chosen cover win over the file")
    func bookFolder() throws {
        let folder = try TemporaryFolder()
        let record = Book(title: "Emma, my copy", authors: ["Jane Austen"], isRead: true)
        try OPFDocument.write(record, to: folder.url)
        let chosen = MinimalPNG.cover(width: 9, height: 9, seed: 7)
        try folder.write("cover.png", data: chosen)
        let files = [
            try folder.write("Emma.epub", data: Self.epub("Emma")),
            try folder.write("Emma.pdf", data: SyntheticPDF(book: Book(title: "Emma")).data()),
        ]

        let read = Self.read(files).candidates
        #expect(read.map(\.book.id) == [record.id, record.id])
        #expect(read.allSatisfy { $0.book.isRead && Self.cover(of: $0) == chosen })
    }

    @Test("a cover beside a book nobody described is not believed")
    func coverWithoutARecord() throws {
        let folder = try TemporaryFolder()
        try folder.write("cover.png", data: MinimalPNG.cover(width: 9, height: 9, seed: 7))
        let file = try folder.write("Emma.epub", data: Self.epub("Emma", coverSeed: 3))
        let read = try #require(Self.read([file]).candidates.first)
        #expect(Self.cover(of: read) == MinimalPNG.cover(width: 8, height: 12, seed: 3))
    }

    // MARK: What a candidate holds

    /// A plan is kept until the sheet is closed, with every candidate in it.
    @Test("a candidate holds no picture, wherever the cover comes from")
    func holdsNoPicture() throws {
        let folder = try TemporaryFolder()
        try OPFDocument.write(Book(title: "Emma", authors: []), to: folder.url)
        try folder.write("cover.png", data: MinimalPNG.cover(width: 9, height: 9, seed: 7))
        let beside = try folder.write("Emma.epub", data: Self.epub("Emma"))
        let inside = try folder.write("sub/Dune.epub", data: Self.epub("Dune"))

        let read = Self.read([beside, inside]).candidates
        #expect(read.count == 2)
        #expect(read.allSatisfy { Self.dataBytes(in: $0) == 0 })
    }

    /// Every byte of `Data` anywhere inside a value.
    private static func dataBytes(in value: Any) -> Int {
        if let data = value as? Data { return data.count }
        return Mirror(reflecting: value).children.reduce(0) { $0 + dataBytes(in: $1.value) }
    }

    // MARK: Out and back in

    @Test(
        "an exported book comes back with everything it had",
        arguments: [ExportOptions.Structure.flat, .authorTitle])
    func roundTrip(structure: ExportOptions.Structure) async throws {
        let temporary = try TemporaryFolder()
        let library = Library(root: try temporary.folder("library"))
        try library.write(LibraryDescriptor(name: "Source"))
        var book = Book(
            title: "Emma", authors: ["Jane Austen"], rating: 8, isRead: true, tags: ["Classic"])
        book.shelves = ["Classics/English"]
        let data = Self.epub("Emma")
        let file = try temporary.write("library/A/Emma (1)/Emma.epub", data: data)
        let chosen = MinimalPNG.cover(width: 9, height: 9, seed: 7)
        try temporary.write("library/A/Emma (1)/cover.png", data: chosen)
        let entry = LibraryEntry(
            book: book, number: 1, folder: "A/Emma (1)",
            formats: [
                BookFormat(
                    bookID: book.id, format: .epub, fileName: "Emma.epub", byteSize: Int64(data.count),
                    sha256: try FileDigest.sha256(of: file, makeHasher: PortableSHA256Hasher.factory))
            ])

        let archive = try temporary.folder("archive")
        var options = ExportPreset.archive.options
        options.structure = structure
        let export = ExportPlanner.plan(
            entries: [entry], libraryRoot: library.root, destination: archive, options: options,
            manifest: .init())
        _ = try await ExportRunner(makeHasher: PortableSHA256Hasher.factory)
            .run(.init(destination: archive, plan: export, libraryName: "Source"), manifest: .init())

        let exported = export.operations.filter { $0.kind == .bookFile }
            .map { archive.appendingPathComponent($0.destinationPath) }
        let (fresh, descriptor) = try Library.create(at: try temporary.folder("fresh"))
        let index = try LibraryIndex(library: fresh)
        let plan = ImportPlanner.plan(candidates: Self.read(exported).candidates)
        let after = try await ShelfRegistration.register(
            plan.shelfPaths, in: fresh, descriptor: descriptor, index: index)
        _ = try await ImportRunner(makeHasher: PortableSHA256Hasher.factory).run(
            .init(library: fresh, plan: plan, sourceDescription: "archive"),
            saveBatch: { try await index.save($0) })

        let back = try #require(try await index.allEntries().first)
        #expect(back.book.id == book.id)
        #expect(back.book.rating == 8)
        #expect(back.book.isRead)
        #expect(back.book.tags == ["Classic"])
        #expect(back.book.shelves == ["Classics/English"])
        #expect(try fresh.readDescriptor().shelves == after.shelves)
        #expect(after.shelves.count == 2)
        let folder = fresh.root.appendingPathComponent(back.folder)
        #expect(try Data(contentsOf: #require(CoverFile.url(in: folder))) == chosen)
    }

    // MARK: Files that cannot be read

    @Test("a file that cannot be read is named, in the plan and in the report")
    func unreadable() async throws {
        let temporary = try TemporaryFolder()
        let good = try temporary.write("source/Emma.epub", data: Self.epub("Emma"))
        // A link to nothing rather than missing permissions: root, which the
        // Linux job runs as, reads a file whatever its permissions say.
        let gone = temporary.url.appendingPathComponent("source/Gone.epub")
        try FileManager.default.createSymbolicLink(
            at: gone, withDestinationURL: temporary.url.appendingPathComponent("nowhere.epub"))

        let reading = Self.read([good, gone])
        #expect(reading.leftOut.map(\.reason.rawValue) == ["unreadable"])

        let plan = ImportPlanner.plan(candidates: reading.candidates, leftOut: reading.leftOut)
        #expect(plan.skipped.map(\.path) == [gone.path])
        let (library, _) = try Library.create(at: try temporary.folder("Lib"))
        let outcome = try await ImportRunner(makeHasher: PortableSHA256Hasher.factory)
            .run(.init(library: library, plan: plan, sourceDescription: "test"))
        #expect(outcome.report.rendered().contains(gone.path))
    }

    @Test("a file without read permission is left out by name")
    func noPermission() throws {
        let temporary = try TemporaryFolder()
        let file = try temporary.write("Locked.epub", data: Self.epub("Locked"))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        // Root reads it anyway; then there is nothing to test.
        guard !FileManager.default.isReadableFile(atPath: file.path) else { return }
        let reading = Self.read([file])
        #expect(reading.candidates.isEmpty)
        #expect(reading.leftOut.map(\.path) == [file.path])
    }

    // MARK: What the runner could not write

    @Test("a cover that is gone when the run gets to it is a warning, not a lost book")
    func coverGone() async throws {
        let temporary = try TemporaryFolder()
        let file = try temporary.write("source/Emma.epub", data: Self.epub("Emma"))
        try OPFDocument.write(Book(title: "Emma", authors: []), to: temporary.url.appendingPathComponent("source"))
        let picture = try temporary.write("source/cover.png", data: MinimalPNG.cover(width: 9, height: 9, seed: 7))
        let (library, _) = try Library.create(at: try temporary.folder("Lib"))
        let plan = ImportPlanner.plan(candidates: Self.read([file]).candidates)
        try FileManager.default.removeItem(at: picture)

        let report = try await ImportRunner(makeHasher: PortableSHA256Hasher.factory)
            .run(.init(library: library, plan: plan, sourceDescription: "test")).report
        #expect(report.failures.isEmpty)
        #expect(report.newBooks == 1)
        #expect(report.warnings.contains { $0.message.contains("cover") })
    }

    @Test("a metadata.opf that could not be written is a warning in the report")
    func opfNotWritten() async throws {
        let temporary = try TemporaryFolder()
        let file = try temporary.write("source/Emma.epub", data: Self.epub("Emma"))
        let (library, _) = try Library.create(at: try temporary.folder("Lib"))
        let plan = ImportPlanner.plan(candidates: Self.read([file]).candidates)
        guard case .newBook(let new)? = plan.operations.first else {
            Issue.record("expected a new book")
            return
        }
        // A folder where the file has to go. It stops root as well.
        try temporary.write("Lib/\(new.folder)/\(OPFDocument.fileName)/blocker", text: "x")

        let report = try await ImportRunner(makeHasher: PortableSHA256Hasher.factory)
            .run(.init(library: library, plan: plan, sourceDescription: "test")).report
        #expect(report.failures.isEmpty)
        #expect(report.warnings.contains { $0.message.contains(OPFDocument.fileName) })
    }

    @Test("books the index did not take are a warning in the report")
    func indexNotWritten() async throws {
        struct Refused: Error {}
        let temporary = try TemporaryFolder()
        let file = try temporary.write("source/Emma.epub", data: Self.epub("Emma"))
        let (library, _) = try Library.create(at: try temporary.folder("Lib"))
        let plan = ImportPlanner.plan(candidates: Self.read([file]).candidates)
        let report = try await ImportRunner(makeHasher: PortableSHA256Hasher.factory).run(
            .init(library: library, plan: plan, sourceDescription: "test"),
            saveBatch: { _ in throw Refused() }
        ).report
        #expect(report.failures.isEmpty)
        #expect(report.rendered().contains("Rebuild Index from Folders"))
    }
}
