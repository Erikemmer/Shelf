import Foundation

/// Gets a library going again whose `library.json` cannot be read.
///
/// Only ever on request: `Library.open` reports the damage and changes nothing.
/// The books are not touched here, and neither is the index — whoever asks for
/// the repair rebuilds it afterwards, which also brings back every shelf a book
/// stands on (ADR 0008).
public enum LibraryRepair {
    public enum Outcome: Equatable, Sendable {
        /// The file can be read; nothing was written.
        case notNeeded
        /// The version before the last write is in place again.
        case restored
        /// There was none that could be read: a new file with default settings.
        case startedAfresh
    }

    /// Whether a repair would bring back the previous version. The question put
    /// to the person says what is lost otherwise.
    public static func hasUsableBackup(_ library: Library) -> Bool { backup(of: library) != nil }

    /// Keeps the damaged file under a name of its own, then writes a good one.
    ///
    /// Throws what reading the file throws when that is not damage: a library
    /// from a newer Shelf is not to be "repaired" down to this one.
    @discardableResult
    public static func run(on library: Library, now: Date = Date()) throws -> Outcome {
        do {
            _ = try library.readDescriptor()
            return .notNeeded
        } catch Library.Failure.damaged {
            try setAside(library, now: now)
        }

        let previous = backup(of: library)
        var descriptor = previous ?? LibraryDescriptor(name: library.name)
        // Now and not only in the rebuild: a book imported before it must not
        // be given a number whose folder is already there.
        descriptor.nextBookNumber = max(descriptor.nextBookNumber, highestNumber(in: library) + 1)
        try library.write(descriptor)
        return previous == nil ? .startedAfresh : .restored
    }

    private static func backup(of library: Library) -> LibraryDescriptor? {
        guard let data = try? Data(contentsOf: library.backupURL),
            let descriptor = try? LibraryDescriptor.decoder.decode(LibraryDescriptor.self, from: data),
            descriptor.schemaVersion <= LibraryDescriptor.currentSchemaVersion
        else { return nil }
        return descriptor
    }

    /// A copy: until the good file is written, the damaged one stays in place
    /// and the folder stays a library.
    private static func setAside(_ library: Library, now: Date) throws {
        let day = String(ISO8601DateFormatter().string(from: now).prefix(10))
        let name = "\(Library.descriptorFileName).damaged-\(day)"
        let manager = FileManager.default
        var target = library.privateFolder.appendingPathComponent(name)
        var attempt = 2
        while manager.fileExists(atPath: target.path) {
            target = library.privateFolder.appendingPathComponent("\(name)-\(attempt)")
            attempt += 1
        }
        do {
            try manager.copyItem(at: library.descriptorURL, to: target)
        } catch {
            throw Library.Failure.cannotWriteDescriptor(library.name)
        }
    }

    private static func highestNumber(in library: Library) -> Int {
        let manager = FileManager.default
        let authors = (try? manager.contentsOfDirectory(atPath: library.root.path)) ?? []
        var highest = 0
        for author in authors where author != Library.privateFolderName {
            let folder = library.root.appendingPathComponent(author)
            let books = (try? manager.contentsOfDirectory(atPath: folder.path)) ?? []
            highest = max(highest, books.map(IndexRebuilder.number(in:)).max() ?? 0)
        }
        return highest
    }
}
