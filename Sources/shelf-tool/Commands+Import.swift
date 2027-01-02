import Foundation
import ShelfCore
import ShelfFixtures

/// Adding a folder of books.
extension Commands {

    // MARK: import

    static func importFolder(_ arguments: [String]) async throws {
        guard arguments.count >= 2 else {
            print("usage: shelf-tool import <source folder> <library folder>")
            exit(2)
        }
        let source = URL(fileURLWithPath: (arguments[0] as NSString).expandingTildeInPath, isDirectory: true)
        let libraryURL = URL(fileURLWithPath: (arguments[1] as NSString).expandingTildeInPath, isDirectory: true)

        let (library, stored) = try openOrCreate(libraryURL)
        var descriptor = stored
        let index = try LibraryIndex(library: library)

        // MARK: Read the source
        let readStarted = Date()
        // Into sub-folders, like the window's own folder drop: an exported
        // library is `Author/Title/book.epub`, and a one-level listing finds
        // nothing in it at all.
        let files = bookFiles(under: source)
        print("reading \(files.count) files from \(source.path)")

        var candidates: [ImportCandidate] = []
        for (number, url) in files.enumerated() {
            guard let candidate = try readCandidate(url, among: files) else { continue }
            candidates.append(candidate)
            if (number + 1) % 1_000 == 0 { print("  read \(number + 1) / \(files.count)") }
        }
        print("read in \(ImportReport.duration(Date().timeIntervalSince(readStarted)))")

        // MARK: Take back what a killed run left
        //
        // The same step `ImportModel.reclaimOrphans` does, and here for the
        // same reason: without it a run that died between two index writes
        // leaves folders nothing points at, and this run plans those books
        // again and copies them into second folders.
        let known = Set(try await index.allEntries().map(\.folder))
        let orphans = OrphanedFolders.find(in: library, knownFolders: known)
        var reclaimed: [String] = []
        var leftOver: [OrphanedFolder] = []
        if !orphans.isEmpty {
            let claimed = OrphanedFolders.claimable(orphans, importing: Set(candidates.map(\.book.id)))
            let adopted = OrphanedFolders.adopt(claimed, in: library, makeHasher: PortableSHA256Hasher.factory)
            try await index.save(adopted)
            let taken = Set(adopted.map(\.folder))
            reclaimed = adopted.map(\.folder).sorted()
            leftOver = orphans.filter { !taken.contains($0.path) }
            print(
                "orphaned folders found: \(orphans.count) – "
                    + "\(reclaimed.count) taken back, \(leftOver.count) left for the user")
        }

        // MARK: Plan
        let knowledge = ImportKnowledge(
            digests: try await index.allFormatDigests(),
            isbns: try await index.allISBNs(),
            titleKeys: try await index.allTitleKeys(),
            formatsByBook: try await formatsByBook(index),
            foldersByBook: try await foldersByBook(index))
        // The stored counter, or the highest number already on the disk if a
        // killed run got further than the descriptor did. It never goes
        // backwards, so a deleted book's number is still not reused.
        let plainStart = max(descriptor.nextBookNumber, try await index.highestBookNumber() + 1)
        let plan = ImportPlanner.plan(
            candidates: candidates, knowledge: knowledge, startingNumber: plainStart,
            existingFolders: existingFolders(library))
        print("plan: \(plan.summary())")

        // The shelves before the books, always. A book's OPF names its shelves
        // as paths, and the index resolves them against the shelves it has
        // been given and *skips what it cannot find* — so saving the books
        // first files every one of them nowhere, without an error (ADR 0008).
        // An archive export carries shelf paths in its OPFs, which is how a
        // re-import comes to need this at all.
        descriptor = try await registerShelves(
            named: Set(candidates.flatMap { $0.book.shelves }), in: library, descriptor: descriptor,
            index: index)

        // What the library already holds for each book a format is being
        // added to. Without it the runner writes an entry holding only the new
        // file and the index forgets the ones already there.
        var collectedKnownentries: [UUID: LibraryEntry] = [:]
        for operation in plan.operations {
            guard case .addFormat(let add) = operation, collectedKnownentries[add.bookID] == nil else { continue }
            collectedKnownentries[add.bookID] = try await index.entry(id: add.bookID)
        }

        // `let`, so the runner's `@Sendable` closure captures a value rather
        // than a variable it could race with.
        let knownEntries = collectedKnownentries

        // MARK: Run
        let runner = ImportRunner(makeHasher: PortableSHA256Hasher.factory)
        let copyStarted = Date()
        // In batches, and *while the run goes on*: one transaction for 5 000
        // books holds a lot of memory, one per book would be 5 000 fsyncs, and
        // an index written only at the end leaves an interrupted run's files
        // invisible to the next one.
        let outcome = try await runner.run(
            ImportRunner.Options(library: library, plan: plan, sourceDescription: source.path),
            progress: { progress in
                if progress.filesDone > 0, progress.filesDone % 1_000 == 0 {
                    print("  copied \(progress.filesDone) / \(progress.filesTotal)")
                }
                // For the proof run: die in the middle, the way a crash or a
                // SIGKILL does. `exit` and not `cancel`, on purpose —
                // cancelling is the *tidy* path and still writes the short last
                // batch, so it leaves no orphans and would prove nothing. This
                // is the untidy one, which is the case that produced 23 folders
                // nothing pointed at.
                if let after = ProcessInfo.processInfo.environment["SHELF_EXIT_AFTER"].flatMap(Int.init),
                    progress.filesDone >= after
                {
                    print("SHELF_EXIT_AFTER=\(after) – leaving the process now, mid-run")
                    exit(9)
                }
            },
            saveBatch: { try await index.save($0) },
            existingEntry: { knownEntries[$0] })
        print("copied, verified and indexed in \(ImportReport.duration(Date().timeIntervalSince(copyStarted)))")

        descriptor.nextBookNumber = outcome.nextBookNumber
        try library.write(descriptor)
        var report = outcome.report
        report.reclaimedFolders = reclaimed
        report.orphanedFolders = leftOver.map(\.path)
        try report.append(to: library)

        print("")
        print(report.rendered())
        print("index holds \(try await index.count()) books")
        if !outcome.report.everythingVerified { exit(1) }
    }
}
