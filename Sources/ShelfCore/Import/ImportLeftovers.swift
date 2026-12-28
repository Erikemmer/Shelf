import Foundation

/// What an import can leave behind when it does not end the way it should: half
/// a copy under a name of Shelf's own, and a folder made for a book that never
/// arrived.
struct ImportLeftovers {
    let library: Library

    /// There while an import runs. Still there at the start of the next one, it
    /// says that Shelf was killed in the middle – the only case in which the
    /// whole library is worth looking through.
    private var marker: URL { library.privateFolder.appendingPathComponent("import-running") }

    func markRunning() { try? Data().write(to: marker) }
    func markFinished() { try? FileManager.default.removeItem(at: marker) }

    func clearAfterKilledRun() {
        guard FileManager.default.fileExists(atPath: marker.path) else { return }
        var folders: Set<String> = []
        for author in subfolders(of: library.root) {
            for book in subfolders(of: library.root.appendingPathComponent(author)) {
                folders.insert("\(author)/\(book)")
            }
        }
        removePartials(in: folders)
    }

    /// Leftovers from a cancelled or failed run. They are never books, so
    /// they go; the books they would have become are simply not in the
    /// index.
    ///
    /// Only `folders` — the ones *this run* wrote into — are looked at, not
    /// the whole library: `copyAndVerify`'s own `partial` path is always
    /// next to the file it stands in for, so a folder this run never
    /// touched cannot hold one of its partials. A recursive walk of the
    /// whole library used to run here regardless, which cost about 0.7 s
    /// against an ~8 000-folder library measured empty of anything to
    /// remove — real time added to the wait Sprint 13, Teil A/B/C found a
    /// quit can already spend up to about twenty seconds inside, for work
    /// that could only ever find something in a folder already on this
    /// list.
    func removePartials(in folders: Set<String>) {
        for folder in folders where !folder.isEmpty {
            let url = library.root.appendingPathComponent(folder, isDirectory: true)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
            for name in names where name.hasPrefix(ImportRunner.partialPrefix) && name.hasSuffix(".part") {
                try? FileManager.default.removeItem(at: url.appendingPathComponent(name))
            }
            removeIfEmpty(url)
            removeIfEmpty(url.deletingLastPathComponent())
        }
    }

    /// `rmdir` refuses a folder with anything in it, which is the whole point:
    /// no look first, and nothing that could arrive in between.
    private func removeIfEmpty(_ folder: URL) {
        guard folder.standardizedFileURL.path != library.root.standardizedFileURL.path else { return }
        rmdir(folder.path)
    }

    private func subfolders(of folder: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { name in
            guard !name.hasPrefix(".") else { return false }
            var isFolder: ObjCBool = false
            let path = folder.appendingPathComponent(name).path
            return FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) && isFolder.boolValue
        }
    }
}
