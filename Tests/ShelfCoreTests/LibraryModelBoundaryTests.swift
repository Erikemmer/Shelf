import Foundation
import Testing

/// `LibraryModel` is one class in several files, one per subject, and Swift has
/// no word for "only these files": what one of them shares with another cannot
/// be `private`. So this reads the **repository**, as `BookFileOnCommandTests`
/// does, and keeps the rest of the app out.
@Suite("Only LibraryModel changes what LibraryModel shows")
struct LibraryModelBoundaryTests {
    /// Everybody may read these and only the model may set them. They would be
    /// `private(set)` in a class of one file.
    private static let readOnly = """
        authorFacets canUndoMerge canUndoOrganize coverCacheBytes coverLeftBehind coverRefreshRequest
        coverRefusal coversOnDisk descriptor duplicateGroups duplicateReasons entries epubWriteStopRequested
        errorMessage fieldRejection fillMissingFields focusRequest focusTagFieldRequest focusTarget
        formatDisposalMessage formatFacets importModel isLoading isRebuilding isScanningForOrphans
        isStoppingBookRun library loader mergeReport onlineCacheBytes onlineMetadata orphanedFolders
        publisherFacets savedDevices selection seriesFacets syncWarning tagDraft tagFacets totals visible
        wasBookRunStopped
        """

    /// Nobody else's business at all. They would be `private`.
    private static let internals = """
        actionName applyFilter autoImportForProof beginBatch beginCoverChange endBookRun exportGate
        folderReading importRunTask index interaction interactionTask isRestoringViewSettings latest logger
        mayLeaveLibrary mayOpen mayRun move opening pendingWrites quitWaitContinuation rebuild record
        refilter refreshCoverCacheSize refreshFacets registerUndo reloadEntries replace save saveSettings
        search selectionChanged session show take undoSteps warmVisible wholeSelection
        """

    private static func names(_ list: String) -> [String] {
        list.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// The places in `source` that reach past what the model offers.
    private static func trespasses(in source: String) throws -> [String] {
        let shown = names(readOnly).joined(separator: "|")
        let hidden = names(internals).joined(separator: "|")
        let change = #"\s*(?:[-+*/]?=(?!=)|\.(?:append|insert|remove\w*|form\w+|subtract|sort|toggle)\b)"#
        let patterns = [
            #"\bmodel[?!]?\.(?:"# + shown + #")\b(?:\[[^\]]*\])?[?!]?"# + change,
            #"[&$](?:self\.)?model[?!]?\.(?:"# + shown + #")\b"#,
            #"\bmodel[?!]?\.(?:"# + hidden + #")\b"#,
        ]
        let code = source.split(separator: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        // `\b` by Unicode's rules sees one word in `selection.insert`.
        return try patterns.flatMap { pattern in
            let regex = try Regex(pattern).wordBoundaryKind(.simple)
            return code.matches(of: regex).map { String(code[$0.range]) }
        }
    }

    @Test("no view and no other model reaches into the library model")
    func nobodyElseWrites() throws {
        let inside = Set(try LocalisationTests.libraryModelSources())
        #expect(inside.count > 1)
        for file in try LocalisationTests.swiftSources() where !inside.contains(file) {
            let found = try Self.trespasses(in: String(contentsOf: file, encoding: .utf8))
            #expect(found.isEmpty, "\(file.lastPathComponent): \(found)")
        }
    }

    @Test(
        "what would be reaching in is recognised",
        arguments: [
            "model.entries = []", "self.model?.selection.insert(id)", "model.savedDevices[0] = device",
            "model.errorMessage\n    = nil", "load(&model.entries)", "Sheet($model.selection)",
            "model.pendingWrites.finish()", "model.index",
        ])
    func recognised(_ code: String) throws {
        #expect(try !Self.trespasses(in: code).isEmpty)
    }

    @Test(
        "reading, and what the model offers, is not",
        arguments: [
            "if model.entries == other {}", "model.selectedBookID = id", "model.importModel?.phase",
            "model.devices.errorMessage = nil", "// model.entries = []", "model.indexing",
        ])
    func allowed(_ code: String) throws {
        #expect(try Self.trespasses(in: code).isEmpty)
    }

    /// A list of names goes stale in silence.
    @Test("every name on the two lists is still one of the model's")
    func listsAreCurrent() throws {
        let source = try LocalisationTests.libraryModelSources()
            .map { try String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
        for name in Self.names(Self.readOnly + "\n" + Self.internals) {
            let declared = try Regex(#"\b(?:var|let|func) "# + name + #"\b"#)
            #expect(source.contains(declared), "\(name) is gone from LibraryModel")
        }
    }
}
