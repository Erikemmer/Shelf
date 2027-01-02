import AppKit
import ShelfCore

/// Merging copies of a book into one.
extension LibraryModel {
    // MARK: Merging books

    enum MergePhase: Equatable {
        case planning
        /// The preview. Nothing has moved.
        case ready(BookMergePlan)
        case running(BookMergeRunner.Progress)
        case done(groupCount: Int, bookCount: Int, failures: [BookMergeRunner.GroupFailure])
    }

    /// Opens the preview for an explicit multi-selection — "Merge Books…".
    /// The lowest book number survives, the same default the bulk command
    /// uses; nothing here yet lets a person choose a different one on
    /// purpose (`docs/BACKLOG.md`).
    func beginMerge(_ selected: [LibraryEntry]) {
        guard selected.count > 1, mayOpen() else { return }
        mergePhase = .planning
        Task { await planMerge(groups: [MergeGroup(bookIDs: selected.map(\.id))]) }
    }

    /// Opens the preview for every group B3's own rule finds safe across the
    /// *whole* library — "Merge All Safe Groups…", offered from the
    /// Duplicates collection.
    func beginMergeAllSafeGroups() {
        guard mayOpen() else { return }
        mergePhase = .planning
        Task {
            guard let index else {
                mergePhase = nil
                return
            }
            do {
                let allEntries = try await index.allEntries()
                await planMerge(groups: MergeCandidates.certainGroups(among: allEntries))
            } catch {
                mergePhase = nil
                show(error, doing: Loc.string("look for books that are safe to merge"))
            }
        }
    }

    private func planMerge(groups: [MergeGroup]) async {
        await pendingWrites.finish()
        guard let library, let index else { return }
        do {
            let allEntries = try await index.allEntries()
            let entriesByID = Dictionary(uniqueKeysWithValues: allEntries.map { ($0.id, $0) })
            let plan = await Task.detached(priority: .userInitiated) {
                BookMergePlanner.plan(
                    groups: groups, entries: entriesByID, library: library,
                    quality: { url, format in MergeQuality.probe(url: url, format: format) },
                    hasCover: { folder in CoverFile.url(in: folder) != nil })
            }.value
            canUndoMerge = !BookMergeManifest.read(in: library).isEmpty
            mergePhase = .ready(plan)
        } catch {
            mergePhase = nil
            show(error, doing: Loc.string("work out which books can be merged"))
        }
    }

    /// Carries out the preview exactly as shown (ADR 0018) and writes the
    /// survivors' metadata through `BookMergeMetadata`, group by group, so
    /// that a run cut off halfway leaves whole groups behind it.
    func runMerge(_ plan: BookMergePlan) {
        guard let library, let index, mayRun(.merge) else { return }
        mergePhase = .running(BookMergeRunner.Progress(done: 0, total: plan.groups.count, currentTitle: ""))
        let manifest = BookMergeManifest.read(in: library)
        let entriesByID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        let metadata = BookMergeMetadata(library: library, index: index)
        bookRun.start { report in
            try await BookMergeRunner(makeHasher: SHA256Hasher.factory)
                .run(
                    .init(library: library, plan: plan, entries: entriesByID, manifest: manifest),
                    progress: report,
                    finished: { try await metadata.apply($0, entries: entriesByID) })
        } progress: { [weak self] in
            self?.mergePhase = .running($0)
        } finish: { [weak self] result in
            guard let self else { return }
            endBookRun()
            do {
                let outcome = try result.get()
                canUndoMerge = !outcome.manifest.isEmpty
                let bookCount = outcome.groups.reduce(0) { $0 + 1 + $1.absorbedIDs.count }
                mergePhase = .done(
                    groupCount: outcome.groups.count, bookCount: bookCount, failures: outcome.failures)
                await reload()
            } catch {
                mergePhase = nil
                show(error, doing: Loc.string("merge the books"))
            }
        }
    }

    /// Puts every merged group back: every absorbed book's folder and index
    /// entry, every moved or discarded file, and out of the survivor's
    /// metadata what the merge brought. A group that fails stays undoable.
    func undoMerge() {
        guard let library, let index, mayRun(.merge) else { return }
        mergePhase = .running(BookMergeRunner.Progress(done: 0, total: 0, currentTitle: ""))
        let manifest = BookMergeManifest.read(in: library)
        let folders = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.folder) })
        let metadata = BookMergeMetadata(library: library, index: index)
        bookRun.start { report in
            try await BookMergeRunner(makeHasher: SHA256Hasher.factory)
                .undo(
                    manifest, in: library, folders: folders, progress: report,
                    restored: { try await metadata.takeBack($0) })
        } progress: { [weak self] in
            self?.mergePhase = .running($0)
        } finish: { [weak self] result in
            guard let self else { return }
            endBookRun()
            do {
                let outcome = try result.get()
                canUndoMerge = !outcome.manifest.isEmpty
                mergePhase = nil
                await reload()
                if !outcome.failures.isEmpty {
                    errorMessage = Loc.string(
                        "Could not %1$@: %2$@", Loc.string("bring the merged books back"),
                        outcome.failures.map(Summaries.line(for:)).joined(separator: "; "))
                }
            } catch {
                mergePhase = nil
                show(error, doing: Loc.string("bring the merged books back"))
            }
        }
    }
}
