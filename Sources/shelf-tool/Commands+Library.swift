import Foundation
import ShelfCore
import ShelfFixtures

/// Rebuilding, showing and editing a library.
extension Commands {

    // MARK: rebuild

    /// Throws the index away and rebuilds it from the folders.
    ///
    /// The proof behind ADR 0001. It prints the counts before and after,
    /// because "the folder is the truth" is a claim about numbers.
    /// Takes every book off every shelf and removes the shelves themselves.
    ///
    /// What a proof run needs in order to be run twice: the shelves it makes
    /// live in three places (`library.json`, the index, and every book's
    /// `metadata.opf`), and clearing only one of them leaves a library that
    /// disagrees with itself. It writes `metadata.opf` files and nothing else —
    /// a book file is never written (CONCEPT §4).
    static func unshelve(_ arguments: [String]) async throws {
        guard let path = arguments.first else {
            print("usage: shelf-tool unshelve <library folder>")
            exit(2)
        }
        let libraryURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        let (library, stored) = try Library.open(libraryURL)
        var descriptor = stored
        let index = try LibraryIndex(library: library)
        let editor = MetadataEditor(library: library)

        let shelved = try await index.allEntries().filter { !$0.book.shelves.isEmpty }
        for entry in shelved {
            let change = MetadataChange.make(from: entry.book) { $0.shelves = [] }
            _ = try await editor.apply(change, to: entry, in: index)
        }
        descriptor.shelves = []
        try library.write(descriptor)
        try await index.saveShelves([])
        print("took \(shelved.count) book(s) off their shelves and removed every shelf")
    }

    /// Puts books on a shelf from the command line, making the shelf if need be.
    ///
    /// What the proof run distributes a thousand books with, and what a
    /// screenshot uses to arrange a library before it is photographed. It goes
    /// through the same path the window does — `MetadataChange` into
    /// `MetadataEditor` — so what it measures is what a drop on a shelf costs,
    /// not what a direct write to the index would cost.
    static func shelve(_ arguments: [String]) async throws {
        guard arguments.count >= 3, let count = Int(arguments[2]) else {
            print("usage: shelf-tool shelve <library> <shelf path> <count> [offset]")
            exit(2)
        }
        let path = arguments[1]
        let offset = arguments.count > 3 ? Int(arguments[3]) ?? 0 : 0
        let (library, index) = try openLibrary(arguments[0])
        var descriptor = try library.readDescriptor()
        let editor = MetadataEditor(library: library)

        // The tree first and the books after: the index resolves a book's paths
        // against the shelves it holds and skips what it cannot find.
        var tree = ShelfTree(descriptor.shelves)
        guard tree.ensure(path: path) != nil else {
            print("“\(path)” is not a shelf path")
            exit(2)
        }
        descriptor.shelves = tree.shelves
        try library.write(descriptor)
        try await index.saveShelves(tree.shelves)

        let books = Array(try await firstBooks(offset + count, in: index).dropFirst(offset))
        var milliseconds: [Double] = []
        for entry in books {
            let change = MetadataChange.make(from: entry.book) { book in
                guard !book.shelves.contains(path) else { return }
                book.shelves = (book.shelves + [path]).sorted()
            }
            guard !change.isEmpty else { continue }
            let started = ContinuousClock.now
            _ = try await editor.apply(change, to: entry, in: index)
            let took = ContinuousClock.now - started
            milliseconds.append(
                Double(took.components.attoseconds) / 1e15 + Double(took.components.seconds) * 1_000)
        }
        print("put \(milliseconds.count) book(s) on \(path)")
        // CONCEPT §11 asks under 20 ms for one assignment; the proof run checks it.
        printTimings(milliseconds, target: 20)
    }

    static func rebuild(_ arguments: [String]) async throws {
        guard let path = arguments.first else {
            print("usage: shelf-tool rebuild <library folder>")
            exit(2)
        }
        let libraryURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        let (library, stored) = try Library.open(libraryURL)
        var descriptor = stored
        let index = try LibraryIndex(library: library)

        let before = try await index.count()
        let digests = try await knownDigests(index)
        print("index holds \(before) books; rebuilding from \(library.root.path)")

        let started = Date()
        let rebuilder = IndexRebuilder(makeHasher: PortableSHA256Hasher.factory)
        let result = try rebuilder.rebuild(library, knownDigests: digests) { scanned, folder in
            if scanned % 1_000 == 0 { print("  \(scanned) · \(folder)") }
        }

        try await index.eraseAll()
        // The tree before the books, and every path any book named made sure
        // of. The index resolves a book's shelf paths against the shelves it
        // holds and skips what it cannot find, so saving the books first files
        // every one of them nowhere. A path `library.json` has lost — a backup
        // restored without the `.shelf` folder — is created rather than
        // dropped: the book said where it stands, and the folder is the truth.
        var tree = ShelfTree(descriptor.shelves)
        for path in result.shelfPathsSeen.sorted() { _ = tree.ensure(path: path) }
        try await index.saveShelves(tree.shelves)
        // The columns' definitions travel with the tree and for the same
        // reason: `library.json` is the authority for both shapes, and the
        // index is a cache of them. Without this a rebuild leaves every column
        // named after its own label, because a book's OPF carries the values
        // and never the names — which is what a proof run found.
        try await index.saveCustomColumns(descriptor.customColumns)
        descriptor.shelves = tree.shelves

        for batch in result.entries.chunked(into: 500) {
            try await index.save(batch)
        }
        // After the books, same as the app: an author has no row until a
        // book claims one.
        try await index.applyAuthorSortOverrides(descriptor.authorSortOverrides)
        descriptor.nextBookNumber = max(descriptor.nextBookNumber, result.highestNumber + 1)
        try library.write(descriptor)

        let after = try await index.count()
        let shelved = try await index.totals().notOnAnyShelf
        print("")
        print("rebuilt in \(ImportReport.duration(Date().timeIntervalSince(started)))")
        print("  shelves: \(tree.shelves.count); books on one: \(after - shelved)")
        print("  before: \(before) books")
        print("  after:  \(after) books")
        print("  folders with no readable book: \(result.unreadableFolders.count)")
        print("  books whose metadata came from the file rather than an OPF: \(result.withoutOPF.count)")
        for folder in result.unreadableFolders.prefix(10) { print("    \(folder)") }
        // An index that was empty before is not a disagreement: that is what
        // "the index was deleted" looks like, and rebuilding it is the point.
        // Saying MISMATCH there taught the proof run to ignore the word.
        guard before == after || before == 0 else {
            print("MISMATCH – the index and the folders disagree")
            exit(1)
        }
        print("index and folders agree")
    }

    // MARK: edit

    /// Sets one book's rating and read status from the command line.
    ///
    /// The same `MetadataEditor` the window uses, so the proof run can make ten
    /// changes and then ask whether the book file survived them – which is the
    /// Sprint 2 form of "the folder is the truth" (ADR 0001).
    static func edit(_ arguments: [String]) async throws {
        guard arguments.count >= 4, let stars = Int(arguments[2]) else {
            print("usage: shelf-tool edit <library> <title substring> <stars 0-5> <read yes|no>")
            exit(2)
        }
        let (library, index) = try openLibrary(arguments[0])
        let entry = try await findBook(arguments[1], in: index)
        let read = ["yes", "true", "1"].contains(arguments[3].lowercased())

        let change = MetadataChange.make(from: entry.book) {
            $0.stars = stars
            $0.isRead = read
        }
        guard !change.isEmpty else {
            print("nothing to change: “\(entry.book.title)” is already \(stars) stars, read=\(read)")
            return
        }
        let updated = try await MetadataEditor(library: library).apply(change, to: entry, in: index)
        print(
            "“\(updated.book.title)”: \(change.fields.map(\.label).joined(separator: ", ")) "
                + "→ \(updated.book.stars) stars (calibre:rating \(updated.book.rating)), "
                + "read=\(updated.book.isRead)")
    }

    // MARK: show

    /// What the index holds about one book – the other half of the edit proof:
    /// erase the index, rebuild it from the folders, and ask again.
    static func show(_ arguments: [String]) async throws {
        guard arguments.count >= 2 else {
            print("usage: shelf-tool show <library> <title substring>")
            exit(2)
        }
        let (_, index) = try openLibrary(arguments[0])
        let entry = try await findBook(arguments[1], in: index)
        print("title:    \(entry.book.title)")
        print("authors:  \(entry.book.authors.joined(separator: ", "))")
        print("folder:   \(entry.folder)")
        print("stars:    \(entry.book.stars)")
        print("rating:   \(entry.book.rating)")
        print("read:     \(entry.book.isRead)")
        print("tags:     \(entry.book.tags.joined(separator: ", "))")
        let ids = entry.book.identifiers.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: " ")
        print("ids:      \(ids)")
        print("modified: \(OPFDate.render(entry.book.modifiedAt))")
    }

    static func openLibrary(_ path: String) throws -> (Library, LibraryIndex) {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        let (library, _) = try Library.open(url)
        return (library, try LibraryIndex(library: library))
    }

    /// The first book whose title contains `needle`, case-insensitively. Enough
    /// for a proof run and for a person at a prompt; the window searches
    /// properly.
    ///
    /// An empty `needle` means the first book in title order. The proof run
    /// uses that: it has to name the same book twice, before and after a
    /// rebuild, without knowing what is in a freshly generated library.
    static func findBook(_ needle: String, in index: LibraryIndex) async throws -> LibraryEntry {
        let all = try await index.allEntries()
        if needle.isEmpty, let first = all.first { return first }
        guard let entry = all.first(where: { $0.book.title.localizedCaseInsensitiveContains(needle) }) else {
            print("no book whose title contains “\(needle)” – \(all.count) books in the index")
            exit(1)
        }
        return entry
    }

    // MARK: The Sprint 2b proof run
    //
    // Four commands that between them answer the questions the sprint brief
    // asks about 5 000 books: what a change costs including the search index,
    // whether the book files survived, how long a search takes over the whole
    // library, and whether a rebuilt-from-scratch index still knows every
    // change.
    //
    // They all address "the first <count> books **by book number**". That
    // order is stable and title order is not: the very first thing `bulk-edit`
    // does is change a title, and "the first 200 by title" would then be a
    // different 200 books before and after.

    /// What `bulk-edit` writes, so `verify-edits` can look for it without a
    /// state file between the two runs.
    static let proofTag = "proof-run-2b"
    static let proofTitleSuffix = " [2b]"
    static func proofDescription(for number: Int) -> String {
        "Edited by the Sprint 2b proof run, book number \(number)."
    }

    /// The first `count` books by book number.
    static func firstBooks(_ count: Int, in index: LibraryIndex) async throws -> [LibraryEntry] {
        let all = try await index.allEntries()
        return Array(all.sorted { $0.number < $1.number }.prefix(count))
    }

    // MARK: bulk-edit

    /// Changes the title, the tags and the description of `count` books, one
    /// write each, and says how long a change takes.
    ///
    /// Each round is one `MetadataEditor.apply`, which is one `metadata.opf`
    /// written and one index update – the search row included. That is what the
    /// window does when a field is finished, so the number this prints is the
    /// number a person waits for.
}
