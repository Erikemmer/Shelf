import Foundation
import ShelfCore
import ShelfFixtures

/// What several commands share.
extension Commands {

    // MARK: Helpers

    /// Reads one file into a candidate: metadata, cover and digest.
    static func readCandidate(_ url: URL, among all: [URL] = []) throws -> ImportCandidate? {
        // `FileFacts` follows symlinks; `attributesOfItem` does not, and the
        // difference is a book imported with a size of eighty bytes.
        guard let format = BookFileFormat.of(url), let facts = FileFacts.of(url) else { return nil }
        let digest = try FileDigest.sha256(of: facts.url, makeHasher: PortableSHA256Hasher.factory)

        // One call for every format. This tool has no app layer, so PDF and
        // CBR come back as their file names with a warning saying why — which
        // is honest, and is what `BookFileReader` says of them.
        let read = BookFileReader.read(url: facts.url, format: format)

        // A `metadata.opf` beside the book outranks the book's own metadata:
        // it is the library's record, where the rating, the read status, the
        // tags and the shelves live (`SidecarMetadata`).
        let folder = url.deletingLastPathComponent()
        let siblings = all.filter { $0.deletingLastPathComponent() == folder }
        var book = read.book
        if let sidecar = SidecarMetadata.url(for: url, in: folder, siblings: siblings),
            let parsed = SidecarMetadata.read(at: sidecar)
        {
            book = SidecarMetadata.merged(parsed, over: read.book)
        }

        return ImportCandidate(
            source: facts.url, byteSize: facts.byteSize, format: format, sha256: digest, book: book,
            cover: read.cover, coverName: read.coverName, drm: read.drm, drmExamined: read.drmExamined,
            modifiedAt: facts.modifiedAt, warnings: read.warnings)
    }

    /// Every book file under a folder, however deep.
    ///
    /// Its own function, not a loop at the call site: `FileDirectoryEnumerator`
    /// cannot be iterated from an `async` context, and `nextObject()` in a
    /// plain function is the way round it that does not spawn anything.
    static func bookFiles(under source: URL) -> [URL] {
        guard
            let walker = FileManager.default.enumerator(
                at: source, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])
        else { return [] }
        var files: [URL] = []
        while let next = walker.nextObject() as? URL {
            guard BookFileFormat.of(next) != nil,
                !BookFileReader.isAuxiliarySidecarFile(next)
            else { continue }
            files.append(next)
        }
        return files.sorted { $0.path < $1.path }
    }

    /// Makes sure every shelf path the incoming books name exists, in
    /// `library.json` and in the index, **before** a book is saved.
    ///
    /// The shape of the shelves lives in `library.json` and membership lives
    /// in each book (ADR 0008), so a library receiving books that remember
    /// shelves it has never heard of has to be told about them first. The
    /// rebuild does exactly this, for exactly this reason.
    static func registerShelves(
        named paths: Set<String>, in library: Library, descriptor: LibraryDescriptor,
        index: LibraryIndex
    ) async throws -> LibraryDescriptor {
        guard !paths.isEmpty else { return descriptor }
        var tree = descriptor.shelfTree
        for path in paths.sorted() { _ = tree.ensure(path: path) }
        var updated = descriptor
        updated.shelves = tree.shelves
        try library.write(updated)
        try await index.saveShelves(updated.shelves)
        print("shelves registered before the books: \(updated.shelves.count)")
        return updated
    }

    static func openOrCreate(_ url: URL) throws -> (Library, LibraryDescriptor) {
        if Library.isLibrary(url) { return try Library.open(url) }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return try Library.create(at: url)
    }

    static func existingFolders(_ library: Library) -> Set<String> {
        let manager = FileManager.default
        guard let authors = try? manager.contentsOfDirectory(atPath: library.root.path) else { return [] }
        var result: Set<String> = []
        for author in authors where author != Library.privateFolderName {
            let authorURL = library.root.appendingPathComponent(author)
            guard authorURL.hasDirectoryPath,
                let books = try? manager.contentsOfDirectory(atPath: authorURL.path)
            else { continue }
            for book in books { result.insert("\(author)/\(book)") }
        }
        return result
    }

    static func formatsByBook(_ index: LibraryIndex) async throws -> [UUID: Set<BookFileFormat>] {
        var result: [UUID: Set<BookFileFormat>] = [:]
        for entry in try await index.allEntries() {
            result[entry.id] = Set(entry.formats.map(\.format))
        }
        return result
    }

    /// Where every book the library already holds lives, so a second import
    /// puts a new format in the folder the book already has rather than being
    /// handed an empty path (ADR 0002, decision 8).
    static func foldersByBook(_ index: LibraryIndex) async throws -> [UUID: String] {
        var result: [UUID: String] = [:]
        for entry in try await index.allEntries() {
            result[entry.id] = entry.folder
        }
        return result
    }

    static func knownDigests(_ index: LibraryIndex) async throws -> [String: String] {
        var result: [String: String] = [:]
        for entry in try await index.allEntries() {
            for format in entry.formats {
                let key = IndexRebuilder.digestKey(
                    folder: entry.folder, fileName: format.fileName, byteSize: format.byteSize,
                    modifiedAt: format.modifiedAt)
                result[key] = format.sha256
            }
        }
        return result
    }
}
