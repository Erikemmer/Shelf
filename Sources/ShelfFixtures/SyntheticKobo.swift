import Foundation
import GRDB
import ShelfCore

/// A `KoboReader.sqlite` with the columns Shelf reads, for tests and for the
/// proof run.
///
/// **Synthetic, like every fixture here** (CLAUDE.md): no borrowed device
/// database goes into this repository, and one would carry somebody's reading
/// history. What this writes is the shape — the `content`, `Shelf` and
/// `ShelfContent` tables with the columns and the value conventions a real
/// Kobo uses — and nothing else. It is enough to prove the reader works and it
/// is honestly not a real device, which is a thing the proof run has to say.
public struct SyntheticKoboDatabase: Sendable {

    /// One book to write into it.
    public struct Entry: Sendable {
        /// Relative to the volume root, as the file really lies there.
        public var path: String
        public var title: String
        public var author: String
        public var percentRead: Int
        public var status: KoboReadingState.ReadStatus
        public var shelves: [String]
        public var lastReadAt: Date?

        public init(
            path: String, title: String, author: String, percentRead: Int = 0,
            status: KoboReadingState.ReadStatus = .unread, shelves: [String] = [], lastReadAt: Date? = nil
        ) {
            self.path = path
            self.title = title
            self.author = author
            self.percentRead = percentRead
            self.status = status
            self.shelves = shelves
            self.lastReadAt = lastReadAt
        }
    }

    public var entries: [Entry]

    public init(entries: [Entry]) {
        self.entries = entries
    }

    public enum WriteError: Error, CustomStringConvertible {
        case notOurDatabase(String)

        public var description: String {
            switch self {
            case .notOurDatabase(let path):
                return "\(path) was not written by this fixture – a real reader's reading history? Left alone."
            }
        }
    }

    /// Writes the database to `url`, making its folder if it is not there.
    ///
    /// Replaces only an empty file or one it wrote itself. The volume it is
    /// pointed at can be a real reader, whose database holds reading positions
    /// and notes that exist nowhere else.
    public func write(to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: url.path) {
            guard try Self.isReplaceable(url) else { throw WriteError.notOurDatabase(url.path) }
            try FileManager.default.removeItem(at: url)
        }

        let queue = try DatabaseQueue(path: url.path)
        try queue.write { db in
            try db.execute(sql: "PRAGMA application_id = \(Self.applicationID)")
            // The columns Shelf reads, with the names and the underscore
            // prefixes a real device uses. The rest of a real `content` table
            // is another hundred columns, none of which this reads.
            try db.execute(
                sql: """
                    CREATE TABLE content (
                      ContentID TEXT PRIMARY KEY NOT NULL,
                      ContentType INTEGER,
                      MimeType TEXT,
                      Title TEXT,
                      Attribution TEXT,
                      ___PercentRead INTEGER,
                      ReadStatus INTEGER,
                      DateLastRead TEXT,
                      ___FileSize INTEGER
                    )
                    """)
            try db.execute(
                sql: """
                    CREATE TABLE Shelf (
                      Name TEXT PRIMARY KEY NOT NULL, InternalName TEXT, Type TEXT, _IsDeleted BOOLEAN
                    )
                    """)
            try db.execute(
                sql: """
                    CREATE TABLE ShelfContent (
                      ShelfName TEXT NOT NULL, ContentId TEXT NOT NULL, _IsDeleted BOOLEAN,
                      PRIMARY KEY (ShelfName, ContentId)
                    )
                    """)

            var shelvesSeen: Set<String> = []
            for entry in entries {
                let contentID = KoboReadingState.onboardPrefix + entry.path
                try db.execute(
                    sql: """
                        INSERT INTO content
                          (ContentID, ContentType, MimeType, Title, Attribution, ___PercentRead,
                           ReadStatus, DateLastRead, ___FileSize)
                        VALUES (?, 6, 'application/epub+zip', ?, ?, ?, ?, ?, 0)
                        """,
                    arguments: [
                        contentID, entry.title, entry.author, entry.percentRead, entry.status.rawValue,
                        entry.lastReadAt.map(Self.timestamp),
                    ])
                for shelf in entry.shelves {
                    if shelvesSeen.insert(shelf).inserted {
                        try db.execute(
                            sql: "INSERT INTO Shelf (Name, InternalName, Type, _IsDeleted) VALUES (?, ?, 'UserTag', 0)",
                            arguments: [shelf, shelf])
                    }
                    try db.execute(
                        sql: "INSERT INTO ShelfContent (ShelfName, ContentId, _IsDeleted) VALUES (?, ?, 0)",
                        arguments: [shelf, contentID])
                }
            }
        }
        try queue.close()
    }

    /// "SHLF", in the header field SQLite keeps for exactly this question.
    static let applicationID: UInt32 = 0x5348_4C46

    /// Read from the header's bytes rather than through SQLite, which would
    /// touch a file that may be somebody's.
    static func isReplaceable(_ url: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let header = [UInt8](try handle.read(upToCount: 72) ?? Data())
        if header.isEmpty { return true }
        guard header.count == 72 else { return false }
        return header[68..<72].reduce(UInt32(0)) { $0 << 8 | UInt32($1) } == applicationID
    }

    /// The date format a Kobo writes.
    static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        return formatter.string(from: date)
    }
}
