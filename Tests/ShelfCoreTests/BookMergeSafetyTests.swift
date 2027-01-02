import Foundation
import Testing

@testable import ShelfCore

/// A merge that goes wrong, or is taken back, with file names as they really
/// are: two copies of one book have the same title and author, and so the same
/// file name. The older tests used different names and could not see any of it.
@Suite("Merging books whose files have the same name, and taking it back")
struct BookMergeSafetyTests {

    /// Two copies of a book on a real disk; the absorbed copy is the better one.
    private struct Pair {
        var survivor: LibraryEntry
        var absorbed: LibraryEntry
        var plan: BookMergeGroupPlan
        var entries: [UUID: LibraryEntry] { [survivor.id: survivor, absorbed.id: absorbed] }
    }

    private let temporary: TemporaryFolder
    private let library: Library
    private let runner: BookMergeRunner

    init() throws {
        let temporary = try TemporaryFolder()
        self.temporary = temporary
        library = try Library.create(at: try temporary.folder("Lib")).0
        let bin = try temporary.folder("bin")
        // Like the Trash: nothing in it is ever replaced by a later arrival.
        let disposal = FolderDisposal { url in
            let target = bin.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }
        runner = BookMergeRunner(makeHasher: PortableSHA256Hasher.factory, disposal: disposal)
    }

    private func entry(_ book: Book, number: Int, text: String) throws -> LibraryEntry {
        let folder = "Austen, Jane/\(book.title) (\(number))"
        let fileName = "\(book.title) - Jane Austen.epub"
        let url = try temporary.write("Lib/\(folder)/\(fileName)", text: text)
        try OPFDocument.write(book, to: url.deletingLastPathComponent())
        let format = BookFormat(
            bookID: book.id, format: .epub, fileName: fileName, byteSize: Int64(text.utf8.count),
            sha256: try FileDigest.sha256(of: url, makeHasher: PortableSHA256Hasher.factory))
        return LibraryEntry(book: book, number: number, folder: folder, formats: [format])
    }

    private func pair(_ title: String, number: Int) throws -> Pair {
        var kept = Book(title: title, authors: ["Jane Austen"])
        kept.tags = ["own"]
        var other = Book(title: title, authors: ["Jane Austen"])
        other.tags = ["other"]
        other.publisher = "Murray"
        let survivor = try entry(kept, number: number, text: "weak \(title)")
        let absorbed = try entry(other, number: number + 1, text: "strong \(title)")
        let plan = BookMergeGroupPlan(
            survivingID: survivor.id, survivingTitle: title, absorbedIDs: [absorbed.id],
            moves: [BookMergeMove(sourceBookID: absorbed.id, format: absorbed.formats[0])],
            discards: [
                BookMergeDiscard(
                    sourceBookID: survivor.id, format: survivor.formats[0], reason: .losingTiebreak)
            ], fills: [], conflicts: [], coverFromBookID: nil)
        return Pair(survivor: survivor, absorbed: absorbed, plan: plan)
    }

    private func options(_ pairs: [Pair]) -> BookMergeRunner.Options {
        .init(
            library: library, plan: BookMergePlan(groups: pairs.map(\.plan)),
            entries: pairs.reduce(into: [:]) { $0.merge($1.entries) { first, _ in first } },
            manifest: BookMergeManifest.read(in: library))
    }

    private func text(of entry: LibraryEntry) -> String? {
        try? String(
            contentsOf: library.root.appendingPathComponent(entry.folder)
                .appendingPathComponent(entry.formats[0].fileName), encoding: .utf8)
    }

    // MARK: Merging

    @Test("the better file takes the place of a weaker one of the same name")
    func sameFileName() async throws {
        let emma = try pair("Emma", number: 1)

        let outcome = try await runner.run(options([emma]))

        #expect(text(of: emma.survivor) == "strong Emma")
        #expect(outcome.groups.first?.newFormats.map(\.sha256) == [emma.absorbed.formats[0].sha256])
    }

    @Test("a group that fails is left as it was, and the groups around it are merged and recorded")
    func oneFailureIsOneGroups() async throws {
        let emma = try pair("Emma", number: 1)
        let persuasion = try pair("Persuasion", number: 3)
        let sanditon = try pair("Sanditon", number: 5)
        try FileManager.default.removeItem(
            at: library.root.appendingPathComponent(persuasion.absorbed.folder)
                .appendingPathComponent(persuasion.absorbed.formats[0].fileName))

        let outcome = try await runner.run(options([emma, persuasion, sanditon]))

        #expect(outcome.groups.map(\.survivingID) == [emma.survivor.id, sanditon.survivor.id])
        #expect(outcome.failures == [.init(title: "Persuasion", reason: .bookNotFound(persuasion.absorbed.id))])
        #expect(text(of: persuasion.survivor) == "weak Persuasion")

        let undone = try await runner.undo(BookMergeManifest.read(in: library), in: library)
        #expect(undone.manifest.isEmpty)
        #expect(text(of: emma.survivor) == "weak Emma")
        #expect(text(of: sanditon.absorbed) == "strong Sanditon")
    }

    /// The failure nobody can foresee: the first file is in the Trash already.
    @Test("a group that fails halfway is put back before the run goes on")
    func rollsBack() async throws {
        var emma = try pair("Emma", number: 1)
        let cover = Data("cover".utf8)
        try temporary.write("Lib/\(emma.absorbed.folder)/cover.jpg", data: cover)
        // Not asked for by any real plan: the survivor has a cover already, and
        // the cover is the last thing to move.
        try temporary.write("Lib/\(emma.survivor.folder)/cover.jpg", data: cover)
        emma.plan.coverFromBookID = emma.absorbed.id

        let outcome = try await runner.run(options([emma]))

        #expect(outcome.failures.map(\.reason) == [.destinationOccupied("cover.jpg")])
        #expect(outcome.manifest.isEmpty)
        #expect(text(of: emma.survivor) == "weak Emma")
        #expect(text(of: emma.absorbed) == "strong Emma")
    }

    @Test("every group is in the manifest before its metadata is written")
    func recordedGroupByGroup() async throws {
        let library = self.library
        let pairs = [try pair("Emma", number: 1), try pair("Persuasion", number: 3)]
        let recorded = Counts()

        _ = try await runner.run(
            options(pairs),
            finished: { _ in await recorded.add(BookMergeManifest.read(in: library).entries.count) })

        #expect(await recorded.all == [1, 2])
    }

    private actor Counts {
        var all: [Int] = []
        func add(_ count: Int) { all.append(count) }
    }

    // MARK: Taking it back

    @Test("the surviving book's own discarded file comes back too")
    func undoBringsBackTheSurvivorsFile() async throws {
        let emma = try pair("Emma", number: 1)
        _ = try await runner.run(options([emma]))

        let undone = try await runner.undo(BookMergeManifest.read(in: library), in: library)

        #expect(undone.manifest.isEmpty)
        #expect(text(of: emma.survivor) == "weak Emma")
        #expect(text(of: emma.absorbed) == "strong Emma")
    }

    @Test("an undo that stopped halfway is finished by asking again")
    func undoCanBeRepeated() async throws {
        let emma = try pair("Emma", number: 1)
        _ = try await runner.run(options([emma]))
        let manifest = BookMergeManifest.read(in: library)
        let trashed = try #require(manifest.entries[0].discards[0].trashedAt)
        let aside = temporary.url.appendingPathComponent("aside")
        try FileManager.default.moveItem(at: trashed, to: aside)

        let first = try await runner.undo(manifest, in: library)
        #expect(first.undone.isEmpty)
        #expect(first.failures.map(\.title) == ["Emma"])
        #expect(!BookMergeManifest.read(in: library).isEmpty)

        try FileManager.default.moveItem(at: aside, to: trashed)
        let second = try await runner.undo(BookMergeManifest.read(in: library), in: library)
        #expect(second.failures.isEmpty)
        #expect(second.manifest.isEmpty)
        #expect(text(of: emma.survivor) == "weak Emma")
        #expect(text(of: emma.absorbed) == "strong Emma")
    }

    @Test("undo finds the surviving book in the folder it has been organised into since")
    func undoFollowsTheBook() async throws {
        let emma = try pair("Emma", number: 1)
        _ = try await runner.run(options([emma]))
        var moved = emma.survivor
        moved.folder = "Austen, Jane/Emma Woodhouse (1)"
        try FileManager.default.moveItem(
            at: library.root.appendingPathComponent(emma.survivor.folder),
            to: library.root.appendingPathComponent(moved.folder))

        let undone = try await runner.undo(
            BookMergeManifest.read(in: library), in: library, folders: [moved.id: moved.folder])

        #expect(undone.failures.isEmpty)
        #expect(text(of: moved) == "weak Emma")
    }

    // MARK: The metadata

    private func onDisk(_ entry: LibraryEntry) throws -> Book {
        let url = library.root.appendingPathComponent(entry.folder).appendingPathComponent(OPFDocument.fileName)
        return try OPFDocument.read(try Data(contentsOf: url), fallbackTitle: "").book
    }

    /// "Stop" can come while a book is being merged. Its files have moved by
    /// then, so the index has to follow; GRDB refuses to write for a task that
    /// has been cancelled.
    @Test("a stop in the middle of a group still leaves files and index in step")
    func stopMidGroup() async throws {
        let index = try LibraryIndex(library: library)
        let metadata = BookMergeMetadata(library: library, index: index)
        let (emma, persuasion) = (try pair("Emma", number: 1), try pair("Persuasion", number: 3))
        for entry in [emma, persuasion].flatMap({ [$0.survivor, $0.absorbed] }) { try await index.save(entry) }
        let bin = try temporary.folder("stopped")
        let stopping = BookMergeRunner(
            makeHasher: PortableSHA256Hasher.factory,
            disposal: FolderDisposal { url in
                withUnsafeCurrentTask { $0?.cancel() }
                let target = bin.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
                try FileManager.default.moveItem(at: url, to: target)
                return target
            })
        let options = self.options([emma, persuasion])

        let outcome = try await Task.detached {
            try await stopping.run(options, finished: { try await metadata.apply($0, entries: options.entries) })
        }.value

        #expect(outcome.failures.isEmpty)
        #expect(outcome.groups.map(\.survivingID) == [emma.survivor.id])
        #expect(try await index.entry(id: emma.absorbed.id) == nil)
        #expect(try await index.entry(id: emma.survivor.id)?.book.publisher == "Murray")
        #expect(try await index.entry(id: persuasion.absorbed.id) != nil)
    }

    /// Merged, edited, taken back: what the merge brought goes, what a person
    /// did afterwards stays, and the file says the same as the index.
    @Test("undo takes the merge's metadata out of the file as well, and leaves later edits alone")
    func undoWritesTheFile() async throws {
        let index = try LibraryIndex(library: library)
        let metadata = BookMergeMetadata(library: library, index: index)
        let emma = try pair("Emma", number: 1)
        for entry in emma.entries.values { try await index.save(entry) }
        _ = try await runner.run(options([emma]), finished: { try await metadata.apply($0, entries: emma.entries) })

        let merged = try #require(try await index.entry(id: emma.survivor.id))
        #expect(Set(merged.book.tags) == ["other", "own"])
        #expect(merged.book.publisher == "Murray")
        let later = MetadataChange.make(from: merged.book) {
            $0.rating = 4
            $0.tags.append("later")
        }
        try await MetadataEditor(library: library).apply(later, to: merged, in: index)

        let undone = try await runner.undo(
            BookMergeManifest.read(in: library), in: library, restored: { try await metadata.takeBack($0) })

        #expect(undone.failures.isEmpty)
        let entry = try #require(try await index.entry(id: emma.survivor.id))
        let file = try onDisk(emma.survivor)
        #expect(Set(entry.book.tags) == ["own", "later"])
        #expect(Set(file.tags) == ["own", "later"])
        #expect(entry.book.publisher == nil)
        #expect(file.publisher == nil)
        #expect(entry.book.rating == 4)
        #expect(file.rating == 4)
        #expect(entry.formats.map(\.sha256) == [emma.survivor.formats[0].sha256])
        #expect(try await index.entry(id: emma.absorbed.id)?.book.tags == ["other"])
    }

    @Test("a value the merge filled in and a person has changed since is not taken away")
    func aChangedValueStays() {
        var prior = Book(title: "Emma", authors: ["Jane Austen"])
        prior.identifiers = ["goodreads": "1"]
        var merged = prior
        merged.publisher = "Murray"
        merged.identifiers["isbn"] = "9780141439587"
        merged.language = "en"
        var today = merged
        today.publisher = "Penguin"
        today.identifiers["asin"] = "B0"

        BookMetadataMerge.takeBack(from: &today, prior: prior, merged: merged)

        #expect(today.publisher == "Penguin")
        #expect(today.identifiers == ["goodreads": "1", "asin": "B0"])
        #expect(today.language == prior.language)
    }
}
