import Foundation
import ShelfCore
import ShelfFixtures

/// The timed proof runs.
extension Commands {

    static func bulkEdit(_ arguments: [String]) async throws {
        guard arguments.count >= 2, let count = Int(arguments[1]) else {
            print("usage: shelf-tool bulk-edit <library> <count>")
            exit(2)
        }
        let (library, index) = try openLibrary(arguments[0])
        let books = try await firstBooks(count, in: index)
        guard !books.isEmpty else {
            print("no books to edit")
            exit(1)
        }
        let editor = MetadataEditor(library: library)

        var milliseconds: [Double] = []
        milliseconds.reserveCapacity(books.count)
        var skipped = 0

        for entry in books {
            // The three fields the brief names, through the same core rules the
            // inspector uses – not by assigning to the model behind their back.
            var edited = entry.book
            switch BookField.title.apply(entry.book.title + proofTitleSuffix, to: edited) {
            case .changed(let next): edited = next
            case .unchanged, .rejected: break
            }
            switch TagEdit.add(proofTag, to: edited) {
            case .changed(let next): edited = next
            case .unchanged, .rejected: break
            }
            switch BookField.description.apply(proofDescription(for: entry.number), to: edited) {
            case .changed(let next): edited = next
            case .unchanged, .rejected: break
            }

            let change = MetadataChange.make(from: entry.book) { $0 = edited }
            guard !change.isEmpty else {
                skipped += 1
                continue
            }

            let started = ContinuousClock.now
            _ = try await editor.apply(change, to: entry, in: index)
            let took = ContinuousClock.now - started
            milliseconds.append(Double(took.components.attoseconds) / 1e15 + Double(took.components.seconds) * 1_000)
        }

        print("edited \(milliseconds.count) books, \(skipped) already carried the change")
        printTimings(milliseconds, target: 50)
    }

    /// Median, worst case and how many were over the target. A mean would hide
    /// the one write that took a second, and the worst case is the one a person
    /// actually notices.
    static func printTimings(_ milliseconds: [Double], target: Double) {
        guard !milliseconds.isEmpty else { return }
        let sorted = milliseconds.sorted()
        let median = sorted[sorted.count / 2]
        let worst = sorted[sorted.count - 1]
        let over = sorted.filter { $0 > target }.count
        print(String(format: "  median: %.1f ms", median))
        print(String(format: "  slowest: %.1f ms", worst))
        print(String(format: "  95th percentile: %.1f ms", sorted[min(sorted.count - 1, (sorted.count * 95) / 100)]))
        print("  over the \(Int(target)) ms target: \(over) of \(sorted.count)")
    }

    // MARK: epub-digests

    /// One line per book: the SHA-256 of its EPUB and the path, for a diff
    /// before and after the edits. The whole promise of v1.0 in one file.
    static func epubDigests(_ arguments: [String]) async throws {
        guard arguments.count >= 2, let count = Int(arguments[1]) else {
            print("usage: shelf-tool epub-digests <library> <count>")
            exit(2)
        }
        let (library, index) = try openLibrary(arguments[0])
        for entry in try await firstBooks(count, in: index) {
            for format in entry.formats.sorted(by: { $0.fileName < $1.fileName }) {
                let url = library.root
                    .appendingPathComponent(entry.folder, isDirectory: true)
                    .appendingPathComponent(format.fileName)
                let digest = try FileDigest.sha256(of: url, makeHasher: PortableSHA256Hasher.factory)
                print("\(digest)  \(entry.folder)/\(format.fileName)")
            }
        }
    }

    // MARK: bulk-tag-undo

    /// Tags many books at once and then undoes it, the way ⌘Z does.
    ///
    /// This is the multiple-selection claim tested where it can be checked to
    /// the byte: *one* undo step for however many books, and after it every
    /// `metadata.opf` is exactly the file it was. Undo is built from
    /// `MetadataChange.inverse`, which carries the previous *value* rather than
    /// re-deriving it, so "restores exactly" is something that can be asserted
    /// rather than hoped for — and this is the assertion.
    ///
    /// The EPUB digests are taken as well, because the one rule that is never
    /// negotiable is that a book file is not written (CONCEPT §4). An edit that
    /// restored every OPF and touched one EPUB would pass the interesting half
    /// of this test and fail the important one.
    static func bulkTagUndo(_ arguments: [String]) async throws {
        guard arguments.count >= 2, let count = Int(arguments[1]) else {
            print("usage: shelf-tool bulk-tag-undo <library> <count> [tag]")
            exit(2)
        }
        let tag = arguments.count > 2 ? arguments[2] : proofTag
        let (library, index) = try openLibrary(arguments[0])
        let books = try await firstBooks(count, in: index)
        guard !books.isEmpty else {
            print("no books to tag")
            exit(1)
        }
        let editor = MetadataEditor(library: library)

        func opf(_ entry: LibraryEntry) -> URL {
            library.root
                .appendingPathComponent(entry.folder, isDirectory: true)
                .appendingPathComponent(OPFDocument.fileName)
        }
        func epubDigest(_ entry: LibraryEntry) throws -> [String] {
            try entry.formats.sorted(by: { $0.fileName < $1.fileName }).map { format in
                try FileDigest.sha256(
                    of: library.root
                        .appendingPathComponent(entry.folder, isDirectory: true)
                        .appendingPathComponent(format.fileName),
                    makeHasher: PortableSHA256Hasher.factory)
            }
        }

        var opfBefore: [UUID: Data] = [:]
        var bookBefore: [UUID: [String]] = [:]
        for entry in books {
            opfBefore[entry.id] = (try? Data(contentsOf: opf(entry))) ?? Data()
            bookBefore[entry.id] = try epubDigest(entry)
        }

        // The edit, as one group. Each change keeps its own inverse, which is
        // what an undo group holds.
        var changes: [(entry: LibraryEntry, change: MetadataChange)] = []
        let started = ContinuousClock.now
        for entry in books {
            guard case .changed(let edited) = TagEdit.add(tag, to: entry.book) else { continue }
            let change = MetadataChange.make(from: entry.book) { $0 = edited }
            guard !change.isEmpty else { continue }
            let updated = try await editor.apply(change, to: entry, in: index)
            changes.append((updated, change))
        }
        let tookToTag = ContinuousClock.now - started
        print("tagged \(changes.count) book(s) with “\(tag)” in \(milliseconds(tookToTag)) ms")

        var changedOnDisk = 0
        for (entry, _) in changes where (try? Data(contentsOf: opf(entry))) != opfBefore[entry.id] {
            changedOnDisk += 1
        }
        guard changedOnDisk == changes.count else {
            print("FAILED – only \(changedOnDisk) of \(changes.count) OPFs actually changed")
            exit(1)
        }
        print("  every one of those \(changes.count) metadata.opf files changed on disk")

        // ⌘Z: the same changes, inverted, newest first.
        let undoStarted = ContinuousClock.now
        for (entry, change) in changes.reversed() {
            _ = try await editor.apply(change.inverse, to: entry, in: index)
        }
        print("undid them in \(milliseconds(ContinuousClock.now - undoStarted)) ms")

        var restored = 0
        var untouched = 0
        var wrong: [String] = []
        for (entry, _) in changes {
            let now = (try? Data(contentsOf: opf(entry))) ?? Data()
            if now == opfBefore[entry.id] {
                restored += 1
            } else {
                wrong.append(entry.folder)
            }
            if try epubDigest(entry) == bookBefore[entry.id] { untouched += 1 }
        }
        print("  metadata.opf byte for byte as before: \(restored) of \(changes.count)")
        print("  EPUBs untouched: \(untouched) of \(changes.count)")
        for folder in wrong.prefix(5) { print("    still different: \(folder)") }

        // The tag must also be gone from the index, not only from the files:
        // a search that still finds it would mean the undo stopped half way.
        let stillFound = try await index.search(tag).count
        print("  books the index still finds under “\(tag)”: \(stillFound)")

        guard restored == changes.count, untouched == changes.count, stillFound == 0 else {
            print("FAILED – the undo did not put everything back")
            exit(1)
        }
        print("ok – \(changes.count) books tagged and undone, every file as it was")
    }

    private static func milliseconds(_ duration: Duration) -> String {
        let value =
            Double(duration.components.attoseconds) / 1e15
            + Double(duration.components.seconds) * 1_000
        return String(format: "%.1f", value)
    }

    // MARK: search-time

    /// How long a search takes over the whole library, run several times.
    ///
    /// Several times because the first one warms SQLite's page cache and the
    /// first one is not what a person meets – they have already searched for
    /// something else. Both numbers are printed so the difference is visible.
    static func searchTime(_ arguments: [String]) async throws {
        guard arguments.count >= 2 else {
            print("usage: shelf-tool search-time <library> <query> [rounds]")
            exit(2)
        }
        let rounds = arguments.count > 2 ? Int(arguments[2]) ?? 20 : 20
        let (_, index) = try openLibrary(arguments[0])
        let query = arguments[1]

        var milliseconds: [Double] = []
        var hits = 0
        for round in 0..<max(1, rounds) {
            let started = ContinuousClock.now
            let found = try await index.search(query)
            let took = ContinuousClock.now - started
            let ms = Double(took.components.attoseconds) / 1e15 + Double(took.components.seconds) * 1_000
            if round == 0 {
                print(String(format: "  first search (cold page cache): %.1f ms", ms))
            } else {
                milliseconds.append(ms)
            }
            hits = found.count
        }
        print("  books in the library: \(try await index.count())")
        print("  hits for “\(query)”: \(hits)")
        printTimings(milliseconds, target: 100)
    }

    // MARK: verify-edits

    /// Whether every one of the changes is still there. Run after a rebuild,
    /// which is the point: the index was thrown away and the answer has to come
    /// out of the folders.
    static func verifyEdits(_ arguments: [String]) async throws {
        guard arguments.count >= 2, let count = Int(arguments[1]) else {
            print("usage: shelf-tool verify-edits <library> <count>")
            exit(2)
        }
        let (_, index) = try openLibrary(arguments[0])
        let books = try await firstBooks(count, in: index)

        var missingTitle = 0
        var missingTag = 0
        var missingDescription = 0
        for entry in books {
            if !entry.book.title.hasSuffix(proofTitleSuffix) { missingTitle += 1 }
            if !entry.book.tags.contains(proofTag) { missingTag += 1 }
            if entry.book.description != proofDescription(for: entry.number) { missingDescription += 1 }
        }

        // And the search index, which is rebuilt with the rest: a tag that
        // cannot be found is a tag the FTS row lost.
        let found = try await index.search(proofTag)

        print("checked \(books.count) books")
        print("  titles without the suffix:      \(missingTitle)")
        print("  books without the tag:          \(missingTag)")
        print("  descriptions that do not match: \(missingDescription)")
        print("  found by searching for the tag: \(found.count)")
        let whole = missingTitle == 0 && missingTag == 0 && missingDescription == 0 && found.count >= books.count
        print(whole ? "  every change survived ✓" : "  CHANGES WERE LOST")
        if !whole { exit(1) }
    }

    // MARK: digest

    static func digest(_ arguments: [String]) throws {
        guard let path = arguments.first else {
            print("usage: shelf-tool digest <file>")
            exit(2)
        }
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        print(try FileDigest.sha256(of: url, makeHasher: PortableSHA256Hasher.factory))
    }
}
