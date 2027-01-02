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
    /// Nothing in it changes after `init`; the folder's class is what the
    /// compiler cannot see that of.
    struct Fixture: @unchecked Sendable {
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
            options: ExportOptions = ExportPreset.booksOnly.options, wholeLibrary: Bool = true
        ) -> ExportPlan {
            ExportPlanner.plan(
                entries: entries, libraryRoot: library.root, destination: destination, options: options,
                manifest: ExportManifest.read(at: destination), coversWholeLibrary: wholeLibrary)
        }

        @discardableResult
        func export(
            _ entries: [LibraryEntry], into destination: URL,
            options: ExportOptions = ExportPreset.booksOnly.options, wholeLibrary: Bool = true
        ) async throws -> ExportReport {
            let plan = self.plan(entries, into: destination, options: options, wholeLibrary: wholeLibrary)
            return try await run(plan, into: destination)
        }

        /// A Trash of the test's own: the real one belongs to whoever runs this,
        /// and Linux has none.
        var trash: FolderDisposal {
            let folder = temporary.url.appendingPathComponent("trash")
            return FolderDisposal { url in
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let place = folder.appendingPathComponent(url.lastPathComponent)
                try FileManager.default.moveItem(at: url, to: place)
                return place
            }
        }

        @discardableResult
        func run(
            _ plan: ExportPlan, into destination: URL, disposal: FolderDisposal? = nil
        ) async throws -> ExportReport {
            try await ExportRunner(
                makeHasher: PortableSHA256Hasher.factory, disposal: disposal ?? trash
            )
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

    // MARK: Taking an old file away

    @Test("an export of a selection takes nothing away")
    func selectionRemovesNothing() async throws {
        let fixture = try Fixture()
        let emma = try fixture.book("Emma", number: 1)
        let persuasion = try fixture.book("Persuasion", number: 2)
        let destination = try fixture.temporary.folder("out")
        try await fixture.export([emma, persuasion], into: destination, options: Self.flat())

        let renamed = try fixture.book("Emma, corrected", number: 1, id: emma.book.id)
        try await fixture.export(
            [renamed], into: destination, options: Self.flat(), wholeLibrary: false)
        #expect(fixture.temporary.exists("out/Jane Austen - Persuasion.epub"))
        #expect(fixture.temporary.exists("out/Jane Austen - Emma.epub"))
    }

    @Test("a book deleted from the library stays in the archive")
    func deletedBookStays() async throws {
        let fixture = try Fixture()
        let emma = try fixture.book("Emma", number: 1)
        let persuasion = try fixture.book("Persuasion", number: 2)
        let destination = try fixture.temporary.folder("out")
        try await fixture.export([emma, persuasion], into: destination, options: Self.flat())

        try await fixture.export([persuasion], into: destination, options: Self.flat())
        #expect(fixture.temporary.exists("out/Jane Austen - Emma.epub"))
    }

    @Test("a book whose file is missing from the library keeps its copy in the archive")
    func missingFileKeepsTheCopy() async throws {
        let fixture = try Fixture()
        let entry = try fixture.book("Emma")
        let destination = try fixture.temporary.folder("out")
        try await fixture.export([entry], into: destination, options: Self.flat())
        try FileManager.default.removeItem(
            at: fixture.library.root.appendingPathComponent("Austen, Jane/Emma (1)"))

        let report = try await fixture.export([entry], into: destination, options: Self.flat())
        #expect(report.skipped.count == 1)
        #expect(fixture.temporary.exists("out/Jane Austen - Emma.epub"))
    }

    @Test("a book whose new file could not be written keeps its old one")
    func failureKeepsTheOldFile() async throws {
        let fixture = try Fixture()
        let entry = try fixture.book("Emma")
        let destination = try fixture.temporary.folder("out")
        try await fixture.export([entry], into: destination, options: Self.flat())

        // A folder where the book file should be: there, and not readable as
        // a file — by nobody, so this holds for root on CI too.
        let renamed = try fixture.book("Emma, corrected", id: entry.book.id)
        let source = fixture.library.root
            .appendingPathComponent(renamed.folder).appendingPathComponent(renamed.formats[0].fileName)
        try FileManager.default.removeItem(at: source)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)

        let report = try await fixture.export([renamed], into: destination, options: Self.flat())
        #expect(report.failures.count == 1)
        #expect(fixture.temporary.exists("out/Jane Austen - Emma.epub"))
    }

    @Test("the old name of a retitled book goes to the Trash, and is named")
    func retitledBook() async throws {
        let fixture = try Fixture()
        let entry = try fixture.book("Emma")
        let destination = try fixture.temporary.folder("out")
        try await fixture.export([entry], into: destination)

        let renamed = try fixture.book("Emma, corrected", id: entry.book.id)
        let plan = fixture.plan([renamed], into: destination)
        #expect(plan.stale.map(\.path) == [Self.emma])
        let report = try await fixture.run(plan, into: destination)
        #expect(report.removed == [Self.emma])
        #expect(fixture.temporary.names(in: "trash") == ["Jane Austen - Emma.epub"])
        // And the folder it leaves empty is tidied away.
        #expect(!fixture.temporary.exists("out/Austen, Jane/Emma (1)"))
    }

    @Test("without a Trash the old file stays, and is named")
    func noTrash() async throws {
        let fixture = try Fixture()
        let entry = try fixture.book("Emma")
        let destination = try fixture.temporary.folder("out")
        try await fixture.export([entry], into: destination)

        let renamed = try fixture.book("Emma, corrected", id: entry.book.id)
        let report = try await fixture.run(
            fixture.plan([renamed], into: destination), into: destination, disposal: FolderDisposal.none)
        #expect(report.notTrashed == [Self.emma])
        #expect(report.rendered().contains(Self.emma))
        #expect(fixture.temporary.exists("out/\(Self.emma)"))
    }

    @Test("a format that is not chosen this time stays")
    func otherFormatStays() throws {
        let fixture = try Fixture()
        let entry = try fixture.book("Emma")
        let pdf = ExportManifest.Entry(
            path: "Jane Austen - Emma.pdf", bookID: entry.book.id, sha256: "", byteSize: 1)
        let manifest = ExportManifest(options: Self.flat(), entries: [pdf])
        let plan = ExportPlanner.plan(
            entries: [entry], libraryRoot: fixture.library.root,
            destination: fixture.temporary.url.appendingPathComponent("out"), options: Self.flat(),
            manifest: manifest, coversWholeLibrary: true)
        #expect(plan.stale.isEmpty)
    }

    @Test("a cancelled run takes nothing away")
    func cancelledRun() async throws {
        let fixture = try Fixture()
        let entry = try fixture.book("Emma")
        let destination = try fixture.temporary.folder("out")
        try await fixture.export([entry], into: destination)

        let renamed = try fixture.book("Emma, corrected", id: entry.book.id)
        let plan = fixture.plan([renamed], into: destination)
        let run = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await fixture.run(plan, into: destination)
        }
        #expect(try await run.value.removed.isEmpty)
        #expect(fixture.temporary.exists("out/\(Self.emma)"))
    }

    // MARK: What is really there

    @Test("a file that has gone from the destination is written again")
    func missingAtTheDestination() async throws {
        let fixture = try Fixture()
        let entry = try fixture.book("Emma")
        let destination = try fixture.temporary.folder("out")
        try await fixture.export([entry], into: destination, options: Self.flat())
        try FileManager.default.removeItem(
            at: destination.appendingPathComponent("Jane Austen - Emma.epub"))

        let plan = fixture.plan([entry], into: destination, options: Self.flat())
        #expect(plan.count(of: .new) == 1)
        try await fixture.export([entry], into: destination, options: Self.flat())
        #expect(fixture.text("out/Jane Austen - Emma.epub") == "the library's Emma")
    }

    /// Notes made in an exported book are somebody's work, even though the file
    /// is Shelf's own by name.
    @Test("a file changed at the destination is left alone, and the plan names it")
    func changedAtTheDestination() async throws {
        let fixture = try Fixture()
        let entry = try fixture.book("Emma")
        let destination = try fixture.temporary.folder("out")
        let name = "Jane Austen - Emma.epub"
        try await fixture.export([entry], into: destination, options: Self.flat())
        try fixture.temporary.write("out/\(name)", text: "the library's Emma, with notes")

        let plan = fixture.plan([entry], into: destination, options: Self.flat())
        #expect(plan.occupied.map(\.path) == [name])
        let report = try await fixture.run(plan, into: destination)
        #expect(report.occupied == [name])
        #expect(fixture.text("out/\(name)") == "the library's Emma, with notes")
    }

    /// The plan goes by the size; the runner reads the file before replacing it.
    @Test("a file changed without changing its size is left alone too")
    func changedAtTheSameSize() async throws {
        let fixture = try Fixture()
        let entry = try fixture.book("Emma", text: "12345")
        let destination = try fixture.temporary.folder("out")
        let name = "Jane Austen - Emma.epub"
        try await fixture.export([entry], into: destination, options: Self.flat())
        try fixture.temporary.write("out/\(name)", text: "abcde")

        let newer = try fixture.book("Emma", text: "123456789", id: entry.book.id)
        let report = try await fixture.export([newer], into: destination, options: Self.flat())
        #expect(report.occupied == [name])
        #expect(fixture.text("out/\(name)") == "abcde")
    }

    @Test("an old name goes only while its file is byte for byte what was written")
    func changedOldName() async throws {
        let fixture = try Fixture()
        let entry = try fixture.book("Emma", text: "12345")
        let destination = try fixture.temporary.folder("out")
        try await fixture.export([entry], into: destination, options: Self.flat())
        try fixture.temporary.write("out/Jane Austen - Emma.epub", text: "abcde")

        let renamed = try fixture.book("Emma, corrected", text: "12345", id: entry.book.id)
        let report = try await fixture.export([renamed], into: destination, options: Self.flat())
        #expect(report.keptBack == ["Jane Austen - Emma.epub"])
        #expect(fixture.text("out/Jane Austen - Emma.epub") == "abcde")
    }

    @Test("a book the library has changed is written over Shelf's own copy")
    func ownCopyIsReplaced() async throws {
        let fixture = try Fixture()
        let entry = try fixture.book("Emma")
        let destination = try fixture.temporary.folder("out")
        try await fixture.export([entry], into: destination, options: Self.flat())
        let newer = try fixture.book("Emma", text: "a newer edition", id: entry.book.id)
        let report = try await fixture.export([newer], into: destination, options: Self.flat())
        #expect(report.occupied.isEmpty)
        #expect(fixture.text("out/Jane Austen - Emma.epub") == "a newer edition")
    }

    // MARK: Which plan the button runs

    @Test("options that cannot be run leave no plan to run")
    func refusedOptionsVoidThePlan() throws {
        var gate = ExportPlanGate()
        let begun = gate.begin(ExportPreset.archive.options)
        let first = try #require(begun)
        #expect(gate.admits(first))
        let refused = gate.begin(ExportOptions(formats: []))
        #expect(refused == nil)
        #expect(!gate.admits(first))
    }

    @Test("an older, slower plan does not win over a newer one")
    func newestPlanWins() throws {
        var gate = ExportPlanGate()
        let slow = gate.begin(ExportPreset.archive.options)
        let latest = gate.begin(ExportPreset.booksOnly.options)
        #expect(gate.admits(try #require(latest)))
        #expect(!gate.admits(try #require(slow)))
    }

    // MARK: Room, and the record of the run

    @Test("links are not refused for want of the room a copy would take")
    func linksNeedNoRoom() async throws {
        let fixture = try Fixture()
        let entry = try fixture.book("Emma")
        // Not made yet, as it is when a new folder is named on the command line.
        let destination = fixture.temporary.url.appendingPathComponent("out")
        let runner = ExportRunner(
            makeHasher: PortableSHA256Hasher.factory, freeSpace: { _ in 1 }, disposal: fixture.trash)

        let copies = fixture.plan([entry], into: destination, options: Self.flat())
        await #expect(throws: ExportRunner.Failure.self) {
            try await runner.run(.init(destination: destination, plan: copies, libraryName: "Test"))
        }

        let links = fixture.plan([entry], into: destination, options: Self.flat(links: true))
        let outcome = try await runner.run(
            .init(destination: destination, plan: links, libraryName: "Test"))
        #expect(outcome.report.hardLinkCount == 1)
        #expect(outcome.report.failures.isEmpty)
    }

    /// Collects what the progress closure sees.
    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [Int] = []
        func add(_ count: Int) { lock.withLock { counts.append(count) } }
        var all: [Int] { lock.withLock { counts } }
    }

    @Test("the manifest is saved while the run is under way, so a crash leaves it right")
    func manifestIsSavedDuringTheRun() async throws {
        let fixture = try Fixture()
        let entries = [
            try fixture.book("Emma", number: 1), try fixture.book("Persuasion", number: 2),
        ]
        let destination = try fixture.temporary.folder("out")
        let seen = Seen()
        let runner = ExportRunner(
            makeHasher: PortableSHA256Hasher.factory, disposal: fixture.trash, saveInterval: 0)
        _ = try await runner.run(
            .init(
                destination: destination, plan: fixture.plan(entries, into: destination),
                libraryName: "Test"),
            progress: { _ in seen.add(ExportManifest.read(at: destination).entries.count) })
        #expect(seen.all == [0, 1])
    }

    @Test("a manifest or a report that cannot be written is said, not swallowed")
    func recordProblemsAreReported() async throws {
        let fixture = try Fixture()
        let entry = try fixture.book("Emma")
        let destination = try fixture.temporary.folder("out")
        _ = try fixture.temporary.folder("out/\(ExportManifest.fileName)")
        let first = try await fixture.export([entry], into: destination, options: Self.flat())
        #expect(first.recordProblems == [.manifest])
        #expect(first.rendered().contains(ExportReport.RecordProblem.manifest.label))

        let other = try fixture.temporary.folder("other")
        _ = try fixture.temporary.folder("other/\(ExportReport.fileName)")
        let second = try await fixture.export([entry], into: other, options: Self.flat())
        #expect(second.recordProblems == [.report])
    }

    /// The new file is there and the manifest still has the old row.
    @Test("a file replaced just before a crash is known by its contents")
    func replacedJustBeforeACrash() async throws {
        let fixture = try Fixture()
        let entry = try fixture.book("Emma")
        let destination = try fixture.temporary.folder("out")
        try await fixture.export([entry], into: destination, options: Self.flat())
        let newer = try fixture.book("Emma", text: "a longer, newer edition", id: entry.book.id)
        try fixture.temporary.write(
            "out/Jane Austen - Emma.epub", text: "a longer, newer edition")

        let plan = fixture.plan([newer], into: destination, options: Self.flat())
        let report = try await fixture.run(plan, into: destination, disposal: FolderDisposal.none)
        #expect(report.keptBack.isEmpty)
        #expect(report.unchanged == 1)
    }
}
