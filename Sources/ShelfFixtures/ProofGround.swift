import Foundation

/// Where the proof commands of `shelf-tool` may write.
///
/// They exist to measure a library that was made for it, and some of them have
/// no way back: `bulk-edit` replaces descriptions, `unshelve` empties every
/// shelf. Given the path of a library somebody reads from, they did exactly
/// that to it. So each says here which argument it changes, and anywhere but
/// under `~/Library/Caches/Shelf/` that takes `--really`.
public enum ProofGround {
    /// The word that says "yes, this library".
    public static let override = "--really"

    /// The test material's own folder.
    public static var home: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/Shelf", isDirectory: true)
    }

    /// The commands that change the library they are given as their first
    /// argument. `organize` is not one of them: it moves nothing without
    /// `--run`, and `organize-undo` is its way back.
    static let changing: Set<String> = [
        "bulk-edit", "bulk-tag-undo", "edit", "shelve", "unshelve", "set-author", "make-collision",
        "epub-write-fixture", "epub-cover-write-fixture",
    ]

    /// The commands that read the books of one folder and write into another,
    /// with the positions of both.
    static let copying: [String: (source: Int, output: Int)] = [
        "epub-roundtrip": (0, 1), "epub-metadata-patch": (0, 1), "epub-cover-patch": (0, 1),
        "epub-cover-real-size": (1, 2), "epub-file-replace-proof": (0, 1),
    ]

    /// Why a call must not run, or `nil`. `arguments` are the ones after the
    /// command, `--really` included if it was given.
    public static func refusal(_ command: String, _ arguments: [String], home: URL = home) -> String? {
        let paths = arguments.filter { $0 != override }
        if let refusal = copyRefusal(command, paths) { return refusal }

        let changes = changing.contains(command) || (command == "merge" && paths.count > 3)
        guard changes, !arguments.contains(override), let library = paths.first else { return nil }
        guard !isInside(library, home) else { return nil }
        return "\(command) changes the library it is given, and “\(library)” is not under "
            + "~/Library/Caches/Shelf. Nothing was changed. Add \(override) if this library is meant."
    }

    /// The books that are read are never the ones that are written, and what is
    /// written is a proof, so it never lands in a library either.
    private static func copyRefusal(_ command: String, _ paths: [String]) -> String? {
        guard let positions = copying[command], paths.count > positions.output else { return nil }
        let output = resolved(paths[positions.output])
        var sources = [resolved(paths[positions.source])]
        if command == "epub-cover-real-size" {
            sources.append(resolved(paths[0]).deletingLastPathComponent())
        }
        if sources.contains(where: { contains($0, output) }) {
            return "the output folder is the folder the books are read from, or lies inside it. Nothing was written."
        }
        if let library = enclosingLibrary(output) {
            return "the output folder lies in the library “\(library.path)”. Nothing was written."
        }
        return nil
    }

    /// Below `folder`, and not that folder itself.
    private static func isInside(_ path: String, _ folder: URL) -> Bool {
        let inner = resolved(path)
        let outer = resolved(folder.path)
        return inner.path != outer.path && contains(outer, inner)
    }

    private static func contains(_ outer: URL, _ inner: URL) -> Bool {
        // Case is folded, because the volume folds it: `Books` and `books` are
        // one folder. On a volume that does not, this refuses once too often.
        let outer = outer.pathComponents.map { $0.lowercased() }
        return inner.pathComponents.map { $0.lowercased() }.starts(with: outer)
    }

    /// Links followed and `..` taken out, also for a folder that is not there
    /// yet: the part that exists is resolved, the rest is put back on.
    private static func resolved(_ path: String) -> URL {
        var existing = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
        var missing: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path), existing.pathComponents.count > 1 {
            missing.append(existing.lastPathComponent)
            existing.deleteLastPathComponent()
        }
        let real = existing.resolvingSymlinksInPath()
        return missing.reversed().reduce(real) { $0.appendingPathComponent($1) }
    }

    /// Shelf's own library or a Calibre one, whichever folder upwards is first.
    private static func enclosingLibrary(_ folder: URL) -> URL? {
        var folder = folder
        while folder.pathComponents.count > 1 {
            let marks = [".shelf/library.json", "metadata.db"].map { folder.appendingPathComponent($0).path }
            if marks.contains(where: FileManager.default.fileExists) { return folder }
            folder.deleteLastPathComponent()
        }
        return nil
    }
}
