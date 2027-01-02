import Foundation

/// Writes an export, and proves every file arrived.
///
/// Copy, verify, then trust, exactly as the import and the transfer do it
/// (ADR 0002): the file goes down under a short random `.part` name, the
/// source is hashed while it is read for the copy, the written file is read
/// back and hashed, and only if the two agree is it renamed into place.
///
/// Two things are its own:
///
/// * **Hard links, where they are possible.** On the same volume a link costs
///   a directory entry and no bytes at all, which turns an archive of a 20 GB
///   library into something somebody will actually run. It is safe here and
///   nowhere else for one reason: **a book file is never written** (CONCEPT
///   §4), so the two names cannot diverge. Across a volume boundary it is a
///   copy, without asking.
/// * **The OPF is rendered, not copied.** The Calibre mapping and the export's
///   own structure both change what it should say.
public struct ExportRunner: Sendable {
    private let makeHasher: HasherFactory
    private let freeSpace: FreeSpaceProbe
    private let disposal: FolderDisposal
    private let saveInterval: TimeInterval

    public init(
        makeHasher: @escaping HasherFactory,
        freeSpace: @escaping FreeSpaceProbe = FileManager.defaultFreeSpaceProbe,
        disposal: FolderDisposal = .trash,
        /// How much work a crash may cost the manifest. Not after every file:
        /// it is written whole, and a large library has thousands of rows.
        saveInterval: TimeInterval = 5
    ) {
        self.makeHasher = makeHasher
        self.freeSpace = freeSpace
        self.disposal = disposal
        self.saveInterval = saveInterval
    }

    public static let partialPrefix = ".shelf-export-"

    public struct Options: Sendable {
        public var destination: URL
        public var plan: ExportPlan
        public var libraryName: String

        public init(destination: URL, plan: ExportPlan, libraryName: String) {
            self.destination = destination
            self.plan = plan
            self.libraryName = libraryName
        }
    }

    public struct Progress: Sendable, Equatable {
        public var filesDone: Int
        public var filesTotal: Int
        public var bytesDone: Int64
        public var bytesTotal: Int64
        public var currentTitle: String

        public init(
            filesDone: Int, filesTotal: Int, bytesDone: Int64, bytesTotal: Int64, currentTitle: String
        ) {
            self.filesDone = filesDone
            self.filesTotal = filesTotal
            self.bytesDone = bytesDone
            self.bytesTotal = bytesTotal
            self.currentTitle = currentTitle
        }

        public var fractionDone: Double { bytesTotal > 0 ? Double(bytesDone) / Double(bytesTotal) : 0 }
    }

    public enum Failure: Error, Equatable {
        case notEnoughSpace(needed: Int64, available: Int64)
        case cannotCreateFolder(String)
        case unsuitableDestination(ExportDestination.Refusal)
    }

    public struct Outcome: Sendable {
        public var report: ExportReport
        public var manifest: ExportManifest
    }

    /// Runs the plan. A file that fails is a line in the report; only a
    /// problem that makes the whole run pointless is thrown.
    public func run(
        _ options: Options,
        manifest existing: ExportManifest = ExportManifest(),
        progress: @Sendable @escaping (Progress) -> Void = { _ in }
    ) async throws -> Outcome {
        let started = Date()
        try checkDestination(for: options)
        let destination = options.destination
        // Whether a link is even possible is a fact about the two volumes,
        // asked once rather than per file.
        let canLink =
            options.plan.options.prefersHardLinks
            && sameVolume(
                options.plan.operations.compactMap(\.source).first, destination)
        try checkSpace(for: options, linking: canLink)

        try makeFolder(destination)
        let folder = ExportDestination(destination)
        // Every old row is kept, whatever options it was written with: the
        // manifest is also the only record of which files here are Shelf's own,
        // and a file it forgets can never be replaced again.
        var rows = existing.byCaselessPath

        var lastSaved = started
        func checkpoint() -> Bool {
            lastSaved = Date()
            let manifest = ExportManifest(
                writtenAt: started, options: options.plan.options,
                entries: rows.values.sorted { $0.path < $1.path })
            return save(manifest, in: folder)
        }

        var written: [ExportReport.Written] = []
        var failures: [ExportReport.Failure] = []
        var occupied = options.plan.occupied.map(\.path)
        var alreadyThere = 0
        // Books with a step that did not work. Their old files stay.
        var unfinished: Set<UUID> = []
        var linked = 0
        var bytes: Int64 = 0
        var done: Int64 = 0
        let work = options.plan.toWrite
        let total = work.reduce(0) { $0 + $1.byteSize }

        for (index, operation) in work.enumerated() {
            if Task.isCancelled { break }
            defer { done += operation.byteSize }
            progress(
                Progress(
                    filesDone: index, filesTotal: work.count, bytesDone: done, bytesTotal: total,
                    currentTitle: operation.title))
            do {
                let key = operation.destinationPath.lowercased()
                let placement = try place(
                    operation, in: folder, previous: rows[key], mayLink: canLink)
                let wasLinked = placement.isHardLink
                rows[key] = .init(
                    path: operation.destinationPath, bookID: operation.bookID,
                    sha256: operation.sha256,
                    // What is really there, because the next run compares it
                    // with what it finds.
                    byteSize: folder.occupant(at: operation.destinationPath).byteSize
                        ?? operation.byteSize,
                    isHardLink: wasLinked, writtenSHA256: placement.digest)
                // A failure here is not the last word: the save at the end is.
                if Date().timeIntervalSince(lastSaved) >= saveInterval { _ = checkpoint() }
                guard placement.wasWritten else {
                    alreadyThere += 1
                    continue
                }
                if wasLinked { linked += 1 } else { bytes += operation.byteSize }
                written.append(
                    .init(
                        title: operation.title, kind: operation.kind, state: operation.state,
                        path: operation.destinationPath, byteSize: operation.byteSize,
                        isHardLink: wasLinked))
            } catch CopyError.occupied {
                unfinished.insert(operation.bookID)
                occupied.append(operation.destinationPath)
            } catch {
                unfinished.insert(operation.bookID)
                failures.append(
                    .init(
                        title: operation.title, path: operation.destinationPath,
                        message: message(for: error)))
            }
        }

        // What this run has written under another name. The old file goes only
        // when every step of its book has worked and the run was not stopped,
        // only while it is byte for byte what was written, and only to the
        // Trash: it may be the last good copy, and if this was wrong
        // somebody has to be able to get it back.
        var removed: [String] = []
        var keptBack: [String] = []
        var notTrashed: [String] = []
        let superseded =
            Task.isCancelled ? [] : options.plan.stale.filter { !unfinished.contains($0.bookID) }
        for entry in superseded {
            let key = entry.path.lowercased()
            let occupant = folder.occupant(at: entry.path)
            guard occupant != .nothing, let url = folder.locate(entry.path) else {
                rows[key] = nil
                continue
            }
            guard occupant == .file(byteSize: entry.byteSize), isAsWritten(url, by: entry) else {
                // Somebody has changed it. It is theirs now.
                keptBack.append(entry.path)
                continue
            }
            do {
                _ = try disposal.dispose(url)
                removed.append(entry.path)
                rows[key] = nil
            } catch {
                notTrashed.append(entry.path)
            }
        }

        // The folder a removed file leaves empty goes too — the same guard as
        // `OrganizeRunner`'s: it must be inside the destination, must not be
        // the destination itself, and must hold nothing at all. Without this a
        // library exported repeatedly grows a book folder per title anybody
        // ever corrected.
        for path in removed {
            var folder = destination.appendingPathComponent(path).deletingLastPathComponent()
            while folder.path != destination.path, folder.path.hasPrefix(destination.path) {
                guard let contents = try? FileManager.default.contentsOfDirectory(atPath: folder.path),
                    contents.isEmpty, (try? FileManager.default.removeItem(at: folder)) != nil
                else { break }
                folder = folder.deletingLastPathComponent()
            }
        }

        var problems: [ExportReport.RecordProblem] = checkpoint() ? [] : [.manifest]
        removePartials(in: destination)

        var report = ExportReport(
            libraryName: options.libraryName,
            destination: destination,
            startedAt: started,
            duration: Date().timeIntervalSince(started),
            written: written,
            unchanged: options.plan.count(of: .unchanged) + alreadyThere,
            skipped: options.plan.skipped,
            failures: failures,
            copiedBytes: bytes,
            hardLinkCount: linked,
            options: options.plan.options,
            removed: removed.sorted(),
            keptBack: keptBack.sorted(),
            occupied: occupied.sorted(),
            notTrashed: notTrashed.sorted(),
            recordProblems: problems)
        if folder.occupant(at: ExportReport.fileName) == .somethingElse
            || (try? report.append(at: destination)) == nil
        {
            problems.append(.report)
            report.recordProblems = problems
        }
        return Outcome(
            report: report,
            manifest: ExportManifest(
                writtenAt: started, options: options.plan.options,
                entries: rows.values.sorted { $0.path < $1.path }))
    }

    /// Whether the manifest is safely at the destination.
    private func save(_ manifest: ExportManifest, in folder: ExportDestination) -> Bool {
        guard folder.occupant(at: ExportManifest.fileName) != .somethingElse else { return false }
        return (try? manifest.write(at: folder.url)) != nil
    }

    // MARK: One file

    private enum Placement {
        case copied(digest: String)
        case linked(digest: String)
        /// The right file was there already, so nothing was written.
        case alreadyThere(isHardLink: Bool, digest: String)

        var wasWritten: Bool {
            if case .alreadyThere = self { return false }
            return true
        }
        var isHardLink: Bool {
            switch self {
            case .copied: return false
            case .linked: return true
            case .alreadyThere(let isHardLink, _): return isHardLink
            }
        }
        /// Of the bytes at the destination.
        var digest: String {
            switch self {
            case .copied(let digest), .linked(let digest), .alreadyThere(_, let digest): return digest
            }
        }
    }

    /// Writes one file, if its place is free or holds this book's own earlier
    /// export. The plan has asked already; this asks again, because the plan
    /// may be minutes old and what is replaced here is gone.
    private func place(
        _ operation: ExportOperation, in folder: ExportDestination,
        previous: ExportManifest.Entry?, mayLink: Bool
    ) throws -> Placement {
        guard let target = folder.locate(operation.destinationPath) else { throw CopyError.occupied }
        var replaces = false
        if folder.occupant(at: operation.destinationPath) != .nothing {
            if let there = try whatIsThere(
                operation, at: target, in: folder, previous: previous, mayLink: mayLink)
            {
                return there
            }
            replaces = true
        }
        try makeFolder(target.deletingLastPathComponent())
        return try write(operation, to: target, replaces: replaces, mayLink: mayLink)
    }

    /// Looks at the file already at the target. `nil` means it is this book's
    /// own and may be replaced; anything that is not Shelf's is thrown.
    private func whatIsThere(
        _ operation: ExportOperation, at target: URL, in folder: ExportDestination,
        previous: ExportManifest.Entry?, mayLink: Bool
    ) throws -> Placement? {
        guard case .file = folder.occupant(at: operation.destinationPath) else {
            throw CopyError.occupied
        }
        if let previous, previous.bookID != operation.bookID { throw CopyError.occupied }
        if let source = operation.source, FileIdentity.of(source) == FileIdentity.of(target) {
            // One file under two names. If it is even one *name*, the target is
            // the library's own file and there is no second copy to fall back on.
            guard !isSameName(source, target) else { throw CopyError.occupied }
            return mayLink
                ? .alreadyThere(isHardLink: true, digest: try linkedDigest(operation, source)) : nil
        }
        // Read, and not judged by its size: what is replaced is gone, and an
        // edit can leave the size as it was.
        let digest = try FileDigest.sha256(of: target, makeHasher: makeHasher, stopsWhenCancelled: false)
        if let previous, previous.contentDigest == digest { return nil }
        // Not what the manifest says. A run that was cut short leaves such
        // files, and then the contents are the very ones to be written;
        // anything else is somebody's own.
        guard try digest == wantedDigest(operation) else { throw CopyError.occupied }
        return .alreadyThere(isHardLink: false, digest: digest)
    }

    private func isAsWritten(_ url: URL, by entry: ExportManifest.Entry) -> Bool {
        guard let written = entry.contentDigest else { return false }
        return (try? FileDigest.sha256(of: url, makeHasher: makeHasher, stopsWhenCancelled: false)) == written
    }

    /// The digest of a file that was linked. The index knows a book's, and
    /// reading every book would cost what the link has just saved; a cover is
    /// small and the index does not know it.
    private func linkedDigest(_ operation: ExportOperation, _ source: URL) throws -> String {
        if operation.kind == .bookFile, !operation.sha256.isEmpty { return operation.sha256 }
        return try FileDigest.sha256(of: source, makeHasher: makeHasher)
    }

    private func isSameName(_ one: URL, _ other: URL) -> Bool {
        one.lastPathComponent.lowercased() == other.lastPathComponent.lowercased()
            && FileIdentity.of(one.deletingLastPathComponent().resolvingSymlinksInPath())
                == FileIdentity.of(other.deletingLastPathComponent().resolvingSymlinksInPath())
    }

    private func wantedDigest(_ operation: ExportOperation) throws -> String {
        guard let source = operation.source else {
            return FileDigest.sha256(
                of: Data((operation.renderedText ?? "").utf8), makeHasher: makeHasher)
        }
        return try FileDigest.sha256(of: source, makeHasher: makeHasher)
    }

    private func write(
        _ operation: ExportOperation, to target: URL, replaces: Bool, mayLink: Bool
    ) throws -> Placement {
        // An OPF has no source: it is the text the *planner* rendered, and
        // carried here rather than rendered again, so that what the manifest
        // recorded the digest of is byte for byte what lands on the disk.
        guard let source = operation.source else {
            let partial = partialURL(beside: target)
            try Data((operation.renderedText ?? "").utf8).write(to: partial, options: .atomic)
            try settle(partial, at: target, replaces: replaces)
            return .copied(digest: try wantedDigest(operation))
        }

        let partial = partialURL(beside: target)
        // A link can fail for reasons a copy will not — a destination that
        // turned out to be another volume after all, a file system with no
        // links. Falling back is better than failing a book over an
        // optimisation.
        if mayLink, (try? FileManager.default.linkItem(at: source, to: partial)) != nil {
            try settle(partial, at: target, replaces: replaces)
            return .linked(digest: try linkedDigest(operation, source))
        }
        // The check before the run counted this file as a link.
        if mayLink, let free = freeSpace(target.deletingLastPathComponent()), free < operation.byteSize {
            throw CopyError.noRoom
        }

        let sourceDigest = try copy(from: source, to: partial)
        let writtenDigest = try FileDigest.sha256(of: partial, makeHasher: makeHasher, fromMedium: true)
        guard sourceDigest == writtenDigest else {
            try? FileManager.default.removeItem(at: partial)
            throw CopyError.checksumMismatch
        }
        try settle(partial, at: target, replaces: replaces)
        return .copied(digest: writtenDigest)
    }

    private func partialURL(beside target: URL) -> URL {
        target.deletingLastPathComponent()
            .appendingPathComponent("\(Self.partialPrefix)\(UUID().uuidString.prefix(8)).part")
    }

    /// Gives a finished file its name.
    ///
    /// An export replaces what it wrote last time, and only that: `replaces`
    /// is true when `whatIsThere` has said the old file is this book's own.
    /// Otherwise the move fails on a file that has turned up since, which is
    /// what it should do.
    private func settle(_ partial: URL, at target: URL, replaces: Bool) throws {
        do {
            if replaces { try FileManager.default.removeItem(at: target) }
            try FileManager.default.moveItem(at: partial, to: target)
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
    }

    private func copy(from source: URL, to destination: URL) throws -> String {
        guard let input = FileHandle(forReadingAtPath: source.path) else { throw CopyError.cannotReadSource }
        defer { try? input.close() }
        guard FileManager.default.createFile(atPath: destination.path, contents: nil),
            let output = FileHandle(forWritingAtPath: destination.path)
        else { throw CopyError.cannotWriteDestination }
        defer { try? output.close() }
        output.bypassCache()

        let hasher = makeHasher()
        var reachedEnd = false
        while !reachedEnd {
            if Task.isCancelled { throw CopyError.cancelled }
            try withAutoreleasePool {
                let chunk = try input.read(upToCount: FileDigest.chunkSize) ?? Data()
                if chunk.isEmpty {
                    reachedEnd = true
                    return
                }
                try output.write(contentsOf: chunk)
                hasher.update(chunk)
            }
        }
        try output.synchronizeToMedium()
        return hasher.finish()
    }

    enum CopyError: Error, Equatable {
        case cannotReadSource
        case cannotWriteDestination
        case checksumMismatch
        case cancelled
        case noRoom
        /// Something the export did not write is lying there.
        case occupied
    }

    private func message(for error: Error) -> String {
        switch error {
        case CopyError.cannotReadSource: return "could not be read out of the library"
        case CopyError.cannotWriteDestination:
            return "could not be written — is there room, and is the folder writable?"
        case CopyError.checksumMismatch:
            return "checksum mismatch — what arrived differs from what left"
        case CopyError.cancelled: return "cancelled"
        case CopyError.noRoom: return "could not be linked, and there is no room for a copy"
        case CopyError.occupied: return "a file this export did not write is already there"
        case Failure.cannotCreateFolder(let name): return "the folder “\(name)” could not be made"
        default: return (error as NSError).localizedDescription
        }
    }

    // MARK: Before the first byte

    private func checkDestination(for options: Options) throws {
        guard let root = options.plan.libraryRoot,
            let refusal = ExportDestination.refusal(for: options.destination, libraryRoot: root)
        else { return }
        throw Failure.unsuitableDestination(refusal)
    }

    private func checkSpace(for options: Options, linking: Bool) throws {
        // A link needs no room, so the question is only about what is copied.
        let needed = options.plan.requiredBytes(linking: linking)
        guard let available = freeSpace(nearestFolder(to: options.destination)) else { return }
        guard available >= needed else {
            throw Failure.notEnoughSpace(needed: needed, available: available)
        }
    }

    /// Whether two paths are on one volume, which is what decides whether a
    /// hard link is even possible. Asked of the file system rather than
    /// guessed from the path: `/Volumes/…` is a good hint and a firmlink is a
    /// counter-example.
    func sameVolume(_ one: URL?, _ other: URL) -> Bool {
        guard let one, let first = FileIdentity.of(one.resolvingSymlinksInPath()),
            let second = FileIdentity.of(nearestFolder(to: other))
        else { return false }
        return first.volume == second.volume
    }

    /// The destination, or the folder it will be made in. Neither a volume nor
    /// its free space can be asked of a folder that does not exist yet.
    private func nearestFolder(to url: URL) -> URL {
        ExportDestination.ancestors(of: url).first ?? url
    }

    private func makeFolder(_ url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw Failure.cannotCreateFolder(url.lastPathComponent)
        }
    }

    /// This runner's own leftovers, one level down and only inside the
    /// destination it was given.
    private func removePartials(in destination: URL) {
        guard let walker = FileManager.default.enumerator(at: destination, includingPropertiesForKeys: nil)
        else { return }
        for case let url as URL in walker {
            let name = url.lastPathComponent
            guard name.hasPrefix(Self.partialPrefix), name.hasSuffix(".part") else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }
}
