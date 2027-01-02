import AppKit
import ShelfCore

/// The one way a change of metadata takes: undo, file, index, window.
extension LibraryModel {
    // MARK: Editing metadata

    /// Applies a change: register the undo first, then write the file, then the
    /// index.
    ///
    /// The order is Selector's, and the reason Sprint 2 starts here rather than
    /// bolting undo on afterwards. The *previous value* goes on the undo stack
    /// before anything is written, because once the file is written nobody can
    /// ask it what it used to say. The step keeps the change and the book's id
    /// and looks the entry up when it is used (`UndoScope`); `UndoSteps.record`
    /// is what gives redo.
    ///
    /// `undoManager` is the window's, handed in by the view from
    /// `@Environment(\.undoManager)` – so ⌘Z belongs to the window the change
    /// was made in, the way every other document app behaves.
    func apply(_ change: MetadataChange, to entry: LibraryEntry, undoManager: UndoManager?) {
        guard !change.isEmpty else { return }
        // `Loc.core`, not the bare name: `MetadataChange.actionName` is one of
        // the core's English words and the Edit menu draws whatever it is
        // given. A German window offered "Widerrufen Title".
        record(
            undo: change.inverse, redo: change, named: Loc.core(change.actionName), on: undoManager
        ) { model, scope, step in
            guard let current = scope.entry(entry.id, open: model.library, among: model.entries)
            else { return false }
            model.startWriting(step, to: current)
            return true
        }
        startWriting(change, to: entry)
    }

    /// The library is captured with the change: closing it or opening another
    /// one before the write's turn comes must not send it elsewhere.
    private func startWriting(_ change: MetadataChange, to entry: LibraryEntry) {
        guard let library, let index else { return }
        let startedAt = ContinuousClock.now
        pendingWrites.enqueue {
            await self.write(change, to: entry, library: library, index: index, startedAt: startedAt)
        }
    }

    /// Whether quitting now would lose something: text in a field, or a write
    /// that has not had its turn.
    var hasUnwrittenEdits: Bool { openEdit.isTouched || !pendingWrites.isEmpty }

    /// Finishes the field being typed in and waits until every edit is on disk.
    /// Answers `false` when a write got stuck and waiting was given up.
    ///
    /// A rebuild stands in the same line and can take minutes. It only fills a
    /// cache, so it is stopped and not waited for; the index stays as it was.
    func writeOutEdits() async -> Bool {
        openEdit.finish()
        folderReading?.cancel()
        return await pendingWrites.finish(givingUpAfter: .seconds(15))
    }

    /// What the window knows about a book now, after the writes before this
    /// one, or the entry as it was handed over when its library is closed.
    func latest(_ entry: LibraryEntry, in index: LibraryIndex) -> LibraryEntry {
        guard self.index === index else { return entry }
        return entries.first { $0.id == entry.id } ?? entry
    }

    /// Puts a step on the window's undo stack, bound to the library that is
    /// open now. The one way in for a step whose redo is not simply its
    /// opposite; `step` registers that itself, synchronously.
    func registerUndo(
        _ name: String, on undoManager: UndoManager?, _ step: @escaping @MainActor (LibraryModel) -> Void
    ) {
        guard let library else { return }
        let scope = UndoScope(library: library)
        undoSteps.register(for: self, named: name, on: undoManager) { model in
            guard scope.covers(model.library) else { return }
            step(model)
        }
    }

    /// The same for a step and its opposite. `perform` starts the write and
    /// answers whether there was anything to act on.
    func record<Step: Sendable>(
        undo: Step, redo: Step, named name: String?, on undoManager: UndoManager?,
        perform: @escaping @MainActor (LibraryModel, UndoScope, Step) -> Bool
    ) {
        guard let library else { return }
        let scope = UndoScope(library: library)
        undoSteps.record(undo: undo, redo: redo, for: self, named: name, on: undoManager) { model, step in
            scope.covers(model.library) && perform(model, scope, step)
        }
    }

    /// Writes a metadata change: the file, then the index, then everything the
    /// window shows that could depend on it.
    ///
    /// The cover no longer goes through here (Sprint 9). It writes a second
    /// file besides `metadata.opf`, and a failure partway through that pair
    /// needs its own unwinding — `CoverReplacement.commit` does that in the
    /// core, where it can be tested, and `commitCoverChange` calls it
    /// directly instead.
    private func write(
        _ change: MetadataChange, to asked: LibraryEntry, library: Library, index: LibraryIndex,
        startedAt: ContinuousClock.Instant
    ) async {
        let editor = MetadataEditor(library: library)
        let entry = latest(asked, in: index)
        do {
            let updated = try await editor.apply(change, to: entry, in: index)
            TimingLog.shared.metadataWritten(change.actionName, since: startedAt)
            guard self.index === index else { return }
            replace(updated)
            // The sidebar's "Unread" has to be right the moment R is pressed;
            // it is one query, not a reload of 5 000 entries.
            totals = try await index.totals(coversOnDisk: coversOnDisk)
            if change.fields.contains(.tags) { tagFacets = try await index.tagFacets() }
            if change.fields.contains(.authors) { authorFacets = try await index.authorFacets() }
            if change.fields.contains(.series) { seriesFacets = try await index.seriesFacets() }
            if change.fields.contains(.publisher) { publisherFacets = try await index.publisherFacets() }
            // So a book that has just been marked read leaves "Unread" at once.
            refilter()
            errorMessage = nil
        } catch {
            show(error, doing: Loc.string("save the change to “%@”", entry.book.title))
        }
    }

    /// Replaces one entry in place.
    ///
    /// Not a reload: reading 5 000 entries back takes about 350 ms, and a key
    /// held down would queue one of those per press. The index is the authority
    /// and it has just been written; the row in memory is brought level with it.
    func replace(_ updated: LibraryEntry) {
        if let position = entries.firstIndex(where: { $0.id == updated.id }) {
            entries[position] = updated
        }
        if let position = visible.firstIndex(where: { $0.id == updated.id }) {
            visible[position] = updated
        }
    }

    /// Stars from the inspector and from the keys 1–5. Clicking or pressing the
    /// rating a book already has clears it, which is how every rating control
    /// that is worth using behaves – otherwise there is no way back to unrated.
    func setStars(_ stars: Int, undoManager: UndoManager?) {
        let books = selectedEntries
        guard !books.isEmpty else { return }
        // Clicking the rating a book already has clears it, which is how every
        // rating control worth using behaves — otherwise there is no way back
        // to unrated. Across a selection the *shared* rating decides: twelve
        // books already at three stars go to unrated, a mixed twelve go to
        // three, because "make these all three" is the useful half.
        let shared = AcrossBooks.sharedStars(books.map(\.book))
        let wanted = shared == stars ? 0 : stars
        edit(books, actionName: Loc.string("Rating"), undoManager: undoManager) { $0.stars = wanted }
    }

    /// The 0 key: unrated, whatever it was.
    func clearRating(undoManager: UndoManager?) {
        edit(selectedEntries, actionName: Loc.string("Rating"), undoManager: undoManager) { $0.stars = 0 }
    }

    /// R, and the checkbox in the inspector.
    func toggleRead(undoManager: UndoManager?) {
        toggleRead(selectedEntries, undoManager: undoManager)
    }

    /// The same for the books a context menu acts on.
    func toggleRead(_ books: [LibraryEntry], undoManager: UndoManager?) {
        guard !books.isEmpty else { return }
        let wanted = AcrossBooks.readStatusAfterToggle(books.map(\.book))
        edit(books, actionName: Loc.string("Read Status"), undoManager: undoManager) { $0.isRead = wanted }
    }

    // MARK: Editing many books at once

    /// Writes a batch of changes one after another, as **one** step on the undo
    /// stack.
    ///
    /// Not one `apply` per book. Each of those asks the index for the totals and
    /// filters the whole library again when it lands, which over 5 000 books is
    /// 5 000 times the work. Here the writes are sequential, and the index is
    /// asked and the window filtered once, at the end.
    ///
    /// Undo is registered **before** the first write, as everywhere else — once
    /// the file is written nobody can ask it what it used to say — and its redo
    /// the moment ⌘Z is pressed. It used to be registered from the `Task` that
    /// does the writing, which is too late: ⇧⌘Z did nothing (`UndoSteps`).
    ///
    /// Returns the write it started, for a caller that has to wait for it. Not
    /// `async` itself: `Fill Missing Fields` calls it inside an open undo group.
    @discardableResult
    func beginBatch(
        _ changes: [(entry: LibraryEntry, change: MetadataChange)], actionName: String,
        undoManager: UndoManager?
    ) -> Task<Void, Never>? {
        guard !changes.isEmpty else { return nil }
        // The name is translated by the caller already: it is a finished
        // sentence, because the count in it has to be pluralised where the
        // count is known.
        record(
            undo: changes.map { (entry: $0.entry, change: $0.change.inverse) }, redo: changes,
            named: actionName, on: undoManager
        ) { model, scope, step in
            let current = scope.current(step, open: model.library, among: model.entries)
            guard !current.isEmpty else { return false }
            model.startWriting(current)
            return true
        }
        return startWriting(changes)
    }

    @discardableResult
    private func startWriting(
        _ changes: [(entry: LibraryEntry, change: MetadataChange)]
    ) -> Task<Void, Never>? {
        guard let library, let index else { return nil }
        return pendingWrites.enqueue { await self.write(changes, library: library, index: index) }
    }

    private func write(
        _ changes: [(entry: LibraryEntry, change: MetadataChange)], library: Library, index: LibraryIndex
    ) async {
        let editor = MetadataEditor(library: library)
        let startedAt = ContinuousClock.now
        var failed = false
        for (entry, change) in changes {
            do {
                // The entry may be stale by a field, and that is safe: the
                // editor reads the `metadata.opf` that is there and lays only
                // the changed fields over it.
                let updated = try await editor.apply(change, to: latest(entry, in: index), in: index)
                if self.index === index { replace(updated) }
            } catch {
                failed = true
                show(error, doing: Loc.string("save the change to “%@”", entry.book.title))
            }
        }
        if changes.count == 1, !failed {
            TimingLog.shared.metadataWritten(changes[0].change.actionName, since: startedAt)
        }
        guard self.index === index else { return }
        if !failed { errorMessage = nil }
        totals = (try? await index.totals(coversOnDisk: coversOnDisk)) ?? totals
        await refreshFacets()
        refilter()
    }
}
