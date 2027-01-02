import AppKit
import ShelfCore

/// Sending a format file or a whole book to the Trash, and bringing it back.
extension LibraryModel {
    // MARK: Sending one format file to the Trash

    /// Sends one of a book's format files to the Trash, keeping the book.
    ///
    /// The core refuses on its own when this would take the book's last file
    /// (`FormatDisposal.Refusal.lastFormat`) — the context menu also disables
    /// itself in that case (`InspectorView`), so reaching the refusal here
    /// would mean the two disagreed, not that a person did something wrong.
    /// Unlike a cover, the file's bytes are never held in memory: `restore`
    /// works from the Trash path `FormatDisposal.remove` reports, hashed
    /// before it is trusted (ADR 0002), which is what makes this undoable at
    /// all for a file that can be tens of megabytes.
    func removeFormat(_ format: BookFormat, from entry: LibraryEntry, undoManager: UndoManager?) {
        guard let library else { return }
        formatDisposalMessage = nil
        do {
            let result = try FormatDisposal.remove(format, from: entry, library: library)
            registerFormatRemovalUndo(result, undoManager: undoManager)
            startFormatRemoval(result, from: entry)
        } catch let refusal as FormatDisposal.Refusal {
            formatDisposalMessage = (Loc.core(refusal.message), refusal.detail)
        } catch {
            formatDisposalMessage = (error.localizedDescription, nil)
        }
    }

    /// Puts the matching restoration on the opposite stack, named the same
    /// way every other undo in this file is: synchronously, before the write
    /// itself is dispatched (`registerCoverUndo` explains why the order
    /// matters for ⇧⌘Z).
    private func registerFormatRemovalUndo(_ result: FormatDisposal.Result, undoManager: UndoManager?) {
        registerUndo(Loc.string("Move to Trash"), on: undoManager) { model in
            model.performFormatRestoration(result, undoManager: undoManager)
        }
    }

    /// The write half of `removeFormat`: takes the format out of the index
    /// and out of what the window shows. The file itself is already gone —
    /// `FormatDisposal.remove` moved it synchronously — so registering the
    /// undo before this runs can never race a write that has not happened
    /// yet.
    private func startFormatRemoval(_ result: FormatDisposal.Result, from entry: LibraryEntry) {
        startIndexing(
            doing: Loc.string("update the index after moving “%@” to the Trash", result.format.fileName)
        ) { model in
            if let now = model.entries.first(where: { $0.id == entry.id }) {
                model.replace(now.removing(result.format))
            }
        } index: { model, index in
            try await index.save(model.latest(entry, in: index).removing(result.format))
        }
    }

    /// Brings the index level with a file or a folder that has just been moved.
    ///
    /// In the line of the pending writes, because a rebuild may be reading the
    /// folders at this moment. What it found before the move replaces the whole
    /// index, and a book brought back with ⌘Z would be gone again.
    ///
    /// The window does not wait: the next step looks a book up in `entries`, and
    /// "is this its last file?" must not be answered from before this one. It is
    /// told a second time afterwards, because a rebuild reads `entries` anew.
    private func startIndexing(
        doing what: String, inWindow show: @escaping @MainActor (LibraryModel) -> Void,
        index write: @escaping @MainActor (LibraryModel, LibraryIndex) async throws -> Void
    ) {
        guard let index else { return }
        show(self)
        refilter()
        pendingWrites.enqueue {
            do {
                try await write(self, index)
                guard self.index === index else { return }
                show(self)
                self.totals = try await index.totals(coversOnDisk: self.coversOnDisk)
                self.refilter()
            } catch {
                self.show(error, doing: what)
            }
        }
    }

    /// What the registered undo calls: puts the file back into the book's
    /// folder — where that is today, not where it was — verified by hash
    /// against the Trash copy, and puts a matching redo (removing it again) on
    /// the opposite stack.
    private func performFormatRestoration(_ removed: FormatDisposal.Result, undoManager: UndoManager?) {
        guard let library else { return }
        formatDisposalMessage = nil
        guard let entry = entries.first(where: { $0.id == removed.format.bookID }) else {
            // The book itself is gone, merged or in the Trash. The file stays
            // in the Trash, and that is said rather than left to be noticed.
            let failure = FormatDisposal.RestoreFailure.cannotMove("")
            formatDisposalMessage = (Loc.core(failure.message), nil)
            return
        }
        let result = removed.movedAlong(to: entry.folder)
        do {
            try FormatDisposal.restore(result, library: library, makeHasher: SHA256Hasher.factory)
        } catch let failure as FormatDisposal.RestoreFailure {
            formatDisposalMessage = (Loc.core(failure.message), failure.detail)
            return
        } catch {
            formatDisposalMessage = (error.localizedDescription, nil)
            return
        }
        registerUndo(Loc.string("Move to Trash"), on: undoManager) { model in
            model.performFormatRemoval(result, undoManager: undoManager)
        }
        startFormatRestoration(result, to: entry)
    }

    /// The redo half of `performFormatRestoration`: removes the file again,
    /// the same write `removeFormat` does, without re-showing the
    /// confirmation — a redo is not a fresh request.
    private func performFormatRemoval(_ result: FormatDisposal.Result, undoManager: UndoManager?) {
        guard let library, let entry = entries.first(where: { $0.id == result.format.bookID }) else { return }
        formatDisposalMessage = nil
        do {
            let redone = try FormatDisposal.remove(result.format, from: entry, library: library)
            registerFormatRemovalUndo(redone, undoManager: undoManager)
            startFormatRemoval(redone, from: entry)
        } catch let refusal as FormatDisposal.Refusal {
            formatDisposalMessage = (Loc.core(refusal.message), refusal.detail)
        } catch {
            formatDisposalMessage = (error.localizedDescription, nil)
        }
    }

    private func startFormatRestoration(_ result: FormatDisposal.Result, to entry: LibraryEntry) {
        startIndexing(
            doing: Loc.string("update the index after bringing back “%@”", result.format.fileName)
        ) { model in
            if let now = model.entries.first(where: { $0.id == entry.id }) {
                model.replace(now.adding(result.format))
            }
        } index: { model, index in
            try await index.save(model.latest(entry, in: index).adding(result.format))
        }
    }

    // MARK: Sending a whole book to the Trash

    /// Sends a book's whole folder to the Trash and takes it out of the
    /// index — the deliberate, explicit command CLAUDE.md's own list of what
    /// may ever be removed names narrowly (a duplicate, a stray "My
    /// Clippings", …), never a routine part of looking at a book.
    /// `FormatDisposal.removeFormat` is the other half: it removes one file
    /// and refuses when it would be the book's last one; this removes the
    /// book entirely, on purpose, and never as a side effect of that refusal.
    func removeBook(_ entry: LibraryEntry, undoManager: UndoManager?) {
        guard let library else { return }
        errorMessage = nil
        do {
            let result = try BookDisposal.remove(entry, library: library)
            // Without a folder nothing went to the Trash, and nothing can come
            // back out of it.
            if result.trashedAt != nil { registerBookRemovalUndo(result, undoManager: undoManager) }
            startBookRemoval(result)
        } catch let refusal as BookDisposal.Refusal {
            errorMessage = [Loc.core(refusal.message), refusal.detail].compactMap { $0 }.joined(separator: " ")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func registerBookRemovalUndo(_ result: BookDisposal.Result, undoManager: UndoManager?) {
        registerUndo(Loc.string("Move Book to Trash"), on: undoManager) { model in
            model.performBookRestoration(result, undoManager: undoManager)
        }
    }

    /// The write half of `removeBook`: takes the book out of the index and
    /// out of what the window shows. The folder itself is already gone —
    /// `BookDisposal.remove` moved it synchronously — so registering the
    /// undo before this runs can never race a write that has not happened
    /// yet.
    private func startBookRemoval(_ result: BookDisposal.Result) {
        startIndexing(
            doing: Loc.string("update the index after moving “%@” to the Trash", result.entry.book.title)
        ) { model in
            model.removeEntry(id: result.entry.id)
        } index: { _, index in
            try await index.delete(id: result.entry.id)
        }
    }

    /// What the registered undo calls: puts the folder back, every file
    /// verified by hash against the Trash copy, and puts a matching redo
    /// (removing it again) on the opposite stack.
    private func performBookRestoration(_ result: BookDisposal.Result, undoManager: UndoManager?) {
        guard let library else { return }
        errorMessage = nil
        do {
            try BookDisposal.restore(result, library: library, makeHasher: SHA256Hasher.factory)
        } catch let failure as BookDisposal.RestoreFailure {
            errorMessage = [Loc.core(failure.message), failure.detail].compactMap { $0 }.joined(separator: " ")
            return
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        registerUndo(Loc.string("Move Book to Trash"), on: undoManager) { model in
            model.performBookRemoval(result, undoManager: undoManager)
        }
        startBookRestoration(result)
    }

    /// The redo half of `performBookRestoration`: removes the book again,
    /// without re-showing the confirmation — a redo is not a fresh request.
    private func performBookRemoval(_ result: BookDisposal.Result, undoManager: UndoManager?) {
        guard let library, let entry = entries.first(where: { $0.id == result.entry.id }) else { return }
        errorMessage = nil
        do {
            let redone = try BookDisposal.remove(entry, library: library)
            registerBookRemovalUndo(redone, undoManager: undoManager)
            startBookRemoval(redone)
        } catch let refusal as BookDisposal.Refusal {
            errorMessage = [Loc.core(refusal.message), refusal.detail].compactMap { $0 }.joined(separator: " ")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func startBookRestoration(_ result: BookDisposal.Result) {
        startIndexing(
            doing: Loc.string("update the index after bringing back “%@”", result.entry.book.title)
        ) { model in
            // A rebuild may have found the folder first.
            guard !model.entries.contains(where: { $0.id == result.entry.id }) else { return }
            model.entries.append(result.entry)
        } index: { model, index in
            try await index.save(model.latest(result.entry, in: index))
        }
    }

    /// Takes one entry out of both arrays the window reads from. The
    /// opposite of `replace(_:)`, which every write until now only ever
    /// needed the "still here, different values" half of.
    ///
    /// Where the selection goes is `SelectionRule.removing`. Left to the filter
    /// it went to the first book of the library, which threw whoever was tidying
    /// a list back to its top.
    private func removeEntry(id: UUID) {
        let left = SelectionRule.removing(id, from: visible.map(\.id), selected: wholeSelection)
        entries.removeAll { $0.id == id }
        visible.removeAll { $0.id == id }
        take(left)
    }
}
