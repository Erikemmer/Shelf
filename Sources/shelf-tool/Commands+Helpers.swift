import Foundation
import ShelfCore
import ShelfFixtures

/// What several commands share.
extension Commands {

    // MARK: Helpers

    /// Reads files the way the window does. This tool has no app layer, so PDF
    /// and CBR come back as their file names with a warning saying why.
    static func reading() -> ImportReading {
        ImportReading(
            makeHasher: PortableSHA256Hasher.factory,
            readFile: { BookFileReader.read(url: $0, format: $1) })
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
