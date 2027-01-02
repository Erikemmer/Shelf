import Foundation

/// The folder an export writes into, and what may be done there.
///
/// Three questions, asked by the planner and asked again by the runner, because
/// minutes can lie between the two: may this folder be a destination at all, does
/// a relative path stay inside it, and what is already lying at that path.
public struct ExportDestination: Sendable {
    public let url: URL
    /// `nil` while the folder does not exist yet, and then nothing is in it.
    private let identity: FileIdentity?

    public init(_ url: URL) {
        self.url = url
        identity = FileIdentity.of(url.resolvingSymlinksInPath())
    }

    // MARK: May it be a destination at all?

    public enum Refusal: String, Error, Sendable, CaseIterable {
        case inTheLibrary
        case aroundTheLibrary
        case anotherLibrary
        case calibreLibrary

        /// The sentence the sheet shows. Looked up in the catalogue there.
        public var message: String {
            switch self {
            case .inTheLibrary:
                return "This folder belongs to the library itself. Choose a folder outside it."
            case .aroundTheLibrary:
                return "The library lies inside this folder. Choose a folder of its own for the export."
            case .anotherLibrary:
                return "This folder belongs to a Shelf library. Choose a folder outside it."
            case .calibreLibrary:
                return "This folder belongs to a Calibre library, which Shelf only ever reads."
            }
        }
    }

    /// Why an export must not go here, or `nil` when it may.
    ///
    /// Folders are compared by what they *are* and not by how they are spelled:
    /// a symlink, or a name in another case, reaches the same folder by a
    /// different path.
    public static func refusal(for destination: URL, libraryRoot: URL) -> Refusal? {
        let folders = ancestors(of: destination)
        if let library = FileIdentity.of(libraryRoot.resolvingSymlinksInPath()),
            folders.contains(where: { FileIdentity.of($0) == library })
        {
            return .inTheLibrary
        }
        if let target = FileIdentity.of(destination.resolvingSymlinksInPath()),
            ancestors(of: libraryRoot).contains(where: { FileIdentity.of($0) == target })
        {
            return .aroundTheLibrary
        }
        if folders.contains(where: Library.isLibrary) { return .anotherLibrary }
        let isCalibre = folders.contains {
            FileManager.default.fileExists(
                atPath: $0.appendingPathComponent(CalibreReader.databaseName).path)
        }
        return isCalibre ? .calibreLibrary : nil
    }

    // MARK: Does a path stay inside?

    /// Whether a relative path is one an export could have written. A manifest
    /// is a file at the destination, so what it says is input and not an order.
    public static func isPlainRelativePath(_ path: String) -> Bool {
        path.split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// The place a relative path names, or `nil` when it leads out of the
    /// folder — by its spelling, or through a symlink on the way.
    public func locate(_ path: String) -> URL? {
        guard Self.isPlainRelativePath(path), let identity else { return nil }
        let target = url.appendingPathComponent(path)
        let parents = Self.ancestors(of: target.deletingLastPathComponent())
        return parents.contains { FileIdentity.of($0) == identity } ? target : nil
    }

    // MARK: What is there?

    public enum Occupant: Equatable, Sendable {
        case nothing
        case file(byteSize: Int64)
        /// A folder, a symlink, or a path that leads out of the destination.
        /// An export writes none of these, so it is somebody else's.
        case somethingElse

        var byteSize: Int64? {
            if case .file(let byteSize) = self { return byteSize }
            return nil
        }
    }

    public func occupant(at path: String) -> Occupant {
        guard identity != nil else { return .nothing }
        guard let target = locate(path) else { return .somethingElse }
        // Does not follow a symlink, which is the point.
        guard let facts = try? FileManager.default.attributesOfItem(atPath: target.path) else {
            return .nothing
        }
        guard facts[.type] as? FileAttributeType == .typeRegular,
            let size = facts[.size] as? NSNumber
        else { return .somethingElse }
        return .file(byteSize: size.int64Value)
    }

    // MARK: Folders above

    /// The folder itself and everything above it, symlinks resolved. Starts at
    /// the nearest folder that exists, because a destination may still have to
    /// be made.
    static func ancestors(of url: URL) -> [URL] {
        var folder = url.standardizedFileURL
        while folder.path != "/", !FileManager.default.fileExists(atPath: folder.path) {
            folder = folder.deletingLastPathComponent()
        }
        folder = folder.resolvingSymlinksInPath()
        var found = [folder]
        while folder.path != "/" {
            folder = folder.deletingLastPathComponent()
            found.append(folder)
        }
        return found
    }
}

/// Which file a path really reaches: the volume and the file's number on it.
/// Two hard links to one file have one identity, and so do two spellings of
/// one path.
struct FileIdentity: Equatable, Sendable {
    var volume: UInt64
    var file: UInt64

    /// Of the thing at the path itself; a symlink is not followed.
    static func of(_ url: URL) -> FileIdentity? {
        guard let facts = try? FileManager.default.attributesOfItem(atPath: url.path),
            let volume = facts[.systemNumber] as? NSNumber,
            let file = facts[.systemFileNumber] as? NSNumber
        else { return nil }
        return FileIdentity(volume: volume.uint64Value, file: file.uint64Value)
    }
}
