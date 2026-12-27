import Foundation
import Testing

@testable import ShelfCore

/// What an export must never do to files that are not its own.
///
/// Every test here runs against real files in a temporary folder: the rules are
/// about what is still on the disk afterwards, and a plan that reads well says
/// nothing about that.
@Suite("An export leaves alone what it did not write")
struct ExportSafetyTests {

    /// A small library on disk, and the entries that describe it.
    struct Fixture {
        let temporary: TemporaryFolder
        let library: Library

        init() throws {
            temporary = try TemporaryFolder()
            library = Library(root: try temporary.folder("library"))
            try library.write(LibraryDescriptor(name: "Test"))
        }

        /// A book whose file is called what a library calls it: "Title - Author".
        func book(
            _ title: String, number: Int = 1, text: String? = nil, id: UUID = UUID()
        ) throws -> LibraryEntry {
            let book = Book(id: id, title: title, authors: ["Jane Austen"])
            let data = Data((text ?? "the library's \(title)").utf8)
            let folder = "Austen, Jane/\(title) (\(number))"
            let fileName = "\(title) - Jane Austen.epub"
            try temporary.write("library/\(folder)/\(fileName)", data: data)
            let format = BookFormat(
                bookID: book.id, format: .epub, fileName: fileName, byteSize: Int64(data.count),
                sha256: FileDigest.sha256(of: data, makeHasher: PortableSHA256Hasher.factory))
            return LibraryEntry(book: book, number: number, folder: folder, formats: [format])
        }

        func plan(
            _ entries: [LibraryEntry], into destination: URL,
            options: ExportOptions = ExportPreset.booksOnly.options
        ) -> ExportPlan {
            ExportPlanner.plan(
                entries: entries, libraryRoot: library.root, destination: destination, options: options,
                manifest: ExportManifest.read(at: destination))
        }

        @discardableResult
        func export(
            _ entries: [LibraryEntry], into destination: URL,
            options: ExportOptions = ExportPreset.booksOnly.options
        ) async throws -> ExportReport {
            try await run(plan(entries, into: destination, options: options), into: destination)
        }

        func run(_ plan: ExportPlan, into destination: URL) async throws -> ExportReport {
            try await ExportRunner(makeHasher: PortableSHA256Hasher.factory)
                .run(
                    .init(destination: destination, plan: plan, libraryName: "Test"),
                    manifest: ExportManifest.read(at: destination)
                ).report
        }

        func text(_ path: String) -> String? {
            (try? Data(contentsOf: temporary.url.appendingPathComponent(path)))
                .map { String(decoding: $0, as: UTF8.self) }
        }
    }

    private static let emma = "Austen, Jane/Emma (1)/Jane Austen - Emma.epub"

    private static func flat(links: Bool = false) -> ExportOptions {
        var options = ExportPreset.booksOnly.options
        options.structure = .flat
        options.prefersHardLinks = links
        return options
    }

    // MARK: The library itself

    /// The pattern makes the exported name the library's own name, so with hard
    /// links the source and the target are one file.
    @Test("an export into the library itself does not touch the book")
    func intoTheLibrary() async throws {
        let fixture = try Fixture()
        let entry = try fixture.book("Emma")
        var options = ExportPreset.booksOnly.options
        options.namePattern = "{title} - {author}"
        options.prefersHardLinks = true

        _ = try? await fixture.export([entry], into: fixture.library.root, options: options)

        #expect(
            fixture.text("library/Austen, Jane/Emma (1)/Emma - Jane Austen.epub")
                == "the library's Emma")
        #expect(!fixture.temporary.exists("library/\(ExportManifest.fileName)"))
    }

    @Test("the library, a folder in it, a folder around it and a symlink to it are refused")
    func refusedDestinations() throws {
        let fixture = try Fixture()
        _ = try fixture.book("Emma")
        let root = fixture.library.root
        let link = fixture.temporary.url.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)

        func refusal(_ url: URL) -> ExportDestination.Refusal? {
            ExportDestination.refusal(for: url, libraryRoot: root)
        }
        #expect(refusal(root) == .inTheLibrary)
        #expect(refusal(root.appendingPathComponent("Austen, Jane")) == .inTheLibrary)
        #expect(refusal(root.appendingPathComponent("not/made/yet")) == .inTheLibrary)
        #expect(refusal(link) == .inTheLibrary)
        #expect(refusal(fixture.temporary.url) == .aroundTheLibrary)
        #expect(refusal(try fixture.temporary.folder("out")) == nil)
        #expect(refusal(fixture.temporary.url.appendingPathComponent("new")) == nil)
    }

    @Test("another Shelf library and a Calibre library are refused")
    func otherLibrariesRefused() throws {
        let fixture = try Fixture()
        let other = try fixture.temporary.folder("other")
        _ = try Library.create(at: other)
        try fixture.temporary.write("calibre/metadata.db", text: "")
        let calibre = fixture.temporary.url.appendingPathComponent("calibre")

        #expect(
            ExportDestination.refusal(for: other, libraryRoot: fixture.library.root)
                == .anotherLibrary)
        #expect(
            ExportDestination.refusal(for: calibre, libraryRoot: fixture.library.root)
                == .calibreLibrary)
    }

    // MARK: Somebody else's files

    @Test("a file the export did not write survives, and is named")
    func foreignFileSurvives() async throws {
        let fixture = try Fixture()
        let entry = try fixture.book("Emma")
        let destination = try fixture.temporary.folder("out")
        try fixture.temporary.write("out/Jane Austen - Emma.epub", text: "my own annotated copy")

        for links in [false, true] {
            let report = try await fixture.export(
                [entry], into: destination, options: Self.flat(links: links))
            #expect(fixture.text("out/Jane Austen - Emma.epub") == "my own annotated copy")
            #expect(report.rendered().contains("Jane Austen - Emma.epub"))
        }
    }

    @Test("the plan names an occupied path instead of counting it as new")
    func planNamesOccupied() throws {
        let fixture = try Fixture()
        let entry = try fixture.book("Emma")
        let destination = try fixture.temporary.folder("out")
        try fixture.temporary.write("out/Jane Austen - Emma.epub", text: "my own annotated copy")

        let plan = fixture.plan([entry], into: destination, options: Self.flat())
        #expect(plan.occupied.map(\.path) == ["Jane Austen - Emma.epub"])
        #expect(plan.isEmpty)
    }

    /// The same size is as far as the plan looks; the runner reads both.
    @Test("a file of the same size and other contents survives too")
    func sameSizeOtherContents() async throws {
        let fixture = try Fixture()
        let entry = try fixture.book("Emma", text: "12345")
        let destination = try fixture.temporary.folder("out")
        try fixture.temporary.write("out/Jane Austen - Emma.epub", text: "abcde")

        let report = try await fixture.export([entry], into: destination, options: Self.flat())
        #expect(fixture.text("out/Jane Austen - Emma.epub") == "abcde")
        #expect(report.occupied == ["Jane Austen - Emma.epub"])
    }

    @Test("a run whose manifest is lost knows its own files by their contents")
    func lostManifest() async throws {
        let fixture = try Fixture()
        let entry = try fixture.book("Emma")
        let destination = try fixture.temporary.folder("out")
        try await fixture.export([entry], into: destination)
        try FileManager.default.removeItem(at: ExportManifest.url(at: destination))

        let report = try await fixture.export([entry], into: destination)
        #expect(report.occupied.isEmpty)
        #expect(report.unchanged == 1)
        #expect(ExportManifest.read(at: destination).entries.map(\.path) == [Self.emma])
    }

    /// In a flat folder two books of one title are told apart by a suffix, and
    /// a selection that holds only one of them must not take the other's name.
    @Test("a selection does not take the name an earlier run gave another book")
    func selectionKeepsOthersNames() async throws {
        let fixture = try Fixture()
        let one = try fixture.book("Emma", number: 1, text: "the first")
        let two = try fixture.book("Emma", number: 2, text: "the second")
        let destination = try fixture.temporary.folder("out")
        try await fixture.export([one], into: destination, options: Self.flat())

        let plan = fixture.plan([two], into: destination, options: Self.flat())
        #expect(plan.operations.map(\.destinationPath) == ["Jane Austen - Emma (2).epub"])
    }

    // MARK: Hard links

    @Test("a linked export run again, and then as a copy, never costs the library its book")
    func linksThenCopies() async throws {
        let fixture = try Fixture()
        let entry = try fixture.book("Emma")
        let destination = try fixture.temporary.folder("out")
        let original = fixture.library.root.appendingPathComponent(
            "Austen, Jane/Emma (1)/Emma - Jane Austen.epub")
        let exported = destination.appendingPathComponent("Jane Austen - Emma.epub")

        try await fixture.export([entry], into: destination, options: Self.flat(links: true))
        try await fixture.export([entry], into: destination, options: Self.flat(links: true))
        #expect(try Data(contentsOf: original) == Data(contentsOf: exported))

        try await fixture.export([entry], into: destination, options: Self.flat())
        #expect(try Data(contentsOf: original) == Data(contentsOf: exported))
        #expect(FileIdentity.of(original) != FileIdentity.of(exported))
    }

    /// On most disks the two names are one file, so what is taken away as the
    /// old name would be the new file.
    @Test("a title corrected by a capital letter only keeps its file")
    func onlyTheCaseChanged() async throws {
        let fixture = try Fixture()
        let id = UUID()
        let before = try fixture.book("emma", id: id)
        let destination = try fixture.temporary.folder("out")
        try await fixture.export([before], into: destination, options: Self.flat())

        let after = try fixture.book("Emma", id: id)
        let report = try await fixture.export([after], into: destination, options: Self.flat())
        #expect(report.removed.isEmpty)
        #expect(fixture.text("out/Jane Austen - Emma.epub") == "the library's Emma")
    }

    // MARK: A manifest is input, not an order

    @Test("a manifest cannot name a file outside the folder it lies in")
    func manifestStaysInside() async throws {
        let fixture = try Fixture()
        let entry = try fixture.book("Emma")
        let destination = try fixture.temporary.folder("out")
        try fixture.temporary.write("outside.txt", text: "12345")
        let manifest = ExportManifest(
            options: ExportPreset.booksOnly.options,
            entries: [.init(path: "../outside.txt", bookID: entry.book.id, sha256: "", byteSize: 5)])
        try manifest.write(at: destination)

        try await fixture.export([entry], into: destination)

        #expect(fixture.text("outside.txt") == "12345")
        #expect(fixture.temporary.exists("out/\(Self.emma)"))
    }

    @Test("a symlink inside the destination is not followed out of it")
    func symlinkIsNotFollowed() async throws {
        let fixture = try Fixture()
        let entry = try fixture.book("Emma")
        let destination = try fixture.temporary.folder("out")
        let elsewhere = try fixture.temporary.folder("elsewhere")
        try FileManager.default.createSymbolicLink(
            at: destination.appendingPathComponent("Austen, Jane"), withDestinationURL: elsewhere)

        let report = try await fixture.export([entry], into: destination)
        #expect(fixture.temporary.names(in: "elsewhere").isEmpty)
        #expect(report.occupied == [Self.emma])
    }

    @Test("only a plain relative path is one an export could have written")
    func plainPaths() {
        for path in ["a.epub", "Austen, Jane/Emma (1)/a.epub", "..a/b"] {
            #expect(ExportDestination.isPlainRelativePath(path))
        }
        for path in ["", "/a", "../a", "a/../b", "a/./b", "a//b", "a/.."] {
            #expect(!ExportDestination.isPlainRelativePath(path))
        }
    }
}
