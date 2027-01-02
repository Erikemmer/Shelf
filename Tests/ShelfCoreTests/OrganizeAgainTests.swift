import Foundation
import Testing

@testable import ShelfCore

/// Organising a library that has been organised before.
///
/// The manifest of the last run stays in the library on purpose — it is the way
/// back — and that is what made it dangerous: a record of *then* was read as a
/// statement about *now*.
@Suite("Organising the same library a second time")
struct OrganizeAgainTests {

    private let runner = OrganizeRunner(makeHasher: PortableSHA256Hasher.factory)

    private func library(_ temporary: TemporaryFolder) throws -> Library {
        let library = Library(root: try temporary.folder("library"))
        try library.write(LibraryDescriptor(name: "Test"))
        return library
    }

    private func book(_ title: String, number: Int = 1, in library: Library) throws -> LibraryEntry {
        let book = Book(title: title, authors: ["Jane Austen"])
        let folder = "Wrong/Place (\(number))"
        let url = library.root.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data("book \(number)".utf8).write(to: url.appendingPathComponent("Book.epub"))
        try OPFDocument.write(book, to: url)
        return LibraryEntry(book: book, number: number, folder: folder)
    }

    private func plan(_ entries: [LibraryEntry], in library: Library) -> OrganizePlan {
        let root = library.root
        return OrganizePlanner.plan(
            entries: entries, foldsCase: VolumeCase.folds(at: root),
            folderExists: { OrganizeBookProbe.exists($0, under: root) },
            folderIsEmpty: { OrganizeBookProbe.isEmpty($0, under: root) },
            folderHoldsBook: { OrganizeBookProbe.holdsBook(at: $0, id: $1, under: root) })
    }

    /// Plans, runs with whatever manifest is on the disk, and lets the entries
    /// follow, exactly as the window and `shelf-tool` do.
    @discardableResult
    private func organize(
        _ entries: inout [LibraryEntry], in library: Library
    ) async throws -> OrganizeRunner.Outcome {
        let outcome = try await runner.run(
            .init(
                library: library, plan: plan(entries, in: library),
                manifest: OrganizeManifest.read(in: library)))
        for (id, folder) in outcome.moved {
            if let at = entries.firstIndex(where: { $0.id == id }) { entries[at].folder = folder }
        }
        return outcome
    }

    private func holds(_ entry: LibraryEntry, in library: Library) -> Bool {
        OrganizeBookProbe.holdsBook(at: entry.folder, id: entry.id, under: library.root)
    }

    /// "Stop" means after this book. Its checksums are read last, and one that
    /// was broken off is no sign of a damaged file.
    @Test("a stop while a book is being moved finishes that book, and only that one")
    func stopFinishesTheBook() async throws {
        let temporary = try TemporaryFolder()
        let library = try self.library(temporary)
        let entries = [try book("Emma", in: library), try book("Persuasion", number: 2, in: library)]
        let options = OrganizeRunner.Options(
            library: library, plan: plan(entries, in: library), manifest: OrganizeManifest.read(in: library))
        let runner = self.runner

        let outcome = try await Task.detached {
            try await runner.run(options, progress: { _ in withUnsafeCurrentTask { $0?.cancel() } })
        }.value

        #expect(outcome.report.failures.isEmpty)
        #expect(outcome.report.moved.count == 1)
    }

    @Test("a book renamed and organised twice is really at its second folder")
    func movesTheSecondTime() async throws {
        let temporary = try TemporaryFolder()
        let library = try self.library(temporary)
        var entries = [try book("Emma First", in: library)]
        try await organize(&entries, in: library)

        entries[0].book.title = "Emma Second"
        let second = try await organize(&entries, in: library)

        #expect(second.report.moved.count == 1)
        #expect(second.report.failures.isEmpty)
        #expect(entries[0].folder == OrganizePlanner.target(for: entries[0]))
        #expect(holds(entries[0], in: library))
    }

    @Test("undo after a second organise takes back the second one, and only that")
    func undoesTheLastRun() async throws {
        let temporary = try TemporaryFolder()
        let library = try self.library(temporary)
        var entries = [try book("Emma First", in: library), try book("Persuasion", number: 2, in: library)]
        try await organize(&entries, in: library)
        let (emma, persuasion) = (entries[0].folder, entries[1].folder)

        entries[0].book.title = "Emma Second"
        try await organize(&entries, in: library)
        let back = try await runner.undo(OrganizeManifest.read(in: library), in: library)

        #expect(back.report.failures.isEmpty)
        #expect(back.moved.map(\.folder) == [emma])
        #expect(temporary.exists("library/\(emma)/Book.epub"))
        #expect(temporary.exists("library/\(persuasion)/Book.epub"))
        #expect(OrganizeManifest.read(in: library).isEmpty)
    }

    /// The way back must not be spent on a run that did nothing.
    @Test("an organise that moves nothing leaves the way back of the last one")
    func anEmptyRunKeepsTheWayBack() async throws {
        let temporary = try TemporaryFolder()
        let library = try self.library(temporary)
        var entries = [try book("Emma", in: library)]
        try await organize(&entries, in: library)
        try await organize(&entries, in: library)

        #expect(OrganizeManifest.read(in: library).entries.map(\.from) == ["Wrong/Place (1)"])
    }

    /// Interrupted, then renamed, then resumed: two moves of one book inside
    /// what is still one organise. The way back leads to where it began.
    @Test("a book moved twice by an interrupted and resumed organise goes back to its first folder")
    func resumedRunKeepsTheOrigin() async throws {
        let temporary = try TemporaryFolder()
        let library = try self.library(temporary)
        var entries = [try book("Emma First", in: library)]
        var interrupted = try await organize(&entries, in: library).manifest
        interrupted.finishedAt = nil
        try interrupted.write(in: library)

        entries[0].book.title = "Emma Second"
        try await organize(&entries, in: library)
        let back = try await runner.undo(OrganizeManifest.read(in: library), in: library)

        #expect(back.report.failures.isEmpty)
        #expect(back.moved.map(\.folder) == ["Wrong/Place (1)"])
        #expect(temporary.exists("library/Wrong/Place (1)/Book.epub"))
    }

    /// The manifest names the right destination, but another book is there.
    @Test("a recorded move is not believed when another book sits at its destination")
    func aRecordIsCheckedAgainstTheDisk() async throws {
        let temporary = try TemporaryFolder()
        let library = try self.library(temporary)
        let emma = try book("Emma", in: library)
        let other = try book("Persuasion", number: 2, in: library)
        let wanted = plan([emma], in: library)
        let target = library.root.appendingPathComponent(wanted.moves[0].to, isDirectory: true)
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(
            at: library.root.appendingPathComponent(other.folder), to: target)
        try FileManager.default.removeItem(at: library.root.appendingPathComponent(emma.folder))
        let manifest = OrganizeManifest(entries: [
            .init(bookID: emma.id, from: emma.folder, to: wanted.moves[0].to, digests: [:])
        ])

        let outcome = try await runner.run(.init(library: library, plan: wanted, manifest: manifest))

        #expect(outcome.moved.isEmpty)
        #expect(outcome.report.failures.count == 1)
    }

    @Test("a book whose right folder is not there is reported, not counted as already right")
    func theRightPathWithNothingAtIt() throws {
        let book = Book(title: "Emma", authors: ["Jane Austen"])
        let entry = LibraryEntry(
            book: book, number: 1, folder: BookFolderName.relativePath(for: book, number: 1))

        let plan = OrganizePlanner.plan(entries: [entry], foldsCase: true, folderExists: { _ in false })

        #expect(plan.alreadyInPlace == 0)
        #expect(plan.blocked.map(\.reason) == [.sourceMissing])
    }
}
