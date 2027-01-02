import Foundation

/// Reads a ZIP archive. Reading only – Shelf never writes a book file.
///
/// An EPUB is a ZIP, and so is a CBZ, so this is the gate every format in
/// Sprint 1 goes through. It works off the *central directory* at the end of
/// the file rather than walking local headers from the front: the central
/// directory is the archive's own index, it is what every other tool trusts,
/// and it means a single entry can be pulled out of a 300 MB comic without
/// reading the 299 MB in front of it.
///
/// The decision to have this at all instead of libarchive is in
/// `docs/adr/0003-zip-in-the-core.md`.
public struct ZipReader: Sendable {
    /// One file inside the archive, as the central directory describes it.
    public struct Entry: Equatable, Sendable {
        /// Path inside the archive, with forward slashes, as stored.
        public var path: String
        public var compressedSize: Int
        public var uncompressedSize: Int
        public var method: Method
        /// Where the local header of this entry starts.
        public var localHeaderOffset: Int
        public var crc32: UInt32
        /// General-purpose bit 0 – the entry's bytes are ZIP-encrypted, a
        /// different thing from an EPUB announcing DRM in its own
        /// `META-INF/encryption.xml`. Nothing in Shelf can decrypt one, so a
        /// writer copying entries forward has to refuse rather than carry a
        /// flag it cannot honour.
        public var isEncrypted: Bool
        /// The DOS date and time the central directory records for this
        /// entry, carried as the two raw 16-bit fields rather than decoded –
        /// nothing here reads them, and a writer passing the entry forward
        /// wants exactly these bits back, not a `Date` re-encoded from them.
        public var modTime: UInt16
        public var modDate: UInt16
        /// The name as stored, when it is not UTF-8 and `path` is therefore
        /// only a likeness of it. A writer carrying the entry forward needs
        /// these bytes: the book's own chapters refer to them.
        public var nameBytes: Data?

        /// Whether the entry is a folder marker rather than a file.
        public var isDirectory: Bool { path.hasSuffix("/") }

        /// The name without its folders – enough to sort the pages of a comic.
        public var fileName: String { String(path.split(separator: "/").last ?? "") }
    }

    /// The compression methods Shelf reads. Anything else is reported by
    /// number rather than guessed at.
    public enum Method: Equatable, Sendable {
        case stored
        case deflate
        case unsupported(UInt16)

        init(_ raw: UInt16) {
            switch raw {
            case 0: self = .stored
            case 8: self = .deflate
            default: self = .unsupported(raw)
            }
        }

        /// The method number a header actually carries – the inverse of
        /// `init(_:)`, for a writer passing an entry's own method forward
        /// rather than always writing `0`.
        var rawValue: UInt16 {
            switch self {
            case .stored: return 0
            case .deflate: return 8
            case .unsupported(let raw): return raw
            }
        }
    }

    public enum Failure: Error, Equatable {
        /// No end-of-central-directory record – this is not a ZIP at all.
        case notAZipArchive
        /// A ZIP64 archive. EPUBs are never this large; a comic could be, and
        /// saying so beats reading the wrong offsets.
        case zip64NotSupported
        case malformedDirectory
        case entryNotFound(String)
        case unsupportedMethod(String, UInt16)
        /// The entry decompressed to something other than its stated size, or
        /// its CRC did not match. Either way the bytes cannot be trusted.
        case corruptEntry(String)
        /// Larger than the caller has any use for, so it was not unpacked.
        case tooLarge(String)
        case cannotRead(String)
    }

    /// The archive's own bytes. Held whole because every file Sprint 1 opens is
    /// an EPUB of a few megabytes; the comic formats that could be hundreds
    /// arrive in Sprint 4 and will want a file-handle-backed variant.
    private let bytes: [UInt8]
    public let entries: [Entry]

    public init(data: Data) throws {
        bytes = Array(data)
        entries = try Self.readDirectory(bytes)
    }

    public init(url: URL) throws {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            throw Failure.cannotRead(url.lastPathComponent)
        }
        try self.init(data: data)
    }

    // MARK: Looking things up

    public func entry(at path: String) -> Entry? {
        entries.first { $0.path == path }
    }

    /// Entries that are files, in the archive's own order.
    public var files: [Entry] {
        entries.filter { !$0.isDirectory }
    }

    // MARK: Reading

    /// What a description or a picture may unpack to when Shelf only wants to
    /// look at it. Far beyond any real one, and small enough that a file built
    /// to fill the memory gets nowhere.
    public static let textLimit = 16 * 1024 * 1024
    public static let pictureLimit = 64 * 1024 * 1024

    /// The bytes of one entry, decompressed. `limit` is for a caller that has no
    /// use for more; without one the entry's own size is the end.
    public func data(for entry: Entry, limit: Int? = nil) throws -> Data {
        if let limit, entry.uncompressedSize > limit { throw Failure.tooLarge(entry.path) }
        let payload = try payloadRange(of: entry)
        let compressed = Data(bytes[payload])

        switch entry.method {
        case .stored:
            guard compressed.count == entry.uncompressedSize else { throw Failure.corruptEntry(entry.path) }
            return compressed
        case .deflate:
            do {
                return try Inflate.raw(compressed, expectedSize: entry.uncompressedSize)
            } catch {
                throw Failure.corruptEntry(entry.path)
            }
        case .unsupported(let method):
            throw Failure.unsupportedMethod(entry.path, method)
        }
    }

    public func data(at path: String, limit: Int? = nil) throws -> Data {
        guard let entry = entry(at: path) else { throw Failure.entryNotFound(path) }
        return try data(for: entry, limit: limit)
    }

    /// The bytes of one entry exactly as the archive stores them – never
    /// decompressed. A writer carrying an entry forward unchanged wants
    /// these, not `data(for:)`'s result recompressed a second time: the same
    /// payload location, the same bounds check, but no `Inflate` call and no
    /// method-specific handling, because passing bytes through needs neither.
    public func compressedData(for entry: Entry) throws -> Data {
        Data(bytes[try payloadRange(of: entry)])
    }

    /// Text of one entry, for a caller that is going to write it again: in the
    /// encoding it declares or not at all, and with a declaration that says
    /// UTF-8 (`XMLText`). Reading alone goes through `data(at:)`, where the XML
    /// parser sees to the encoding itself. Here the checksum counts as well:
    /// damage would be written back as if the book said so.
    public func text(at path: String) throws -> String {
        let data = try data(at: path, limit: Self.textLimit)
        guard let entry = entry(at: path), ZipCRC32.of(data) == entry.crc32 else { throw Failure.corruptEntry(path) }
        return try XMLText.decode(data)
    }

    /// Where an entry's compressed bytes sit, read from its *local* header –
    /// the central directory knows the offset of the header, not of the data,
    /// and the two name lengths can differ.
    private func payloadRange(of entry: Entry) throws -> Range<Int> {
        let header = entry.localHeaderOffset
        guard header + 30 <= bytes.count,
            Self.uint32(bytes, header) == 0x0403_4B50
        else { throw Failure.malformedDirectory }

        let nameLength = Int(Self.uint16(bytes, header + 26))
        let extraLength = Int(Self.uint16(bytes, header + 28))
        let start = header + 30 + nameLength + extraLength
        let end = start + entry.compressedSize
        guard start <= bytes.count, end <= bytes.count else { throw Failure.malformedDirectory }
        return start..<end
    }

    // MARK: The central directory

    private static func readDirectory(_ bytes: [UInt8]) throws -> [Entry] {
        let eocd = try endOfCentralDirectory(bytes)
        var offset = eocd.directoryOffset
        var result: [Entry] = []
        result.reserveCapacity(eocd.entryCount)

        for _ in 0..<eocd.entryCount {
            guard offset + 46 <= bytes.count, uint32(bytes, offset) == 0x0201_4B50 else {
                throw Failure.malformedDirectory
            }
            let nameLength = Int(uint16(bytes, offset + 28))
            let extraLength = Int(uint16(bytes, offset + 30))
            let commentLength = Int(uint16(bytes, offset + 32))
            let nameStart = offset + 46
            guard nameStart + nameLength <= bytes.count else { throw Failure.malformedDirectory }

            let compressed = Int(uint32(bytes, offset + 20))
            let uncompressed = Int(uint32(bytes, offset + 24))
            let localOffset = Int(uint32(bytes, offset + 42))
            // 0xFFFFFFFF in any size or offset means the real value is in a
            // ZIP64 extra field. Rather than read half of it, say so.
            guard compressed != 0xFFFF_FFFF, uncompressed != 0xFFFF_FFFF, localOffset != 0xFFFF_FFFF else {
                throw Failure.zip64NotSupported
            }

            // Bit 11 of the flags says the name is UTF-8; without it the
            // standard says CP437, but in practice everything that writes EPUBs
            // writes UTF-8, so UTF-8 is tried first either way.
            let name = Data(bytes[nameStart..<(nameStart + nameLength)])
            let utf8Name = String(data: name, encoding: .utf8)
            result.append(
                Entry(
                    path: utf8Name ?? String(decoding: name, as: UTF8.self),
                    compressedSize: compressed,
                    uncompressedSize: uncompressed,
                    method: Method(uint16(bytes, offset + 10)),
                    localHeaderOffset: localOffset,
                    crc32: uint32(bytes, offset + 16),
                    isEncrypted: uint16(bytes, offset + 8) & 0x0001 != 0,
                    modTime: uint16(bytes, offset + 12),
                    modDate: uint16(bytes, offset + 14),
                    nameBytes: utf8Name == nil ? name : nil))
            offset = nameStart + nameLength + extraLength + commentLength
        }
        return result
    }

    private struct EndOfCentralDirectory {
        var entryCount: Int
        var directoryOffset: Int
    }

    /// Finds the end-of-central-directory record.
    ///
    /// It is at the end of the file, but a trailing comment of up to 64 KB may
    /// follow it, so the only way to find it is to search backwards for its
    /// signature. Searching backwards rather than forwards matters: the four
    /// signature bytes can occur inside compressed data too, and the last
    /// occurrence is the real one.
    private static func endOfCentralDirectory(_ bytes: [UInt8]) throws -> EndOfCentralDirectory {
        let minimum = 22
        guard bytes.count >= minimum else { throw Failure.notAZipArchive }
        let earliest = max(0, bytes.count - minimum - 0xFFFF)

        var index = bytes.count - minimum
        while index >= earliest {
            if uint32(bytes, index) == 0x0605_4B50 {
                let count = Int(uint16(bytes, index + 10))
                let offset = Int(uint32(bytes, index + 16))
                // A ZIP64 archive puts 0xFFFF / 0xFFFFFFFF here and the real
                // numbers in a separate record.
                guard count != 0xFFFF, offset != 0xFFFF_FFFF else { throw Failure.zip64NotSupported }
                guard offset <= bytes.count else { throw Failure.malformedDirectory }
                return EndOfCentralDirectory(entryCount: count, directoryOffset: offset)
            }
            index -= 1
        }
        throw Failure.notAZipArchive
    }

    // MARK: Little-endian reads

    private static func uint16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        guard offset + 2 <= bytes.count else { return 0 }
        return UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func uint32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        guard offset + 4 <= bytes.count else { return 0 }
        return UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
}
