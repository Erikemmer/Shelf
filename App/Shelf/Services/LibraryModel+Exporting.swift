import AppKit
import ShelfCore

/// Exporting the library or a selection.
extension LibraryModel {
    // MARK: Exporting (Sprint 8)

    enum ExportPhase: Equatable {
        case choosing
        /// The chosen folder must not be written into, and why.
        case refused(ExportDestination.Refusal)
        case planning
        case ready(ExportPlan)
        case running(ExportRunner.Progress)
        case done(ExportReport)
    }

    func beginExport(selectionOnly: Bool) {
        exportsSelectionOnly = selectionOnly && !selectedEntries.isEmpty
        exportPhase = .choosing
    }

    /// What would be written. Asked again whenever an option changes, because
    /// the count under the button has to be the count the button executes.
    ///
    /// Not `async`: the old plan has to be gone before this returns, or ⏎ still
    /// runs it.
    func planExport() {
        guard let library, let destination = exportDestination else { return }
        guard let ticket = exportGate.begin(exportOptions) else {
            exportPhase = .choosing
            return
        }
        if let refusal = ExportDestination.refusal(for: destination, libraryRoot: library.root) {
            exportPhase = .refused(refusal)
            return
        }
        exportPhase = .planning
        let selectionOnly = exportsSelectionOnly
        let entries = selectionOnly ? selectedEntries : self.entries
        let options = exportOptions
        let root = library.root
        Task {
            let plan = await Task.detached(priority: .userInitiated) {
                ExportPlanner.plan(
                    entries: entries, libraryRoot: root, destination: destination, options: options,
                    manifest: ExportManifest.read(at: destination),
                    coversWholeLibrary: !selectionOnly)
            }.value
            // The sheet may have been closed meanwhile, or asked for another.
            guard exportGate.admits(ticket), exportPhase == .planning else { return }
            exportPhase = .ready(plan)
        }
    }

    func runExport(_ plan: ExportPlan) {
        guard let library, let destination = exportDestination, !bookRun.isRunning else { return }
        exportPhase = .running(
            ExportRunner.Progress(
                filesDone: 0, filesTotal: plan.toWrite.count, bytesDone: 0,
                bytesTotal: plan.bytesToWrite, currentTitle: ""))
        let name = library.name
        bookRun.start { report in
            try await ExportRunner(makeHasher: SHA256Hasher.factory)
                .run(
                    .init(destination: destination, plan: plan, libraryName: name),
                    manifest: ExportManifest.read(at: destination), progress: report)
        } progress: { [weak self] in
            self?.exportPhase = .running($0)
        } finish: { [weak self] result in
            guard let self else { return }
            endBookRun()
            do {
                let outcome = try result.get()
                exportPhase = .done(outcome.report)
            } catch ExportRunner.Failure.unsuitableDestination(let refusal) {
                exportPhase = .refused(refusal)
            } catch {
                exportPhase = nil
                show(error, doing: Loc.string("export the library"))
            }
        }
    }
}
