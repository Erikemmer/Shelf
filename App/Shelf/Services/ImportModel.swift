import AppKit
import Dispatch
import Observation
import ShelfCore
import os

/// The state of the import sheet: what was found, what the plan is, and how far
/// a run has got.
///
/// It is its own model rather than part of `LibraryModel` so a run survives the
/// sheet being closed and reopened – the same reason Selector's `IngestModel`
/// is separate.
///
/// The value the user confirms is the value the runner is handed: the counting
/// protocol and the run are the same `ImportPlan` (Leitlinie: "Importe mit
/// Zählprotokoll").
@MainActor
@Observable
final class ImportModel {
    enum Phase: Equatable {
        case idle
        /// Reading the files: metadata, covers and digests.
        case examining(done: Int, total: Int)
        /// The plan is ready and waiting for the user.
        case ready
        case running(ImportRunner.Progress)
        case finished(ImportReport)

        var isBusy: Bool {
            switch self {
            case .examining, .running: return true
            case .idle, .ready, .finished: return false
            }
        }
    }

    private(set) var phase: Phase = .idle
    private(set) var plan = ImportPlan.empty
    /// Where the files came from, in the words the report uses.
    private(set) var sourceDescription = ""
    private(set) var errorMessage: String?
    /// Where the library's counter stands after a run.
    private(set) var nextBookNumber = 1
    /// The books the run added, for the model to put into the index.
    private(set) var imported: [LibraryEntry] = []
    /// The counting protocol, when the source is a Calibre library.
    ///
    /// A folder of loose files has nothing like it: there is no database to
    /// count against, so `ImportPlan.summary()` is the whole story there. A
    /// Calibre library has two sources that can disagree, and the numbers the
    /// person needs before pressing Import are what the disagreement looks like
    /// (CONCEPT §7.3).
    private(set) var calibreCensus: CalibreCensus?
    /// Calibre's column definitions, to be stored before the books are.
    @ObservationIgnored private(set) var calibreColumns: [CalibreCustomColumn] = []

    private let library: Library
    @ObservationIgnored private let index: LibraryIndex
    @ObservationIgnored private var candidates: [ImportCandidate] = []
    @ObservationIgnored private let examination = SupersedingTask()

    init(library: Library, index: LibraryIndex) {
        self.library = library
        self.index = index
        nextBookNumber = (try? library.readDescriptor().nextBookNumber) ?? 1
    }

    // MARK: Examining a Calibre library

    /// Reads a Calibre library and works out the plan. **Nothing is written**,
    /// and the Calibre folder is only read — `metadata.db` through a copy
    /// (ADR 0009).
    func examineCalibre(_ folder: URL) async {
        await supersede { await self.performExamineCalibre(folder) }
    }

    /// Runs one examination as the model's own `Task`, so `cancel()` has
    /// something real to cancel, and a newer examination cancels an older one.
    private func supersede(_ body: @escaping @MainActor () async -> Void) async {
        await examination.run(body)
    }

    private func performExamineCalibre(_ folder: URL) async {
        reset()
        sourceDescription = Loc.string("Calibre library %@", folder.lastPathComponent)
        phase = .examining(done: 0, total: 0)

        let destination = library.root
        let cache = Self.calibreCacheDirectory
        let onProgress = examiningProgress()
        // Detached: reading the database and hashing every file is the slow
        // part of a large library, and none of it belongs on the main actor.
        let outcome = await CancellableDetached.run {
            () -> Result<(CalibreLibrary, CalibreCensus, [ImportCandidate]), any Error> in
            do {
                let calibre = try CalibreReader().read(folder: folder, cacheDirectory: cache)
                let census = CalibreCensusTaker().take(of: calibre, destination: destination)
                let read = CalibreImportSource(makeHasher: SHA256Hasher.factory).read(calibre, progress: onProgress)
                return .success((calibre, census, read.candidates))
            } catch {
                return .failure(error)
            }
        }

        // Cancelled while reading: `cancel()` has already put the sheet back;
        // a late result must not bring a plan back to life. The database read
        // itself is one synchronous call and cannot be interrupted midway.
        guard !Task.isCancelled else { return }
        switch outcome {
        case .failure(let error):
            phase = .idle
            errorMessage = Self.describe(error, folder: folder)
        case .success(let (calibre, census, found)):
            calibreCensus = census
            calibreColumns = calibre.customColumns
            candidates = found
            await buildPlan()
        }
    }

    /// Where the copy of `metadata.db` goes. Never under `~/Documents`, which is
    /// synced.
    static var calibreCacheDirectory: URL {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Caches/Shelf")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A sentence somebody can act on, rather than the error's own words.
    static func describe(_ error: any Error, folder: URL) -> String {
        switch error as? CalibreReader.Failure {
        case .noDatabase:
            return Loc.string(
                "%@ holds no metadata.db, so it is not a Calibre library. Choose the folder that "
                    + "has metadata.db in it.", folder.lastPathComponent)
        case .cannotCopy(let reason):
            return Loc.string("Shelf could not copy metadata.db in order to read it: %@", reason)
        case .cannotOpen(let reason):
            return Loc.string("Shelf could not read metadata.db: %@", reason)
        case nil:
            return (error as NSError).localizedDescription
        }
    }

    // MARK: Examining

    /// Reads the dropped files and works out the plan. Nothing is written.
    func examine(_ urls: [URL]) async {
        await supersede { await self.performExamine(urls) }
    }

    private func performExamine(_ urls: [URL]) async {
        reset()
        phase = .examining(done: 0, total: 0)
        // Off the main actor: a folder can hold thousands of files, or lie on a
        // drive that takes its time.
        let files = await CancellableDetached.run { Self.books(in: urls) }
        guard !Task.isCancelled else { return }
        sourceDescription = Self.describe(urls, fileCount: files.count)

        guard !files.isEmpty else {
            phase = .idle
            errorMessage =
                Loc.string(
                    "No books in what you chose. Shelf reads %@.",
                    BookFileFormat.importable.map { $0.rawValue.uppercased() }
                        .joined(separator: ", "))
            return
        }

        phase = .examining(done: 0, total: files.count)
        let onProgress = examiningProgress()
        // Detached so reading several thousand files does not block the window.
        // `ImportCandidate` is `Sendable`, so the result crosses back cleanly.
        let read = await CancellableDetached.run { () -> [ImportCandidate] in
            var result: [ImportCandidate] = []
            result.reserveCapacity(files.count)
            for (index, url) in files.enumerated() {
                if Task.isCancelled { return result }
                onProgress(index, files.count)
                if let candidate = Self.candidate(for: url) { result.append(candidate) }
            }
            return result
        }

        guard !Task.isCancelled else { return }
        candidates = read
        await buildPlan()
    }

    /// Counts the files being read into the sheet, at most thirty times a second:
    /// one task per file would keep the main actor busy with nothing else.
    private func examiningProgress() -> @Sendable (Int, Int) -> Void {
        let number = examinationNumber
        let last = OSAllocatedUnfairLock(initialState: Date.distantPast)
        return { [weak self] done, total in
            let isDue = last.withLock { last -> Bool in
                let now = Date()
                guard now.timeIntervalSince(last) > 1.0 / 30 else { return false }
                last = now
                return true
            }
            guard isDue else { return }
            Task { @MainActor in
                guard let self, self.examinationNumber == number, case .examining = self.phase else { return }
                self.phase = .examining(done: done, total: total)
            }
        }
    }

    /// Which reading the sheet is showing. Every `reset` starts a new one, so a
    /// late count from a cancelled reading has nowhere to go.
    @ObservationIgnored private var examinationNumber = 0

    /// Folders the last, killed run left behind that this one took back, and
    /// the ones it could not — both go into the report.
    @ObservationIgnored private var reclaimedFolders: [String] = []
    @ObservationIgnored private(set) var orphanedFolders: [OrphanedFolder] = []

    private func buildPlan() async {
        do {
            // Before anything is planned: the folders on disk that the index
            // does not know. A run killed between two `saveBatch` calls leaves
            // up to 200 of them, and without this step the next run plans those
            // books again and copies them into *second* folders — measured at
            // 23 in the Sprint 3 run. The ones whose OPF names a book this very
            // import carries are read into the index here, so the planner then
            // sees a library that already holds them and the ordinary duplicate
            // rules do the rest.
            // Every `await` below is a point where `cancel()` or a newer
            // examination may have run; the guard after each keeps a stale task
            // from writing or from bringing a plan back to life.
            guard !Task.isCancelled else { return }
            try await reclaimOrphans()
            guard !Task.isCancelled else { return }

            let knowledge = ImportKnowledge(
                digests: try await index.allFormatDigests(),
                isbns: try await index.allISBNs(),
                titleKeys: try await index.allTitleKeys(),
                formatsByBook: try await formatsByBook(),
                foldersByBook: try await foldersByBook())
            guard !Task.isCancelled else { return }
            let descriptor = try library.readDescriptor()
            nextBookNumber = descriptor.nextBookNumber
            // The stored counter, or the highest number already on the disk if a
            // killed run got further than the descriptor did. It never goes
            // backwards, so a deleted book's number is still not reused.
            let startingNumber = max(
                descriptor.nextBookNumber, try await index.highestBookNumber() + 1)
            guard !Task.isCancelled else { return }
            plan = ImportPlanner.plan(
                candidates: candidates,
                knowledge: knowledge,
                startingNumber: startingNumber,
                existingFolders: Self.existingFolders(library))
            phase = .ready
        } catch {
            // A cancelled examination is not a broken index (Sprint 15, Teil A).
            guard !Task.isCancelled else { return }
            errorMessage = Loc.string("Could not read the library index: %@", (error as NSError).localizedDescription)
            phase = .idle
        }
    }

    /// Takes back what an interrupted run left, and remembers the rest.
    ///
    /// Reading and hashing a few hundred folders is not main-actor work, so the
    /// walk runs detached; only the entries come back. Nothing is copied,
    /// nothing is written into the folders, and nothing is removed — an orphan
    /// this run cannot attribute stays exactly where it is and is named in the
    /// report and in `Library ▸ Find Orphaned Folders…`.
    private func reclaimOrphans() async throws {
        reclaimedFolders = []
        orphanedFolders = []
        guard !candidates.isEmpty else { return }

        let known = Set(try await index.allEntries().map(\.folder))
        let wanted = Set(candidates.map(\.book.id))
        let library = self.library

        let (adopted, claimedPaths, leftOver) = await Task.detached(priority: .userInitiated) {
            () -> ([LibraryEntry], [String], [OrphanedFolder]) in
            let orphans = OrphanedFolders.find(in: library, knownFolders: known)
            guard !orphans.isEmpty else { return ([], [], []) }
            let claimed = OrphanedFolders.claimable(orphans, importing: wanted)
            let entries = OrphanedFolders.adopt(claimed, in: library, makeHasher: SHA256Hasher.factory)
            // Only a folder that actually read back as a book counts as taken:
            // one that did not is still an orphan, and saying otherwise in the
            // report would be the kind of quiet lie this whole feature is about.
            let taken = Set(entries.map(\.folder))
            return (entries, entries.map(\.folder).sorted(), orphans.filter { !taken.contains($0.path) })
        }.value

        guard !adopted.isEmpty || !leftOver.isEmpty else { return }
        try await index.save(adopted)
        reclaimedFolders = claimedPaths
        orphanedFolders = leftOver
    }

    private func formatsByBook() async throws -> [UUID: Set<BookFileFormat>] {
        var result: [UUID: Set<BookFileFormat>] = [:]
        for entry in try await index.allEntries() {
            result[entry.id] = Set(entry.formats.map(\.format))
        }
        return result
    }

    /// Where every book already lives. Without it the planner hands the runner
    /// an empty folder for a format added to a book the library already has,
    /// and the runner refuses rather than writing into the library root
    /// (ADR 0002, decision 8).
    private func foldersByBook() async throws -> [UUID: String] {
        var result: [UUID: String] = [:]
        for entry in try await index.allEntries() {
            result[entry.id] = entry.folder
        }
        return result
    }

    // MARK: Running

    /// Signalled the instant the copy itself returns — cancelled, finished or
    /// failed, on its own background thread, independent of the main actor.
    /// `nil` whenever nothing is copying.
    ///
    /// This exists for `AppDelegate.applicationShouldTerminate(_:)`, and for
    /// one specific, measured reason: a `Task { @MainActor in … }` scheduled
    /// from inside that delegate callback never got a turn, in testing
    /// against the real, running app. AppKit's own `.terminateLater` wait,
    /// and a hand-rolled `RunLoop.run(mode:before:)` poll tried in its place,
    /// both block the main thread from *within* a block already running on
    /// GCD's main queue — and that queue is serial, so a second block
    /// enqueued on it (which is what a `Task` hop onto the main actor comes
    /// down to) simply never starts until the first one returns. A plain
    /// `DispatchSemaphore`, signalled from a `Task.detached` that never
    /// needed the main queue in the first place, is not caught by that.
    @ObservationIgnored private(set) var copyFinishedSemaphore: DispatchSemaphore?

    /// The columns' definitions before the books, for the same reason the
    /// shelf tree goes first (ADR 0008): a value whose column the index has
    /// never heard of has nowhere to go. Here and not while examining, which
    /// promises to write nothing, and beside the columns the library has.
    private func saveCalibreColumns() async throws {
        guard !calibreColumns.isEmpty else { return }
        var descriptor = try library.readDescriptor()
        descriptor.customColumns = CalibreCustomColumn.merged(calibreColumns, into: descriptor.customColumns)
        try library.write(descriptor)
        try await index.saveCustomColumns(descriptor.customColumns)
    }

    /// Copies the files the plan names, verifying each one.
    func run() async {
        guard case .ready = phase, !plan.isEmpty else { return }
        do {
            try await saveCalibreColumns()
        } catch {
            errorMessage = Self.describe(error)
            return
        }
        let runner = ImportRunner(makeHasher: SHA256Hasher.factory)
        let options = ImportRunner.Options(
            library: library, plan: plan, sourceDescription: sourceDescription)
        phase = .running(
            ImportRunner.Progress(
                filesDone: 0, filesTotal: plan.fileCount, bytesDone: 0, bytesTotal: plan.totalBytes,
                currentTitle: ""))

        // The entries the plan is going to add a format to. Only those: a
        // library of 8 000 books has no business being held in memory to copy
        // three files into it.
        var collectedKnown: [UUID: LibraryEntry] = [:]
        for operation in plan.operations {
            guard case .addFormat(let add) = operation, collectedKnown[add.bookID] == nil else { continue }
            collectedKnown[add.bookID] = try? await index.entry(id: add.bookID)
        }

        // `let`, so the runner's `@Sendable` closure captures a value rather
        // than a variable it could race with.
        let known = collectedKnown
        // `index` itself is a `let` already; named again so the `.detached`
        // closure below captures it explicitly, crossing the actor boundary.
        let index = index

        // The copy itself runs `.detached`, off the main actor, on purpose —
        // see `copyFinishedSemaphore`'s own comment for the failure this
        // closes. `withTaskCancellationHandler` is what makes a cancellation
        // of *this* function (the ambient, main-actor task `runImport()` is
        // itself running on) reach the detached one, which a plain
        // `Task.detached` handle would not do on its own.
        let semaphore = DispatchSemaphore(value: 0)
        copyFinishedSemaphore = semaphore
        defer { copyFinishedSemaphore = nil }
        let lastProgressUpdate = OSAllocatedUnfairLock(initialState: Date.distantPast)

        let copyTask = Task.detached(priority: .userInitiated) {
            defer { semaphore.signal() }
            // The index is written in batches **while the run goes on**: one
            // transaction for thousands of books holds a lot of memory, one
            // per book would be as many fsyncs, and writing it only at the
            // end meant an import stopped halfway left files on disk that
            // nothing knew about — so the next run copied every one of them
            // again.
            return try await runner.run(
                options,
                progress: { progress in
                    // Throttled to ~30 updates a second, not one `Task {
                    // @MainActor in … }` per file: a fast synthetic import
                    // calls this thousands of times a second, and every one
                    // of those was a block queued ahead of anything else
                    // asked of the main actor — measured to include
                    // `AppDelegate`'s own termination handling, which could
                    // end up waiting behind the entire rest of the run
                    // before getting a turn (`CHANGELOG.md`, Sprint 13,
                    // Teil C). The first update is never throttled, so the
                    // sheet does not sit blank while a small import finishes
                    // inside one throttle window.
                    let shouldUpdate = lastProgressUpdate.withLock { last -> Bool in
                        let now = Date()
                        guard progress.filesDone == 0 || now.timeIntervalSince(last) > 1.0 / 30 else {
                            return false
                        }
                        last = now
                        return true
                    }
                    guard shouldUpdate else { return }
                    Task { @MainActor [weak self] in
                        guard let self, case .running = self.phase else { return }
                        self.phase = .running(progress)
                    }
                },
                saveBatch: { try await index.save($0) },
                // What the library already holds for a book the run is adding a
                // format to. Taken before the run rather than queried during
                // it: the runner's closure is synchronous, and a book being
                // added to is one the planner already named.
                existingEntry: { known[$0] })
        }

        do {
            let outcome = try await withTaskCancellationHandler {
                try await copyTask.value
            } onCancel: {
                copyTask.cancel()
            }
            imported = outcome.entries
            nextBookNumber = outcome.nextBookNumber
            var report = outcome.report
            report.reclaimedFolders = reclaimedFolders
            report.orphanedFolders = orphanedFolders.map(\.path)
            try? report.append(to: library)
            phase = .finished(report)
        } catch {
            errorMessage = Self.describe(error)
            phase = .ready
        }
    }

    /// Stops an examination in progress and puts the sheet back to idle. A
    /// running copy is not this method's business: that is
    /// `LibraryModel.cancelImportRun()`.
    func cancel() {
        guard case .examining = phase else { return }
        examination.cancel()
        reset()
    }

    func reset() {
        examinationNumber += 1
        phase = .idle
        plan = .empty
        candidates = []
        imported = []
        errorMessage = nil
        calibreCensus = nil
        calibreColumns = []
        reclaimedFolders = []
        orphanedFolders = []
    }

    // MARK: Reading files

    /// One file into a candidate: metadata, cover and digest.
    ///
    /// `nonisolated` and static because it runs off the main actor: reading a
    /// few thousand EPUBs and hashing them must not touch the window's thread,
    /// and a static method of a `@MainActor` type would be main-actor isolated
    /// like everything else in here.
    nonisolated private static func candidate(for url: URL) -> ImportCandidate? {
        // The format comes from the name the *user* sees; everything else from
        // the file the name points at (`FileFacts` follows symlinks).
        guard let format = BookFileFormat.of(url),
            let facts = FileFacts.of(url),
            let digest = try? FileDigest.sha256(of: facts.url, makeHasher: SHA256Hasher.factory)
        else { return nil }

        // One call for every format since Sprint 4: `FileReader` picks the
        // reader off `BookFileFormat.readerLayer` — the core for EPUB, MOBI,
        // AZW3 and CBZ, this layer for PDF and CBR, and the file name for KFX,
        // which nothing can read. It never throws: a file that will not parse
        // is still a book named after itself, and what went wrong is in the
        // warnings and therefore in `Import-Report.txt`.
        //
        // The *original* URL is handed in for the name, because that is what
        // the user chose; the bytes come from `facts.url`, which has followed
        // any symlink.
        let read = FileReader.read(url: facts.url, format: format)
        var book = read.book
        // A file behind a symlink is named by the link, and the link's name is
        // the one the person picked. Only when the file itself said nothing.
        if !read.fromTheFile, facts.url != url {
            let stem = url.deletingPathExtension().lastPathComponent
            book = Book(title: FileNameMetadata.title(from: stem), authors: FileNameMetadata.authors(from: stem))
        }
        // A `metadata.opf` already beside the file is the authority
        // (CONCEPT §5.3) — the same precedence `IndexRebuilder.readFolder`
        // already gives a folder already in a library, extended here to one
        // being imported for the first time (`SidecarOPF`, Sprint 21, Teil B4).
        if let fromOPF = SidecarOPF.book(besideFile: facts.url, fallbackTitle: book.title) {
            book = fromOPF
        }
        return ImportCandidate(
            source: facts.url, byteSize: facts.byteSize, format: format, sha256: digest, book: book,
            cover: read.cover, coverName: read.coverName, drm: read.drm, drmExamined: read.drmExamined,
            modifiedAt: facts.modifiedAt, warnings: read.warnings)
    }

    /// Every book file in what was chosen: the files themselves, and the
    /// contents of any folder, recursively.
    nonisolated private static func books(in urls: [URL]) -> [URL] {
        var found: [URL] = []
        for url in urls {
            if url.hasDirectoryPath {
                guard
                    let walker = FileManager.default.enumerator(
                        at: url, includingPropertiesForKeys: [.isRegularFileKey],
                        options: [.skipsHiddenFiles, .skipsPackageDescendants])
                else { continue }
                for case let file as URL in walker
                where BookFileFormat.of(file) != nil && !BookFileReader.isAuxiliarySidecarFile(file) {
                    found.append(file)
                }
            } else if BookFileFormat.of(url) != nil && !BookFileReader.isAuxiliarySidecarFile(url) {
                found.append(url)
            }
        }
        // Sorted and de-duplicated: dropping a folder and one of its files at
        // once must not import that file twice.
        return Array(Set(found)).sorted { $0.path < $1.path }
    }

    private static func existingFolders(_ library: Library) -> Set<String> {
        let manager = FileManager.default
        guard let authors = try? manager.contentsOfDirectory(atPath: library.root.path) else { return [] }
        var result: Set<String> = []
        for author in authors where author != Library.privateFolderName {
            let authorURL = library.root.appendingPathComponent(author)
            guard authorURL.hasDirectoryPath,
                let books = try? manager.contentsOfDirectory(atPath: authorURL.path)
            else { continue }
            for book in books { result.insert("\(author)/\(book)") }
        }
        return result
    }

    private static func describe(_ urls: [URL], fileCount: Int) -> String {
        if urls.count == 1, let first = urls.first {
            return first.hasDirectoryPath
                ? first.path
                : Loc.string(
                    "%1$@ from %2$@", Loc.count("%lld files", fileCount),
                    first.deletingLastPathComponent().path)
        }
        return Loc.string(
            "%1$@ from %2$@", Loc.count("%lld files", fileCount),
            Loc.count("%lld places", urls.count))
    }

    private static func describe(_ error: any Error) -> String {
        if case ImportRunner.Failure.notEnoughSpace(let needed, let available) = error {
            return Loc.string(
                "Not enough room: %1$@ needed, %2$@ free. Nothing was copied.", Loc.size(needed),
                Loc.size(available))
        }
        return (error as NSError).localizedDescription
    }
}

extension Array {
    /// Runs of at most `size`, for writing the index in transactions that are
    /// neither one per book nor one for all of them.
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0 else { return [self] }
        return stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}
