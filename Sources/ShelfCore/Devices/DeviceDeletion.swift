import Foundation

/// Deleting files from a device — the one destructive thing Shelf does, and
/// the only one that needs a sentence of its own
/// ([ADR 0014](../../../docs/adr/0014-deleting-on-a-device-needs-a-named-confirmation.md)).
///
/// Three rules, and they are structural rather than a matter of care:
///
/// * **Only from a menu item of its own, or a sync's list that was ticked.**
///   Nothing here is reachable from a transfer, a refresh or a reconnect. A deletion that is a side effect of a
///   sync is how people lose books they never chose to lose (CONCEPT §8.3).
/// * **Only after a confirmation that names every file.** `Confirmation` is
///   that text, it is built here, and it is what the test checks — a dialog
///   saying "Delete 214 files?" names nothing and can be agreed to by accident.
/// * **The library is never touched.** This type cannot reach it: it takes
///   device paths and a volume, and has no library to touch.
public enum DeviceDeletion {

    /// What the dialog says, built from the files themselves.
    public struct Confirmation: Equatable, Sendable {
        public var deviceName: String
        public var files: [DeviceFile]
        /// Title per book id, so a file can be named by its book as well as by
        /// its file name.
        public var titles: [UUID: String]
        /// Which device was asked about. Without one there is nowhere to
        /// delete, so forgetting it deletes nothing.
        public var device: DeviceIdentity?

        public init(
            deviceName: String, files: [DeviceFile], titles: [UUID: String] = [:], device: DeviceIdentity? = nil
        ) {
            self.device = device
            self.deviceName = deviceName
            self.files = files
            self.titles = titles
        }

        public var totalBytes: Int64 { files.reduce(0) { $0 + $1.byteSize } }

        public var question: String {
            "Delete \(files.count) file\(files.count == 1 ? "" : "s") from “\(deviceName)”?"
        }

        /// The sentence under the question. It says what will *not* happen as
        /// plainly as what will: the fear this dialog has to answer is "will
        /// this take the book out of my library too".
        public var explanation: String {
            "\(ByteCount.format(totalBytes)) will be removed from the device. "
                + "Your library is not touched — the books stay in it, and can be sent again."
        }

        /// Every file, by name, with the book it belongs to when that is
        /// known. This is the list the dialog shows in full; it is not
        /// summarised and it is not truncated, because a name nobody can see
        /// is a file nobody agreed to.
        public var lines: [String] {
            files.map { file in
                guard let id = file.bookID, let title = titles[id] else { return file.path }
                return "\(file.path)  —  \(title)"
            }
        }
    }

    /// Why nothing was removed at a path. Raw values are what the window shows.
    public enum Refusal: String, CaseIterable, Sendable {
        case outsideTheDevice = "the path points outside the device"
        case notAFile = "it is not a single file"
        case insideALibrary = "the file belongs to a library"
        case deviceGone = "the device is no longer connected"
    }

    /// What happened.
    public struct Outcome: Equatable, Sendable {
        public var deleted: [String]
        /// Path → why not.
        public var failed: [String: String]

        public init(deleted: [String] = [], failed: [String: String] = [:]) {
            self.deleted = deleted
            self.failed = failed
        }

        /// Nothing was deleted, for one reason.
        public init(refusing files: [DeviceFile], because refusal: Refusal) {
            self.init(
                failed: Dictionary(files.map { ($0.path, refusal.rawValue) }, uniquingKeysWith: { first, _ in first }))
        }

        public var summary: String {
            failed.isEmpty
                ? "Deleted \(deleted.count) file\(deleted.count == 1 ? "" : "s") from the device."
                : "Deleted \(deleted.count) of \(deleted.count + failed.count) files; \(failed.count) could not be removed."
        }
    }

    /// Removes the named files from the volume, and takes them out of the
    /// manifest.
    ///
    /// A path that tries to leave the volume is refused rather than followed:
    /// the paths come from a listing of the device, but a manifest is a file
    /// on a card somebody else may have written, and `..` in it must not reach
    /// the library.
    public static func delete(
        _ files: [DeviceFile], fromVolume volume: URL, manifest: inout DeviceManifest
    ) -> Outcome {
        var outcome = Outcome()
        for file in files {
            guard let url = safeURL(for: file.path, on: volume) else {
                outcome.failed[file.path] = Refusal.outsideTheDevice.rawValue
                continue
            }
            // Originals, and there is no Trash on a device. Asked of every path,
            // however it came to be in the list.
            guard !ExportDestination.ancestors(of: url).contains(where: Library.holdsBooks) else {
                outcome.failed[file.path] = Refusal.insideALibrary.rawValue
                continue
            }
            // `removeItem` takes a folder with all that is in it. A file that is
            // gone already gets the system's own words below.
            let type = try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
            guard type == nil || type == .typeRegular else {
                outcome.failed[file.path] = Refusal.notAFile.rawValue
                continue
            }
            do {
                try FileManager.default.removeItem(at: url)
                outcome.deleted.append(file.path)
            } catch {
                outcome.failed[file.path] = (error as NSError).localizedDescription
            }
        }
        manifest.forget(paths: outcome.deleted)
        return outcome
    }

    /// A path on the volume, or nothing when it would escape it — by `..` or
    /// through a linked folder.
    static func safeURL(for path: String, on volume: URL) -> URL? {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return nil }
        let url = volume.appendingPathComponent(path)
        let folders = ExportDestination.ancestors(of: url.deletingLastPathComponent()).map(\.path)
        guard let top = ExportDestination.ancestors(of: volume).first?.path, folders.contains(top) else { return nil }
        return url
    }
}
