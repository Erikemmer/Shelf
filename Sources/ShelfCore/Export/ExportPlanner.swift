import Foundation

/// One file an export would write.
public struct ExportOperation: Equatable, Sendable, Identifiable {
    public enum Kind: String, Sendable, CaseIterable {
        /// A book file, copied or linked out of the library.
        case bookFile
        /// `cover.jpg`, copied.
        case cover
        /// `metadata.opf`, rendered fresh — because the Calibre mapping and
        /// the chosen structure can change what it should say.
        case opf

        public var label: String {
            switch self {
            case .bookFile: return "book files"
            case .cover: return "covers"
            case .opf: return "metadata files"
            }
        }
    }

    /// What a second run has to decide about each file.
    public enum State: String, Sendable, CaseIterable {
        case new
        /// The library's copy differs from what the manifest says was written.
        case changed
        /// Already there, at the size it was written with, and the library's copy
        /// has not changed. Nothing is written and nothing is read.
        case unchanged

        public var label: String {
            switch self {
            case .new: return "new"
            case .changed: return "changed"
            case .unchanged: return "unchanged"
            }
        }
    }

    public var bookID: UUID
    public var title: String
    public var kind: Kind
    /// In the library, absolute. `nil` for an OPF, which is rendered rather
    /// than copied.
    public var source: URL?
    /// Relative to the destination folder.
    public var destinationPath: String
    public var byteSize: Int64
    /// The library's digest, which is what decides `state` on the next run.
    public var sha256: String
    public var state: State
    /// For an OPF, the very text that was hashed — so what the manifest
    /// records and what lands on the disk cannot be two different strings.
    /// `nil` for everything that is copied rather than rendered.
    public var renderedText: String?

    public var id: String { destinationPath }

    public init(
        bookID: UUID, title: String, kind: Kind, source: URL?, destinationPath: String,
        byteSize: Int64, sha256: String, state: State, renderedText: String? = nil
    ) {
        self.bookID = bookID
        self.title = title
        self.kind = kind
        self.source = source
        self.destinationPath = destinationPath
        self.byteSize = byteSize
        self.sha256 = sha256
        self.state = state
        self.renderedText = renderedText
    }
}

/// A book that will not be written out, and why.
public struct SkippedExport: Equatable, Sendable, Identifiable {
    public var bookID: UUID
    public var title: String
    public var reason: Reason

    public var id: UUID { bookID }

    public enum Reason: String, Sendable, CaseIterable {
        /// None of its formats was ticked.
        case noChosenFormat
        /// The file the index names is not in the library folder.
        case fileMissing

        public var label: String {
            switch self {
            case .noChosenFormat: return "none of its formats was chosen"
            case .fileMissing: return "the file is not in the library folder"
            }
        }
    }

    public init(bookID: UUID, title: String, reason: Reason) {
        self.bookID = bookID
        self.title = title
        self.reason = reason
    }
}

/// A file that will not be written, because something the export did not write
/// is already lying at its path.
public struct OccupiedExport: Equatable, Sendable, Identifiable {
    public var bookID: UUID
    public var title: String
    /// Relative to the destination folder.
    public var path: String

    public var id: String { path }

    public init(bookID: UUID, title: String, path: String) {
        self.bookID = bookID
        self.title = title
        self.path = path
    }
}

/// The counting protocol: what an export would write, before it writes it.
public struct ExportPlan: Equatable, Sendable {
    /// The same 5 % headroom the import and the transfer use.
    public static let freeSpaceMargin = 1.05

    public var operations: [ExportOperation]
    public var skipped: [SkippedExport]
    /// Paths where somebody else's file is lying. Named, and never written.
    public var occupied: [OccupiedExport]
    /// The library this was planned from, so the runner can refuse to write
    /// into it whoever calls it.
    public var libraryRoot: URL?
    public var options: ExportOptions
    /// Files a previous run of *this* export wrote that this one writes under
    /// another name — a book whose title has changed since.
    ///
    /// They have to go, and the proof run is why. Left in place, the
    /// destination holds the book twice: once under its old name with its old
    /// `metadata.opf`, once under its new. Importing such a folder, the older
    /// copy sorts first, is read first, and wins — so a re-import came back
    /// with titles the library had changed weeks earlier. An export that does
    /// not tidy its own output is not an archive, it is an accumulation.
    ///
    /// Never merely "not in this plan": a book that has been deleted from the
    /// library, or whose file is missing there, has its last good copy here. See
    /// `ExportPlanner.superseded`. The runner adds what only it can know — that
    /// every step of the book has worked — and moves the file to the Trash.
    public var stale: [ExportManifest.Entry]
    /// Set when the destination holds a manifest written with *other* options,
    /// so "unchanged" could not be trusted and everything is being written
    /// again. Named rather than silent: a full rewrite that was expected to be
    /// an increment is exactly the surprise worth a sentence.
    public var optionsChanged: Bool

    public init(
        operations: [ExportOperation] = [], skipped: [SkippedExport] = [],
        occupied: [OccupiedExport] = [], libraryRoot: URL? = nil,
        options: ExportOptions = ExportOptions(), stale: [ExportManifest.Entry] = [],
        optionsChanged: Bool = false
    ) {
        self.operations = operations
        self.skipped = skipped
        self.occupied = occupied
        self.libraryRoot = libraryRoot
        self.options = options
        self.stale = stale
        self.optionsChanged = optionsChanged
    }

    public static let empty = ExportPlan()

    /// Only what actually has to be written.
    public var toWrite: [ExportOperation] { operations.filter { $0.state != .unchanged } }
    public var isEmpty: Bool { toWrite.isEmpty }

    public func count(of state: ExportOperation.State) -> Int {
        operations.count { $0.state == state }
    }

    public func count(of kind: ExportOperation.Kind, state: ExportOperation.State? = nil) -> Int {
        operations.count { $0.kind == kind && (state == nil || $0.state == state) }
    }

    public var bookCount: Int { Set(operations.filter { $0.kind == .bookFile }.map(\.bookID)).count }
    public var bytesToWrite: Int64 { toWrite.reduce(0) { $0 + $1.byteSize } }
    public var requiredBytes: Int64 {
        Int64((Double(bytesToWrite) * Self.freeSpaceMargin).rounded(.up))
    }

    /// The room the run needs. A link needs none; what is rendered has no file
    /// in the library to link to and is always written.
    public func requiredBytes(linking: Bool) -> Int64 {
        guard linking else { return requiredBytes }
        let rendered = toWrite.filter { $0.source == nil }.reduce(0) { $0 + $1.byteSize }
        return Int64((Double(rendered) * Self.freeSpaceMargin).rounded(.up))
    }

    /// "412 books · 37 new · 4 changed · 371 unchanged · 1.2 GB to write".
    public func summary() -> String {
        guard !operations.isEmpty || !occupied.isEmpty else { return "Nothing to export" }
        var parts = ["\(bookCount) book\(bookCount == 1 ? "" : "s")"]
        for state in ExportOperation.State.allCases where count(of: state) > 0 {
            parts.append("\(count(of: state)) \(state.label)")
        }
        if bytesToWrite > 0 { parts.append("\(ByteCount.format(bytesToWrite)) to write") }
        if !stale.isEmpty { parts.append("\(stale.count) no longer wanted") }
        if !occupied.isEmpty { parts.append("\(occupied.count) names already taken") }
        if !skipped.isEmpty { parts.append("\(skipped.count) left out") }
        return parts.joined(separator: " · ")
    }

    public func fits(freeBytes: Int64?) -> Bool {
        guard let freeBytes else { return true }
        return freeBytes >= requiredBytes
    }
}

/// Works out every file an export would write.
///
/// Pure, and for the usual reason: which formats go, what each file is called,
/// whether a second run has anything to do, what an unwritable book is — each
/// of those is a rule that can be wrong, and none of them is about a disk.
public enum ExportPlanner {

    public static func plan(
        entries: [LibraryEntry],
        libraryRoot: URL,
        /// The folder it would go into. It need not exist yet.
        destination: URL,
        options: ExportOptions,
        /// What a previous export left at the destination.
        manifest: ExportManifest = ExportManifest(),
        /// Whether `entries` is the whole library. A selection takes nothing
        /// away, so this has to be said and is not assumed.
        coversWholeLibrary: Bool = false,
        /// Whether a source file is really in the library folder.
        fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) },
        /// The cover in a book's folder, if it has one. Its own closure
        /// because "which of six extensions is it" is a disk question.
        coverFile: (URL) -> URL? = { CoverFile.url(in: $0) },
        /// What already lies at a path in the destination; `nil` asks the disk.
        occupant: ((String) -> ExportDestination.Occupant)? = nil
    ) -> ExportPlan {
        let folderAtDestination = ExportDestination(destination)
        let ownership = Ownership(
            manifest: manifest, occupant: occupant ?? { folderAtDestination.occupant(at: $0) })
        var operations: [ExportOperation] = []
        var occupied: [OccupiedExport] = []
        var skipped: [SkippedExport] = []
        var takenPaths: Set<String> = []

        // A manifest written with other options describes a differently shaped
        // destination, so nothing in it can be believed about this one.
        let optionsChanged = !manifest.isEmpty && manifest.options != options
        let known = optionsChanged ? [:] : manifest.byPath

        func add(_ operation: ExportOperation) {
            guard ownership.mayWrite(operation) else {
                occupied.append(
                    .init(
                        bookID: operation.bookID, title: operation.title,
                        path: operation.destinationPath))
                return
            }
            operations.append(operation)
        }
        func state(_ path: String, _ digest: String) -> ExportOperation.State {
            Self.state(
                of: path, digest: digest, in: known, prefersHardLinks: options.prefersHardLinks,
                occupant: ownership.occupant(path))
        }
        func path(_ folder: String, _ name: String, for book: Book) -> String {
            let isFlat = options.structure == .flat
            return unique(join(folder, name), avoiding: &takenPaths) {
                isFlat && ownership.isHeldByAnotherBook($0, than: book.id)
            }
        }

        for entry in entries.sorted(by: { $0.book.title < $1.book.title }) {
            let book = entry.book
            let folder = libraryRoot.appendingPathComponent(entry.folder, isDirectory: true)
            let chosen = entry.formats.filter { options.includes($0.format) }
            guard !chosen.isEmpty else {
                skipped.append(.init(bookID: book.id, title: book.title, reason: .noChosenFormat))
                continue
            }

            let present = chosen.filter { fileExists(folder.appendingPathComponent($0.fileName)) }
            guard !present.isEmpty else {
                skipped.append(.init(bookID: book.id, title: book.title, reason: .fileMissing))
                continue
            }

            let bookFolder = destinationFolder(for: entry, options: options)
            for format in present.sorted(by: { $0.format < $1.format }) {
                let name = NamePattern.name(
                    for: entry, pattern: options.namePattern, extension: format.format.fileExtension)
                let path = path(bookFolder, name, for: book)
                add(
                    .init(
                        bookID: book.id, title: book.title, kind: .bookFile,
                        source: folder.appendingPathComponent(format.fileName),
                        destinationPath: path, byteSize: format.byteSize, sha256: format.sha256,
                        state: state(path, format.sha256)))
            }

            if options.includesCover, let cover = coverFile(folder) {
                // Named for the book rather than always `cover.jpg`, because a
                // flat export would otherwise have one cover for the whole
                // folder — and in a per-book folder the two names are the same
                // thing to everything that reads one.
                let name =
                    options.structure == .flat
                    ? NamePattern.name(
                        for: entry, pattern: options.namePattern,
                        extension: cover.pathExtension)
                    : "\(CoverFile.baseName).\(cover.pathExtension)"
                let path = path(bookFolder, name, for: book)
                let facts = FileFacts.of(cover)
                add(
                    .init(
                        bookID: book.id, title: book.title, kind: .cover, source: cover,
                        destinationPath: path, byteSize: facts?.byteSize ?? 0,
                        // The cover's digest is not in the index, so "has it
                        // changed" is answered by size and modification date —
                        // the same cheap question `IndexRebuilder` asks before
                        // it re-hashes a book file.
                        sha256: facts.map { "\($0.byteSize)-\(Int($0.modifiedAt.timeIntervalSince1970))" } ?? "",
                        state: state(
                            path, facts.map { "\($0.byteSize)-\(Int($0.modifiedAt.timeIntervalSince1970))" } ?? "")))
            }

            if options.includesOPF {
                let path = path(
                    bookFolder,
                    options.structure == .flat
                        ? NamePattern.name(for: entry, pattern: options.namePattern, extension: "opf")
                        : OPFDocument.fileName,
                    for: book)
                let text = opfText(for: entry, options: options)
                // Portable rather than CryptoKit: the planner is pure core
                // and builds on Linux, and this digest is only ever compared
                // with another one this same code made.
                let digest = FileDigest.sha256(
                    of: Data(text.utf8), makeHasher: PortableSHA256Hasher.factory)
                add(
                    .init(
                        bookID: book.id, title: book.title, kind: .opf, source: nil,
                        destinationPath: path, byteSize: Int64(text.utf8.count), sha256: digest,
                        state: state(path, digest), renderedText: text))
            }
        }

        let stale =
            coversWholeLibrary
            ? superseded(in: manifest, by: operations, exceptFor: Set(occupied.map(\.bookID))) : []

        return ExportPlan(
            operations: operations, skipped: skipped, occupied: occupied, libraryRoot: libraryRoot,
            options: options, stale: stale, optionsChanged: optionsChanged)
    }

    /// The files of an earlier run that this plan replaces under another name.
    ///
    /// Only a file whose book is in the plan, with a new file of the same kind
    /// beside it. So a book that is gone from the library keeps its copy here,
    /// and so does a format that is missing there or was not chosen this time.
    static func superseded(
        in manifest: ExportManifest, by operations: [ExportOperation], exceptFor blocked: Set<UUID>
    ) -> [ExportManifest.Entry] {
        // Without regard to case, because on most disks "emma.epub" *is*
        // "Emma.epub", and taking the old name away would take the new file.
        let wanted = Set(operations.map { $0.destinationPath.lowercased() })
        var written: [UUID: Set<String>] = [:]
        for operation in operations {
            written[operation.bookID, default: []].insert(role(of: operation.destinationPath))
        }
        return manifest.entries
            .filter { entry in
                !wanted.contains(entry.path.lowercased()) && !blocked.contains(entry.bookID)
                    && written[entry.bookID]?.contains(role(of: entry.path)) == true
            }
            .sorted { $0.path < $1.path }
    }

    /// What a file is to its book, read off its name because that is all a
    /// manifest has. Whatever is neither a book nor an OPF is the cover.
    private static func role(of path: String) -> String {
        let url = URL(fileURLWithPath: path)
        if url.pathExtension.lowercased() == "opf" { return ExportOperation.Kind.opf.rawValue }
        return BookFileFormat.of(url)?.rawValue ?? ExportOperation.Kind.cover.rawValue
    }

    /// Whose file lies where at the destination, as far as the manifest knows.
    struct Ownership {
        /// By path without regard to case, like `unique`.
        private let entries: [String: ExportManifest.Entry]
        let occupant: (String) -> ExportDestination.Occupant

        init(
            manifest: ExportManifest, occupant: @escaping (String) -> ExportDestination.Occupant
        ) {
            entries = manifest.byCaselessPath
            self.occupant = occupant
        }

        /// Whether the path is free, or holds this very book's earlier export.
        ///
        /// A file the manifest does not name but that has the right size may be
        /// Shelf's own from a run that was cut short. The runner compares the
        /// contents; the plan does not, because it is made on every keystroke.
        func mayWrite(_ operation: ExportOperation) -> Bool {
            switch occupant(operation.destinationPath) {
            case .nothing: return true
            case .somethingElse: return false
            case .file(let byteSize):
                guard let entry = entries[operation.destinationPath.lowercased()] else {
                    return byteSize == operation.byteSize
                }
                // Another size than was written: somebody has worked on it, and
                // it is theirs now. Unless it is the very size to be written,
                // which a run cut short leaves behind an old row; the runner
                // reads the file and decides.
                return entry.bookID == operation.bookID
                    && (byteSize == entry.byteSize || byteSize == operation.byteSize)
            }
        }

        /// A flat export of a selection must not give this book the name an
        /// earlier run gave to another one.
        func isHeldByAnotherBook(_ path: String, than bookID: UUID) -> Bool {
            guard let entry = entries[path.lowercased()], entry.bookID != bookID else { return false }
            return occupant(path) != .nothing
        }
    }

    /// The OPF text one book gets in the export. Rendered rather than copied,
    /// because the Calibre mapping changes what it should say — and because a
    /// copied OPF would carry a cover path that the export's own structure may
    /// have changed.
    public static func opfText(for entry: LibraryEntry, options: ExportOptions) -> String {
        let book = options.mapsShelvesToTags ? CalibreTagMapping.mapped(entry.book) : entry.book
        return OPFDocument.render(book)
    }

    static func destinationFolder(for entry: LibraryEntry, options: ExportOptions) -> String {
        switch options.structure {
        case .flat: return ""
        case .authorTitle:
            return BookFolderName.relativePath(for: entry.book, number: entry.number)
        }
    }

    static func join(_ folder: String, _ name: String) -> String {
        folder.isEmpty ? name : "\(folder)/\(name)"
    }

    /// Two books can share an author and a title, and a flat export has no
    /// running number to keep them apart — the same problem a device has, and
    /// the same answer: a suffix (`TransferPlanner.uniqueName`).
    ///
    /// Case-insensitively, because the destination may be a FAT card and two
    /// names differing only in case would be one file there.
    static func unique(
        _ path: String, avoiding taken: inout Set<String>,
        isHeld: (String) -> Bool = { _ in false }
    ) -> String {
        guard taken.contains(path.lowercased()) || isHeld(path) else {
            taken.insert(path.lowercased())
            return path
        }
        let ext = (path as NSString).pathExtension
        let stem = ext.isEmpty ? path : String(path.dropLast(ext.count + 1))
        var attempt = 2
        var candidate = path
        repeat {
            candidate = ext.isEmpty ? "\(stem) (\(attempt))" : "\(stem) (\(attempt)).\(ext)"
            attempt += 1
        } while taken.contains(candidate.lowercased()) || isHeld(candidate)
        taken.insert(candidate.lowercased())
        return candidate
    }

    /// A manifest says what was written, not what is still there, so "unchanged"
    /// also asks for the file.
    static func state(
        of path: String, digest: String, in known: [String: ExportManifest.Entry],
        prefersHardLinks: Bool, occupant: ExportDestination.Occupant
    ) -> ExportOperation.State {
        guard let previous = known[path], occupant != .nothing else { return .new }
        // A link where a copy is wanted would pass for a second copy of the
        // bytes and is not one.
        let isRightKind = prefersHardLinks || !previous.isHardLink
        let isIntact = occupant == .file(byteSize: previous.byteSize)
        return previous.sha256 == digest && isIntact && isRightKind ? .unchanged : .changed
    }
}
