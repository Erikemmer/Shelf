import AppKit
import ShelfCore

/// Writing into a book's own file, on command only (ADR 0021).
extension LibraryModel {
    // MARK: Writing into a book's own file (Sprint 10, Schritt E2)

    /// Where the `Write into the Book File…` sheet has got to.
    enum EPUBWritePhase: Equatable {
        case planning
        /// The preview. Nothing has been written.
        case ready(EPUBWrite.Plan)
        case running(EPUBWrite.Progress)
        case done(EPUBWrite.Report)
    }

    /// Opens the sheet on a fresh plan for `entry` — the whole selection if
    /// `entry` is part of it and there is more than one book selected,
    /// otherwise just `entry` alone, the same "book or selection" rule
    /// `BookMenu.subject` already uses.
    func beginEPUBWrite(for entry: LibraryEntry) {
        let books = selection.contains(entry.id) && selection.count > 1 ? selectedEntries : [entry]
        beginEPUBWrite(for: books)
    }

    func beginEPUBWrite(for books: [LibraryEntry]) {
        guard mayOpen() else { return }
        epubWritePhase = .planning
        Task { await planEPUBWrite(books) }
    }

    private func planEPUBWrite(_ asked: [LibraryEntry]) async {
        await pendingWrites.finish()
        let books = asked.compactMap { book in entries.first { $0.id == book.id } }
        guard let library else { return }
        let plan = await Task.detached(priority: .userInitiated) {
            EPUBWrite.plan(for: books, library: library, makeHasher: SHA256Hasher.factory)
        }.value
        epubWritePhase = .ready(plan)
    }

    /// Writes every book the plan names, one at a time — `EPUBWrite.run`'s
    /// own rule, never a `TaskGroup` here either. The plan handed in is the
    /// exact plan `beginEPUBWrite` showed; nothing is replanned first.
    func runEPUBWrite(_ plan: EPUBWrite.Plan) {
        guard let library, let index, mayRun(.bookFileWrite) else { return }
        epubWritePhase = .running(EPUBWrite.Progress(done: 0, total: plan.books.count, currentTitle: ""))
        epubWriteStopRequested = false
        let ids = Set(plan.books.map(\.entryID))
        let entriesByID = Dictionary(uniqueKeysWithValues: entries.filter { ids.contains($0.id) }.map { ($0.id, $0) })
        bookRun.start { report in
            await EPUBWrite.run(
                plan.books, entries: entriesByID, library: library, index: index,
                makeHasher: SHA256Hasher.factory, progress: report)
        } progress: { [weak self] in
            self?.epubWritePhase = .running($0)
        } finish: { [weak self] result in
            guard let self, let report = try? result.get() else { return }
            endBookRun()
            epubWritePhase = .done(report)
            await reload()
        }
    }

    /// "Stop After This Book" — the write already in flight finishes (it is
    /// atomic and is never interrupted partway through, ADR 0021), and every
    /// book after it is left exactly as it was, reported as not attempted
    /// rather than silently missing.
    func stopEPUBWrite() {
        stopBookRun()
        epubWriteStopRequested = true
    }
}
