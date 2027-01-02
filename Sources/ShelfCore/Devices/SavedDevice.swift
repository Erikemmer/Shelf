import Foundation

/// A user-defined reader profile persisted in `library.json` with a curated
/// selection of library books to keep in sync with the device (e.g. a Kindle
/// running KOReader over the Calibre wireless protocol).
public struct SavedDevice: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    /// Ordered, deduplicated list of library book IDs selected for this device.
    public var bookIDs: [UUID]
    /// When `true`, syncing also removes books currently on the device that are
    /// not part of `bookIDs`. Defaults to `false` so nothing is deleted unless
    /// explicitly turned on.
    public var removeUnselectedOnSync: Bool
    /// Last synced SHA-256 digest per book ID, so wireless readers (like
    /// KOReader, which do not report file sizes or hashes during handshake)
    /// still reliably detect when a library EPUB was updated.
    public var syncedDigests: [UUID: String]

    public init(
        id: UUID = UUID(),
        name: String,
        bookIDs: [UUID] = [],
        removeUnselectedOnSync: Bool = false,
        syncedDigests: [UUID: String] = [:]
    ) {
        self.id = id
        self.name = name
        self.bookIDs = bookIDs
        self.removeUnselectedOnSync = removeUnselectedOnSync
        self.syncedDigests = syncedDigests
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        bookIDs = try values.decodeIfPresent([UUID].self, forKey: .bookIDs) ?? []
        removeUnselectedOnSync =
            try values.decodeIfPresent(Bool.self, forKey: .removeUnselectedOnSync) ?? false
        syncedDigests =
            try values.decodeIfPresent([UUID: String].self, forKey: .syncedDigests) ?? [:]
    }
}

/// What a sync between a `SavedDevice` selection and a connected reader will do.
public struct DeviceSyncPlan: Equatable, Sendable {
    public struct Upload: Identifiable, Equatable, Sendable {
        public let operation: TransferOperation
        /// `true` when the book is already on the device but the library file
        /// has changed (size or hash) and should be re-sent.
        public let isUpdate: Bool

        public var id: String { operation.id }

        public init(operation: TransferOperation, isUpdate: Bool) {
            self.operation = operation
            self.isUpdate = isUpdate
        }
    }

    public let savedDeviceName: String
    public let targetDeviceName: String
    public let uploads: [Upload]
    public let unchangedCount: Int
    public let removals: [DeviceFile]
    public let unsendable: [SkippedTransfer]

    public init(
        savedDeviceName: String,
        targetDeviceName: String,
        uploads: [Upload],
        unchangedCount: Int,
        removals: [DeviceFile],
        unsendable: [SkippedTransfer]
    ) {
        self.savedDeviceName = savedDeviceName
        self.targetDeviceName = targetDeviceName
        self.uploads = uploads
        self.unchangedCount = unchangedCount
        self.removals = removals
        self.unsendable = unsendable
    }

    public var newUploads: [Upload] { uploads.filter { !$0.isUpdate } }
    public var updateUploads: [Upload] { uploads.filter(\.isUpdate) }
    public var totalUploadBytes: Int64 { uploads.reduce(0) { $0 + $1.operation.byteSize } }
    public var isUpToDate: Bool { uploads.isEmpty && removals.isEmpty }

    public var transferPlan: TransferPlan {
        TransferPlan(operations: uploads.map(\.operation), skipped: unsendable)
    }
}

/// Computes the diff between a `SavedDevice`'s curated book selection and the
/// files currently reported on a connected device.
public enum DeviceSyncPlanner {

    public static func plan(
        savedDevice: SavedDevice,
        entries: [LibraryEntry],
        libraryRoot: URL,
        connectedDevice: ConnectedDevice,
        filesOnDevice: [DeviceFile],
        manifest: DeviceManifest
    ) -> DeviceSyncPlan {
        let entriesByID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        let selectedIDSet = Set(savedDevice.bookIDs)

        // Index files currently on the device by matched library book ID.
        var deviceFilesByBookID: [UUID: [DeviceFile]] = [:]
        for file in filesOnDevice {
            if let bid = file.bookID {
                deviceFilesByBookID[bid, default: []].append(file)
            }
        }

        var uploads: [DeviceSyncPlan.Upload] = []
        var unchangedCount = 0
        var unsendable: [SkippedTransfer] = []

        for bookID in savedDevice.bookIDs {
            guard let entry = entriesByID[bookID] else { continue }
            guard let chosen = pickFormat(for: entry, profile: connectedDevice.profile) else {
                unsendable.append(
                    SkippedTransfer(
                        bookID: entry.id,
                        title: entry.book.title,
                        reason: .noCompatibleFormat))
                continue
            }

            let folder = libraryRoot.appendingPathComponent(entry.folder, isDirectory: true)
            let source = folder.appendingPathComponent(chosen.fileName)
            let existingFiles = deviceFilesByBookID[bookID] ?? []

            if let matchingFile = existingFiles.first(where: { $0.format == chosen.format })
                ?? existingFiles.first
            {
                let manifestEntry = manifest.entries.first { $0.path == matchingFile.path }
                let savedDigest = savedDevice.syncedDigests[bookID]
                let savedHashChanged =
                    savedDigest != nil && !chosen.sha256.isEmpty && savedDigest != chosen.sha256
                let manifestHashChanged =
                    manifestEntry != nil && !chosen.sha256.isEmpty
                    && manifestEntry?.sha256 != chosen.sha256
                let sizeChanged = matchingFile.byteSize > 0 && matchingFile.byteSize != chosen.byteSize

                if savedHashChanged || manifestHashChanged || sizeChanged {
                    let op = TransferOperation(
                        bookID: entry.id,
                        title: entry.book.title,
                        author: entry.book.authors.first ?? "",
                        format: chosen.format,
                        source: source,
                        destinationPath: matchingFile.path,
                        byteSize: chosen.byteSize,
                        sourceDigest: chosen.sha256)
                    uploads.append(DeviceSyncPlan.Upload(operation: op, isUpdate: true))
                } else {
                    unchangedCount += 1
                }
            } else {
                let fileName = DeviceFileName.of(entry.book, format: chosen.format)
                let destPath =
                    connectedDevice.profile.booksFolder.isEmpty
                    ? fileName
                    : "\(connectedDevice.profile.booksFolder)/\(fileName)"
                let op = TransferOperation(
                    bookID: entry.id,
                    title: entry.book.title,
                    author: entry.book.authors.first ?? "",
                    format: chosen.format,
                    source: source,
                    destinationPath: destPath,
                    byteSize: chosen.byteSize,
                    sourceDigest: chosen.sha256)
                uploads.append(DeviceSyncPlan.Upload(operation: op, isUpdate: false))
            }
        }

        let removals: [DeviceFile]
        if savedDevice.removeUnselectedOnSync {
            removals = filesOnDevice.filter { file in
                guard let bid = file.bookID else { return true }
                return !selectedIDSet.contains(bid)
            }
        } else {
            removals = []
        }

        return DeviceSyncPlan(
            savedDeviceName: savedDevice.name,
            targetDeviceName: connectedDevice.name,
            uploads: uploads,
            unchangedCount: unchangedCount,
            removals: removals,
            unsendable: unsendable)
    }

    private static func pickFormat(for entry: LibraryEntry, profile: DeviceProfile) -> BookFormat? {
        for accepted in profile.preferredFormats {
            if let match = entry.formats.first(where: { $0.format == accepted }) {
                return match
            }
        }
        return nil
    }
}
