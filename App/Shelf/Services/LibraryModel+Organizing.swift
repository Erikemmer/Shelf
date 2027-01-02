import AppKit
import ShelfCore

/// Moving the book folders to where their metadata says.
extension LibraryModel {
    // MARK: Organising the folders (Sprint 8)

    /// Where the `Organize Library…` sheet has got to.
    enum OrganizePhase: Equatable {
        case planning
        /// The preview. Nothing has moved.
        case ready(OrganizePlan)
        case running(OrganizeRunner.Progress)
        case done(OrganizeReport)
    }
    /// Whether the app should keep folders in step with metadata changes.
    ///
    /// **Off by default** (ADR 0018). A path can be referenced from outside
    /// Shelf — a script, a hardlink backup, a Finder alias — and somebody who
    /// has those must not be surprised. With it on, a metadata change only
    /// *offers* an organise; nothing moves inside a keystroke either way.
    var keepFoldersInStep: Bool {
        get { UserDefaults.standard.bool(forKey: Self.keepFoldersKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.keepFoldersKey) }
    }

    static let keepFoldersKey = "de.erikemmer.shelf.keepFoldersInStep"

    /// Opens the sheet on a fresh preview. Nothing is moved by this.
    func beginOrganize() {
        guard mayOpen() else { return }
        organizeSuggestion = nil
        organizePhase = .planning
        Task { await planOrganize() }
    }

    private func planOrganize() async {
        // The folder names are planned from what the books say, and an edit may
        // still be on its way to the disk.
        await pendingWrites.finish()
        guard let library, let index else { return }
        do {
            let entries = try await index.allEntries()
            let root = library.root
            let plan = await Task.detached(priority: .userInitiated) {
                OrganizePlanner.plan(
                    entries: entries, foldsCase: VolumeCase.folds(at: root),
                    folderExists: { OrganizeBookProbe.exists($0, under: root) },
                    folderIsEmpty: { OrganizeBookProbe.isEmpty($0, under: root) },
                    folderHoldsBook: { OrganizeBookProbe.holdsBook(at: $0, id: $1, under: root) })
            }.value
            // A stale cache is the cache's problem, and it is put right before
            // the person is shown anything (ADR 0001).
            if !plan.relocated.isEmpty {
                await writeFolders(plan.relocated.map { ($0.bookID, $0.folder) })
                // The window too: an edit is refused when the folder it knows
                // for the book is not there.
                await reload()
            }
            canUndoOrganize = !OrganizeManifest.read(in: library).isEmpty
            organizePhase = .ready(plan)
        } catch {
            organizePhase = nil
            show(error, doing: Loc.string("work out where the folders should be"))
        }
    }

    /// Moves the folders the preview named — and only those.
    func runOrganize(_ plan: OrganizePlan) {
        guard let library, mayRun(.organize) else { return }
        organizePhase = .running(OrganizeRunner.Progress(done: 0, total: plan.moves.count, currentTitle: ""))
        let manifest = OrganizeManifest.read(in: library)
        bookRun.start { report in
            try await OrganizeRunner(makeHasher: SHA256Hasher.factory)
                .run(.init(library: library, plan: plan, manifest: manifest), progress: report)
        } progress: { [weak self] in
            self?.organizePhase = .running($0)
        } finish: { [weak self] result in
            guard let self else { return }
            endBookRun()
            do {
                let outcome = try result.get()
                // The folder first, the index second — always.
                await writeFolders(outcome.moved)
                save(outcome.report, in: library)
                canUndoOrganize = !outcome.manifest.isEmpty
                organizePhase = .done(outcome.report)
                await reload()
            } catch {
                organizePhase = nil
                show(error, doing: Loc.string("move the folders"))
            }
        }
    }

    /// Puts every folder the manifest names back where it came from.
    func undoOrganize() {
        guard let library, mayRun(.organize) else { return }
        organizePhase = .running(OrganizeRunner.Progress(done: 0, total: 0, currentTitle: ""))
        let manifest = OrganizeManifest.read(in: library)
        bookRun.start { report in
            try await OrganizeRunner(makeHasher: SHA256Hasher.factory).undo(manifest, in: library, progress: report)
        } progress: { [weak self] in
            self?.organizePhase = .running($0)
        } finish: { [weak self] result in
            guard let self else { return }
            endBookRun()
            do {
                let outcome = try result.get()
                await writeFolders(outcome.moved)
                save(outcome.report, in: library)
                canUndoOrganize = !outcome.manifest.isEmpty
                organizePhase = .done(outcome.report)
                await reload()
            } catch {
                organizePhase = nil
                show(error, doing: Loc.string("put the folders back"))
            }
        }
    }

    func save(_ report: OrganizeReport, in library: Library) {
        do {
            try report.append(in: library)
        } catch {
            show(error, doing: Loc.string("write the report"))
        }
    }

    /// Brings the index level with where the folders now are.
    private func writeFolders(_ moved: [(bookID: UUID, folder: String)]) async {
        guard let index else { return }
        for (bookID, folder) in moved {
            do {
                guard var entry = try await index.entry(id: bookID) else { continue }
                entry.folder = folder
                try await index.save(entry)
            } catch {
                show(error, doing: Loc.string("save the change to “%@”", folder))
            }
        }
    }
}
