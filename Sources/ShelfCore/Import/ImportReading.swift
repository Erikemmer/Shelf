import Foundation

/// Reads the files of an import, one after another, into candidates.
///
/// One type for the window and for `shelf-tool`. Until December 2026 each had
/// its own version of this, and only the tool's asked whether a `metadata.opf`
/// speaks for the file beside it. In the window one stray OPF in a folder of
/// downloads gave every book there the same title and the same identity.
///
/// How a format is read stays with the caller: PDF and CBR need Apple's
/// frameworks, which this package must not import.
public struct ImportReading: Sendable {
    public typealias FileReading = @Sendable (URL, BookFileFormat) -> BookFileReader.Result

    public private(set) var candidates: [ImportCandidate] = []
    /// Files that could not be read. Named in the plan and in the report: a
    /// file that is silently not there looks like one that was imported
    /// (ADR 0002, decision 11).
    public private(set) var leftOut: [SkippedImport] = []

    private let makeHasher: HasherFactory
    private let readFile: FileReading
    /// The book files lying in each folder met so far. Kept, because a folder
    /// of five thousand downloads would otherwise be listed five thousand times.
    private var neighbours: [URL: [URL]] = [:]

    public init(makeHasher: @escaping HasherFactory, readFile: @escaping FileReading) {
        self.makeHasher = makeHasher
        self.readFile = readFile
    }

    /// Reads one file: metadata, cover and digest. A file that is not a book
    /// is passed over; one that is and cannot be read goes into `leftOut`.
    public mutating func add(_ url: URL) {
        // The format comes from the name the *user* sees; everything else from
        // the file the name points at (`FileFacts` follows symlinks).
        guard let format = BookFileFormat.of(url) else { return }
        guard let facts = FileFacts.of(url),
            let digest = try? FileDigest.sha256(of: facts.url, makeHasher: makeHasher)
        else {
            leftOut.append(.init(path: url.path, reason: .unreadable))
            return
        }

        // Never throws: a file that will not parse is still a book named after
        // itself, and what went wrong is in the warnings and so in the report.
        var hasCover = false
        // The cover is read along, because the warnings say when there is none,
        // and let go again: the pool frees it before the next file.
        let read = withAutoreleasePool {
            var read = readFile(facts.url, format)
            hasCover = read.cover != nil
            read.cover = nil
            return read
        }
        let beside = record(beside: facts.url)
        let fromFile = Self.book(from: read, chosenAs: url, readFrom: facts.url)
        candidates.append(
            ImportCandidate(
                source: facts.url, byteSize: facts.byteSize, format: format, sha256: digest,
                book: beside.map { SidecarMetadata.merged($0.parsed, over: fromFile) } ?? fromFile,
                cover: beside?.cover.map(CoverSource.file) ?? (hasCover ? .bookFile : nil),
                drm: read.drm, drmExamined: read.drmExamined, modifiedAt: facts.modifiedAt,
                warnings: read.warnings))
    }

    /// A file behind a symlink is named by the link, and the link's name is the
    /// one the person picked. Only when the file itself said nothing.
    private static func book(from read: BookFileReader.Result, chosenAs url: URL, readFrom file: URL) -> Book {
        guard !read.fromTheFile, file.lastPathComponent != url.lastPathComponent else { return read.book }
        let stem = url.deletingPathExtension().lastPathComponent
        return Book(title: FileNameMetadata.title(from: stem), authors: FileNameMetadata.authors(from: stem))
    }

    /// The OPF that describes this file, and the cover kept with it.
    ///
    /// The cover only together with a believed OPF: that is where somebody who
    /// replaced a bad cover put the better one. A picture in a folder nobody
    /// described is just a picture.
    private mutating func record(beside file: URL) -> (parsed: OPFDocument.Parsed, cover: URL?)? {
        let folder = file.deletingLastPathComponent()
        guard let opf = SidecarMetadata.url(for: file, in: folder, siblings: bookFiles(in: folder)),
            let parsed = SidecarMetadata.read(at: opf)
        else { return nil }
        return (parsed, SidecarMetadata.cover(beside: opf))
    }

    /// Every book file in the folder, not only the ones that were chosen: one
    /// file picked out of a pile is still lying in a pile. A folder that cannot
    /// be listed gives none, and then a shared OPF is not believed.
    private mutating func bookFiles(in folder: URL) -> [URL] {
        if let known = neighbours[folder] { return known }
        let names = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        let books = (names ?? []).filter {
            BookFileFormat.of($0) != nil && !BookFileReader.isAuxiliarySidecarFile($0)
        }
        neighbours[folder] = books
        return books
    }
}
