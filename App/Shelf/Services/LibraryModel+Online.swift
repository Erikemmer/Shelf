import AppKit
import ShelfCore

/// Metadata from the online services and from a Calibre library.
extension LibraryModel {
    // MARK: Online metadata

    /// ⌘E. Asks both services about the selected books, one at a time.
    ///
    /// A multiple selection walks through the books in order with a decision
    /// for each — there is no automatic bulk match in v1.0, and a "do them all"
    /// button would be one (CONCEPT §9).
    func presentFetchMetadata() {
        guard library != nil, !selectedEntries.isEmpty else { return }
        onlineMetadata?.start(with: selectedEntries)
        isFetchMetadataSheetPresented = true
    }

    /// Takes over the ticked fields, as one step on the undo stack.
    ///
    /// Through the very same `apply` an inspector edit goes through: undo
    /// registered from the *old* book before anything is written, then
    /// `metadata.opf`, then the index. Nothing about a value having come from
    /// the net changes that path — which is why a fetched title can be undone
    /// with ⌘Z like a typed one.
    func applyFetchedMetadata(undoManager: UndoManager?) {
        guard let online = onlineMetadata, let entry = online.currentBook else { return }
        let chosen = online.chosenProposals
        guard !chosen.isEmpty else { return }

        let applied = MetadataMerge.apply(chosen, to: entry.book)
        if let refusal = applied.refused.first {
            // One refused value does not cost the others: the rest is applied
            // and the refusal is said out loud.
            fieldRejection = FieldRejection(key: "online", message: Loc.message(for: refusal.why))
        }
        let change = MetadataChange.make(from: entry.book) { $0 = applied.book }
        apply(change, to: entry, undoManager: undoManager)
    }

    /// The name ⌘Z will show afterwards, and the sheet's own button label.
    func fetchedMetadataSummary() -> String? {
        guard let online = onlineMetadata else { return nil }
        let count = online.chosenProposals.count
        guard count > 0 else { return nil }
        return Loc.count("%lld fields", count)
    }

    func refreshOnlineCacheSize() async {
        onlineCacheBytes = await OnlineMetadataModel.cacheSize()
    }

    func clearOnlineCache() async {
        await OnlineMetadataModel.clearCache()
        await refreshOnlineCacheSize()
    }

    // MARK: Fill missing fields (Sprint 18, Teil C4)

    /// Opens the batch preview across every book in the library — not only
    /// the selection, since the whole point is to answer "what is still
    /// missing" for the collection, not for whatever happens to be selected.
    /// Nothing is asked or written until this is confirmed (ADR 0018), and
    /// the network questions run only once the sheet's own button starts them.
    func presentFillMissingFields() {
        guard library != nil else { return }
        fillMissingFields?.reset()
        isFillMissingFieldsSheetPresented = true
    }

    /// Closing the sheet stops what it was doing, whichever way it was closed.
    func dismissFillMissingFields() {
        isFillMissingFieldsSheetPresented = false
        fillMissingFields?.reset()
    }

    func beginFillMissingFieldsSearch() {
        fillMissingFields?.begin(over: entries)
    }

    /// "Calibre-Bibliothek als Quelle wählen…" (Teil B4) — the same Open
    /// panel path as importing from Calibre (`presentCalibrePanel`), but
    /// this one only ever reads: nothing is imported, nothing is written
    /// until the combined preview's own Apply is pressed.
    func chooseCalibreSourceForFillMissingFields() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = Loc.string("Choose")
        panel.message = Loc.string(
            "Choose your Calibre library – the folder that holds metadata.db. Shelf only reads it.")
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        fillMissingFields?.chooseCalibreSource(folder)
    }

    /// Writes every book's plan and fetches every gap's cover, as **one**
    /// undo step — the same discipline `Standardize Fields…` and `Similar
    /// Spellings…` already keep: the value shown is the value written, and
    /// undoing the whole run is one ⌘Z regardless of how many books or
    /// covers it touched.
    ///
    /// Cancelling while the covers are still loading writes nothing at all.
    /// What was edited since the search is left as it is
    /// (`FillMissingFields.stillOpen`).
    func applyFillMissingFields(_ result: FillMissingFields.Result, undoManager: UndoManager?) {
        fillMissingFields?.apply { await self.writeMissingFields(result, undoManager: undoManager) }
    }

    private func writeMissingFields(_ result: FillMissingFields.Result, undoManager: UndoManager?) async {
        guard let fillMissingFields, let library else { return }
        let gaps = fillMissingFields.coverGaps(among: entries)
        let loaded = await fillMissingFields.fetchCovers(for: gaps)
        // An edit still on its way to the disk counts as made.
        await pendingWrites.finish()
        // All of that took a while; these plans belong to one library.
        guard !Task.isCancelled, self.library == library else { return }

        let changes = FillMissingFields.stillOpen(
            result.plans.map { ($0.entry, $0.change) }, among: entries)
        let stillWithout = Set(fillMissingFields.coverGaps(among: entries).map(\.id))
        let covers = loaded.filter { stillWithout.contains($0.entry.id) }
        guard !changes.isEmpty || !covers.isEmpty else {
            fillMissingFields.markDone(booksFilled: 0, coversFilled: 0)
            return
        }
        // The group is opened and closed without an `await` in between: while
        // one is open, a ⌘Z or another edit in the window would end up in it.
        undoManager?.beginUndoGrouping()
        let actionName = Loc.string("Fill Missing Fields")
        let fields = beginBatch(changes, actionName: actionName, undoManager: undoManager)
        let pictures = covers.compactMap { cover in
            let current = entries.first { $0.id == cover.entry.id } ?? cover.entry
            return beginCoverChange(cover.data, to: current, undoManager: undoManager)
        }
        undoManager?.setActionName(actionName)
        undoManager?.endUndoGrouping()
        await fields?.value
        for picture in pictures { await picture.value }
        guard !Task.isCancelled else { return }
        fillMissingFields.markDone(booksFilled: changes.count, coversFilled: covers.count)
    }
}
