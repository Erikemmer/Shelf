import Foundation

/// Writing a book's own EPUB file — the rule that a book file is never
/// written falls here, for the first time, and falls in a controlled way.
///
/// `docs/adr/0021-…` is the decision; this is where it becomes code. Every
/// step below can refuse on its own, and a refusal at any step leaves the
/// original file exactly as it was — no `.part`, no half-result, nothing
/// changed but what the step that failed was trying to change.
///
/// **No ⌘Z.** The Trash is the way back, exactly as it is for a replaced
/// cover (`CoverReplacement`, ADR 0020): the original goes there, not to
/// `removeItem`, and a person can drag it out. Undo is not built on top of
/// that Trash the way a cover's is — two different answers to ⌘Z for two
/// different kinds of file change (a small picture kept in memory, a whole
/// book kept nowhere) would be worse than one consistent answer for both:
/// look in the Trash.
///
/// **Sequential, never concurrent, across several books.** A caller
/// replacing many books' files in one go does them one at a time. At
/// 24 MB and 187 entries per book (a real, illustrated EPUB — the size
/// that matters, `CHANGELOG.md`), the peak memory this costs is one book's,
/// not the whole batch's.
public enum EPUBFileReplacement {
    public struct Result: Equatable, Sendable {
        /// Where the new file ended up — the same path the original had.
        public var written: URL
        /// The original file's name, for a report to name — by the time
        /// anybody reads this it has been moved out of the book's folder
        /// and, ordinarily, on into the Trash.
        public var displacedOriginal: String
        /// The format row this book's index entry should be given in place
        /// of its old one: same `bookID`, same `fileName`, same `format`
        /// (`.epub`) — new `byteSize`, `sha256` and `modifiedAt`, freshly
        /// read off the file that is now actually there.
        public var format: BookFormat
        /// What became of the displaced original. The swap itself has
        /// already succeeded by the time this is decided — see
        /// `DisposalOutcome` for why a failure here is a fact, not a
        /// refusal.
        public var originalDisposal: DisposalOutcome
    }

    /// What happened to the book's old bytes, after the new ones were
    /// already safely in place at its path.
    public enum DisposalOutcome: Equatable, Sendable {
        /// The original reached the Trash. `at` is where `FolderDisposal`
        /// itself says it landed — `nil` when the disposal used cannot say
        /// (a test double, most often).
        case trashed(at: URL?)
        /// The book is correct — the swap happened before this was even
        /// attempted — but the old bytes could not be moved to the Trash.
        /// They stay in a hidden folder beside the book (`asidePrefix`);
        /// `name` is the path from the book's folder, so a caller can say
        /// where. Offered to the Trash again by the next write there, never
        /// deleted. Not an error: the book already has the file it is meant
        /// to have.
        case keptBeside(name: String, reason: String)
    }

    public enum Refusal: Error, Equatable, Sendable {
        /// The file is not named `.epub`, or is not readable as one at all —
        /// checked before anything else, so a wrong file never gets this far.
        case notAnEPUB
        /// `META-INF/encryption.xml` is present. Refused in the core, before
        /// the file is even opened for writing — not a check a window has to
        /// remember to add (CONCEPT §12).
        case drmProtected
        /// The volume the book's folder is on will not take a write. Found
        /// before anything is attempted, not discovered halfway through one.
        case readOnlyVolume(String)
        case cannotWrite(String)
        /// The new file was written, but reopening it with Shelf's own
        /// reader did not give back the title, the author or the cover the
        /// caller expected, or the archive itself would not read. The
        /// original is untouched; the `.part` is swept away.
        case readBackFailed(String)
        /// The file is no longer the one the plan was made from: another
        /// program, or a sync, has changed it since. The plan's bytes were
        /// built from the old content, so writing them would undo that change.
        case changedSincePlanned

        /// The sentence, with no system text interpolated into it — one
        /// catalogue key rather than one per error the file system can have.
        public var message: String {
            switch self {
            case .notAnEPUB:
                return "That is not a readable EPUB, so nothing was written."
            case .drmProtected:
                return "This book is protected, so Shelf will not write into its file."
            case .readOnlyVolume(let volume):
                return "“\(volume)” cannot be written to, so nothing was changed."
            case .cannotWrite:
                return "The new file could not be written, so the book still has the one it had."
            case .readBackFailed:
                return "The new file did not read back correctly, so it was discarded and nothing changed."
            case .changedSincePlanned:
                return "The book's file has changed since the list was made, so nothing was written. "
                    + "Start again to see it as it is now."
            }
        }

        /// What the file system or the reader said, shown under the
        /// sentence rather than folded into it.
        public var detail: String? {
            switch self {
            case .notAnEPUB, .drmProtected, .changedSincePlanned: return nil
            case .readOnlyVolume: return nil
            case .cannotWrite(let why), .readBackFailed(let why): return why
            }
        }
    }

    /// The prefix every half-written *new* book file carries, so an
    /// interrupted run's debris is never mistaken for a book and is swept
    /// before the next attempt — the same reason `ImportRunner.partialPrefix`,
    /// `ExportRunner.partialPrefix` and `CoverReplacement.partialPrefix` are
    /// each named and swept. The original never carries it (`asidePrefix`).
    public static let partialPrefix = ".shelf-epub-write-"

    // MARK: Preflight

    /// Everything that can be decided before a single byte is written:
    /// is this a readable EPUB, is it free of DRM, and can its folder
    /// actually be written to. Called on its own so a caller can show a
    /// refusal before doing any of the work `replace` would otherwise do
    /// and then have to undo.
    public static func preflight(_ url: URL) throws {
        guard BookFileFormat.of(url) == .epub, let archive = try? ZipReader(url: url) else {
            throw Refusal.notAnEPUB
        }
        guard archive.entry(at: EPUBMetadata.encryptionPath) == nil else {
            throw Refusal.drmProtected
        }
        let folder = url.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: folder.path) else {
            throw Refusal.readOnlyVolume(Self.volumeName(of: folder))
        }
    }

    /// The volume's own display name, for the refusal to name — `folder`
    /// itself when the name cannot be read, which still says something
    /// rather than nothing.
    private static func volumeName(of url: URL) -> String {
        (try? url.resourceValues(forKeys: [.volumeNameKey]))?.volumeName ?? url.path
    }

    // MARK: Writing

    /// Replaces the EPUB at `url` with `newContent`, in place — same path,
    /// same name, different bytes.
    ///
    /// The order is the one every other write in Shelf uses, for the reason
    /// `CoverReplacement.replace` and `copyAndVerify` use it: the new file is
    /// complete and proven **before** anything is taken away, so a failure at
    /// any point up to the swap leaves the book with the file it already had.
    ///
    /// 1. What an earlier call left here is dealt with first: an original a
    ///    crash stranded goes back to its place, one the Trash refused is
    ///    offered again (`EPUBOriginals.swift`). Then preflight — see above.
    /// 2. `newContent` is written under a `.part` name, in the same folder.
    /// 3. **Read back with Shelf's own reader.** The title, the author and
    ///    the cover it names all have to come back, and the archive itself
    ///    has to parse — `EPUBMetadata.read`, the same reader an import
    ///    uses. Only once this passes does the new file count for anything.
    /// 4. The bytes on disk are hashed and checked against `newContent`'s own
    ///    hash — the same "copy, verify, then trust" ADR 0002 already asks
    ///    of everything else that lands on disk, applied to a file that was
    ///    generated rather than copied.
    /// 5. **The swap itself is two renames within the same folder, not a
    ///    rename either side of a trip to the Trash.** `trashItem` is not
    ///    guaranteed instant — it can be slow, it can go through iCloud, it
    ///    can hang — and putting it between "the original is gone" and "the
    ///    new file is in place" would leave the book with no file at all for
    ///    as long as that takes. So: the original is renamed, within the
    ///    folder, into a hidden folder of its own (5a); the new file is
    ///    then renamed onto the original's exact path (5b). Both are plain
    ///    renames on the same volume — as close to atomic as this gets. If
    ///    5a fails, nothing has moved and the `.part` is swept. If 5b fails,
    ///    5a is undone — the original goes back to its path — and the
    ///    `.part` is swept. If the *process* ends between the two, the next
    ///    look at the book puts the original back (`restoreStranded`).
    ///    Immediately before 5a the file is hashed once more against
    ///    `plannedFrom`: a file changed since the plan is refused.
    /// 6. Only now, with the book already correct, is the renamed-aside
    ///    original offered to `FolderDisposal`. A disposal that refuses it
    ///    is not this call failing — the book already has the file it is
    ///    meant to have — so it is reported in `Result.originalDisposal`
    ///    rather than thrown, and the old bytes stay where 5a put them.
    @discardableResult
    public static func replace(
        with newContent: Data, at url: URL, bookID: UUID, plannedFrom: String? = nil,
        disposal: FolderDisposal = .trash, makeHasher: HasherFactory = PortableSHA256Hasher.factory
    ) throws -> Result {
        let folder = url.deletingLastPathComponent()
        restoreStranded(in: folder, expecting: url.lastPathComponent)
        try preflight(url)
        // What the original had, so the read-back below can ask for the
        // same shape of book back rather than merely "something parsed" —
        // an EPUB with a title and no author is ordinary; one that had an
        // author and comes back without one is a book that lost data.
        let before = try EPUBMetadata.read(url: url)

        sweepPartials(in: folder)
        disposeOfKeptOriginals(in: folder, disposal: disposal)
        let part = folder.appendingPathComponent("\(partialPrefix)\(UUID().uuidString.prefix(8)).part")
        do {
            try newContent.write(to: part, options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: part)
            throw Refusal.cannotWrite(error.localizedDescription)
        }

        do {
            try Self.verifyReadBack(part, expecting: before)
        } catch {
            try? FileManager.default.removeItem(at: part)
            throw Refusal.readBackFailed(String(describing: error))
        }

        let expectedDigest = FileDigest.sha256(of: newContent, makeHasher: makeHasher)
        guard let writtenDigest = try? FileDigest.sha256(of: part, makeHasher: makeHasher),
            writtenDigest == expectedDigest
        else {
            try? FileManager.default.removeItem(at: part)
            throw Refusal.readBackFailed("the written file's own hash did not match what was written")
        }

        if let plannedFrom, (try? FileDigest.sha256(of: url, makeHasher: makeHasher)) != plannedFrom {
            try? FileManager.default.removeItem(at: part)
            throw Refusal.changedSincePlanned
        }

        let originalName = url.lastPathComponent
        let displaced: URL
        do {
            displaced = try setAside(url)
        } catch {
            try? FileManager.default.removeItem(at: part)
            throw Refusal.cannotWrite(error.localizedDescription)
        }

        do {
            try FileManager.default.moveItem(at: part, to: url)
        } catch {
            // Roll back: the first rename is undone, not left half-done. Only
            // with a file back in its place does the `.part` go: if even the
            // rollback fails, it is how `restoreStranded` knows what happened.
            try? FileManager.default.moveItem(at: displaced, to: url)
            rmdir(displaced.deletingLastPathComponent().path)
            if FileManager.default.fileExists(atPath: url.path) { try? FileManager.default.removeItem(at: part) }
            throw Refusal.cannotWrite(error.localizedDescription)
        }

        // The book is correct from here on, whatever happens next.
        let originalDisposal: DisposalOutcome
        do {
            let trashedAt = try disposal.dispose(displaced)
            originalDisposal = .trashed(at: trashedAt)
            rmdir(displaced.deletingLastPathComponent().path)
        } catch {
            originalDisposal = .keptBeside(
                name: "\(displaced.deletingLastPathComponent().lastPathComponent)/\(originalName)",
                reason: error.localizedDescription)
        }

        let facts = FileFacts.of(url)
        let format = BookFormat(
            bookID: bookID, format: .epub, fileName: originalName,
            byteSize: facts?.byteSize ?? Int64(newContent.count), sha256: writtenDigest,
            modifiedAt: facts?.modifiedAt ?? Date(), drm: nil)
        return Result(
            written: url, displacedOriginal: originalName, format: format, originalDisposal: originalDisposal)
    }

    /// Reopens a candidate file with Shelf's own reader and checks it holds
    /// the same shape of book `expecting` did: a title always (a book
    /// without one does not happen), an author if the original had one, a
    /// cover if the original had one. Never the window's reader, never a
    /// second implementation: the same `EPUBMetadata` an import trusts.
    private static func verifyReadBack(_ url: URL, expecting before: EPUBMetadata.Result) throws {
        let read = try EPUBMetadata.read(url: url)
        guard !read.book.title.isEmpty else {
            throw Refusal.readBackFailed("no title read back")
        }
        guard before.book.authors.isEmpty || !read.book.authors.isEmpty else {
            throw Refusal.readBackFailed("the author did not come back")
        }
        guard before.cover == nil || read.cover != nil else {
            throw Refusal.readBackFailed("the cover did not come back")
        }
    }
}

extension EPUBFileReplacement {
    /// What a commit turned out to do: the entry with its format record
    /// updated, or the refusal that stopped it.
    public enum Commit {
        /// `beforeSHA256` is the hash the index already held for this
        /// book's EPUB before this call touched anything — read off
        /// `entry.formats`, never recomputed, so it is exactly what a
        /// manifest recording "the way back" needs and nothing this call
        /// has to hash a second time.
        case wrote(LibraryEntry, beforeSHA256: String, result: Result)
        /// The book's file is the new one and its original is accounted for in
        /// `result`, but the index would not take the new hash. Its own case,
        /// because calling it a failure would say the book had not changed.
        case wroteWithoutIndex(beforeSHA256: String, result: Result, reason: String)
        case refused(Refusal)
    }

    /// The whole path from new bytes to a saved index entry: `replace`
    /// above, then that file's own format row in `entry.formats` is
    /// replaced with the fresh one and the entry is saved.
    ///
    /// `fileName` says which EPUB, because a book can hold two; without it, the
    /// first, which is also the one `EPUBWrite` plans for.
    ///
    /// **Only the index changes.** `byteSize`, `sha256` and `modifiedAt` are
    /// properties of the file itself, re-derivable from it at any time —
    /// exactly like everything else a rebuild reads straight off the folders
    /// rather than trusting a stored copy of (ADR 0001). Writing them into
    /// `metadata.opf` as well would be a second copy of a fact that goes
    /// stale the moment anything else touches the file, and that nothing
    /// reads back out of the OPF regardless — the sidecar mirrors what
    /// cannot be reconstructed from the folder, and a file's own hash always
    /// can be.
    @discardableResult
    public static func commit(
        _ newContent: Data, to entry: LibraryEntry, fileName: String? = nil, plannedFrom: String? = nil,
        library: Library, index: LibraryIndex, disposal: FolderDisposal = .trash,
        makeHasher: HasherFactory = PortableSHA256Hasher.factory
    ) async throws -> Commit {
        guard
            let epub = entry.formats.first(where: {
                $0.format == .epub && (fileName == nil || $0.fileName == fileName)
            })
        else {
            return .refused(.notAnEPUB)
        }
        let beforeSHA256 = epub.sha256
        let folder = library.root.appendingPathComponent(entry.folder, isDirectory: true)
        let url = folder.appendingPathComponent(epub.fileName)

        let result: Result
        do {
            result = try replace(
                with: newContent, at: url, bookID: entry.book.id, plannedFrom: plannedFrom, disposal: disposal,
                makeHasher: makeHasher)
        } catch let refusal as Refusal {
            return .refused(refusal)
        }

        var updated = entry
        updated.formats = entry.formats.map { $0.fileName == epub.fileName ? result.format : $0 }
        do {
            try await index.save(updated)
        } catch {
            return .wroteWithoutIndex(
                beforeSHA256: beforeSHA256, result: result, reason: error.localizedDescription)
        }
        return .wrote(updated, beforeSHA256: beforeSHA256, result: result)
    }
}
