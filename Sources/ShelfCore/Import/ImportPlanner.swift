import Foundation

/// One file offered for import, with everything already read out of it.
///
/// The planner works on values, never on files: that is what lets the whole of
/// "what would this import do" be tested without a disk, and it is what makes
/// the counting protocol the user confirms *the same plan* the runner executes.
public struct ImportCandidate: Equatable, Sendable {
    /// Where the file is now. Never written to, never moved.
    public var source: URL
    public var byteSize: Int64
    public var format: BookFileFormat
    /// Of the file's bytes. The strongest duplicate test there is.
    public var sha256: String
    /// What the file says about itself, or what its name says.
    public var book: Book
    /// Where the cover is, not the cover: the plan holds every candidate until
    /// the sheet is closed.
    public var cover: CoverSource?
    public var drm: DRMKind?
    /// `nil` defers to the format's own `drmIsExaminable` at `BookFormat`
    /// construction – see `BookFileReader.Result.drmExamined`, which this is
    /// carried over from.
    public var drmExamined: Bool?
    public var modifiedAt: Date
    /// What could not be read. Carried into the report; never a reason to skip.
    public var warnings: [String]

    public init(
        source: URL,
        byteSize: Int64,
        format: BookFileFormat,
        sha256: String,
        book: Book,
        cover: CoverSource? = nil,
        drm: DRMKind? = nil,
        drmExamined: Bool? = nil,
        modifiedAt: Date = Date(),
        warnings: [String] = []
    ) {
        self.source = source
        self.byteSize = byteSize
        self.format = format
        self.sha256 = sha256
        self.book = book
        self.cover = cover
        self.drm = drm
        self.drmExamined = drmExamined
        self.modifiedAt = modifiedAt
        self.warnings = warnings
    }
}

/// What the library already holds, as far as the planner needs to know.
///
/// A snapshot taken in one go before planning, rather than a question asked per
/// file: 3 000 dropped files would otherwise be 9 000 round trips to SQLite.
public struct ImportKnowledge: Equatable, Sendable {
    /// SHA-256 → the book that file already belongs to.
    public var digests: [String: UUID]
    /// Normalised ISBN → book.
    public var isbns: [String: UUID]
    /// Folded title+author → books. A list, because two different books can
    /// genuinely share both.
    public var titleKeys: [String: [UUID]]
    /// Which formats each book already has, so a second EPUB of the same book
    /// is a duplicate but its AZW3 is a new format.
    public var formatsByBook: [UUID: Set<BookFileFormat>]
    /// Where each book already lives, relative to the library root.
    ///
    /// Two jobs, and both of them only became necessary with Sprint 3.
    ///
    /// **A format added to a book that is already in the library needs its
    /// folder.** ADR 0002 decision 8 says a new format joins the book it
    /// belongs to *in the folder it already has*, and until this existed the
    /// planner had no way to say where that was: it handed the runner an empty
    /// folder, which the runner rightly refuses rather than writing into the
    /// library root. The case never came up because nothing had yet imported
    /// twice into the same library. A Calibre import does, every time it is
    /// resumed.
    ///
    /// **Its keys are also the books the library knows by identity**, which is
    /// how a resumed Calibre import recognises a book whose bytes have changed:
    /// Calibre's UUID is the book's identity (CONCEPT §5.3), and a folder
    /// import never matches here because its candidates carry fresh ones.
    public var foldersByBook: [UUID: String]

    public init(
        digests: [String: UUID] = [:],
        isbns: [String: UUID] = [:],
        titleKeys: [String: [UUID]] = [:],
        formatsByBook: [UUID: Set<BookFileFormat>] = [:],
        foldersByBook: [UUID: String] = [:]
    ) {
        self.digests = digests
        self.isbns = isbns
        self.titleKeys = titleKeys
        self.formatsByBook = formatsByBook
        self.foldersByBook = foldersByBook
    }
}

/// What the import will do with one file.
public enum ImportOperation: Equatable, Sendable {
    /// A book the library does not have: its folder is created and the file,
    /// the cover and `metadata.opf` are written into it.
    case newBook(NewBook)
    /// A book it does have, in a format it does not: only the file is copied
    /// into the existing folder, and the OPF is rewritten.
    case addFormat(AddFormat)

    public struct NewBook: Equatable, Sendable {
        public var candidate: ImportCandidate
        /// The running number the folder name gets.
        public var number: Int
        /// Relative to the library root.
        public var folder: String
        public var fileName: String

        public init(candidate: ImportCandidate, number: Int, folder: String, fileName: String) {
            self.candidate = candidate
            self.number = number
            self.folder = folder
            self.fileName = fileName
        }
    }

    public struct AddFormat: Equatable, Sendable {
        public var candidate: ImportCandidate
        public var bookID: UUID
        public var folder: String
        public var fileName: String

        public init(candidate: ImportCandidate, bookID: UUID, folder: String, fileName: String) {
            self.candidate = candidate
            self.bookID = bookID
            self.folder = folder
            self.fileName = fileName
        }
    }

    public var candidate: ImportCandidate {
        switch self {
        case .newBook(let operation): return operation.candidate
        case .addFormat(let operation): return operation.candidate
        }
    }

    public var byteSize: Int64 { candidate.byteSize }
}

/// A file the import will leave alone, and why.
public struct SkippedImport: Equatable, Sendable {
    public var path: String
    public var reason: Reason
    /// The book it duplicates, when that is why.
    public var existingTitle: String?

    public enum Reason: String, Sendable, CaseIterable {
        /// Byte-for-byte the same file the library already has.
        case sameContent
        /// Same ISBN, same format.
        case sameISBN
        /// Same title and author, same format.
        case sameTitleAndAuthor
        /// Two files in this very import are the same book and format.
        case duplicateWithinImport
        /// The library already holds this exact book, by its UUID, in this
        /// format. Only a Calibre import can see this: its candidates carry
        /// Calibre's own UUIDs, where a folder import mints fresh ones.
        case sameBook
        /// The book the file was chosen for has a file of this format.
        case formatAlreadyThere
        /// The file is there, or its name is, and it could not be read: no
        /// permission, a drive that is gone, a link to nothing.
        case unreadable
        /// Calibre lists the file and its folder has not got it.
        case missing
        /// Not a book format Shelf imports.
        case notABook

        public var label: String {
            switch self {
            case .sameContent: return "already in the library (identical file)"
            case .sameISBN: return "already in the library (same ISBN)"
            case .sameTitleAndAuthor: return "already in the library (same title and author)"
            case .duplicateWithinImport: return "the same book twice in this import"
            case .sameBook: return "already in the library (the same book)"
            case .formatAlreadyThere: return "the book already has a file of this format"
            case .unreadable: return "could not be read"
            case .missing: return "listed by Calibre, but not there"
            case .notABook: return "not a book format Shelf reads"
            }
        }
    }

    public init(path: String, reason: Reason, existingTitle: String? = nil) {
        self.path = path
        self.reason = reason
        self.existingTitle = existingTitle
    }
}

/// The dry run: what would happen, before a single byte is copied.
///
/// This is what the counting protocol in the import sheet shows, and the exact
/// value the runner is handed afterwards – so what the user confirmed and what
/// happens cannot differ (Leitlinie: "Importe mit Zählprotokoll").
public struct ImportPlan: Equatable, Sendable {
    /// Headroom on top of the payload, for the file system's own overhead.
    /// The same 5 % Selector's ingest uses.
    public static let freeSpaceMargin = 1.05

    public var operations: [ImportOperation]
    public var skipped: [SkippedImport]

    public init(operations: [ImportOperation] = [], skipped: [SkippedImport] = []) {
        self.operations = operations
        self.skipped = skipped
    }

    public static let empty = ImportPlan()

    public var isEmpty: Bool { operations.isEmpty }
    public var fileCount: Int { operations.count }
    public var totalBytes: Int64 { operations.reduce(0) { $0 + $1.byteSize } }

    public var newBookCount: Int {
        operations.count { if case .newBook = $0 { return true } else { return false } }
    }
    public var addedFormatCount: Int {
        operations.count { if case .addFormat = $0 { return true } else { return false } }
    }

    public func count(of format: BookFileFormat) -> Int {
        operations.count { $0.candidate.format == format }
    }

    public func skipped(for reason: SkippedImport.Reason) -> [SkippedImport] {
        skipped.filter { $0.reason == reason }
    }

    /// Bytes that must be free before the run may start. Checked up front:
    /// running out of space halfway is the one failure that leaves a library
    /// half-imported.
    public var requiredBytes: Int64 {
        Int64((Double(totalBytes) * Self.freeSpaceMargin).rounded(.up))
    }

    /// The counting protocol, in the words the sheet shows.
    ///
    /// "3 new books · 1 new format · 2 skipped · 14.2 MB" – every number the
    /// user needs to decide whether to press Import.
    public func summary() -> String {
        var parts: [String] = []
        if newBookCount > 0 { parts.append("\(newBookCount) new book\(newBookCount == 1 ? "" : "s")") }
        if addedFormatCount > 0 {
            parts.append("\(addedFormatCount) new format\(addedFormatCount == 1 ? "" : "s")")
        }
        if !skipped.isEmpty { parts.append("\(skipped.count) skipped") }
        if operations.isEmpty && skipped.isEmpty { return "Nothing to import" }
        parts.append(ByteCount.format(totalBytes))
        return parts.joined(separator: " · ")
    }
}

/// Turns a pile of files into a plan.
///
/// Pure – it never touches a file. Everything that makes an import risky lives
/// here, where it can be tested: which files are duplicates, which book a new
/// format belongs to, what each folder is called, and that no two books ever
/// aim at the same folder.
public enum ImportPlanner {

    /// What makes two books the same one, besides identical bytes.
    public enum Matching: Sendable {
        /// The identity, a neighbour's name, the ISBN, the title.
        case evidence
        /// The identity alone. For a Calibre library, where every entry is a
        /// book somebody keeps apart from the others on purpose.
        case identity
    }

    public static func plan(
        candidates: [ImportCandidate],
        knowledge: ImportKnowledge = ImportKnowledge(),
        /// The library's counter. The planner hands out numbers from here and
        /// the caller stores the value it ends at.
        startingNumber: Int = 1,
        /// Folder paths already in the library, so a plan can never aim at a
        /// folder that exists. The caller lists them from disk.
        existingFolders: Set<String> = [],
        /// Files that never became a candidate because they could not be read.
        /// Part of the plan, so that they are named before the run and after.
        leftOut: [SkippedImport] = [],
        matching: Matching = .evidence,
        /// The book the files were chosen for ("Add Format…"). Then there is
        /// nothing to recognise, whatever the files say about themselves.
        addingTo target: LibraryEntry? = nil
    ) -> ImportPlan {
        var operations: [ImportOperation] = []
        var skipped = leftOut
        var number = max(1, startingNumber)
        // Case-insensitively, because APFS is: two books whose folders differ
        // only in case would be one folder on a normal Mac.
        var takenFolders = Set(existingFolders.map { $0.lowercased() })

        // What this very import has already decided, so a drop that contains
        // both the EPUB and the AZW3 of one book creates one book with two
        // formats rather than two books.
        var matcher = ImportMatcher(knowledge: knowledge, matching: matching)
        var plannedFormats: [UUID: Set<BookFileFormat>] = [:]
        var plannedDigests: Set<String> = []
        // Only stems that more than one file shares are in here: a lone file is
        // a book and needs no rule.
        let siblingGroups = siblingKeys(of: candidates)

        // The order decides two things, so it is chosen rather than incidental.
        //
        // *Preferred format first*: when one drop holds a book's EPUB and its
        // AZW3, whichever comes first becomes the new book, and its metadata
        // and its cover are the ones kept. EPUB is the format Shelf can
        // actually read metadata out of in Sprint 1, so letting an AZW3 win
        // would mean a book named after its file for no reason.
        //
        // *Then by path*: a stable tiebreak, so two runs over the same folder
        // produce the same numbers and the same report.
        let ordered = candidates.sorted {
            $0.format.preferenceRank == $1.format.preferenceRank
                ? $0.source.path < $1.source.path
                : $0.format.preferenceRank < $1.format.preferenceRank
        }
        for candidate in ordered {
            let path = candidate.source.path

            // 1. The same bytes. Nothing else needs asking.
            if let existing = knowledge.digests[candidate.sha256] {
                skipped.append(
                    .init(path: path, reason: .sameContent, existingTitle: title(of: existing, in: knowledge)))
                continue
            }
            if plannedDigests.contains(candidate.sha256) {
                skipped.append(.init(path: path, reason: .duplicateWithinImport))
                continue
            }

            // 2. The book somebody chose for the file, or the one it belongs to
            //    by its identity, its neighbours, its ISBN or its title.
            let sibling = siblingGroups[path]
            if let match = target.map(chosen) ?? matcher.match(for: candidate, siblingKey: sibling) {
                matcher.didMatch(match, siblingKey: sibling)
                let alreadyHas =
                    (knowledge.formatsByBook[match.id] ?? []).union(plannedFormats[match.id] ?? [])
                if alreadyHas.contains(candidate.format) {
                    skipped.append(
                        .init(path: path, reason: match.reason, existingTitle: match.title))
                    continue
                }
                // Same book, new format: one more file in the folder it
                // already has. Never a second folder – that is what makes
                // "Add Format…" and a drag of a second file the same thing.
                operations.append(
                    .addFormat(
                        .init(
                            candidate: candidate, bookID: match.id, folder: match.folder,
                            fileName: BookFolderName.fileName(
                                for: target?.book ?? candidate.book, format: candidate.format))))
                plannedFormats[match.id, default: []].insert(candidate.format)
                plannedDigests.insert(candidate.sha256)
                continue
            }

            // 3. A book the library does not have.
            let assigned = number
            number += 1
            let folder = uniqueFolder(for: candidate.book, number: assigned, avoiding: &takenFolders)
            operations.append(
                .newBook(
                    .init(
                        candidate: candidate, number: assigned, folder: folder,
                        fileName: BookFolderName.fileName(for: candidate.book, format: candidate.format))))
            matcher.willCreate(candidate.book, in: folder, siblingKey: sibling)
            plannedFormats[candidate.book.id, default: []].insert(candidate.format)
            plannedDigests.insert(candidate.sha256)
        }

        return ImportPlan(
            operations: operations,
            skipped: skipped.sorted { $0.path < $1.path })
    }

    /// The stem each candidate shares with a neighbour, by source path.
    ///
    /// Keyed by the source *folder* as well as the name, because two downloads
    /// of one title in two folders are two files somebody kept apart — the
    /// case the three duplicate rules exist for, and one this rule must not
    /// pre-empt. A stem no second file shares is left out: one file is a book
    /// and needs no rule.
    static func siblingKeys(of candidates: [ImportCandidate]) -> [String: String] {
        var byKey: [String: [String]] = [:]
        for candidate in candidates {
            byKey[siblingKey(for: candidate.source), default: []].append(candidate.source.path)
        }
        var result: [String: String] = [:]
        for (key, paths) in byKey where paths.count > 1 {
            for path in paths { result[path] = key }
        }
        return result
    }

    /// The folder a file is in and the name it carries without its extension,
    /// folded the way two titles are folded — so `Emma - Jane Austen.epub` and
    /// `Emma-Jane Austen.pdf` are still neighbours.
    ///
    /// A NUL between the two halves, because it is the one byte a path cannot
    /// contain: without it a folder ending in the next key's first characters
    /// could collide with it.
    static func siblingKey(for source: URL) -> String {
        let folder = source.deletingLastPathComponent().path
        let stem = source.deletingPathExtension().lastPathComponent
        return "\(folder)\u{0}\(DuplicateKey.foldKeepingMarks(stem))"
    }

    private static func chosen(_ target: LibraryEntry) -> ImportMatcher.Match {
        .init(id: target.id, folder: target.folder, title: target.book.title, reason: .formatAlreadyThere)
    }

    private static func title(of id: UUID, in knowledge: ImportKnowledge) -> String? {
        // The snapshot carries no titles – naming the book in the report is the
        // caller's job, which has the index open. Kept as a hook so the report
        // wording does not have to change when it does.
        _ = (id, knowledge)
        return nil
    }

    /// The folder for a new book, guaranteed not to collide.
    ///
    /// The number already makes the title unique, so a collision means the
    /// folder is genuinely there – a leftover from a deleted book, or a library
    /// whose counter was reset. A suffix is added rather than reusing the
    /// folder: writing into a folder with somebody else's files in it is the
    /// one thing an import must not do.
    private static func uniqueFolder(for book: Book, number: Int, avoiding taken: inout Set<String>) -> String {
        let base = BookFolderName.relativePath(for: book, number: number)
        guard taken.contains(base.lowercased()) else {
            taken.insert(base.lowercased())
            return base
        }
        var attempt = 2
        while taken.contains("\(base)-\(attempt)".lowercased()) { attempt += 1 }
        let folder = "\(base)-\(attempt)"
        taken.insert(folder.lowercased())
        return folder
    }
}

/// Byte counts in the words the interface uses.
///
/// One place, because a report that says "1.4 GB" and a status bar that says
/// "1468 MB" about the same number is a bug report waiting to happen.
public enum ByteCount {
    public static func format(_ count: Int64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var value = Double(count)
        var unit = 0
        while value >= 1024, unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        return unit == 0 ? "\(count) B" : String(format: "%.1f %@", value, units[unit])
    }
}
