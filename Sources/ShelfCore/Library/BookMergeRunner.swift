import Foundation

/// Carrying out a `BookMergePlan`: moving files, discarding the losers,
/// trashing what an absorbed book leaves empty behind — never metadata.
///
/// **Metadata is deliberately not this type's job.** `MetadataEditor.apply`
/// already writes an OPF the safe way, merging changed fields onto whatever
/// is on disk rather than overwriting unknown ones, and `LibraryIndex.save`/
/// `.delete` already are the index's own writers. This runner hands its
/// caller a finished `GroupOutcome` — the survivor's complete new format
/// list, the books to delete — and the caller writes metadata through the
/// mechanisms that already do that correctly, the same separation
/// `OrganizeRunner` keeps from the metadata it never touches either. That
/// caller is `BookMergeMetadata`, handed in as a closure and called group by
/// group, so a run that dies leaves whole groups behind and not files on one
/// side with the index on the other.
///
/// **A group is the unit in everything here.** It is recorded when it is done,
/// it fails on its own without taking the run with it, and a group that fails
/// halfway is put back before the next one starts.
public struct BookMergeRunner: Sendable {
    public var makeHasher: HasherFactory
    public var disposal: FolderDisposal

    public init(makeHasher: @escaping HasherFactory, disposal: FolderDisposal = .trash) {
        self.makeHasher = makeHasher
        self.disposal = disposal
    }

    public struct Options: Sendable {
        public var library: Library
        public var plan: BookMergePlan
        /// Every book a group in `plan` refers to, survivor and absorbed
        /// alike, as the index currently holds it.
        public var entries: [UUID: LibraryEntry]
        public var manifest: BookMergeManifest

        public init(
            library: Library, plan: BookMergePlan, entries: [UUID: LibraryEntry],
            manifest: BookMergeManifest = BookMergeManifest()
        ) {
            self.library = library
            self.plan = plan
            self.entries = entries
            self.manifest = manifest
        }
    }

    public struct Progress: Sendable, Equatable {
        public var done: Int
        public var total: Int
        public var currentTitle: String

        public init(done: Int, total: Int, currentTitle: String) {
            self.done = done
            self.total = total
            self.currentTitle = currentTitle
        }
    }

    /// What one group's merge actually did, resolved down to what the
    /// caller needs to finish the job.
    public struct GroupOutcome: Sendable, Equatable {
        public var survivingID: UUID
        /// The survivor's complete, final list of format files.
        public var newFormats: [BookFormat]
        /// Absorbed books, gone – to be deleted from the index.
        public var absorbedIDs: [UUID]
    }

    public struct Outcome: Sendable {
        public var manifest: BookMergeManifest
        public var groups: [GroupOutcome]
        public var failures: [GroupFailure]
    }

    /// One group that was not merged, or not taken back, and why.
    public struct GroupFailure: Sendable, Equatable {
        public var title: String
        public var reason: Failure
    }

    public enum Failure: Error, Equatable, Sendable {
        case bookNotFound(UUID)
        case destinationOccupied(String)
        case moveFailed(String)
        case hashMismatch(String)
        /// The files are where they belong, and the metadata or the index
        /// could not be brought level with them.
        case notRecorded(String)

        /// The sentence the window shows, by way of the catalogue (ADR 0016).
        public var label: String { Self.labels[labelIndex] }

        /// Which file, or what the system said. Not a sentence, and not
        /// translated.
        public var detail: String? {
            switch self {
            case .bookNotFound: return nil
            case .destinationOccupied(let text), .moveFailed(let text), .hashMismatch(let text),
                .notRecorded(let text):
                return text
            }
        }

        /// Listed, so `LocalisationTests` can walk every one of them.
        public static let labels = [
            "a book or its folder is not where the library says it is",
            "another file or folder is in the way",
            "a file could not be moved",
            "a file is not the one the library knows",
            "the files are in place, but the library could not record it",
        ]

        private var labelIndex: Int {
            switch self {
            case .bookNotFound: return 0
            case .destinationOccupied: return 1
            case .moveFailed: return 2
            case .hashMismatch: return 3
            case .notRecorded: return 4
            }
        }
    }

    // MARK: run

    /// `finished` is called after each group is on the disk and in the
    /// manifest, and is where the caller writes metadata and index. What it
    /// throws is that group's failure.
    public func run(
        _ options: Options,
        progress: @Sendable @escaping (Progress) -> Void = { _ in },
        finished: @Sendable (GroupOutcome) async throws -> Void = { _ in }
    ) async throws -> Outcome {
        var manifest = options.manifest
        let done = options.plan.groups.compactMap { finishedEntry(for: $0, in: manifest, options: options) }
        var groupOutcomes: [GroupOutcome] = []
        var failures: [GroupFailure] = []
        var wasCancelled = false

        for (index, groupPlan) in options.plan.groups.enumerated() {
            if Task.isCancelled {
                wasCancelled = true
                break
            }
            progress(
                Progress(done: index, total: options.plan.groups.count, currentTitle: groupPlan.survivingTitle))

            do {
                let entry = try mergeOrResume(groupPlan, done: done, manifest: &manifest, options: options)
                let result = outcome(
                    from: entry, survivorFormats: options.entries[groupPlan.survivingID]?.formats ?? [])
                do { try await finished(result) } catch {
                    throw Failure.notRecorded(error.localizedDescription)
                }
                groupOutcomes.append(result)
            } catch {
                failures.append(.init(title: groupPlan.survivingTitle, reason: Self.reason(for: error)))
            }
        }

        if !wasCancelled, manifest.finishedAt == nil { manifest.finishedAt = Date() }
        try? manifest.write(in: options.library)
        return Outcome(manifest: manifest, groups: groupOutcomes, failures: failures)
    }

    private static func reason(for error: any Error) -> Failure {
        (error as? Failure) ?? .moveFailed(error.localizedDescription)
    }

    /// One group's row: the one an earlier run left, or the one its merge has
    /// just earned — written out before anything else happens, because until
    /// then nothing knows the way back.
    private func mergeOrResume(
        _ groupPlan: BookMergeGroupPlan, done: [BookMergeManifest.Entry],
        manifest: inout BookMergeManifest, options: Options
    ) throws -> BookMergeManifest.Entry {
        if let entry = finishedEntry(for: groupPlan, in: manifest, options: options) { return entry }

        let (entry, failure) = try runGroup(groupPlan, options: options)
        manifest.beginIfFinished(keeping: done)
        manifest.record(entry)
        try? manifest.write(in: options.library)
        if let failure { throw failure }
        return entry
    }

    /// The manifest's row for this group, if its word that the group is done
    /// still holds: the same books went into the same survivor, and none of
    /// the files the plan wants out of their folders is there any more. The
    /// manifest outlives its run, so a row alone only says it happened *once*.
    private func finishedEntry(
        for groupPlan: BookMergeGroupPlan, in manifest: BookMergeManifest, options: Options
    ) -> BookMergeManifest.Entry? {
        let wanted: [(UUID, String)] =
            groupPlan.moves.map { ($0.sourceBookID, $0.format.fileName) }
            + groupPlan.discards.map { ($0.sourceBookID, $0.format.fileName) }
        let isWaiting = wanted.contains { bookID, fileName in
            guard bookID != groupPlan.survivingID, let folder = options.entries[bookID]?.folder else { return false }
            return OrganizeBookProbe.exists("\(folder)/\(fileName)", under: options.library.root)
        }
        guard !isWaiting,
            let entry = manifest.entry(for: groupPlan.survivingID, absorbing: groupPlan.absorbedIDs),
            entry.isComplete
        else { return nil }
        return entry
    }

    /// Carries out one group: the losers to the Trash first, then the winners
    /// in. **In that order**, because two copies of one book have the same
    /// title and author and therefore the same file name, and the winner needs
    /// the very name the loser is holding.
    ///
    /// Everything that can be known to go wrong is asked before the first file
    /// goes (`checkFiles`). What goes wrong after that is put back and thrown;
    /// only if even that fails does a row come back together with the failure,
    /// so that `Undo Merge` can still finish the job.
    private func runGroup(
        _ groupPlan: BookMergeGroupPlan, options: Options
    ) throws -> (entry: BookMergeManifest.Entry, failure: Failure?) {
        guard let survivorEntry = options.entries[groupPlan.survivingID] else {
            throw Failure.bookNotFound(groupPlan.survivingID)
        }
        try checkFiles(of: groupPlan, options: options)
        let survivorFolder = options.library.root.appendingPathComponent(survivorEntry.folder, isDirectory: true)
        var entry = BookMergeManifest.Entry(
            survivingID: groupPlan.survivingID, priorSurvivorEntry: survivorEntry,
            absorbedEntries: groupPlan.absorbedIDs.compactMap { options.entries[$0] },
            moves: [], discards: [], coverMove: nil, absorbedFolderTrash: [])

        do {
            for discard in groupPlan.discards {
                entry.discards.append(try self.discard(discard, options: options))
            }
            for move in groupPlan.moves {
                entry.moves.append(try self.move(move, into: survivorFolder, options: options))
            }
            entry.coverMove = try moveCover(from: groupPlan.coverFromBookID, into: survivorFolder, options: options)
        } catch {
            do {
                try undoFiles(of: entry, survivorFolder: survivorFolder, in: options.library)
            } catch let second {
                return (entry, Self.reason(for: second))
            }
            throw error
        }

        entry.absorbedFolderTrash = trashAbsorbedFolders(groupPlan.absorbedIDs, options: options)
        return (entry, nil)
    }

    /// Whether every file the group is about to touch is there and is the one
    /// the plan was made for, and whether the way in is free. Asked before
    /// anything goes to the Trash: a winner that turns out to be missing must
    /// not have cost the loser its place.
    private func checkFiles(of groupPlan: BookMergeGroupPlan, options: Options) throws {
        let files: [(UUID, BookFormat)] =
            groupPlan.moves.map { ($0.sourceBookID, $0.format) }
            + groupPlan.discards.map { ($0.sourceBookID, $0.format) }
        for (bookID, format) in files {
            let url = try fileURL(format, of: bookID, options: options)
            guard FileManager.default.fileExists(atPath: url.path) else { throw Failure.bookNotFound(bookID) }
            guard holds(url, sha256: format.sha256) else { throw Failure.hashMismatch(format.fileName) }
        }
        let leaving = Set(
            groupPlan.discards.filter { $0.sourceBookID == groupPlan.survivingID }.map(\.format.fileName))
        for move in groupPlan.moves where !leaving.contains(move.format.fileName) {
            let target = try fileURL(move.format, of: groupPlan.survivingID, options: options)
            guard !FileManager.default.fileExists(atPath: target.path) else {
                throw Failure.destinationOccupied(move.format.fileName)
            }
        }
    }

    private func fileURL(_ format: BookFormat, of bookID: UUID, options: Options) throws -> URL {
        guard let entry = options.entries[bookID] else { throw Failure.bookNotFound(bookID) }
        return options.library.root.appendingPathComponent(entry.folder, isDirectory: true)
            .appendingPathComponent(format.fileName)
    }

    private func move(
        _ move: BookMergeMove, into survivorFolder: URL, options: Options
    ) throws -> BookMergeManifest.MoveRecord {
        try moveVerified(
            from: fileURL(move.format, of: move.sourceBookID, options: options),
            to: survivorFolder.appendingPathComponent(move.format.fileName), expectedSHA256: move.format.sha256)
        return .init(fromBookID: move.sourceBookID, fileName: move.format.fileName, sha256: move.format.sha256)
    }

    private func discard(
        _ discard: BookMergeDiscard, options: Options
    ) throws -> BookMergeManifest.DiscardRecord {
        let trashedAt = try disposal.dispose(fileURL(discard.format, of: discard.sourceBookID, options: options))
        return .init(
            fromBookID: discard.sourceBookID, fileName: discard.format.fileName,
            sha256: discard.format.sha256, trashedAt: trashedAt)
    }

    private func moveCover(
        from coverFromBookID: UUID?, into survivorFolder: URL, options: Options
    ) throws -> BookMergeManifest.MoveRecord? {
        guard let coverFromBookID, let coverEntry = options.entries[coverFromBookID] else { return nil }
        let coverFolder = options.library.root.appendingPathComponent(coverEntry.folder, isDirectory: true)
        guard let coverURL = CoverFile.url(in: coverFolder) else { return nil }
        let fileName = coverURL.lastPathComponent
        let destination = survivorFolder.appendingPathComponent(fileName)
        let hash: String
        do {
            hash = try FileDigest.sha256(of: coverURL, makeHasher: makeHasher, stopsWhenCancelled: false)
        } catch {
            throw Failure.moveFailed(error.localizedDescription)
        }
        try moveVerified(from: coverURL, to: destination, expectedSHA256: hash)
        return BookMergeManifest.MoveRecord(fromBookID: coverFromBookID, fileName: fileName, sha256: hash)
    }

    /// Every absorbed book's folder, by this point holding nothing but
    /// residue — every real file already moved in or discarded — sent to the
    /// Trash whole. A folder that could not be disposed of is left exactly
    /// where it is and simply missing from the returned records; the group's
    /// other moves already happened and are not undone for this one failure.
    private func trashAbsorbedFolders(
        _ absorbedIDs: [UUID], options: Options
    ) -> [BookMergeManifest.FolderTrashRecord] {
        absorbedIDs.compactMap { bookID in
            guard let entry = options.entries[bookID] else { return nil }
            let folder = options.library.root.appendingPathComponent(entry.folder, isDirectory: true)
            let trashedAt = try? disposal.dispose(folder)
            return BookMergeManifest.FolderTrashRecord(bookID: bookID, trashedAt: trashedAt)
        }
    }

    /// Moves one file and reads it back. A file that arrived as something else
    /// goes back where it was: verified means compared (ADR 0002).
    private func moveVerified(from: URL, to: URL, expectedSHA256: String) throws {
        guard !FileManager.default.fileExists(atPath: to.path) else {
            throw Failure.destinationOccupied(to.lastPathComponent)
        }
        do {
            try FileManager.default.moveItem(at: from, to: to)
        } catch {
            throw Failure.moveFailed(error.localizedDescription)
        }
        guard holds(to, sha256: expectedSHA256) else {
            try? FileManager.default.moveItem(at: to, to: from)
            throw Failure.hashMismatch(to.lastPathComponent)
        }
    }

    /// Whether this very file is at `url`.
    private func holds(_ url: URL, sha256: String) -> Bool {
        (try? FileDigest.sha256(of: url, makeHasher: makeHasher, stopsWhenCancelled: false)) == sha256
    }

    /// Rebuilds the survivor's final format list from a manifest entry,
    /// whether it was just written or read back for a resumed group.
    ///
    /// **A discard can be the survivor's own file, not only an absorbed
    /// one** — found live, the first time this ran against a real library:
    /// two different EPUBs of the same format competing, and the survivor's
    /// own copy loses `FormatPreference`'s tie-break to the absorbed book's.
    /// The file is correctly gone from disk either way; leaving it in
    /// `newFormats` would have the index still claim it exists.
    private func outcome(from entry: BookMergeManifest.Entry, survivorFormats: [BookFormat]) -> GroupOutcome {
        let discardedFromSurvivor = Set(
            entry.discards.filter { $0.fromBookID == entry.survivingID }.map(\.fileName))
        var formats = survivorFormats.filter { !discardedFromSurvivor.contains($0.fileName) }
        for move in entry.moves {
            guard
                let original = entry.absorbedEntries
                    .first(where: { $0.id == move.fromBookID })?
                    .formats.first(where: { $0.fileName == move.fileName })
            else { continue }
            if !formats.contains(where: { $0.id == original.id }) { formats.append(original) }
        }
        return GroupOutcome(
            survivingID: entry.survivingID, newFormats: formats,
            absorbedIDs: entry.absorbedEntries.map(\.id))
    }

    // MARK: undo

    /// One group whose files are all back, for the caller to bring metadata
    /// and index level with.
    public struct UndoneGroup: Sendable, Equatable {
        public var merge: BookMergeManifest.Entry

        public var priorSurvivorEntry: LibraryEntry { merge.priorSurvivorEntry }
        public var restoredEntries: [LibraryEntry] { merge.absorbedEntries }
    }

    public struct UndoOutcome: Sendable {
        public var manifest: BookMergeManifest
        public var undone: [UndoneGroup]
        public var failures: [GroupFailure]
    }

    /// Reverses every group in `manifest`, newest first: a book that took in
    /// two others, one after the other, has to give the later one back first.
    ///
    /// **It can be repeated.** A group that fails keeps its row, and the next
    /// attempt passes over whatever is already back, so an undo that stopped
    /// halfway is finished by asking again. A row goes only after `restored`,
    /// where the caller writes metadata and index, has gone through as well.
    ///
    /// `folders` is where the index has each book *today*. A surviving book
    /// may have been organised into another folder since the merge.
    public func undo(
        _ manifest: BookMergeManifest, in library: Library, folders: [UUID: String] = [:],
        progress: @Sendable @escaping (Progress) -> Void = { _ in },
        restored: @Sendable (UndoneGroup) async throws -> Void = { _ in }
    ) async throws -> UndoOutcome {
        var working = manifest
        var undone: [UndoneGroup] = []
        var failures: [GroupFailure] = []
        var waiting: Set<UUID> = []
        let backwards = Array(working.entries.reversed())

        for (index, entry) in backwards.enumerated() {
            if Task.isCancelled { break }
            let title = entry.priorSurvivorEntry.book.title
            progress(Progress(done: index, total: backwards.count, currentTitle: title))
            // An earlier merge of a book whose later one is still in place
            // waits for it; its row stays, and so does the way back.
            guard waiting.isDisjoint(with: entry.id) else {
                waiting.formUnion(entry.id)
                continue
            }

            let group = UndoneGroup(merge: entry)
            do {
                try undoGroup(entry, survivorFolder: folders[entry.survivingID], in: library)
                do { try await restored(group) } catch {
                    throw Failure.notRecorded(error.localizedDescription)
                }
                undone.append(group)
                working.entries.removeAll { $0.id == entry.id }
                try? working.write(in: library)
            } catch {
                waiting.formUnion(entry.id)
                failures.append(.init(title: title, reason: Self.reason(for: error)))
            }
        }

        if working.entries.isEmpty {
            BookMergeManifest.remove(in: library)
        } else {
            try? working.write(in: library)
        }
        return UndoOutcome(manifest: working, undone: undone, failures: failures)
    }

    private func undoGroup(
        _ entry: BookMergeManifest.Entry, survivorFolder: String?, in library: Library
    ) throws {
        let survivorFolder = library.root.appendingPathComponent(
            survivorFolder ?? entry.priorSurvivorEntry.folder, isDirectory: true)
        guard FileManager.default.fileExists(atPath: survivorFolder.path) else {
            throw Failure.bookNotFound(entry.survivingID)
        }
        // Folders first: an absorbed book's own folder has to exist again
        // before anything can move back into it.
        for absorbed in entry.absorbedEntries {
            try undoFolder(of: absorbed, trashedAt: entry.trashedFolder(for: absorbed.id), in: library)
        }
        try undoFiles(of: entry, survivorFolder: survivorFolder, in: library)
    }

    /// Brings one absorbed book's folder back, or finds it already there –
    /// from an attempt that stopped later on, or because it never went.
    private func undoFolder(of absorbed: LibraryEntry, trashedAt: URL?, in library: Library) throws {
        let files = FileManager.default
        let destination = library.root.appendingPathComponent(absorbed.folder, isDirectory: true)
        let trashed = trashedAt.flatMap { files.fileExists(atPath: $0.path) ? $0 : nil }

        guard files.fileExists(atPath: destination.path) else {
            guard let trashed else { throw Failure.bookNotFound(absorbed.id) }
            do {
                // The author's folder may have gone since, emptied by an organise.
                try files.createDirectory(
                    at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try files.moveItem(at: trashed, to: destination)
            } catch {
                throw Failure.moveFailed(error.localizedDescription)
            }
            return
        }
        // Something is there. It is this book's folder unless the real one is
        // still in the Trash or the OPF names somebody else.
        let hasOPF = files.fileExists(atPath: destination.appendingPathComponent(OPFDocument.fileName).path)
        let isAnotherBooks =
            hasOPF && !OrganizeBookProbe.holdsBook(at: absorbed.folder, id: absorbed.id, under: library.root)
        guard trashed == nil, !isAnotherBooks else { throw Failure.destinationOccupied(absorbed.folder) }
    }

    /// Every file back to the folder it came from: the winners out of the
    /// survivor's folder first, which frees the name a loser may need there.
    private func undoFiles(
        of entry: BookMergeManifest.Entry, survivorFolder: URL, in library: Library
    ) throws {
        func folder(of bookID: UUID) throws -> URL {
            if bookID == entry.survivingID { return survivorFolder }
            guard let absorbed = entry.absorbedEntries.first(where: { $0.id == bookID }) else {
                throw Failure.bookNotFound(bookID)
            }
            return library.root.appendingPathComponent(absorbed.folder, isDirectory: true)
        }

        for move in entry.moves + [entry.coverMove].compactMap({ $0 }) {
            try bringBack(
                from: survivorFolder.appendingPathComponent(move.fileName),
                to: folder(of: move.fromBookID).appendingPathComponent(move.fileName), sha256: move.sha256)
        }
        for discard in entry.discards {
            try bringBack(
                from: discard.trashedAt,
                to: folder(of: discard.fromBookID).appendingPathComponent(discard.fileName),
                sha256: discard.sha256)
        }
    }

    /// One file back, or nothing to do because it is there already.
    private func bringBack(from source: URL?, to destination: URL, sha256: String) throws {
        if holds(destination, sha256: sha256) { return }
        guard let source else { throw Failure.moveFailed(destination.lastPathComponent) }
        try moveVerified(from: source, to: destination, expectedSHA256: sha256)
    }
}
