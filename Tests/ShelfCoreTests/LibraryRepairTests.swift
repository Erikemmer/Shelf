import Foundation
import Testing

@testable import ShelfCore

/// A `library.json` that cannot be read used to be a dead end: opening said
/// "not a library, make one", and making one said "there is one already".
@Suite("A damaged library.json is repaired, and only when asked")
struct LibraryRepairTests {
    private static let damage = Data("{ \"name\" : \"Lib\", \"shel".utf8)

    /// A library with one shelf, a second write behind it, and one book folder.
    private static func library(in temporary: TemporaryFolder) throws -> Library {
        let root = try temporary.folder("Lib")
        var (library, descriptor) = try Library.create(at: root)
        descriptor.shelves = [Shelf(name: "Fiction")]
        try library.write(descriptor)
        descriptor.nextBookNumber = 8
        try library.write(descriptor)
        try temporary.folder("Lib/Some Author/A Book (41)")
        return library
    }

    private static func backup(of library: Library) -> URL {
        library.privateFolder.appendingPathComponent("library.json.bak")
    }

    private static func files(in library: Library) throws -> [String: Data] {
        let names = try FileManager.default.contentsOfDirectory(atPath: library.privateFolder.path)
        return names.reduce(into: [:]) { result, name in
            result[name] = (try? Data(contentsOf: library.privateFolder.appendingPathComponent(name))) ?? Data()
        }
    }

    // MARK: Reading

    @Test("an arrangement this version does not know gives the default, not a closed library")
    func unknownViewValues() throws {
        let temporary = try TemporaryFolder()
        let library = try Self.library(in: temporary)
        let text = try String(contentsOf: library.descriptorURL, encoding: .utf8)
        #expect(text.contains("\"grid\""))
        try Data(text.replacingOccurrences(of: "\"grid\"", with: "\"timeline\"").utf8)
            .write(to: library.descriptorURL)

        let read = try library.readDescriptor()
        #expect(read.view.mode == .grid)
        #expect(read.shelves.map(\.name) == ["Fiction"])
    }

    @Test("the version before the last write is kept, and damage never replaces it")
    func previousVersionIsKept() throws {
        let temporary = try TemporaryFolder()
        let library = try Self.library(in: temporary)
        let before = try Data(contentsOf: library.descriptorURL)
        var descriptor = try library.readDescriptor()
        descriptor.nextBookNumber = 9
        try library.write(descriptor)
        #expect(try Data(contentsOf: Self.backup(of: library)) == before)

        try Self.damage.write(to: library.descriptorURL)
        try library.write(descriptor)
        #expect(try Data(contentsOf: Self.backup(of: library)) == before)
    }

    @Test("opening says what is wrong and writes nothing")
    func openingOnlySays() throws {
        let temporary = try TemporaryFolder()
        let library = try Self.library(in: temporary)
        try Self.damage.write(to: library.descriptorURL)
        let before = try Self.files(in: library)

        #expect(throws: Library.Failure.damaged("Lib")) { try Library.open(library.root) }
        #expect(LibraryRepair.hasUsableBackup(library))
        #expect(try Self.files(in: library) == before)
    }

    @Test("a newer library is named as one, even when nothing else in it can be read")
    func newerIsNotDamaged() throws {
        let temporary = try TemporaryFolder()
        let library = try Self.library(in: temporary)
        try Data("{ \"schemaVersion\" : 99, \"shelves\" : \"elsewhere\" }".utf8).write(to: library.descriptorURL)
        let before = try Self.files(in: library)

        let newer = Library.Failure.newerSchema(found: 99, supported: LibraryDescriptor.currentSchemaVersion)
        #expect(throws: newer) { try Library.open(library.root) }
        #expect(throws: newer) { try LibraryRepair.run(on: library) }
        #expect(try Self.files(in: library) == before)
    }

    // MARK: Repairing

    @Test("the repair takes the previous version and keeps the damaged one")
    func repairFromBackup() throws {
        let temporary = try TemporaryFolder()
        let library = try Self.library(in: temporary)
        try Self.damage.write(to: library.descriptorURL)

        #expect(try LibraryRepair.run(on: library) == .restored)
        let (_, descriptor) = try Library.open(library.root)
        #expect(descriptor.shelves.map(\.name) == ["Fiction"])
        // Past the folders that are there: the previous version is older.
        #expect(descriptor.nextBookNumber == 42)
        let kept = try Self.files(in: library).filter { $0.key.hasPrefix("library.json.damaged-") }
        #expect(Array(kept.values) == [Self.damage])
    }

    @Test("without a usable previous version it starts afresh, and a second repair keeps both files")
    func repairWithoutBackup() throws {
        let temporary = try TemporaryFolder()
        let library = try Self.library(in: temporary)
        for damage in [Self.damage, Data("again".utf8)] {
            try Data("no better".utf8).write(to: Self.backup(of: library))
            try damage.write(to: library.descriptorURL)
            #expect(!LibraryRepair.hasUsableBackup(library))
            #expect(try LibraryRepair.run(on: library) == .startedAfresh)
        }
        let (_, descriptor) = try Library.open(library.root)
        #expect(descriptor.name == "Lib")
        #expect(descriptor.nextBookNumber == 42)
        let kept = try Self.files(in: library).filter { $0.key.hasPrefix("library.json.damaged-") }
        #expect(Set(kept.values) == [Self.damage, Data("again".utf8)])
    }

    @Test("a library that can be read is left alone")
    func healthyIsLeftAlone() throws {
        let temporary = try TemporaryFolder()
        let library = try Self.library(in: temporary)
        let before = try Self.files(in: library)
        #expect(try LibraryRepair.run(on: library) == .notNeeded)
        #expect(try Self.files(in: library) == before)
    }
}
