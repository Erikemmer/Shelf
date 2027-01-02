import Foundation

/// The metadata half of a merge, and of taking one back: `metadata.opf` and the
/// index, brought level with the files `BookMergeRunner` has just moved.
///
/// In the core because both halves are rules, and the second one was wrong
/// where nothing could test it: it put the old values into the index and left
/// the merged ones in the file, which is the truth (ADR 0001).
public struct BookMergeMetadata: Sendable {
    private let editor: MetadataEditor
    private let index: LibraryIndex

    public init(library: Library, index: LibraryIndex) {
        editor = MetadataEditor(library: library)
        self.index = index
    }

    /// Writes the survivor's merged metadata and complete format list, and
    /// takes the absorbed books out of the index.
    public func apply(
        _ outcome: BookMergeRunner.GroupOutcome, entries: [UUID: LibraryEntry]
    ) async throws {
        guard var survivor = entries[outcome.survivingID] else {
            throw BookMergeRunner.Failure.bookNotFound(outcome.survivingID)
        }
        let absorbed = outcome.absorbedIDs.compactMap { entries[$0] }
        let merged = BookMetadataMerge.merge(
            surviving: survivor.book, absorbed: absorbed.map { ($0.id, $0.book) })
        let change = MetadataChange.make(from: survivor.book) { $0 = merged.book }
        survivor.formats = outcome.newFormats
        let (editor, index, complete) = (editor, index, survivor)
        try await finishingRegardless {
            try await editor.apply(change, to: complete, in: index)
            for id in outcome.absorbedIDs { try await index.delete(id: id) }
        }
    }

    /// The way back: the counter-change, laid over the survivor **as it is
    /// today** and written the way every change is, file first. The absorbed
    /// books return as they were; their own `metadata.opf` came back with
    /// their folders.
    public func takeBack(_ group: BookMergeRunner.UndoneGroup) async throws {
        let prior = group.priorSurvivorEntry
        let index = self.index
        var survivor = try await finishingRegardless { try await index.entry(id: prior.id) } ?? prior
        let merged = BookMetadataMerge.merge(
            surviving: prior.book, absorbed: group.restoredEntries.map { ($0.id, $0.book) })
        let change = MetadataChange.make(from: survivor.book) {
            BookMetadataMerge.takeBack(from: &$0, prior: prior.book, merged: merged.book)
        }
        survivor.formats = formats(of: survivor, without: group.merge)
        let (editor, complete) = (editor, survivor)
        try await finishingRegardless {
            try await editor.apply(change, to: complete, in: index)
            try await index.save(group.restoredEntries)
        }
    }

    /// Today's files, less the ones that went back, plus the survivor's own
    /// that came out of the Trash. A file added since the merge stays listed.
    private func formats(
        of survivor: LibraryEntry, without merge: BookMergeManifest.Entry
    ) -> [BookFormat] {
        let gone = Set(merge.moves.map(\.fileName))
        let returned = Set(merge.discards.filter { $0.fromBookID == merge.survivingID }.map(\.fileName))
        let kept = survivor.formats.filter { !gone.contains($0.fileName) && !returned.contains($0.fileName) }
        return kept + merge.priorSurvivorEntry.formats.filter { returned.contains($0.fileName) }
    }
}
