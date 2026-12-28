import AppKit
import ShelfCore

/// Reading the index into what the window shows, and the pictures with it.
extension LibraryModel {
    // MARK: Sidebar customisation

    func isSidebarSectionVisible(_ section: SidebarSection) -> Bool {
        !hiddenSidebarSections.contains(section.rawValue)
    }

    func toggleSidebarSection(_ section: SidebarSection) {
        if hiddenSidebarSections.contains(section.rawValue) {
            hiddenSidebarSections.remove(section.rawValue)
        } else {
            hiddenSidebarSections.insert(section.rawValue)
            // If hiding a section whose filter is currently active, clear it.
            switch section {
            case .tags where filter.tag != nil: filter.tag = nil
            case .authors where filter.author != nil: filter.author = nil
            case .series where filter.series != nil: filter.series = nil
            case .publishers where filter.publisher != nil: filter.publisher = nil
            case .formats where filter.format != nil: filter.format = nil
            case .shelves where filter.shelfPath != nil: filter.shelfPath = nil
            case .devices where filter.savedDeviceID != nil:
                filter.savedDeviceID = nil
                filter.savedDeviceName = nil
            default: break
            }
        }
    }

    func showAllSidebarSections() {
        hiddenSidebarSections.removeAll()
    }

    // MARK: Reading the index

    /// Everything the window shows about a library, in one pass.
    func reload() async {
        guard let index else { return }
        // Captured with `index`: if load(_:) switches libraries while this
        // runs, the count must not land under the new library's path.
        let reloading = library
        do {
            let read = try await session.result(of: { try await index.allEntries(sortedBy: order) })
            guard let read else { return }
            entries = read
            // Every change to the book count (an import, a delete, a Calibre
            // sync) passes through here, so the welcome screen's "Recent"
            // count is refreshed at the one place that cannot be forgotten.
            if let reloading { recents.updateBookCount(path: reloading.root.path, to: entries.count) }
            // Before the totals and before the filter, because both of them
            // ask it. It was neither: the set came from the cover *cache* and
            // was refreshed at a different moment, so `Missing Cover` counted
            // one thing and showed another until the grid had been looked at.
            await refreshCoversOnDisk()
            guard self.index === index else { return }
            let sidebar = try await session.result(of: {
                try await index.sidebar(coversOnDisk: coversOnDisk)
            })
            guard let sidebar else { return }
            totals = sidebar.totals
            tagFacets = sidebar.tags
            authorFacets = sidebar.authors
            seriesFacets = sidebar.series
            publisherFacets = sidebar.publishers
            formatFacets = sidebar.formats
            duplicateReasons = sidebar.duplicates
            duplicateGroups = DuplicateGroups(reasons: duplicateReasons)
            totals.duplicates = duplicateGroups.certain.count
            totals.possibleDuplicates = duplicateGroups.possible.count
            refilter()
            // Which books are on a device depends on the library's books, so
            // the match is made again whenever those change. It reads the
            // devices and never writes to them.
            await devices.refresh(entries: entries)
        } catch {
            show(error, doing: Loc.string("read the library index"))
        }
    }

    func reloadEntries() {
        Task { await reload() }
    }

    /// Applies the filter and the search to `entries`.
    ///
    /// The facets are matched in memory; only the text search goes to the index,
    /// because only FTS5 can answer it.
    func refilter() {
        guard let index else { return applyFilter(matching: nil) }
        search.look(for: filter.searchText, with: { try await index.search($0) }) { [weak self] answer in
            guard let self, self.index === index else { return }
            switch answer {
            case .everything:
                self.applyFilter(matching: nil)
            case .found(let ids):
                self.applyFilter(matching: ids)
            case .failed(let error):
                // Every book and a banner. An empty grid would claim that
                // nothing matches, which nobody knows.
                self.applyFilter(matching: nil)
                self.show(error, doing: Loc.string("search the library"))
            }
        }
    }

    func applyFilter(matching ids: Set<UUID>?) {
        let savedDeviceBookIDs: Set<UUID>? = filter.savedDeviceID.flatMap { did in
            savedDevice(id: did).map { Set($0.bookIDs) }
        }
        visible = entries.filter { entry in
            if let ids, !ids.contains(entry.id) { return false }
            return filter.matches(
                entry,
                coversOnDisk: coversOnDisk,
                duplicates: duplicateGroups,
                savedDeviceBookIDs: savedDeviceBookIDs)
        }
        // Narrowed to one series, the grid is in series order, whatever the
        // sort menu says. A series has exactly one order that means anything,
        // and "Mistborn 3.5 between 3 and 4" is the reason the index is a
        // `Double`. Sorted in memory rather than by asking the index again:
        // a few thousand rows sort in well under a millisecond, where a query
        // per sidebar click is a round trip.
        if filter.series != nil {
            visible.sort { left, right in
                let ours = left.book.series?.index ?? .greatestFiniteMagnitude
                let theirs = right.book.series?.index ?? .greatestFiniteMagnitude
                if ours != theirs { return ours < theirs }
                return left.book.titleSort.localizedCaseInsensitiveCompare(right.book.titleSort)
                    == .orderedAscending
            }
        }
        // A selection the filter just hid is not kept: the inspector would show
        // a book that is not on screen. Except while a field of it has the
        // keyboard: correcting an author can take the book out of the very
        // filter it was found with, and the next field, already being typed
        // in, must not turn into another book's. (Choosing another filter
        // finishes the field first, so this never holds a selection back then.)
        if let selected = selectedBookID, !visible.contains(where: { $0.id == selected }) {
            if openEdit.isOpen, entries.contains(where: { $0.id == selected }) {
                warmVisible()
                return
            }
            selectedBookID = visible.first?.id
        } else if selectedBookID == nil {
            selectedBookID = visible.first?.id
        }
        warmVisible()
    }

    /// Walks the book folders and notes which have a cover file, putting back
    /// any cover an interrupted swap left in its hidden holder.
    ///
    /// Off the main actor, because it is one or two `stat` calls per book and a
    /// library can hold thousands. Called from `reload`, before the totals and
    /// the filter, which are the two things that read it.
    private func refreshCoversOnDisk() async {
        guard let root = library?.root else {
            coversOnDisk = []
            return
        }
        let books = entries
        // The same walk, and now also the one place a cover a crash stranded
        // mid-swap comes back: a folder with no cover gets one directory
        // listing, a folder with one costs what it always did
        // (`CoverReplacement.scan`, ADR 0020 addendum).
        let found = await session.result(of: {
            await Task.detached(priority: .utility) {
                // The same for a book file a write was cut off on (ADR 0021).
                EPUBFileReplacement.restoreStranded(root: root, entries: books)
                return CoverReplacement.scan(root: root, entries: books).withCover
            }.value
        })
        if let found { coversOnDisk = found }
    }

    // MARK: Warming and interaction

    /// Called on every scroll, key repeat and slider drag.
    ///
    /// Warming stands still while this window is open: a decode cannot be
    /// called back once started, so not starting one is the only lever there is
    /// (Selector's ADR 0003, follow-up).
    func noteInteraction() {
        interaction.note()
        guard let loader else { return }
        interactionTask?.cancel()
        interactionTask = Task { [weak self] in
            await loader.setInteracting(true)
            guard let remaining = self?.interaction.remainingQuietTime() else {
                await loader.setInteracting(false)
                return
            }
            try? await Task.sleep(for: .seconds(remaining))
            guard !Task.isCancelled, self?.interaction.isActive() == false else { return }
            await loader.setInteracting(false)
        }
    }

    func warmVisible() {
        guard let loader else { return }
        warmer.warm(visible, around: selectedIndex ?? 0, using: loader)
    }

    // MARK: Cover size

    func enlargeCovers() {
        coverSide = min(Self.coverSideRange.upperBound, coverSide + Self.coverSideStep)
    }

    func shrinkCovers() {
        coverSide = max(Self.coverSideRange.lowerBound, coverSide - Self.coverSideStep)
    }

    // MARK: What the sidebar knows about a book

    /// Every rule that flagged this book, best-founded first — what the
    /// inspector lists when a book is both a byte-for-byte copy and a
    /// title match.
    func duplicateReasons(for id: UUID) -> [DuplicateReason] {
        let found = duplicateReasons[id] ?? []
        return DuplicateReason.allCases.filter { found.contains($0) }
    }

    /// How many books the selected book's series holds – the "of 7" in
    /// "Book 3 of 7". Read off the sidebar's facets, which are already loaded.
    func seriesCount(named name: String) -> Int? {
        seriesFacets.first { $0.name == name }?.count
    }

    // MARK: The cover cache

    /// The folder is walked on the cache's own actor, not here.
    func refreshCoverCacheSize() async {
        guard let loader else { return }
        let bytes = await loader.diskCacheBytes()
        // Another library may be open by now, with a cache of its own.
        if self.loader === loader { coverCacheBytes = bytes }
    }

    func clearCoverCache() async {
        guard let loader else { return }
        await loader.clearDiskCache()
        coversOnDisk = []
        coverCacheBytes = 0
        warmer.reset()
        await reload()
    }
}
