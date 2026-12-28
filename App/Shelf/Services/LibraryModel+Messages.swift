import AppKit
import ShelfCore
import os

/// What the window says: errors and the status bar.
extension LibraryModel {
    // MARK: Errors

    /// Says what happened and what to do, never only that something failed.
    func show(_ error: any Error, doing what: String) {
        let detail: String
        switch error {
        case let failure as Library.Failure:
            detail = Self.describe(failure)
        case let failure as LibraryIndex.Failure:
            detail = Self.describe(failure)
        case let failure as ImportRunner.Failure:
            detail = Self.describe(failure)
        case OrphanedFolders.Failure.indexIsEmpty:
            detail = Loc.string(
                "the index is empty, so every book would look like an orphan. Use Library ▸ "
                    + "Rebuild Index from Folders first.")
        case OPFDocument.Failure.cannotWrite(let name):
            detail = Loc.string(
                "the metadata.opf in “%@” could not be read or written, so it was left as it is. "
                    + "Is it locked, or still in iCloud?", name)
        case let failure as MetadataEditor.Failure:
            detail = Self.describe(failure)
        default:
            detail = (error as NSError).localizedDescription
        }
        errorMessage = Loc.string("Could not %1$@: %2$@", what, detail)
        Self.logger.error("\(self.errorMessage ?? "", privacy: .public)")
    }

    private static func describe(_ failure: Library.Failure) -> String {
        switch failure {
        case .notALibrary(let name):
            return Loc.string("“%@” is not a Shelf library. Use New Library… to make one there.", name)
        case .alreadyALibrary(let name):
            return Loc.string("“%@” already holds a library. Open it instead.", name)
        case .cannotCreate(let name):
            return Loc.string("the folder “%@” could not be created. Is the disk writable?", name)
        case .cannotWriteDescriptor(let name):
            return Loc.string(
                "library.json in “%@” could not be written. Is the disk full or read-only?", name)
        case .newerSchema(let found, let supported):
            return Loc.string(
                "it was written by a newer Shelf (format %1$@; this one reads %2$@). Update Shelf "
                    + "to open it.", String(found), String(supported))
        case .damaged(let name):
            return Loc.string("library.json in “%@” is damaged. Open the library again to repair it.", name)
        case .cannotRead(let name):
            return Loc.string(
                "library.json in “%@” could not be read. Is the disk connected, and may you open the file?",
                name)
        }
    }

    private static func describe(_ failure: LibraryIndex.Failure) -> String {
        switch failure {
        case .cannotOpen(let name, let reason), .damaged(let name, let reason):
            return Loc.string(
                "the index of “%1$@” could not be opened (%2$@). The books are safe – the index "
                    + "can be rebuilt from the folders.", name, reason)
        }
    }

    private static func describe(_ failure: MetadataEditor.Failure) -> String {
        switch failure {
        case .folderMissing(let folder):
            return Loc.string(
                "the book’s folder “%@” is not there. Nothing was written. Is the disk connected?", folder)
        }
    }

    private static func describe(_ failure: ImportRunner.Failure) -> String {
        switch failure {
        case .notEnoughSpace(let needed, let available):
            return Loc.string(
                "there is not enough room: %1$@ needed, %2$@ free. Nothing was copied.",
                Loc.size(needed), Loc.size(available))
        case .cannotCreateFolder(let name):
            return Loc.string("the folder for “%@” could not be created.", name)
        }
    }

    func dismissError() {
        errorMessage = nil
    }

    func dismissSyncWarning() {
        syncWarning = nil
    }

    // MARK: What the status bar says

    var statusLine: String {
        guard library != nil else { return "" }
        var parts: [String] = []
        if filter.isNarrowed || visible.count != entries.count {
            parts.append(Loc.string("%1$@ of %2$@ books", grouped(visible.count), grouped(entries.count)))
        } else {
            parts.append(Loc.count("%lld books", entries.count))
        }
        if !authorFacets.isEmpty { parts.append(Loc.count("%lld authors", authorFacets.count)) }
        if !seriesFacets.isEmpty { parts.append(Loc.count("%lld series", seriesFacets.count)) }
        return parts.joined(separator: " · ")
    }

    /// The same grouping SwiftUI gives `Text("\(count)")`, which is what the
    /// sidebar's counts go through. Without it the accessibility tree showed
    /// "4.996" in the sidebar and "4996 books" in the status bar one line
    /// below – two number formats in one window.
    private func grouped(_ count: Int) -> String {
        count.formatted(.number)
    }
}
