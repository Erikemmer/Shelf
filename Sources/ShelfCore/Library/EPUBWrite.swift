import Foundation

/// "Write into the Book File" — Schritt E2's core, no window in it.
///
/// Plan, then run, the same two-step shape `OrganizePlan`/`TransferRunner`
/// already use, for the same reason (ADR 0002, decision 6): the plan a
/// person reads in the confirmation sheet is the exact plan `run` carries
/// out, computed once, never recomputed between the two — a field could
/// otherwise change under the sheet's feet between "shown" and "written".
///
/// `docs/adr/0021-…` decided this may happen at all; `EPUBFileReplacement`
/// is the file-level mechanics (preflight, the swap, the Trash). This type
/// is what sits between a `LibraryEntry` and that: which fields differ,
/// which of them can actually be written, and the bytes to write if the
/// person says so.
public enum EPUBWrite {

    // MARK: The plan — nothing written yet

    /// One field `EPUBOPFPatch` can change, and what the book's own file
    /// currently holds beside what Shelf would write into it.
    public struct FieldChange: Equatable, Sendable {
        public enum Field: String, CaseIterable, Sendable {
            case title, authors, publisher, published, language, description
        }
        public var field: Field
        public var before: String
        public var after: String
        /// `false` when this field's name is in `BookPlan.unwritten` — the
        /// sheet marks it, rather than silently leaving it off the list the
        /// way the old "never invents structure" behaviour once did
        /// (`CHANGELOG.md`, Sprint 10 part 2).
        public var willBeWritten: Bool
        /// Empty in Shelf, and not in the file. The file keeps what it has:
        /// an empty field may as well mean that nobody filled it in, and that is
        /// no instruction to take something out of a book (ADR 0021).
        public var isKept: Bool { after.isEmpty && !before.isEmpty }
        public var changed: Bool { before != after && !isKept }

        public init(field: Field, before: String, after: String, willBeWritten: Bool) {
            self.field = field
            self.before = before
            self.after = after
            self.willBeWritten = willBeWritten
        }
    }

    /// What Shelf would do to a book's cover — beside `FieldChange` rather
    /// than one more case of it, because a cover is not text `EPUBOPFPatch`
    /// places into `<metadata>`; it is a whole other file, patched by
    /// `EPUBCoverPatch`, and its "before" and "after" are image bytes a
    /// caller must describe in words, not values a sheet can print as-is.
    public struct CoverPlan: Equatable, Sendable {
        /// The book's own current cover image, read from its file — `nil`
        /// when the EPUB has none.
        public var beforeBytes: Data?
        /// What Shelf would write: the `cover.<ext>` file beside the book —
        /// `nil` when Shelf has no cover of its own to offer for this book,
        /// in which case there is nothing to compare or write and the sheet
        /// shows no cover row at all, the same way a book with no EPUB
        /// format is never shown a "format" row.
        public var afterBytes: Data?
        /// `true` only when `afterBytes` exists and differs, byte for byte,
        /// from what the book's file already holds —
        /// `EPUBCoverPatch.Result.changed`, read back rather than
        /// recomputed, so the sheet's "already the same" tag can never
        /// disagree with what `run` actually decides to write.
        public var changed: Bool

        public init(beforeBytes: Data?, afterBytes: Data?, changed: Bool) {
            self.beforeBytes = beforeBytes
            self.afterBytes = afterBytes
            self.changed = changed
        }
    }

    /// What replacing one book's EPUB would do — computed once, from the
    /// file as it stands right now, and handed unchanged to `run`.
    public struct BookPlan: Identifiable, Equatable, Sendable {
        public var id: UUID { entryID }
        public var entryID: UUID
        public var title: String
        public var fileName: String
        public var changes: [FieldChange]
        /// Fields `EPUBOPFPatch` could not place, by name — `["title"]`
        /// when the book had none and none is ever invented, and so on.
        public var unwritten: [String]
        public var cover: CoverPlan
        /// The modification date the finished file will carry. With it, the
        /// expectation and the same source file, `run` builds exactly the bytes
        /// this plan was made with — so the plan need not hold them: a whole
        /// library's finished books do not fit into memory.
        let preparedAt: Date
        /// The hash of the file this plan was made from. `run` writes only
        /// while the file still has it.
        let sourceSHA256: String
        /// What the finished file has to read back as before it replaces anything.
        let expectation: EPUBFileReplacement.Expectation
        /// The book carries a signature of its contents, which no longer holds
        /// once anything in it is written. Said before, not found out later.
        public let isSigned: Bool

        /// Whether writing this plan would actually change anything in the
        /// file. `false` when every field is either already the same as
        /// Shelf's own value or one `EPUBOPFPatch` cannot place, and the
        /// cover is either the same or has none to offer — the sheet's own
        /// "already the same" / "cannot be written" tags, read back. A book
        /// like this offered the command anyway, before this existed: its
        /// file still went to the Trash and got rewritten, for no
        /// difference at all — exactly the accidental write ADR 0021 exists
        /// to prevent. `run` never touches a plan where this is `false`.
        public var hasChange: Bool {
            changes.contains { $0.willBeWritten && $0.changed } || cover.changed
        }
    }

    /// Why a book has no plan at all — decided before a sheet is ever shown
    /// for it, the same preflight `EPUBFileReplacement.replace` itself
    /// would make.
    public enum PlanFailure: Error, Equatable, Sendable {
        /// No EPUB among this book's formats. Only EPUBs are ever written
        /// into (`docs/adr/0021-…`); PDF, MOBI and AZW3 are always left
        /// alone.
        case noEPUB
        case refused(EPUBFileReplacement.Refusal)
        /// Shelf's author list for this book does not have the same count
        /// as the `dc:creator` elements already in the file. Adding or
        /// removing an author is out of scope on purpose
        /// (`EPUBOPFPatch.Failure.authorCountMismatch`) — refused rather
        /// than guessed.
        case authorCountMismatch(existing: Int, new: Int)
        /// The book's own description is in an encoding Shelf cannot be sure
        /// of, and writing it back would garble what nobody touched.
        case uncertainEncoding
        /// What the file declares as its cover image is not an image.
        case coverIsNotAnImage
        case cannotPrepare(String)
    }

    /// Computes what would change for one entry's EPUB. Reads the file,
    /// writes nothing. `EPUBFileReplacement.preflight` runs first, so a
    /// DRM-protected book or one on a read-only volume is refused here,
    /// before any sheet is shown for it.
    ///
    /// The one thing it may move: a book a crash left without its EPUB gets it
    /// back first (`EPUBFileReplacement.restoreStranded`), or it could never be
    /// planned for again.
    public static func plan(
        for entry: LibraryEntry, library: Library, makeHasher: HasherFactory = PortableSHA256Hasher.factory
    ) -> Swift.Result<BookPlan, PlanFailure> {
        guard let epub = entry.formats.first(where: { $0.format == .epub }) else {
            return .failure(.noEPUB)
        }
        let folder = library.root.appendingPathComponent(entry.folder, isDirectory: true)
        let url = folder.appendingPathComponent(epub.fileName)
        if !FileManager.default.fileExists(atPath: url.path) {
            EPUBFileReplacement.restoreStranded(in: folder, expecting: epub.fileName)
        }

        do {
            try EPUBFileReplacement.preflight(url)
        } catch let refusal as EPUBFileReplacement.Refusal {
            return .failure(.refused(refusal))
        } catch {
            return .failure(.cannotPrepare(error.localizedDescription))
        }

        do {
            let data = try Data(contentsOf: url)
            let archive = try ZipReader(data: data)
            // No fallback here, on purpose: `EPUBMetadata.read`'s fallback
            // title exists for import, where a book must end up with
            // *something*. This "before" is shown next to what Shelf
            // already holds, as what the file itself has right now — a
            // fallback guessed from the very same file name as Shelf's own
            // import once used would make an absent title read back as a
            // value that happens to match, which is a file that has no
            // title at all pretending to already agree. The empty
            // `fallbackTitle` silences `EPUBMetadata.read`'s author guess
            // the same way, one parameter below its title guess — the two
            // are one fix, not two, and `EPUBWriteTests` proves both.
            //
            // When a read is comparing what a file already has against what
            // Shelf would write, nothing here is ever guessed — guessing
            // belongs only to import, where a guessed title is better than
            // none at all.
            let beforeRead = EPUBMetadata.read(archive, fallbackTitle: "")
            let before = beforeRead.book
            let after = entry.book

            var fields = EPUBOPFPatch.Fields(
                title: after.title, authors: after.authors.isEmpty ? nil : after.authors,
                language: after.language, publisher: after.publisher, published: after.published,
                description: after.description)
            Self.leaveOut(&fields, sameAs: before)

            // The cover Shelf would offer: `cover.<ext>` beside the book,
            // the same file `CoverFile` already treats as this book's
            // cover everywhere else in the app. `nil` when there is none —
            // nothing to compare, nothing to write, no cover row at all
            // (Sprint 11, Schritt 3).
            let afterCoverBytes = CoverFile.url(in: folder).flatMap { try? Data(contentsOf: $0) }
            let now = Date()
            // Built whole and let go again: what cannot be built is refused
            // here, before anybody is asked.
            let prepared = try prepare(fields, cover: afterCoverBytes, in: archive, now: now)

            let plan = BookPlan(
                entryID: entry.book.id, title: after.title, fileName: epub.fileName,
                changes: Self.changes(before: before, after: after, unwritten: prepared.unwritten),
                unwritten: prepared.unwritten,
                cover: CoverPlan(
                    beforeBytes: beforeRead.cover, afterBytes: afterCoverBytes, changed: prepared.coverChanged),
                preparedAt: now, sourceSHA256: FileDigest.sha256(of: data, makeHasher: makeHasher),
                expectation: EPUBFileReplacement.Expectation(
                    fields: fields, unwritten: prepared.unwritten, cover: prepared.coverChanged ? afterCoverBytes : nil),
                isSigned: archive.entry(at: "META-INF/signatures.xml") != nil)
            return .success(plan)
        } catch EPUBOPFPatch.Failure.authorCountMismatch(let existing, let new) {
            return .failure(.authorCountMismatch(existing: existing, new: new))
        } catch is XMLText.Failure {
            return .failure(.uncertainEncoding)
        } catch EPUBCoverPatch.Failure.coverIsNotAnImage {
            return .failure(.coverIsNotAnImage)
        } catch {
            return .failure(.cannotPrepare(String(describing: error)))
        }
    }

    /// Takes out every field the file already says, so that it keeps the file's
    /// own spelling: "1813" is not to become a full date because the title was
    /// changed. A date is the same when its day is, which is all the sheet shows.
    private static func leaveOut(_ fields: inout EPUBOPFPatch.Fields, sameAs before: Book) {
        if fields.title == before.title { fields.title = nil }
        if fields.authors == before.authors { fields.authors = nil }
        if fields.language == before.language { fields.language = nil }
        if fields.publisher == before.publisher { fields.publisher = nil }
        if fields.description == before.description { fields.description = nil }
        if let new = fields.published, let old = before.published,
            dateFormatter.string(from: new) == dateFormatter.string(from: old)
        {
            fields.published = nil
        }
    }

    // MARK: Building a book's new bytes

    private struct Prepared {
        var content: Data
        var unwritten: [String]
        var coverChanged: Bool
    }

    /// The one place the finished bytes come from, for the plan and for the
    /// write alike. The same arguments give the same bytes.
    private static func prepare(
        _ fields: EPUBOPFPatch.Fields, cover: Data?, in archive: ZipReader, now: Date
    ) throws -> Prepared {
        let patched = try EPUBOPFPatch.entries(patching: fields, in: archive, now: now)
        let withFields = try EPUBArchiveWriter.archive(patched.entries)
        guard let cover else {
            return Prepared(content: withFields, unwritten: patched.unwritten, coverChanged: false)
        }
        // Read from the metadata-patched archive, not the original:
        // `EPUBOPFPatch` only ever touches `<metadata>`, never `<manifest>`,
        // so this sees the same cover declarations the original did — but
        // building on it means a cover change lands in the one archive the
        // field changes already did.
        let result = try EPUBCoverPatch.entries(patchingCover: cover, in: try ZipReader(data: withFields))
        return Prepared(
            content: result.changed ? try EPUBArchiveWriter.archive(result.entries) : withFields,
            unwritten: patched.unwritten, coverChanged: result.changed)
    }

    /// The bytes `plan` stands for, built when they are needed. Refused when the
    /// file is not the one the plan was made from; `EPUBFileReplacement` looks
    /// once more right before the swap.
    private static func content(
        for plan: BookPlan, of entry: LibraryEntry, library: Library, makeHasher: HasherFactory
    ) throws -> Data {
        let folder = library.root.appendingPathComponent(entry.folder, isDirectory: true)
        let url = folder.appendingPathComponent(plan.fileName)
        EPUBFileReplacement.restoreStranded(in: folder, expecting: plan.fileName)
        try EPUBFileReplacement.preflight(url)
        let data = try Data(contentsOf: url)
        guard FileDigest.sha256(of: data, makeHasher: makeHasher) == plan.sourceSHA256 else {
            throw EPUBFileReplacement.Refusal.changedSincePlanned
        }
        return try prepare(
            plan.expectation.fields, cover: plan.expectation.cover, in: try ZipReader(data: data),
            now: plan.preparedAt
        ).content
    }

    /// Every entry, planned — the books that can be written, and the ones
    /// that cannot, by name and by reason. Never a partial plan silently
    /// dropping a book: what cannot be prepared is named so the sheet can
    /// show it, the same way `OrganizePlan.blocked` names what an organise
    /// cannot move.
    public struct Plan: Equatable, Sendable {
        public struct Skipped: Equatable, Sendable {
            public var title: String
            public var failure: PlanFailure
        }
        public var books: [BookPlan]
        public var skipped: [Skipped]
    }

    public static func plan(
        for entries: [LibraryEntry], library: Library, makeHasher: HasherFactory = PortableSHA256Hasher.factory
    ) -> Plan {
        var books: [BookPlan] = []
        var skipped: [Plan.Skipped] = []
        for entry in entries {
            switch Self.plan(for: entry, library: library, makeHasher: makeHasher) {
            case .success(let plan): books.append(plan)
            case .failure(let failure): skipped.append(.init(title: entry.book.title, failure: failure))
            }
        }
        return Plan(books: books, skipped: skipped)
    }

    /// Whether this book is even worth offering the command for — no disk
    /// access, just what the index already knows. The real, disk-backed
    /// refusal is `plan(for:library:)`'s preflight; this is only what gates
    /// a menu item from being shown for a book that plainly does not
    /// qualify.
    public static func isEligible(_ entry: LibraryEntry) -> Bool {
        entry.formats.contains { $0.format == .epub && $0.drm == nil }
    }

    private static func changes(before: Book, after: Book, unwritten: [String]) -> [FieldChange] {
        func text(_ date: Date?) -> String {
            guard let date else { return "" }
            return Self.dateFormatter.string(from: date)
        }
        func make(_ field: FieldChange.Field, _ before: String, _ after: String, key: String) -> FieldChange {
            FieldChange(field: field, before: before, after: after, willBeWritten: !unwritten.contains(key))
        }
        return [
            make(.title, before.title, after.title, key: "title"),
            make(
                .authors, before.authors.joined(separator: ", "), after.authors.joined(separator: ", "),
                key: "authors"),
            make(.publisher, before.publisher ?? "", after.publisher ?? "", key: "publisher"),
            make(.published, text(before.published), text(after.published), key: "date"),
            make(.language, before.language ?? "", after.language ?? "", key: "language"),
            make(.description, before.description ?? "", after.description ?? "", key: "description"),
        ]
    }

    /// A plain calendar day, the same shape `EPUBOPFPatch` writes into
    /// `dc:date` — no time, no zone drift between what the sheet shows and
    /// what lands in the file.
    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter
    }()

    // MARK: Writing — sequential, never concurrent

    public struct Progress: Equatable, Sendable {
        public var done: Int
        public var total: Int
        public var currentTitle: String

        public init(done: Int, total: Int, currentTitle: String) {
            self.done = done
            self.total = total
            self.currentTitle = currentTitle
        }
    }

    public struct BookOutcome: Equatable, Sendable {
        public enum Result: Equatable, Sendable {
            /// The hash the book's EPUB had before this call, the hash it
            /// has now, and where the displaced original went — exactly
            /// what `EPUBWriteManifest` records, read back rather than
            /// recomputed so the sheet's own summary and the manifest line
            /// can never disagree about what happened.
            case wrote(beforeSHA256: String, afterSHA256: String, disposal: EPUBFileReplacement.DisposalOutcome)
            /// As `wrote`, but the index could not be brought up to date. The
            /// book is right; "Rebuild Index from Folders" puts the rest right.
            case wroteWithoutIndex(
                beforeSHA256: String, afterSHA256: String, disposal: EPUBFileReplacement.DisposalOutcome,
                reason: String)
            case failed(String)
            /// `plan.hasChange` was `false` — nothing was written, nothing
            /// went to the Trash, the index is untouched. Not a failure:
            /// the book was left exactly as it was, on purpose.
            case noChange
            /// The plan had a real change, but `run` never reached it — an
            /// earlier book in the same run failed, or the run was stopped
            /// after the one before it. The file is exactly as it was;
            /// nothing about this book was touched, the same as any book
            /// this run was never asked to consider at all.
            case notAttempted
        }
        public var entryID: UUID
        public var title: String
        public var result: Result

        /// Where the original went, for a book whose file really was written.
        public var disposal: EPUBFileReplacement.DisposalOutcome? {
            switch result {
            case .wrote(_, _, let disposal), .wroteWithoutIndex(_, _, let disposal, _): return disposal
            case .failed, .noChange, .notAttempted: return nil
            }
        }
    }

    public struct Report: Equatable, Sendable {
        public var outcomes: [BookOutcome]
        /// Every book whose file was written, whatever the index then did.
        public var succeeded: Int { outcomes.filter { $0.disposal != nil }.count }
        public var failed: Int { count { if case .failed = $0 { true } else { false } } }
        public var noChange: Int { count { if case .noChange = $0 { true } else { false } } }
        public var notAttempted: Int { count { if case .notAttempted = $0 { true } else { false } } }
        /// The title and reason of every book `run` gave up on — what a
        /// halted run's own summary names, so "stopped after a failure"
        /// is never a bare sentence with nothing behind it.
        public var failures: [(title: String, reason: String)] {
            outcomes.compactMap {
                guard case .failed(let reason) = $0.result else { return nil }
                return ($0.title, reason)
            }
        }

        /// The books that were written and that the index does not know about.
        public var withoutIndex: [String] {
            outcomes.compactMap {
                guard case .wroteWithoutIndex = $0.result else { return nil }
                return $0.title
            }
        }
        /// The originals the Trash would not take, by book and by where each one
        /// is instead — so the summary never says "in the Trash" of a file that
        /// is not.
        public var keptBeside: [(title: String, name: String)] {
            outcomes.compactMap {
                guard case .keptBeside(let name, _) = $0.disposal else { return nil }
                return ($0.title, name)
            }
        }

        private func count(where predicate: (BookOutcome.Result) -> Bool) -> Int {
            outcomes.filter { predicate($0.result) }.count
        }

        public init(outcomes: [BookOutcome]) {
            self.outcomes = outcomes
        }
    }

    /// Builds every plan's bytes again and writes them into its own book, one
    /// book at a time. Never a `TaskGroup`, never `async let` — the same
    /// rule `EPUBFileReplacement`'s own doc comment states for a caller
    /// replacing several books' files, restated here because this is that
    /// caller: at 24 MB and 187 entries for a real, illustrated EPUB, the
    /// peak memory a run of these costs is one book's, not the whole
    /// batch's.
    ///
    /// **Stops after the first book that fails, rather than pressing on
    /// through the rest of the selection.** A book that fails here has
    /// already been left exactly as it was — `EPUBFileReplacement.replace`
    /// never leaves a half-swapped file — so stopping costs nothing about
    /// that book; what it buys is that a run against hundreds of books
    /// never quietly writes past something a person would have wanted to
    /// look at first. Every plan `run` never reaches this way — because an
    /// earlier one failed, or because the caller's own `Task` was
    /// cancelled (checked once per book, at the same point the progress
    /// callback fires, the same "Nach diesem Buch anhalten" shape
    /// `OrganizeRunner` already checks `Task.isCancelled` at) — comes back
    /// as `.notAttempted`, named rather than silently missing from the
    /// report.
    public static func run(
        _ plans: [BookPlan], entries: [UUID: LibraryEntry], library: Library, index: LibraryIndex,
        disposal: FolderDisposal = .trash, makeHasher: HasherFactory = PortableSHA256Hasher.factory,
        isCancelled: @Sendable () -> Bool = { Task.isCancelled },
        progress: @Sendable (Progress) -> Void = { _ in }
    ) async -> Report {
        var outcomes: [BookOutcome] = []
        var stopped = false
        for (offset, plan) in plans.enumerated() {
            if stopped || isCancelled() {
                outcomes.append(BookOutcome(entryID: plan.entryID, title: plan.title, result: .notAttempted))
                continue
            }
            progress(Progress(done: offset, total: plans.count, currentTitle: plan.title))
            guard plan.hasChange else {
                outcomes.append(BookOutcome(entryID: plan.entryID, title: plan.title, result: .noChange))
                continue
            }
            guard let entry = entries[plan.entryID] else {
                outcomes.append(
                    BookOutcome(entryID: plan.entryID, title: plan.title, result: .failed("no longer in the library")))
                stopped = true
                continue
            }
            do {
                let content = try Self.content(for: plan, of: entry, library: library, makeHasher: makeHasher)
                let commit = try await EPUBFileReplacement.commit(
                    content, to: entry, fileName: plan.fileName, plannedFrom: plan.sourceSHA256,
                    expecting: plan.expectation, library: library, index: index, disposal: disposal,
                    makeHasher: makeHasher)
                switch commit {
                case .wrote(_, let beforeSHA256, let result):
                    let outcome = BookOutcome(
                        entryID: plan.entryID, title: plan.title,
                        result: .wrote(
                            beforeSHA256: beforeSHA256, afterSHA256: result.format.sha256,
                            disposal: result.originalDisposal))
                    outcomes.append(outcome)
                    EPUBWriteManifest.append(outcome, in: library)
                case .wroteWithoutIndex(let beforeSHA256, let result, let reason):
                    let outcome = BookOutcome(
                        entryID: plan.entryID, title: plan.title,
                        result: .wroteWithoutIndex(
                            beforeSHA256: beforeSHA256, afterSHA256: result.format.sha256,
                            disposal: result.originalDisposal, reason: reason))
                    outcomes.append(outcome)
                    EPUBWriteManifest.append(outcome, in: library)
                    // An index that refused one book will refuse the next.
                    stopped = true
                case .refused(let refusal):
                    outcomes.append(
                        BookOutcome(entryID: plan.entryID, title: plan.title, result: .failed(refusal.message)))
                    stopped = true
                }
            } catch let refusal as EPUBFileReplacement.Refusal {
                outcomes.append(
                    BookOutcome(entryID: plan.entryID, title: plan.title, result: .failed(refusal.message)))
                stopped = true
            } catch {
                outcomes.append(
                    BookOutcome(entryID: plan.entryID, title: plan.title, result: .failed(String(describing: error))))
                stopped = true
            }
        }
        progress(Progress(done: plans.count, total: plans.count, currentTitle: ""))
        return Report(outcomes: outcomes)
    }
}
