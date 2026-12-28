import Foundation

/// The file a book had before "Write into the Book File" gave it a new one, for
/// as long as it is not in the Trash.
///
/// During the swap it is renamed into a hidden folder beside the book, under
/// its own name — the arrangement `CoverReplacement` uses, for the same two
/// reasons: it keeps the name a person knows it by, and nothing about it says
/// `.part`, so no sweep of Shelf's own leftovers can ever take it. **Nothing
/// here deletes.** An original leaves its folder for the Trash or for its old
/// place, and otherwise stays (ADR 0021, addendum of 28 December 2026).
extension EPUBFileReplacement {
    /// The prefix of that hidden folder.
    public static let asidePrefix = ".shelf-epub-original-"

    /// What Shelf up to 1.3 called a set-aside original: a file with the same
    /// prefix as its own half-written ones. Still recognised, so that an
    /// original an older version left behind is not swept as debris.
    private static let olderAsideSuffix = "-original.part"

    // MARK: Setting aside

    /// Renames the original into a new hidden folder beside it.
    static func setAside(_ url: URL) throws -> URL {
        let holder = url.deletingLastPathComponent().appendingPathComponent(
            "\(asidePrefix)\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: holder, withIntermediateDirectories: false)
        let aside = holder.appendingPathComponent(url.lastPathComponent)
        do {
            try FileManager.default.moveItem(at: url, to: aside)
        } catch {
            rmdir(holder.path)
            throw error
        }
        return aside
    }

    // MARK: Afterwards

    /// Puts back an original whose book lost its file because the process ended
    /// between the two renames of a swap.
    ///
    /// That moment has a signature nothing else has: an original set aside,
    /// *and* a finished new file still under its `.part` name. Only then is
    /// anything moved. An original the Trash merely refused stays where it is,
    /// or a book somebody has since removed would come back on its own.
    ///
    /// `fileName` is what the index says the book's EPUB is called; only needed
    /// for an original an older version set aside, whose name does not say.
    @discardableResult
    public static func restoreStranded(in folder: URL, expecting fileName: String? = nil) -> Bool {
        let names = Self.names(in: folder)
        guard names.contains(where: isPartial) else { return false }

        // The newest one: an older holder may be here because a Trash refused,
        // and what it holds is not what the interrupted swap displaced.
        let holders = names.filter { $0.hasPrefix(asidePrefix) }
            .map { folder.appendingPathComponent($0, isDirectory: true) }
        if let holder = holders.max(by: { modified($0) < modified($1) }) {
            var restored = false
            for name in Self.names(in: holder) {
                let home = folder.appendingPathComponent(name)
                guard !FileManager.default.fileExists(atPath: home.path) else { continue }
                let moved = try? FileManager.default.moveItem(at: holder.appendingPathComponent(name), to: home)
                restored = restored || moved != nil
            }
            rmdir(holder.path)
            return restored
        }

        guard let fileName, let older = names.first(where: { isOlderAside($0) }) else { return false }
        let home = folder.appendingPathComponent(fileName)
        guard !FileManager.default.fileExists(atPath: home.path) else { return false }
        return (try? FileManager.default.moveItem(at: folder.appendingPathComponent(older), to: home)) != nil
    }

    /// The same for a whole library, when it is opened: one `stat` per EPUB, and
    /// a directory listing only for a book whose file is not there.
    @discardableResult
    public static func restoreStranded(root: URL, entries: [LibraryEntry]) -> [UUID] {
        entries.filter { entry in
            let folder = root.appendingPathComponent(entry.folder, isDirectory: true)
            return entry.formats.contains { format in
                format.format == .epub
                    && !FileManager.default.fileExists(atPath: folder.appendingPathComponent(format.fileName).path)
                    && restoreStranded(in: folder, expecting: format.fileName)
            }
        }.map(\.id)
    }

    /// Offers the originals an earlier write had to leave here to the Trash once
    /// more. What it still refuses stays.
    static func disposeOfKeptOriginals(in folder: URL, disposal: FolderDisposal) {
        for name in Self.names(in: folder) {
            let url = folder.appendingPathComponent(name)
            if isOlderAside(name) {
                _ = try? disposal.dispose(url)
            } else if name.hasPrefix(asidePrefix) {
                for original in Self.names(in: url) {
                    _ = try? disposal.dispose(url.appendingPathComponent(original))
                }
                rmdir(url.path)
            }
        }
    }

    /// Removes this folder's half-written *new* EPUBs, if an earlier run left
    /// any — never through the disposal, because the Trash is for what a person
    /// might want back and this was never theirs.
    static func sweepPartials(in folder: URL) {
        for name in Self.names(in: folder) where isPartial(name) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    // MARK: Telling them apart

    private static func isOlderAside(_ name: String) -> Bool {
        name.hasPrefix(partialPrefix) && name.hasSuffix(olderAsideSuffix)
    }

    private static func isPartial(_ name: String) -> Bool {
        name.hasPrefix(partialPrefix) && name.hasSuffix(".part") && !isOlderAside(name)
    }

    private static func names(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    private static func modified(_ url: URL) -> Date {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attributes?[.modificationDate] as? Date ?? .distantPast
    }
}
