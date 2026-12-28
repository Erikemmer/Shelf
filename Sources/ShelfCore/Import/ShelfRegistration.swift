import Foundation

/// Tells a library about the shelves its incoming books name.
///
/// **Before a book is saved.** The shape of the shelves lives in `library.json`
/// and membership lives in each book (ADR 0008), so the index skips a shelf it
/// has never heard of, without an error. The rebuild does the same, for the same
/// reason.
public enum ShelfRegistration {

    /// Makes sure every path exists, in `library.json` and in the index, and
    /// returns the descriptor as it now stands.
    public static func register(
        _ paths: Set<String>, in library: Library, descriptor: LibraryDescriptor, index: LibraryIndex
    ) async throws -> LibraryDescriptor {
        guard !paths.isEmpty else { return descriptor }
        var tree = descriptor.shelfTree
        for path in paths.sorted() { _ = tree.ensure(path: path) }
        var updated = descriptor
        updated.shelves = tree.shelves
        try library.write(updated)
        try await index.saveShelves(updated.shelves)
        return updated
    }
}

extension ImportPlan {
    /// The shelves the new books are on. Not those of the skipped ones: a shelf
    /// deleted here must not come back because an old archive still names it.
    public var shelfPaths: Set<String> {
        var paths: Set<String> = []
        for case .newBook(let new) in operations { paths.formUnion(new.candidate.book.shelves) }
        return paths
    }
}
