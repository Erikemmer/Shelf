import Foundation

/// A user-defined reader profile persisted in `library.json` with a curated
/// selection of library books to keep in sync with the device (e.g. a Kindle
/// running KOReader over the Calibre wireless protocol).
public struct SavedDevice: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    /// Ordered, deduplicated list of library book IDs selected for this device.
    public var bookIDs: [UUID]
    /// When `true`, syncing also offers to remove books currently on the device
    /// that are not part of `bookIDs`: by name, and only once ticked. Defaults to `false` so nothing is deleted unless
    /// explicitly turned on.
    public var removeUnselectedOnSync: Bool
    /// Last synced SHA-256 digest per book ID, so wireless readers (like
    /// KOReader, which do not report file sizes or hashes during handshake)
    /// still reliably detect when a library EPUB was updated.
    public var syncedDigests: [UUID: String]
    /// The reader this selection belongs to: `ConnectedDevice.syncKey` of the
    /// first one it was synced with. On any other one nothing is deleted.
    public var deviceKey: String?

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
        deviceKey = try values.decodeIfPresent(String.self, forKey: .deviceKey)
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
    /// Selected books that are there by name, and nobody knows whether they are
    /// still the library's. Neither sent nor called unchanged.
    public let unchecked: [DeviceFile]
    /// What would be deleted, once it has been read and ticked.
    public private(set) var removals: [DeviceFile]
    /// Files nobody can place: manuals, books bought elsewhere. Shown while
    /// deleting is on, and never deleted by a sync.
    public let unknownFiles: [DeviceFile]
    /// The selection belongs to another reader, so nothing is offered here.
    public let isOtherDevice: Bool
    public let unsendable: [SkippedTransfer]
    /// The device this was worked out for.
    public let device: DeviceIdentity?

    public init(
        savedDeviceName: String,
        targetDeviceName: String,
        uploads: [Upload],
        unchangedCount: Int,
        unchecked: [DeviceFile] = [],
        removals: [DeviceFile],
        unsendable: [SkippedTransfer],
        device: DeviceIdentity? = nil,
        unknownFiles: [DeviceFile] = [],
        isOtherDevice: Bool = false
    ) {
        self.unknownFiles = unknownFiles
        self.isOtherDevice = isOtherDevice
        self.savedDeviceName = savedDeviceName
        self.targetDeviceName = targetDeviceName
        self.uploads = uploads
        self.unchangedCount = unchangedCount
        self.unchecked = unchecked
        self.removals = removals
        self.unsendable = unsendable
        self.device = device
    }

    public var newUploads: [Upload] { uploads.filter { !$0.isUpdate } }
    public var updateUploads: [Upload] { uploads.filter(\.isUpdate) }
    public var hasNothingToDo: Bool { uploads.isEmpty && removals.isEmpty }
    public var isUpToDate: Bool { hasNothingToDo && unchecked.isEmpty }

    /// The same sync without the deletions, which is what runs until they have
    /// been ticked.
    public var withoutRemovals: DeviceSyncPlan {
        var plan = self
        plan.removals = []
        return plan
    }

    public var transferPlan: TransferPlan {
        TransferPlan(operations: uploads.map(\.operation), skipped: unsendable, device: device)
    }
}

extension ConnectedDevice {
    /// Which reader this is, from one day to the next. Over Wi-Fi only the name
    /// it gives itself, which two readers of one model share.
    public var syncKey: String {
        if isWireless { return "wifi:\(name)" }
        return volume.volumeID.map { "volume:\($0)" } ?? "name:\(name)"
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
        // The names other books already have there. A file nobody can place is
        // left out on purpose: a new book is refused at that name rather than
        // put beside it once more with every sync.
        var takenPaths: Set<String> = []
        for file in filesOnDevice {
            if let bid = file.bookID {
                deviceFilesByBookID[bid, default: []].append(file)
                takenPaths.insert(file.path.lowercased())
            }
        }

        var uploads: [DeviceSyncPlan.Upload] = []
        var unchangedCount = 0
        var unchecked: [DeviceFile] = []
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

            if let matchingFile = existingFiles.first(where: { $0.format == chosen.format }) {
                // What was read off the device counts for more than what was
                // noted down after the last sync.
                let known =
                    manifest.entry(at: matchingFile.path)?.sha256 ?? savedDevice.syncedDigests[bookID]
                let isSame = isSame(matchingFile, as: chosen, known: known)

                if isSame == nil, connectedDevice.isWireless {
                    unchecked.append(matchingFile)
                } else if isSame == false {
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
            } else if existingFiles.contains(where: { connectedDevice.profile.accepts($0.format) }) {
                // The book is there in another format the device can open. That
                // file is never the target: it would hold EPUB bytes and be
                // called .pdf.
                unchangedCount += 1
            } else {
                let profile = connectedDevice.profile
                let destPath = TransferPlanner.uniqueName(
                    DeviceFileName.of(entry.book, format: chosen.format, pattern: profile.fileNamePattern),
                    format: chosen.format, avoiding: &takenPaths, in: profile.booksFolder)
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

        let deletes = savedDevice.removeUnselectedOnSync
        let isOtherDevice =
            deletes && savedDevice.deviceKey != nil && savedDevice.deviceKey != connectedDevice.syncKey
        let removals =
            deletes && !isOtherDevice
            ? filesOnDevice.filter { file in file.bookID.map { !selectedIDSet.contains($0) } ?? false } : []
        let unknownFiles = deletes ? filesOnDevice.filter { $0.bookID == nil } : []

        return DeviceSyncPlan(
            savedDeviceName: savedDevice.name,
            targetDeviceName: connectedDevice.name,
            uploads: uploads,
            unchangedCount: unchangedCount,
            unchecked: unchecked,
            removals: removals,
            unsendable: unsendable,
            device: connectedDevice.identity,
            unknownFiles: unknownFiles,
            isOtherDevice: isOtherDevice)
    }

    /// `nil` when nobody knows: a digest is missing on either side. Two missing
    /// ones are not the same digest.
    private static func isSame(_ file: DeviceFile, as format: BookFormat, known: String?) -> Bool? {
        // KOReader names no size; it arrives as 0.
        if file.byteSize > 0, file.byteSize != format.byteSize { return false }
        guard let known, !known.isEmpty, !format.sha256.isEmpty else { return nil }
        return known == format.sha256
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
