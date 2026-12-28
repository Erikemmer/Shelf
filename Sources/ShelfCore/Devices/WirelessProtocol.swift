import Foundation

/// Opcodes for the Calibre Smart Device / Wireless Device protocol used by
/// KOReader's built-in "Connect to Calibre" plugin (`calibre.koplugin`).
public enum WirelessOpcode: Int, Codable, Sendable, Equatable {
    case ok = 0
    case setCalibreDeviceInfo = 1
    case setCalibreDeviceName = 2
    case getDeviceInformation = 3
    case totalSpace = 4
    case freeSpace = 5
    case getBookCount = 6
    case sendBooklists = 7
    case sendBook = 8
    case getInitializationInfo = 9
    case bookDone = 11
    case noop = 12
    case deleteBook = 13
    case getBookFileSegment = 14
    case getBookMetadata = 15
    case sendBookMetadata = 16
    case displayMessage = 17
    case calibreBusy = 18
    case setLibraryInfo = 19
    case error = 20
    case getCollections = 21
    case updateCollections = 22
}

/// Wire framing for the Calibre Smart Device protocol:
/// `<decimal byte length>[<opcode>,<json object>]`.
public enum WirelessFraming {

    public enum DecodeError: Error, Equatable {
        case invalidLengthPrefix
        case invalidFrameStructure
        case frameTooLarge
    }

    public static func encode(opcode: WirelessOpcode, payloadData: Data = Data("{}".utf8)) -> Data {
        var body = Data("[\(opcode.rawValue),".utf8)
        body.append(payloadData)
        body.append(Data("]".utf8))
        var frame = Data("\(body.count)".utf8)
        frame.append(body)
        return frame
    }

    public static func encode<T: Encodable>(opcode: WirelessOpcode, payload: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let payloadData = try encoder.encode(payload)
        return encode(opcode: opcode, payloadData: payloadData)
    }

    /// Attempts to decode one complete frame from the front of `buffer`.
    /// Returns `nil` when more bytes are needed.
    public static func decodeNext(from buffer: inout Data) throws -> (opcode: WirelessOpcode, payloadData: Data)? {
        guard !buffer.isEmpty else { return nil }

        // Read leading ASCII decimal length up to '[' (0x5B).
        var digitsEnd: Int?
        let scanLimit = min(buffer.count, 16)
        for i in 0..<scanLimit {
            let byte = buffer[buffer.startIndex + i]
            if byte == 0x5B {  // '['
                digitsEnd = i
                break
            }
            if byte < 0x30 || byte > 0x39 {
                throw DecodeError.invalidLengthPrefix
            }
        }

        guard let prefixLength = digitsEnd else {
            if buffer.count >= 16 { throw DecodeError.invalidLengthPrefix }
            return nil
        }

        guard prefixLength > 0,
            let lengthString = String(data: buffer.prefix(prefixLength), encoding: .utf8),
            let bodyLength = Int(lengthString),
            bodyLength >= 2
        else {
            throw DecodeError.invalidLengthPrefix
        }
        // Refused before it is waited for: waiting for it is what would fill
        // the memory.
        guard bodyLength <= WirelessLimits.maxFrameBytes else { throw DecodeError.frameTooLarge }

        let totalNeeded = prefixLength + bodyLength
        guard buffer.count >= totalNeeded else { return nil }

        let bodySlice = buffer.subdata(in: (buffer.startIndex + prefixLength)..<(buffer.startIndex + totalNeeded))
        buffer.removeFirst(totalNeeded)

        guard let parsed = try JSONSerialization.jsonObject(with: bodySlice) as? [Any],
            parsed.count >= 2,
            let rawOpcode = parsed[0] as? Int,
            let opcode = WirelessOpcode(rawValue: rawOpcode),
            // Anything else raises an Objective-C exception two lines down,
            // which no `catch` stops: one bad frame would end the app.
            JSONSerialization.isValidJSONObject(parsed[1])
        else {
            throw DecodeError.invalidFrameStructure
        }

        let payloadData = try JSONSerialization.data(withJSONObject: parsed[1], options: [.withoutEscapingSlashes])
        return (opcode, payloadData)
    }
}

/// UDP broadcast discovery constants and reply formatter for KOReader.
public enum WirelessDiscovery {
    /// Standard ports KOReader's `calibre.koplugin` probes with `"hello"`.
    public static let broadcastPorts: [UInt16] = [54982, 48123, 39001, 44044, 59678]
    public static let defaultTCPPort: UInt16 = 9090

    public static func replyData(hostname: String, tcpPort: UInt16) -> Data {
        Data("calibre wireless device client (on \(hostname));9090,\(tcpPort)".utf8)
    }
}

/// One book reported by KOReader during `GET_BOOK_COUNT` / `NOOP` metadata sync.
public struct WirelessBookRecord: Equatable, Sendable {
    public var priKey: Int
    public var lpath: String
    public var uuid: UUID?
    public var title: String?
    public var authors: [String]
    public var byteSize: Int64
    public var lastModified: Date?
    /// Of the device's own copy, once it has been read back. KOReader names no
    /// digest, so `nil` means nobody has looked — never "the same".
    public var sha256: String?

    public init(
        priKey: Int, lpath: String, uuid: UUID? = nil, title: String? = nil,
        authors: [String] = [], byteSize: Int64 = 0, lastModified: Date? = nil, sha256: String? = nil
    ) {
        self.priKey = priKey
        self.lpath = lpath
        self.uuid = uuid
        self.title = title
        self.authors = authors
        self.byteSize = byteSize
        self.lastModified = lastModified
        self.sha256 = sha256
    }
}

/// Matches books reported by KOReader against Shelf's library entries.
public enum WirelessDeviceMatching {

    public static func matchedFiles(
        from records: [WirelessBookRecord], to entries: [LibraryEntry]
    ) -> [DeviceFile] {
        var byID: [UUID: LibraryEntry] = [:]
        var byFileName: [String: UUID] = [:]
        for entry in entries {
            byID[entry.id] = entry
            for format in entry.formats {
                let candidate = DeviceFileName.of(
                    entry.book, format: format.format, pattern: DeviceFileName.defaultPattern)
                byFileName[candidate.lowercased()] = entry.id
                byFileName[format.fileName.lowercased()] = entry.id
            }
        }

        return records.compactMap { record in
            let url = URL(fileURLWithPath: record.lpath)
            // Not a book Shelf knows, exactly as in a listing over USB. Calling
            // it an EPUB made it a target for one.
            guard let format = BookFileFormat.of(url) else { return nil }
            var matchedBookID: UUID?
            var matchedBy: DeviceFile.Match?

            if let uuid = record.uuid, byID[uuid] != nil {
                matchedBookID = uuid
                matchedBy = .manifest
            } else {
                let baseName = (record.lpath as NSString).lastPathComponent.lowercased()
                if let id = byFileName[baseName] {
                    matchedBookID = id
                    matchedBy = .name
                }
            }

            return DeviceFile(
                path: record.lpath,
                format: format,
                byteSize: record.byteSize,
                modifiedAt: record.lastModified ?? Date(),
                bookID: matchedBookID,
                matchedBy: matchedBy
            )
        }
        .sorted { $0.path.localizedCaseInsensitiveCompare($1.path) == .orderedAscending }
    }

    /// What is known to be on the device: only files whose bytes were read off
    /// it. The library's digest says nothing about them.
    public static func manifest(
        for files: [DeviceFile], records: [WirelessBookRecord], entries: [LibraryEntry]
    ) -> DeviceManifest {
        let digests = Dictionary(
            records.compactMap { record in record.sha256.map { (record.lpath, $0) } },
            uniquingKeysWith: { _, last in last })
        let byID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var manifest = DeviceManifest(deviceID: DeviceProfile.koreaderWireless.id)
        for file in files {
            guard let digest = digests[file.path], !digest.isEmpty, let id = file.bookID, let entry = byID[id]
            else { continue }
            manifest.record(
                .init(
                    path: file.path, bookID: id, title: entry.book.title,
                    author: entry.book.authors.joined(separator: ", "), format: file.format,
                    byteSize: file.byteSize, sha256: digest, sentAt: file.modifiedAt))
        }
        return manifest
    }
}

/// Typed JSON payloads exchanged with KOReader during handshake & transfer.
public enum WirelessPayloads {

    public struct InitRequest: Encodable, Sendable {
        public var serverProtocolVersion: Int = 1
        public var validExtensions: [String] = ["epub", "kepub", "pdf", "cbz", "cbr", "mobi", "azw3"]
        public var passwordChallenge: String = ""
        public var currentLibraryName: String
        public var currentLibraryUUID: String
        public var calibreVersion: [Int] = [7, 0, 0]
        public var canSupportUpdateBooks: Bool = true
        public var canSupportLpathChanges: Bool = true
        public var pubdateFormat: String = "yyyy-MM-dd"
        public var timestampFormat: String = "yyyy-MM-dd"
        public var lastModifiedFormat: String = "yyyy-MM-dd"

        public init(libraryName: String, libraryUUID: String) {
            self.currentLibraryName = libraryName
            self.currentLibraryUUID = libraryUUID
        }

        /// The names are KOReader's, not this project's.
        enum CodingKeys: String, CodingKey {
            case serverProtocolVersion, validExtensions, passwordChallenge
            case currentLibraryName, currentLibraryUUID
            case calibreVersion = "calibre_version"
            case canSupportUpdateBooks, canSupportLpathChanges
            case pubdateFormat, timestampFormat, lastModifiedFormat
        }
    }

    public struct InitResponse: Decodable, Sendable {
        public var appName: String?
        public var deviceKind: String?
        public var deviceName: String?
        public var versionOK: Bool?
        public var maxBookContentPacketLen: Int?
    }

    public struct FreeSpaceResponse: Decodable, Sendable {
        public var freeSpaceOnDevice: Int64?

        enum CodingKeys: String, CodingKey {
            case freeSpaceOnDevice = "free_space_on_device"
        }
    }

    public struct BookCountResponse: Decodable, Sendable {
        public var count: Int?
    }

    public struct BookIDResponse: Decodable, Sendable {
        public var priKey: Int
        public var uuid: String?
        public var lpath: String
        public var lastModified: String?

        enum CodingKeys: String, CodingKey {
            case priKey, uuid, lpath
            case lastModified = "last_modified"
        }
    }

    public struct BookMetadataRequest: Encodable, Sendable {
        public var title: String
        public var authors: [String]
        public var uuid: String
        public var lpath: String
        public var size: Int64
        public var tags: [String]
        public var series: String?
        public var seriesIndex: Double?
        public var publisher: String?
        public var comments: String?
        public var languages: [String]

        public init(entry: LibraryEntry, lpath: String, size: Int64) {
            self.title = entry.book.title
            self.authors = entry.book.authors
            self.uuid = entry.id.uuidString.lowercased()
            self.lpath = lpath
            self.size = size
            self.tags = entry.book.tags
            self.series = entry.book.series?.name
            self.seriesIndex = entry.book.series?.index
            self.publisher = entry.book.publisher
            self.comments = entry.book.description
            self.languages = entry.book.language.map { [$0] } ?? []
        }

        enum CodingKeys: String, CodingKey {
            case title, authors, uuid, lpath, size, tags, series
            case seriesIndex = "series_index"
            case publisher, comments, languages
        }
    }

    public struct SendBookRequest: Encodable, Sendable {
        public var lpath: String
        public var length: Int64
        public var thisBook: Int
        public var totalBooks: Int
        public var metadata: BookMetadataRequest
        public var willStreamBinary: Bool = true
        public var canSupportLpathChanges: Bool = true

        public init(
            lpath: String, length: Int64, thisBook: Int, totalBooks: Int,
            metadata: BookMetadataRequest
        ) {
            self.lpath = lpath
            self.length = length
            self.thisBook = thisBook
            self.totalBooks = totalBooks
            self.metadata = metadata
        }
    }

    public struct DeleteBookRequest: Encodable, Sendable {
        public var lpaths: [String]
        public init(lpaths: [String]) { self.lpaths = lpaths }
    }

    /// Asks for a file back. KOReader reads only `lpath` and always sends the
    /// whole file; the rest is what Calibre sends and older versions expect.
    public struct FileSegmentRequest: Encodable, Sendable {
        public var lpath: String
        public var position = 0
        public var thisBook = 0
        public var totalBooks = 1
        public var canStream = true
        public var canStreamBinary = true
        public init(lpath: String) { self.lpath = lpath }
    }

    public struct FileSegmentResponse: Decodable, Sendable {
        public var fileLength: Int64?
    }

    public struct SetLibraryInfoRequest: Encodable, Sendable {
        public var libraryName: String
        public var libraryUuid: String
        public init(libraryName: String = "Shelf", libraryUuid: String = "shelf-library") {
            self.libraryName = libraryName
            self.libraryUuid = libraryUuid
        }
    }

    public struct EjectNoopRequest: Encodable, Sendable {
        public var ejecting: Bool = true
        public init() {}
    }

    public static let fallbackHostName = "Mac"
    public static let fallbackDeviceName = "KOReader"
    public static let wirelessLabel = "WLAN"
    public static let fallbackRefusalMessage = "The device did not accept the file."
}

extension DeviceProfile {
    /// Virtual wireless profile for KOReader connected over Wi-Fi.
    /// Prefers `.epub` first so Shelf sends the cover-patched EPUBs natively.
    public static let koreaderWireless = DeviceProfile(
        id: "koreader",
        name: "KOReader",
        markers: [],
        volumeNames: [],
        booksFolder: "",
        formats: [.epub, .kepub, .pdf, .cbz, .cbr, .mobi, .azw3],
        preferredFormats: [.epub, .kepub, .pdf, .cbz, .cbr, .mobi, .azw3],
        fileNamePattern: DeviceFileName.defaultPattern,
        readBack: .fileList,
        note: nil
    )
}
