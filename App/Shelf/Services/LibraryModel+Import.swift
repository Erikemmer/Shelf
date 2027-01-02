import AppKit
import ShelfCore

/// Adding books, and stopping an import cleanly.
extension LibraryModel {
    // MARK: Adding books

    func presentAddBooksPanel() {
        guard let importModel, mayOpen() else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = Loc.string("Choose")
        panel.message = Loc.string("Choose books or a folder of books to add.")
        panel.allowedContentTypes = []
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        isImportSheetPresented = true
        Task { await importModel.examine(panel.urls) }
    }

    /// Adds another file to the book that is selected.
    ///
    /// The same operation as dragging a second file onto the window, and it
    /// goes through the same `ImportPlanner`, with one difference: the book is
    /// handed along. The person has already said which one it is, and a
    /// `scan.pdf` cannot. The file becomes an `.addFormat` into the folder that
    /// book has (ADR 0002, decision 8). Nothing here writes over a file that is
    /// there — a file of the same name in the folder is refused by the runner,
    /// not overwritten.
    ///
    /// A *second copy of a format the book already has* is skipped as a
    /// duplicate, and the sheet says so before anything is copied. That is the
    /// planner's judgement and not this method's, which is the point of not
    /// having a second path for it.
    func presentAddFormatPanel() {
        guard let importModel, let entry = selectedEntry, mayOpen() else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = Loc.string("Add")
        panel.message = Loc.string(
            "Choose another file for this book. It is copied in beside the ones that are there; "
                + "nothing is written over.")
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        isImportSheetPresented = true
        Task { await importModel.examine(panel.urls, addingTo: entry) }
    }

    /// Choose a Calibre library, count it, and show the counting protocol.
    ///
    /// The folder with `metadata.db` in it, which is what Calibre calls the
    /// library. **Only ever read** — and the database only through a copy
    /// (ADR 0009). Nothing is written anywhere until Import is pressed.
    func presentCalibrePanel() {
        guard let importModel, mayOpen() else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = Loc.string("Choose")
        panel.message = Loc.string(
            "Choose your Calibre library – the folder that holds metadata.db. Shelf only reads it.")
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        isImportSheetPresented = true
        Task { await importModel.examineCalibre(folder) }
    }

    /// Books dropped on the window. The same path as the panel, so the counting
    /// protocol appears either way – nothing is copied without being shown first.
    func handleDrop(_ urls: [URL]) {
        guard let importModel else {
            // Dropping a library folder onto the welcome screen opens it.
            if let first = urls.first, first.hasDirectoryPath { open(first) }
            return
        }
        guard !urls.isEmpty, mayOpen() else { return }
        isImportSheetPresented = true
        Task { await importModel.examine(urls) }
    }

    /// Runs the import the sheet is showing, then reloads.
    func runImport() async {
        guard let importModel, let library, let index else { return }
        await importModel.run()
        // **Re-read, do not write back what was cached.** The counter moved on
        // and has to be stored, but an import can put things in `library.json`
        // that this window's copy predates: a Calibre import writes the custom
        // columns' definitions there before it copies a single file. Writing
        // the cached copy back erased them — the import worked, the values were
        // in every book's OPF, and the inspector showed nothing because the
        // library no longer knew what the columns were called.
        do {
            var stored = try library.readDescriptor()
            stored.nextBookNumber = max(stored.nextBookNumber, importModel.nextBookNumber)
            if self.index === index { self.descriptor = stored }
            try library.write(stored)
        } catch {
            show(error, doing: Loc.string("save the settings of this library"))
        }
        // `runImport()` runs inside `importRunTask`, which a Cancel click or a
        // quit may have just cancelled (`cancelImportRun()`). GRDB's async
        // reads cooperatively check `Task.isCancelled` and throw
        // `CancellationError` before touching the database — the same check
        // Sprint 13, Teil C's Bug 3 found silently losing a write
        // (`CHANGELOG.md`). Reloading in that same cancelled task turned a
        // perfectly good index read into a false "Could not read the library
        // index" banner right after a person's own Cancel or Quit
        // (`docs/BACKLOG.md`) — the data were never at risk, only the message
        // was wrong. A detached task starts uncancelled regardless of what
        // cancelled the caller, so a *real* read failure (a locked or corrupt
        // index) still surfaces; only the false one from cancellation does not.
        await Task.detached { [weak self] in
            await self?.reload()
        }.value
    }

    // MARK: Stopping a running import cleanly

    /// Whether an import is between "Import" and "Done" — the only phase
    /// worth waiting for before the app quits. `.examining` has written
    /// nothing to disk yet; `.idle`, `.ready` and `.finished` have nothing
    /// left to lose either.
    var isImportRunning: Bool { importRunTask != nil }

    /// `ImportModel.copyFinishedSemaphore`, reached through here because
    /// `AppDelegate` only ever holds a `LibraryModel`. See that property's
    /// own comment for why a plain `Task` wait cannot stand in for this.
    var importCopyFinishedSemaphore: DispatchSemaphore? { importModel?.copyFinishedSemaphore }

    /// Starts the sheet's confirmed plan in its own tracked `Task`.
    func beginImportRun() {
        guard importRunTask == nil, mayRun(.importing) else { return }
        importRunTask = Task { [weak self] in
            await self?.runImport()
            self?.importRunTask = nil
        }
    }

    /// Cancels a running import the tidy way. `ImportRunner` already writes
    /// its short last batch on a cooperative cancellation
    /// (`ImportRunner.swift`'s own `saveBatch` doc comment), so everything
    /// already copied and verified stays exactly as safe as it was; only the
    /// one file being copied when this is called is not finished.
    func cancelImportRun() {
        importRunTask?.cancel()
    }

    /// Waits for a run in flight to actually stop — cancelled or finished on
    /// its own — or for `forceQuitNow()` to be called, whichever comes
    /// first. Returns at once when nothing is running — safe to call
    /// unconditionally.
    ///
    /// The race is the point: `importRunTask?.value` alone can take the
    /// worst case Sprint 13, Teil A measured (up to about twenty seconds
    /// against a large in-flight backlog), and a person watching a stuck
    /// quit should not have to reach for Force Quit to get past it.
    func waitForImportRunToFinishOrForceQuit() async {
        guard let task = importRunTask else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            quitWaitContinuation = continuation
            Task { @MainActor [weak self] in
                await task.value
                self?.resumeQuitWaitIfNeeded()
            }
        }
    }

    /// The escape hatch: whatever is still copying is abandoned exactly as a
    /// hard kill would abandon it — bounded at
    /// `ImportRunner.indexBatchSize - 1` books, found afterwards by `Find
    /// Orphaned Folders…` — a person's own choice instead of an impatient
    /// Force Quit that would leave the very same thing behind anyway.
    func forceQuitNow() {
        resumeQuitWaitIfNeeded()
    }

    private func resumeQuitWaitIfNeeded() {
        quitWaitContinuation?.resume()
        quitWaitContinuation = nil
    }

    /// Test-only automation hook, the same shape as `SHELF_TIMING` and
    /// `SMOKE_LIBRARY`: a proof script needs to start a real import in the
    /// running app without driving the Add Books panel through System
    /// Events. Silent unless `SHELF_AUTO_IMPORT_SOURCE` named a folder.
    func autoImportForProof(from source: URL) async {
        guard let importModel else { return }
        isImportSheetPresented = true
        await importModel.examine([source])
        guard case .ready = importModel.phase else { return }
        beginImportRun()
    }
}
