import Foundation
import Testing

@testable import ShelfCore

@Suite("KOReader wireless protocol")
struct WirelessProtocolTests {

    @Test("frames encode with length prefix and round-trip cleanly")
    func framingRoundTrip() throws {
        let req = WirelessPayloads.InitRequest(libraryName: "Shelf", libraryUUID: "lib-1")
        let encoded = try WirelessFraming.encode(opcode: .getInitializationInfo, payload: req)

        var buffer = encoded
        let decoded = try WirelessFraming.decodeNext(from: &buffer)
        #expect(decoded?.opcode == .getInitializationInfo)
        #expect(buffer.isEmpty)

        var pingBuffer = try WirelessFraming.encode(opcode: .noop, payload: ["ping": "pong"])
        let pingFrame = try WirelessFraming.decodeNext(from: &pingBuffer)
        let payload = try JSONDecoder().decode([String: String].self, from: try #require(pingFrame?.payloadData))
        #expect(payload["ping"] == "pong")
    }

    @Test("partial frame waits for remaining bytes before decoding")
    func partialFrame() throws {
        let full = WirelessFraming.encode(opcode: .freeSpace)
        var partial = full.prefix(full.count - 2)
        #expect(try WirelessFraming.decodeNext(from: &partial) == nil)
        #expect(partial.count == full.count - 2)

        partial.append(full.suffix(2))
        let decoded = try WirelessFraming.decodeNext(from: &partial)
        #expect(decoded?.opcode == .freeSpace)
        #expect(partial.isEmpty)
    }

    /// KOReader reads these names off the wire, so renaming a Swift property
    /// must never rename them. It iterates `calibre_version` without checking
    /// that it is there, and a missing one is a Lua error on the device.
    @Test("the field names on the wire are KOReader's own")
    func wireNames() throws {
        func keys(_ value: some Encodable) throws -> Set<String> {
            let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
            return Set(try #require(object as? [String: Any]).keys)
        }
        let request = WirelessPayloads.InitRequest(libraryName: "Shelf", libraryUUID: "lib-1")
        #expect(try keys(request).isSuperset(of: ["calibre_version", "passwordChallenge", "validExtensions"]))

        let book = Book(
            id: UUID(), title: "Dune", authors: ["Frank Herbert"], series: SeriesRef(name: "Dune", index: 1))
        let entry = LibraryEntry(book: book, number: 1, folder: "Herbert, Frank/Dune (1)", formats: [])
        let metadata = WirelessPayloads.BookMetadataRequest(entry: entry, lpath: "Dune.epub", size: 1)
        #expect(try keys(metadata).isSuperset(of: ["series", "series_index", "lpath", "size", "uuid"]))

        let free = try JSONDecoder().decode(
            WirelessPayloads.FreeSpaceResponse.self, from: Data(#"{"free_space_on_device":42}"#.utf8))
        #expect(free.freeSpaceOnDevice == 42)
    }

    @Test("a frame that claims to be enormous is refused instead of waited for")
    func enormousFrame() {
        var buffer = Data("99999999999[0,{".utf8)
        #expect(throws: WirelessFraming.DecodeError.frameTooLarge) {
            _ = try WirelessFraming.decodeNext(from: &buffer)
        }
    }

    /// `JSONSerialization.data(withJSONObject:)` raises an Objective-C
    /// exception for a bare number, which no Swift `catch` can stop: one frame
    /// like this from the network ended the app.
    @Test("a payload that is not an object is an error, not a crash")
    func scalarPayload() {
        var buffer = Data("5[0,7]".utf8)
        #expect(throws: WirelessFraming.DecodeError.invalidFrameStructure) {
            _ = try WirelessFraming.decodeNext(from: &buffer)
        }
    }

    @Test("discovery reply matches Calibre wireless format")
    func discoveryReply() {
        let reply = String(data: WirelessDiscovery.replyData(hostname: "MacBook", tcpPort: 9090), encoding: .utf8)
        #expect(reply == "calibre wireless device client (on MacBook);9090,9090")
    }

    @Test("wireless records match library books by UUID or filename")
    func matching() {
        let id1 = UUID()
        let id2 = UUID()
        let entry1 = LibraryEntry(
            book: Book(id: id1, title: "Dune", authors: ["Frank Herbert"]),
            number: 1,
            folder: "Herbert, Frank/Dune (1)",
            formats: [BookFormat(bookID: id1, format: .epub, fileName: "Dune.epub", byteSize: 1000, sha256: "abc")])
        let entry2 = LibraryEntry(
            book: Book(id: id2, title: "Piranesi", authors: ["Susanna Clarke"]),
            number: 2,
            folder: "Clarke, Susanna/Piranesi (2)",
            formats: [BookFormat(bookID: id2, format: .epub, fileName: "Piranesi.epub", byteSize: 2000, sha256: "def")])

        let expectedName = DeviceFileName.of(
            entry2.book, format: .epub, pattern: DeviceFileName.defaultPattern)
        let records = [
            WirelessBookRecord(priKey: 1, lpath: "Anything/Custom.epub", uuid: id1, byteSize: 1000),
            WirelessBookRecord(priKey: 2, lpath: "Susanna Clarke/\(expectedName)", uuid: nil, byteSize: 2000),
        ]

        let matched = WirelessDeviceMatching.matchedFiles(from: records, to: [entry1, entry2])
        #expect(matched.count == 2)
        #expect(matched.first(where: { $0.bookID == id1 })?.matchedBy == .manifest)
        #expect(matched.first(where: { $0.bookID == id2 })?.matchedBy == .name)
    }
}
