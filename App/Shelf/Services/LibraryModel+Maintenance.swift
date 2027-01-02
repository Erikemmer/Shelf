import AppKit
import ShelfCore

/// Orphaned folders and rebuilding the index.
extension LibraryModel {
    // MARK: Orphaned folders

    /// Opens the sheet and walks the library for folders nothing points at.
    ///
    /// A folder is an orphan when the index holds no book that lives in it —
    /// what an import killed between two index writes leaves behind. The walk
    /// only *reads*: names, sizes and each folder's `metadata.opf`. Nothing is
    /// moved, and the sheet shows every file by name before anything can be.
    func findOrphanedFolders() async {
        guard let library, let index, mayOpen() else { return }
        isOrphanSheetPresented = true
        isScanningForOrphans = true
        defer { isScanningForOrphans = false }
        do {
            let found = try await session.result(of: {
                let books = Dictionary(
                    try await index.allEntries().map { ($0.id, $0.folder) }, uniquingKeysWith: { first, _ in first })
                return try await Task.detached(priority: .userInitiated) {
                    try OrphanedFolders.findForCleanup(
                        in: library, knownFolders: Set(books.values), knownBooks: books)
                }.value
            })
            if let found { orphanedFolders = found }
        } catch {
            orphanedFolders = []
            // An empty sheet would say that every folder belongs to a book.
            isOrphanSheetPresented = false
            show(error, doing: Loc.string("look for orphaned folders"))
        }
    }

    /// Moves the listed folders to the Trash, after the user confirmed a list
    /// that named every file in them.
    ///
    /// The Trash and never a delete: Shelf's judgement that a folder is debris
    /// is a judgement, and the difference between a mistake and a disaster is
    /// whether the folder can be dragged back out. The library's own books are
    /// never in this list — it is built from what the index does *not* hold.
    func trashOrphanedFolders(_ asked: [OrphanedFolder]) async {
        guard let library, let index, !asked.isEmpty, mayRun(.orphans) else { return }
        let folders: [OrphanedFolder]
        do {
            // An undo may have brought a book back into one of them since.
            await pendingWrites.finish()
            let known = Set(try await index.allEntries().map(\.folder))
            folders = OrphanedFolders.stillOrphaned(asked, knownFolders: known)
            guard self.index === index else { return }
        } catch {
            show(error, doing: Loc.string("look for orphaned folders"))
            return
        }
        let gone = Set(asked.map(\.path)).subtracting(folders.map(\.path))
        orphanedFolders.removeAll { gone.contains($0.path) }
        guard !folders.isEmpty else { return }
        let failures = await Task.detached(priority: .userInitiated) {
            OrphanedFolders.moveToTrash(folders, in: library)
        }.value

        let moved = folders.count - failures.count
        orphanedFolders.removeAll { folder in
            failures.allSatisfy { $0.path != folder.path } && folders.contains { $0.path == folder.path }
        }
        if failures.isEmpty {
            errorMessage = nil
        } else {
            errorMessage =
                Loc.string(
                    "%1$@ moved to the Trash, %2$lld could not be: %3$@", Plural.folders(moved),
                    failures.count,
                    failures.map { "\($0.path) – \($0.message)" }.joined(separator: "; "))
        }
        await reload()
    }

    // MARK: Rebuilding

    /// Throws the index away and rebuilds it from the folders.
    ///
    /// Offered in the menu because it is the answer to every "the index and the
    /// folders disagree" – and it is safe to offer precisely because the folder
    /// is the truth (ADR 0001). It never writes or deletes a book file.
    func rebuildIndex() async {
        guard let library, let descriptor, let index, mayOpen() else { return }
        await rebuild(library, descriptor: descriptor, index: index, setAside: nil)
        focusGrid()
    }

    /// In the line of the pending writes: an edit started before it is on disk
    /// when the folders are read, and one started after it (⌘Z) is written into
    /// the new index and not swept away with the old one.
    func rebuild(
        _ library: Library, descriptor: LibraryDescriptor, index: LibraryIndex, setAside: URL?
    ) async {
        isRebuilding = true
        isLoading = true
        defer {
            isRebuilding = false
            isLoading = false
        }
        await pendingWrites.enqueue {
            do {
                let result = try await self.readFolders(of: library)
                let stored = try await IndexRebuilder.store(
                    result, in: library, descriptor: descriptor, index: index)
                guard self.index === index else { return }
                self.descriptor = stored
                self.warmer.reset()
                await self.reload()
                self.errorMessage = Self.rebuildNotes(result, setAside: setAside)
            } catch is CancellationError {
                return
            } catch {
                await self.reload()
                self.show(error, doing: Loc.string("rebuild the index"))
            }
        }.value
    }

    private func readFolders(of library: Library) async throws -> IndexRebuilder.Result {
        // Reuse the digests of files that have not changed: hashing a whole
        // library again is minutes of disk for no new information.
        var digests: [String: String] = [:]
        var folders: [UUID: String] = [:]
        var dates: [UUID: Date] = [:]
        for entry in entries {
            folders[entry.id] = entry.folder
            dates[entry.id] = entry.book.addedAt
            for format in entry.formats {
                let key = IndexRebuilder.digestKey(
                    folder: entry.folder, fileName: format.fileName, byteSize: format.byteSize,
                    modifiedAt: format.modifiedAt)
                digests[key] = format.sha256
            }
        }
        let reading = Task.detached(priority: .userInitiated) { [digests, folders, dates] in
            try IndexRebuilder(makeHasher: SHA256Hasher.factory)
                .rebuild(library, knownDigests: digests, knownFolders: folders, knownDates: dates)
        }
        folderReading = reading
        defer { folderReading = nil }
        return try await reading.value
    }

    /// What a person has to know after a rebuild, or `nil` when it went as it
    /// should.
    private static func rebuildNotes(_ result: IndexRebuilder.Result, setAside: URL?) -> String? {
        var notes: [String] = []
        if let setAside {
            notes.append(
                Loc.string(
                    "The library’s index was damaged and has been built again from the folders. The "
                        + "books were not touched. The old index is kept as %@.", setAside.lastPathComponent))
        }
        if !result.duplicateFolders.isEmpty {
            let named = result.duplicateFolders.prefix(3).map(\.folder).joined(separator: ", ")
            notes.append(
                Loc.string(
                    "%1$lld folder(s) are copies of a book that is in another folder, and are not "
                        + "shown: %2$@. Nothing was changed.", result.duplicateFolders.count,
                    result.duplicateFolders.count > 3 ? named + " …" : named))
        }
        if !result.vanished.isEmpty {
            let named = result.vanished.prefix(3).joined(separator: ", ")
            notes.append(
                Loc.string(
                    "%1$lld file(s) or folder(s) went away while the library was being read, and were "
                        + "left out: %2$@.", result.vanished.count,
                    result.vanished.count > 3 ? named + " …" : named))
        }
        if !result.unreadableFolders.isEmpty {
            notes.append(
                Loc.string(
                    "%1$lld folder(s) hold no readable book. Nothing was changed or removed – "
                        + "see %2$@.", result.unreadableFolders.count, ImportReport.fileName))
        }
        return notes.isEmpty ? nil : notes.joined(separator: " ")
    }
}
