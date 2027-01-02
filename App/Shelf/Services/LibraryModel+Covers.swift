import AppKit
import ShelfCore

/// Changing a cover.
extension LibraryModel {
    // MARK: Changing a cover

    /// Downloads the cover the sheet is showing and puts it beside the book.
    ///
    /// Down the same path as `Set Cover…` and the drop target since Sprint 9:
    /// the online model downloads and this writes, so a cover from the net
    /// goes to the Trash-and-generation chain like any other and is undone
    /// with ⌘Z like any other. Before that it wrote the file itself and could
    /// only ever write into an empty folder, which meant a cover fetched once
    /// could never be corrected.
    func fetchCoverFromTheNet(undoManager: UndoManager?) async {
        guard let library, let online = onlineMetadata, let entry = online.currentBook,
            let data = await online.fetchCoverData()
        else { return }
        // The folder is relative to a library, and the next one can have the
        // same: a copy of this one, for instance.
        guard self.library == library else { return }
        switch CoverImage.prepare(data) {
        case .success(let prepared):
            let current = entries.first { $0.id == entry.id } ?? entry
            await applyCover(prepared, to: current, undoManager: undoManager)
            online.coverWasWritten(as: CoverFile.name(for: prepared))
        case .failure(let refusal):
            coverRefusal = refusal
        }
    }

    /// A picture that arrived as bytes rather than as a file: dragged out of a
    /// web page, or out of Preview.
    func setCover(of entry: LibraryEntry, fromImageData data: Data, undoManager: UndoManager?) async {
        switch CoverImage.prepare(data) {
        case .success(let prepared): await applyCover(prepared, to: entry, undoManager: undoManager)
        case .failure(let refusal): coverRefusal = refusal
        }
    }

    /// `Set Cover…`, and an image dropped on the inspector.
    ///
    /// The picture is prepared before anything on disk moves: a 6 000 px
    /// photograph is brought down to `CoverImageRule.maxEdgePixels`, a HEIC or
    /// a TIFF is written again as JPEG because a book folder cannot name
    /// either, and a cover that is already the right size and the right format
    /// comes through byte for byte.
    func setCover(of entry: LibraryEntry, fromFileAt url: URL, undoManager: UndoManager?) async {
        // The open panel hands back a URL the sandbox has opened for us; a URL
        // dropped on the window has to be asked for. Harmless for the first
        // case, which simply answers false.
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        switch CoverImage.prepare(contentsOf: url) {
        case .success(let data): await applyCover(data, to: entry, undoManager: undoManager)
        case .failure(let refusal): coverRefusal = refusal
        }
    }

    /// `Take Cover from Book File` — pull the picture out of the book again.
    ///
    /// Useful twice: when an earlier import took the cover from the wrong one
    /// of a book's formats, and when somebody wants back what the file itself
    /// carries after trying something else.
    ///
    /// The format is chosen, not guessed: a book with an EPUB and a PDF has two
    /// different pictures inside it, so the caller says which. Reading goes
    /// through `FileReader`, the same dispatch the importer uses, so a PDF is
    /// page 1 rendered and a CBZ is its first image without a second code path
    /// that could disagree with the first.
    func takeCoverFromBookFile(
        of entry: LibraryEntry, format: BookFormat, undoManager: UndoManager?
    ) async {
        guard let library else { return }
        let url = library.root
            .appendingPathComponent(entry.folder, isDirectory: true)
            .appendingPathComponent(format.fileName)
        let bookFormat = format.format
        // Off the main actor: a 400 MB PDF rendered on the window's thread is a
        // beach ball, and reading a book file is exactly what `ImportModel`
        // does in a detached task for the same reason.
        let read = await Task.detached(priority: .userInitiated) {
            FileReader.read(url: url, format: bookFormat)
        }.value
        // A large file takes a while, and another library may be open by now.
        guard self.library == library else { return }
        guard let cover = read.cover, !cover.isEmpty else {
            coverRefusal = .notAnImage
            return
        }
        switch CoverImage.prepare(cover) {
        case .success(let data): await applyCover(data, to: entry, undoManager: undoManager)
        case .failure(let refusal): coverRefusal = refusal
        }
    }

    /// The one path every direct cover action goes down — `Set Cover…`, a
    /// drop, `Take Cover from Book File`, a download. Awaited by its caller,
    /// so e.g. `fetchCoverFromTheNet`'s "Saved as…" note is not shown before
    /// the file has actually landed.
    ///
    /// Registers the undo synchronously, then awaits the write. See
    /// `beginCoverChange` for why the synchronous half is the whole of what
    /// makes ⇧⌘Z work at all.
    func applyCover(_ bytes: Data?, to entry: LibraryEntry, undoManager: UndoManager?) async {
        await beginCoverChange(bytes, to: entry, undoManager: undoManager)?.value
    }

    /// What a cover action has to decide before either write: whether there is
    /// anything to do, and what to keep in case it has to be undone.
    private enum CoverChangePreparation {
        /// The picture is already what is on disk, or the bytes are refused
        /// outright. `coverRefusal` is already set for the second case.
        case nothingToDo
        case proceed(previous: Data?)
    }

    /// Reads the current cover synchronously — one small file, off the fast
    /// path for every other edit — and refuses before anything moves. Shared
    /// by the awaited entry point and the one `registerUndo` calls, so the
    /// two agree about what counts as a change.
    private func prepareCoverChange(_ bytes: Data?, in folder: URL) -> CoverChangePreparation {
        let previous = CoverFile.url(in: folder).flatMap { try? Data(contentsOf: $0) }
        // Nothing to do, and nothing to put on the undo stack: choosing the
        // picture that is already there is not a change.
        guard previous != bytes else { return .nothingToDo }
        // Before either write, so a dropped text file never moves a generation.
        if let bytes, !CoverReplacement.accepts(bytes) {
            coverRefusal = .notAnImage
            return .nothingToDo
        }
        return .proceed(previous: previous)
    }

    /// The synchronous half of every cover change, and all that an undo or a
    /// redo calls. Returns the write it started, or `nil` when there was
    /// nothing to do. **Not `async`, and must not be.** The closure AppKit
    /// hands an undo/redo action cannot `await`, and only a `registerUndo`
    /// call made *while still inside* the current undo/redo invocation lands
    /// on the opposite stack — one made after a `Task` has let the run loop
    /// turn always goes back onto the undo stack, however it got there.
    ///
    /// That — and nothing about the write itself — is why ⇧⌘Z never worked
    /// before this: the previous shape wrapped this whole call in
    /// `Task { await model.applyCover(...) }`, which returns before
    /// `registerUndo` inside it ever runs, by which time `isUndoing` has
    /// already gone back to false. Every earlier redo landed on the undo
    /// stack instead — pressing ⌘Z a second time replayed the change forward
    /// again rather than doing nothing or a real redo. Confirmed by driving
    /// the real window before this fix: the Edit menu read a disabled
    /// "Redo", and a second ⌘Z moved the picture forward instead of leaving
    /// it alone.
    ///
    /// So this registers first, synchronously, exactly where `apply(_
    /// change:)` does for every other field, and only *then* fires the write
    /// in a `Task` without waiting for it.
    @discardableResult
    func beginCoverChange(
        _ bytes: Data?, to entry: LibraryEntry, undoManager: UndoManager?
    ) -> Task<Void, Never>? {
        guard let library, let index else { return nil }
        coverRefusal = nil
        coverLeftBehind = []
        let folder = library.root.appendingPathComponent(entry.folder, isDirectory: true)
        guard case .proceed(let previous) = prepareCoverChange(bytes, in: folder) else { return nil }
        registerCoverUndo(previous: previous, bookID: entry.id, undoManager: undoManager)
        return pendingWrites.enqueue {
            await self.commitCoverChange(bytes, to: entry, library: library, index: index)
        }
    }

    /// Puts the inverse on the window's undo stack and names it in the Edit
    /// menu. Forwards and backwards both come through here, which is what keeps
    /// them agreeing about what the previous picture was.
    ///
    /// The previous value is the picture itself, held in memory on the undo
    /// stack. That is a few hundred kilobytes per step — a cover is capped at
    /// `CoverImageRule.maxEdgePixels` before it ever gets here — and it is the
    /// only way an undo can restore a file that has gone to the Trash without
    /// going and digging in the Trash for it. `nil` means "no cover", which is
    /// what undoing the *first* cover on a book has to restore. Anything else
    /// would leave the folder saying one thing and the book saying another.
    private func registerCoverUndo(previous: Data?, bookID: UUID, undoManager: UndoManager?) {
        registerUndo(Loc.core(MetadataChange.Field.cover.label), on: undoManager) { model in
            // The entry as it is *now*, not as it was captured: its folder may
            // have moved, and handing back a stale generation would write the
            // same number twice and leave the grid on a thumbnail of the
            // picture being undone.
            guard let current = model.entries.first(where: { $0.id == bookID }) else { return }
            model.beginCoverChange(previous, to: current, undoManager: undoManager)
        }
    }

    /// The actual writes, through `CoverReplacement.commit`: the generation
    /// first, then the picture, with the generation put back if the picture
    /// write fails.
    ///
    /// Was inline here until this had a name of its own in the core: the
    /// generation moving and staying moved when the picture write failed was
    /// a small, permanent lie in `metadata.opf` — a replacement the OPF
    /// claimed had happened and the folder said had not. Moved to
    /// `CoverReplacement.commit` both to fix that and because `LibraryModel`
    /// has no test target of its own (`docs/BACKLOG.md`): the fix could not
    /// otherwise be proven, only asserted.
    private func commitCoverChange(
        _ bytes: Data?, to asked: LibraryEntry, library: Library, index: LibraryIndex
    ) async {
        let startedAt = ContinuousClock.now
        let entry = latest(asked, in: index)
        do {
            switch try await CoverReplacement.commit(bytes, to: entry, library: library, index: index) {
            case .wrote(let updated, let leftBehind):
                TimingLog.shared.metadataWritten(MetadataChange.Field.cover.label, since: startedAt)
                replace(updated)
                errorMessage = nil
                coverLeftBehind = leftBehind
            case .refused(let refusal):
                coverRefusal = refusal
                return
            }
        } catch {
            show(error, doing: Loc.string("save the change to “%@”", entry.book.title))
            return
        }

        guard self.index === index else { return }
        if bytes == nil {
            coversOnDisk.remove(entry.id)
        } else {
            coversOnDisk.insert(entry.id)
        }
        await loader?.forget(entry.id)
        coverRefreshRequest += 1
        totals = (try? await index.totals(coversOnDisk: coversOnDisk)) ?? totals
    }
}
