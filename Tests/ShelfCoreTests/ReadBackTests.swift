#if canImport(Darwin)
    import Darwin
    import Foundation
    import Testing

    @testable import ShelfCore

    /// "Read back" has to mean read off the disk. What the Mac has just written
    /// is still in its memory, and a card that lost it would be proved good by
    /// the Mac's own copy.
    ///
    /// Asked of the kernel (`mincore`): how much of the file is in memory after
    /// a run that wrote it and read it back. Darwin only, like the switch itself.
    @Suite("A copy is read back off the disk and not out of memory")
    struct ReadBackTests {
        /// Not a whole number of pages, as no book is.
        private let payload = Data((0..<600_001).map { UInt8(truncatingIfNeeded: $0 &* 31) })

        private func shareInMemory(_ url: URL) throws -> Double {
            let descriptor = open(url.path, O_RDONLY)
            try #require(descriptor >= 0)
            defer { close(descriptor) }
            let length = payload.count
            let map = try #require(mmap(nil, length, PROT_READ, MAP_SHARED, descriptor, 0))
            try #require(map != MAP_FAILED)
            defer { munmap(map, length) }
            let pageSize = Int(getpagesize())
            var pages = [CChar](repeating: 0, count: (length + pageSize - 1) / pageSize)
            try #require(mincore(map, length, &pages) == 0)
            return Double(pages.count { $0 & 1 != 0 }) / Double(pages.count)
        }

        private func entry(_ temporary: TemporaryFolder) throws -> LibraryEntry {
            let book = Book(title: "Dune", authors: ["An Author"])
            try temporary.write("library/f/Dune.epub", data: payload)
            return LibraryEntry(
                book: book, number: 1, folder: "f",
                formats: [
                    BookFormat(
                        bookID: book.id, format: .epub, fileName: "Dune.epub", byteSize: Int64(payload.count),
                        sha256: FileDigest.sha256(of: payload, makeHasher: PortableSHA256Hasher.factory))
                ])
        }

        @Test("a book sent to a device")
        func transfer() async throws {
            let temporary = try TemporaryFolder()
            let volume = try temporary.folder("volume")
            let kobo = ConnectedDevice(
                volume: MountedVolume(url: volume, name: "KOBO"),
                profile: try #require(DeviceProfiles.profile(id: "kobo")))
            let plan = TransferPlanner.plan(
                candidates: [
                    .init(entry: try entry(temporary), folder: temporary.url.appendingPathComponent("library/f"))
                ], device: kobo)
            let outcome = try await TransferRunner(makeHasher: PortableSHA256Hasher.factory)
                .run(.init(device: kobo, plan: plan, manifest: DeviceManifest(deviceID: "kobo")))
            let sent = try #require(outcome.report.sent.first)
            #expect(try shareInMemory(volume.appendingPathComponent(sent.path)) < 0.1)
        }

        @Test("a book exported")
        func export() async throws {
            let temporary = try TemporaryFolder()
            let destination = try temporary.folder("export")
            let plan = ExportPlanner.plan(
                entries: [try entry(temporary)], libraryRoot: temporary.url.appendingPathComponent("library"),
                destination: destination, options: ExportPreset.booksOnly.options,
                manifest: ExportManifest.read(at: destination))
            _ = try await ExportRunner(makeHasher: PortableSHA256Hasher.factory)
                .run(
                    .init(destination: destination, plan: plan, libraryName: "Test"),
                    manifest: ExportManifest.read(at: destination))
            let file = try #require(plan.operations.first { $0.source != nil })
            #expect(try shareInMemory(destination.appendingPathComponent(file.destinationPath)) < 0.1)
        }

        @Test("a book imported")
        func importing() async throws {
            let temporary = try TemporaryFolder()
            let (library, _) = try Library.create(at: try temporary.folder("library"))
            let source = try temporary.write("source/Dune.epub", data: payload)
            let candidate = ImportCandidate(
                source: source, byteSize: Int64(payload.count), format: .epub,
                sha256: FileDigest.sha256(of: payload, makeHasher: PortableSHA256Hasher.factory),
                book: Book(title: "Dune", authors: ["An Author"]))
            let outcome = try await ImportRunner(makeHasher: PortableSHA256Hasher.factory)
                .run(.init(library: library, plan: ImportPlanner.plan(candidates: [candidate]), sourceDescription: "x"))
            let entry = try #require(outcome.entries.first)
            let file = library.root.appendingPathComponent(entry.folder)
                .appendingPathComponent(entry.formats[0].fileName)
            #expect(try shareInMemory(file) < 0.1)
        }
    }
#endif
