import Foundation

/// Opening a library's index when the index may be damaged or gone.
///
/// The index is a cache and may be lost at any time (ADR 0001). For that to be
/// true of the *app*, a library must open without a usable one: a damaged file
/// is put aside and an empty index takes its place, and whoever opens the
/// library is told that the folders have to be read again.
public enum IndexOpening {
    public struct Opened: Sendable {
        public let index: LibraryIndex
        /// Where the damaged index went, when there was one. Never deleted: it
        /// is a cache, and it is still somebody's file.
        public let setAside: URL?
        /// The index knows no book and the folders hold some.
        public let needsRebuild: Bool
    }

    /// Only *damage* is put aside. An index that cannot be opened for another
    /// reason — a read-only disk, a missing permission — is probably fine, and
    /// that failure is thrown on.
    public static func open(_ library: Library) async throws -> Opened {
        var setAside: URL?
        let index: LibraryIndex
        do {
            index = try LibraryIndex(library: library)
        } catch LibraryIndex.Failure.damaged {
            setAside = try putAside(library)
            index = try LibraryIndex(library: library)
        }
        let isEmpty = try await index.count() == 0
        return Opened(index: index, setAside: setAside, needsRebuild: isEmpty && holdsBooks(library))
    }

    /// Renames the database and the two files SQLite keeps beside it, which
    /// belong together: a new database must not find the old one's log.
    private static func putAside(_ library: Library) throws -> URL {
        let manager = FileManager.default
        let base =
            Library.indexFileName + OPFDocument.damagedMarker + String(OPFDate.render(Date()).prefix(10))
        var name = base
        var suffix = 2
        while manager.fileExists(atPath: library.privateFolder.appendingPathComponent(name).path) {
            name = "\(base)-\(suffix)"
            suffix += 1
        }
        for part in ["-wal", "-shm", ""] {
            let old = library.privateFolder.appendingPathComponent(Library.indexFileName + part)
            guard manager.fileExists(atPath: old.path) else { continue }
            try manager.moveItem(at: old, to: library.privateFolder.appendingPathComponent(name + part))
        }
        return library.privateFolder.appendingPathComponent(name)
    }

    /// Whether any folder two levels down holds a book file. Stops at the first.
    private static func holdsBooks(_ library: Library) -> Bool {
        let manager = FileManager.default
        func folders(in url: URL) -> [URL] {
            let found = try? manager.contentsOfDirectory(
                at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [])
            return (found ?? []).filter(\.hasDirectoryPath)
        }
        return folders(in: library.root).contains { author in
            guard author.lastPathComponent != Library.privateFolderName else { return false }
            return folders(in: author).contains { book in
                let names = (try? manager.contentsOfDirectory(atPath: book.path)) ?? []
                return names.contains {
                    BookFileFormat.from(fileExtension: ($0 as NSString).pathExtension) != nil
                }
            }
        }
    }
}

extension IndexRebuilder {
    /// Writes what a walk found: the index first, in one transaction, then
    /// `library.json`. When the index refuses, neither has changed.
    ///
    /// The library and its descriptor are handed in rather than looked up, so
    /// that a window which has moved on to another library cannot mix the two.
    /// `library.json` is read again before it is written, because the window
    /// may have saved something in it — a column width, a device — while the
    /// folders were being read; `descriptor` stands in when it cannot be read.
    ///
    /// **On the caller's actor**, so that nothing of the caller's runs between
    /// that reading and that writing.
    ///
    /// A shelf path that a book names and `library.json` has lost — a backup
    /// restored without its `.shelf` folder — is created rather than dropped:
    /// the book said where it stands, and the folder is the truth (ADR 0008).
    public static func store(
        _ result: Result, in library: Library, descriptor: LibraryDescriptor, index: LibraryIndex,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> LibraryDescriptor {
        var tree = descriptor.shelfTree
        for path in result.shelfPathsSeen.sorted() { _ = tree.ensure(path: path) }
        try await index.replaceAll(
            with: result.entries, shelves: tree.shelves, customColumns: descriptor.customColumns,
            authorSortOverrides: descriptor.authorSortOverrides)

        var stored = (try? library.readDescriptor()) ?? descriptor
        stored.shelves = tree.shelves
        stored.nextBookNumber = max(stored.nextBookNumber, result.highestNumber + 1)
        try library.write(stored)
        return stored
    }
}
