import Foundation
import GRDB
import Testing

@testable import ShelfCore
@testable import ShelfFixtures

/// The counting protocol, and the bridge from a Calibre library to the
/// importer that was already there.
@Suite("Importing from Calibre")
struct CalibreImportTests {

    /// A closure and not a returned tuple. `TemporaryFolder` deletes its folder
    /// in `deinit`, and a caller writing `let (_, library, _) = try fixture()`
    /// throws the folder away on the spot — the library value survives, every
    /// file it points at does not, and eight tests failed at once with numbers
    /// that all looked like nought.
    private func withFixture(
        count: Int = 5, quirks: Bool = true,
        _ body: (CalibreLibrary, URL) throws -> Void
    ) throws {
        let root = try TemporaryFolder()
        let folder = root.url.appending(path: "Calibre Library")
        let cache = root.url.appending(path: "cache")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try SyntheticCalibreLibrary.write(to: folder, options: .init(count: count, includeQuirks: quirks))
        let library = try CalibreReader().read(folder: folder, cacheDirectory: cache)
        try withExtendedLifetime(root) { try body(library, folder) }
    }

    // MARK: The counting protocol

    /// Both sides, because they disagree: `data` is what the library believes
    /// and the folder is what it has. A count from one of them alone is the one
    /// that makes an import look fine and then fail halfway.
    @Test("the census counts the database and the disk, and says where they differ")
    func census() throws {
        try withFixture() { library, _ in
            let census = CalibreCensusTaker(freeSpace: { _ in 1_000_000_000 })
                .take(of: library, destination: URL(fileURLWithPath: "/tmp"))

            #expect(census.books == 5)
            #expect(census.authors == 3)
            #expect(census.series == 2)
            #expect(census.tags == 3)
            // Five books, five listed EPUBs, one of which is not on the disk.
            #expect(census.formats[.epub] == 4)
            #expect(census.missingFiles.count == 1)
            #expect(census.orphanFiles.count == 1)
            #expect(census.booksWithoutCover == 1)
            #expect(census.totalBytes > 0)
            #expect(census.customColumns.count == 4)
            #expect(census.unknownColumns.count == 1)
        }
    }

    /// The same 5 % `ImportPlan` uses, so the sheet and the runner cannot
    /// disagree about what "enough room" means (ADR 0002, decision 5).
    @Test("room needed is the payload plus five per cent, and it is checked")
    func roomNeeded() throws {
        try withFixture() { library, _ in
            let tight = CalibreCensusTaker(freeSpace: { _ in 1 })
                .take(of: library, destination: URL(fileURLWithPath: "/tmp"))
            #expect(tight.requiredBytes > tight.totalBytes)
            #expect(tight.requiredBytes == Int64((Double(tight.totalBytes) * ImportPlan.freeSpaceMargin).rounded(.up)))
            #expect(tight.hasRoom == false)
            #expect(!tight.mayImport)

            let roomy = CalibreCensusTaker(freeSpace: { _ in 1_000_000_000 })
                .take(of: library, destination: URL(fileURLWithPath: "/tmp"))
            #expect(roomy.hasRoom == true)
            #expect(roomy.mayImport)
        }
    }

    /// Nobody has chosen a destination yet, so there is no free-space line —
    /// rather than a guess, or a zero that reads as "no room".
    @Test("with no destination there is no free-space answer at all")
    func noDestination() throws {
        try withFixture() { library, _ in
            let census = CalibreCensusTaker().take(of: library)
            #expect(census.availableBytes == nil)
            #expect(census.hasRoom == nil)
            #expect(census.mayImport)
            #expect(!census.lines().contains { $0.contains("Free at the destination") })
        }
    }

    /// `cover.jpg` and `metadata.opf` are furniture, not orphans. A real orphan
    /// is a book file Calibre left behind when a format was removed from the
    /// library but not from the folder.
    @Test("only a book file counts as an orphan")
    func orphansAreBooks() throws {
        try withFixture() { library, _ in
            let census = CalibreCensusTaker().take(of: library)
            #expect(census.orphanFiles == ["Le Guin, Ursula K./An Orphan (999)/orphan.epub"])
        }
    }

    // MARK: The bridge

    @Test("every file that is there becomes a candidate, with Calibre's metadata")
    func candidates() throws {
        try withFixture() { library, _ in
            let read = CalibreImportSource(makeHasher: PortableSHA256Hasher.factory).read(library)

            #expect(read.candidates.count == 4)
            #expect(read.missingFiles.count == 1)
            let first = try #require(read.candidates.first)
            #expect(first.format == .epub)
            #expect(first.sha256.count == 64)
            #expect(first.book.publisher == "Gollancz")
            #expect(!first.book.tags.isEmpty)
        }
    }

    /// Calibre's UUID travels on the candidate, which is what lets a resumed
    /// import rejoin its own books rather than copying them again.
    @Test("the candidate carries Calibre's UUID, not a fresh one")
    func candidateKeepsTheUUID() throws {
        try withFixture() { library, _ in
            let read = CalibreImportSource(makeHasher: PortableSHA256Hasher.factory).read(library)
            let fromDatabase = Set(library.books.map(\.book.id))
            #expect(read.candidates.allSatisfy { fromDatabase.contains($0.book.id) })
        }
    }

    /// Somebody who replaced a bad cover did it in Calibre, next to the book.
    /// Reading the EPUB again would quietly undo that.
    @Test("the cover comes from Calibre's cover.jpg, and is named after its bytes")
    func coverComesFromTheFolder() throws {
        try withFixture() { library, _ in
            let read = CalibreImportSource(makeHasher: PortableSHA256Hasher.factory).read(library)
            let withCover = try #require(read.candidates.first { $0.cover != nil })
            // Calibre calls it `cover.jpg` whatever the bytes are; `CoverFile` names
            // it after what it actually holds, so a PNG arrives as `cover.png`.
            guard case .file(let url)? = withCover.cover else {
                Issue.record("expected the file in Calibre's folder")
                return
            }
            #expect(url.lastPathComponent == "cover.jpg")
            #expect(try CoverFile.name(for: Data(contentsOf: url)) == "cover.png")
        }
    }

    @Test("a book the database lists and the disk has not got is reported, not imported")
    func missingFileIsReported() throws {
        try withFixture() { library, _ in
            let read = CalibreImportSource(makeHasher: PortableSHA256Hasher.factory).read(library)
            #expect(
                read.missingFiles == ["Clarke, Susanna/Synthetic Book 3 (3)/Synthetic Book 3 - Clarke, Susanna.epub"])
            // The plan names it from here on, and so does the report.
            #expect(read.leftOut.map(\.reason) == [.missing])
            // And the other four came through regardless.
            #expect(read.candidates.count == 4)
        }
    }

    /// The custom values are on the *book*, because the book is what the
    /// planner and the runner carry. The first version kept them in a field of
    /// `CalibreBook` beside the book, and every one of them was dropped
    /// silently — nothing fails when a dictionary is empty.
    @Test("the custom column values ride on the book into the import")
    func customValuesReachTheCandidate() throws {
        try withFixture() { library, _ in
            let read = CalibreImportSource(makeHasher: PortableSHA256Hasher.factory).read(library)
            let first = try #require(read.candidates.first)
            #expect(first.book.customValues["pages"] != nil)
            #expect(first.book.customValues["shelf_note"] != nil)
        }
    }

    /// Calibre writes `isoformat(sep=" ")`, which has microseconds whenever the
    /// clock had them. Unread, the book was "added today".
    @Test(
        "a time with fractions of a second is read, in Calibre's spelling and in the OPF's",
        arguments: ["2014-02-10 18:27:11.424000+00:00", "2014-02-10T18:27:11.424000+00:00", "2014-02-10 18:27:11.4"])
    func fractionalSeconds(text: String) throws {
        #expect(OPFDate.parse(text) == OPFDate.parse("2014-02-10T18:27:11+00:00"))
    }

    @Test("the day a book was added comes with it, and one that cannot be read is said")
    func addedAt() throws {
        let root = try TemporaryFolder()
        let folder = root.url.appending(path: "Calibre Library")
        try SyntheticCalibreLibrary.write(to: folder, options: .init(count: 2, includeQuirks: false))
        let queue = try DatabaseQueue(path: folder.appending(path: "metadata.db").path)
        try queue.write { db in
            try db.execute(sql: "UPDATE books SET timestamp = '2014-02-10 18:27:11.424000+00:00' WHERE id = 1")
            try db.execute(
                sql: "UPDATE books SET timestamp = 'last tuesday', pubdate = '0101-01-01 00:00:00+00:00' WHERE id = 2")
        }
        try queue.close()

        let books = try CalibreReader().read(folder: folder, cacheDirectory: root.url).books
        #expect(books[0].book.addedAt == OPFDate.parse("2014-02-10T18:27:11+00:00"))
        #expect(books[0].warnings.isEmpty)
        // One line, for the time. Calibre's "no date" is not an unreadable one.
        #expect(books[1].warnings.count == 1)
        #expect(books[1].warnings.first?.contains("last tuesday") == true)
    }

    @Test("a protected file is recognised on the way in, not at the next rebuild")
    func protectedFile() throws {
        try withFixture(count: 2, quirks: false) { library, folder in
            let book = Book(title: "Protected", authors: ["A"])
            let file = try #require(library.books.first?.files.first)
            try SyntheticEPUB.withAdobeDRM(book: book).data().write(to: folder.appending(path: file.relativePath))

            let read = CalibreImportSource(makeHasher: PortableSHA256Hasher.factory).read(library)
            #expect(read.candidates.map(\.drm) == [.adobeADEPT, nil])
            #expect(read.candidates.map(\.drmExamined) == [true, true])
        }
    }

    /// The database is somebody else's file. A path in it does not get to name
    /// a file outside the library.
    @Test("a path that leads out of the Calibre folder is not followed")
    func pathsStayInside() throws {
        try withFixture(count: 2, quirks: false) { library, folder in
            let outside = folder.deletingLastPathComponent().appending(path: "elsewhere")
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            for name in ["book.epub", "cover.jpg"] {
                try SyntheticEPUB(book: Book(title: "X")).data().write(to: outside.appending(path: name))
            }
            var changed = library
            changed.books[0].folder = "../elsewhere"
            changed.books[0].files[0].relativePath = "../elsewhere/book.epub"

            let source = CalibreImportSource(makeHasher: PortableSHA256Hasher.factory)
            #expect(source.coverFile(for: changed.books[0], in: folder) == nil)
            let read = source.read(changed)
            #expect(read.candidates.count == 1)
            #expect(read.missingFiles == ["../elsewhere/book.epub"])
        }
    }

    /// Closing the sheet has to end the reading as well: hashing a large library
    /// in the background keeps a disk busy for nobody.
    @Test("a cancelled reading stops after the file in hand")
    func readingStops() async throws {
        let root = try TemporaryFolder()
        let folder = root.url.appending(path: "Calibre Library")
        try SyntheticCalibreLibrary.write(to: folder, options: .init(count: 5, includeQuirks: false))
        let fixture = try CalibreReader().read(folder: folder, cacheDirectory: try root.folder("cache"))
        let total = fixture.books.reduce(0) { $0 + $1.files.count }
        let source = CalibreImportSource(makeHasher: PortableSHA256Hasher.factory)

        let read = await Task.detached {
            source.read(fixture) { done, _ in
                if done == 1 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }.value

        #expect(total > 2)
        #expect(read.candidates.count <= 1)
        // The rest has not been looked at. It is not missing.
        #expect(read.missingFiles.count <= 1)
    }

    private func column(_ number: Int, _ label: String, _ name: String) -> CalibreCustomColumn {
        CalibreCustomColumn(number: number, label: label, name: name, kind: .text)
    }

    @Test("a second Calibre library adds its columns to the ones that are there")
    func columnsAreMerged() {
        let mine = [column(1, "read_date", "Date read"), column(2, "note", "Note")]
        let theirs = [column(1, "pages", "Pages"), column(2, "note", "My note")]
        let merged = CalibreCustomColumn.merged(theirs, into: mine)
        #expect(merged.map(\.label) == ["read_date", "note", "pages"])
        // The same label is the same column, and the newer import names it.
        #expect(merged[1].name == "My note")
    }
}
