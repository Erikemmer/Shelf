import AppKit
import ShelfCore

/// Opening, creating, repairing and closing a library.
extension LibraryModel {
    // MARK: Opening and creating

    func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = Loc.string("Open Library")
        panel.message = Loc.string("Choose a Shelf library folder.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url)
    }

    func presentNewLibraryPanel() {
        let panel = NSSavePanel()
        panel.prompt = Loc.string("Create Library")
        panel.message = Loc.string("Choose where the new library folder goes.")
        panel.nameFieldStringValue = Loc.string("My Library")
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        createLibrary(at: url)
    }

    func createLibrary(at url: URL) {
        guard mayLeaveLibrary() else { return }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            _ = try Library.create(at: url)
            open(url)
        } catch {
            show(error, doing: Loc.string("create a library at %@", url.lastPathComponent))
        }
    }

    /// Opens a library folder, or offers to make one when the folder is not a
    /// library yet.
    func open(_ url: URL) {
        guard mayLeaveLibrary() else { return }
        recents.beginAccess(to: url)
        guard Library.isLibrary(url) else {
            // A plain folder is a reasonable thing to drop; say what is missing
            // and what to do rather than only refusing.
            errorMessage =
                Loc.string(
                    "“%@” is not a Shelf library. Use New Library… to make one there, or open a "
                        + "folder that already holds one.", url.lastPathComponent)
            return
        }
        Task { await load(url) }
    }

    func open(recent entry: RecentLibrary) {
        guard let url = recents.openable(entry) else {
            errorMessage = Loc.string("“%@” is not available right now. Is the disk connected?", entry.name)
            return
        }
        open(url)
    }

    /// - Parameter rebuilding: reads the folders even when the index is fine.
    ///   Here and not after it, because a second rebuild would take away what
    ///   the first one had to say about a damaged index.
    private func load(_ url: URL, rebuilding: Bool = false) async {
        let started = opening.begin()
        isLoading = true
        // Only the newest opening may say that nothing is loading any more.
        defer { if opening.isCurrent(started) { isLoading = false } }
        TimingLog.shared.libraryOpenBegan(url.lastPathComponent)
        do {
            let found = try await opening.result(of: {
                // What was typed last is on its way to the disk. The same
                // library may be the one that is opened again.
                openEdit.finish()
                await pendingWrites.finish()
                let (library, descriptor) = try Library.open(url)
                return (library, descriptor, try await IndexOpening.open(library))
            })
            // Asked again: an import may have been started during the wait.
            guard let (library, descriptor, opened) = found, mayLeaveLibrary() else { return }
            let index = opened.index
            let loader = CoverLoader(library: library)

            forgetLibrary()
            self.library = library
            self.descriptor = descriptor
            // Before anything is read, so the first query is in the order the
            // library was left in rather than in the default one.
            isRestoringViewSettings = true
            order = descriptor.view.order
            viewMode = descriptor.view.mode
            tableColumns = descriptor.view.tableColumns
            hiddenSidebarSections = Set(descriptor.view.hiddenSidebarSections)
            isRestoringViewSettings = false
            savedDevices = descriptor.savedDevices
            self.index = index
            self.loader = loader
            importModel = ImportModel(library: library, index: index)
            onlineMetadata = OnlineMetadataModel(libraryRoot: library.root)
            fillMissingFields?.reset()
            fillMissingFields = FillMissingFieldsModel(
                fetcher: onlineMetadata!.fetcher, libraryRoot: library.root,
                loadImage: { url in
                    try await URLSessionTransport().image(at: url, userAgent: NetworkPolicy.standard.userAgent)
                })
            errorMessage = nil
            syncWarning = library.syncWarning

            await reload()
            // The index is a cache (ADR 0001): without a usable one the
            // library is read from its folders instead of shown as empty.
            if rebuilding || opened.needsRebuild || opened.setAside != nil {
                await rebuild(library, descriptor: descriptor, index: index, setAside: opened.setAside)
            }
            guard self.index === index else { return }
            // A library that has just opened should answer the arrow keys. The
            // grid only becomes focusable once it exists, which is after this
            // load, so the request is made here rather than in an `onAppear`
            // the welcome screen would have swallowed.
            focusGrid()
            TimingLog.shared.entriesReady(entries.count)
            recents.record(library, bookCount: entries.count)

            // Once per open, in the background: a cache over its limit is
            // trimmed oldest first.
            // The menu says how much there is, so it is counted after that.
            Task.detached(priority: .background) { [weak self] in
                await loader.trimDiskCache()
                await self?.refreshCoverCacheSize()
            }

            // A proof script needs to start a real import without driving the
            // Add Books panel through System Events — the same reason
            // `Scripts/smoke.sh` hands a library over on the command line
            // instead of typing into Open Recent. Silent unless
            // `SHELF_AUTO_IMPORT_SOURCE` names a folder (Sprint 13, Teil B/C).
            if let sourcePath = ProcessInfo.processInfo.environment["SHELF_AUTO_IMPORT_SOURCE"] {
                let source = URL(fileURLWithPath: sourcePath, isDirectory: true)
                Task { await self.autoImportForProof(from: source) }
            }
        } catch Library.Failure.damaged {
            pendingRepair = Library(root: url)
        } catch {
            show(error, doing: Loc.string("open %@", url.lastPathComponent))
        }
    }

    /// Repairs the file, opens the library and rebuilds its index, which brings
    /// back every shelf a book stands on.
    func repair(_ damaged: Library) async {
        do {
            try LibraryRepair.run(on: damaged)
        } catch {
            show(error, doing: Loc.string("repair “%@”", damaged.name))
            return
        }
        await load(damaged.root, rebuilding: true)
    }

    // MARK: Closing

    func closeLibrary() {
        guard mayLeaveLibrary() else { return }
        // An opening that is still under way is not wanted any more either.
        opening.begin()
        isLoading = false
        forgetLibrary()
    }

    /// Everything the window knows about the library it is leaving: its books,
    /// and the filter, the messages and the sheets that are about them. A plan
    /// made for one library and pressed in the next would act on the wrong
    /// folders.
    private func forgetLibrary() {
        // Belongs to the library being left, so before anything is forgotten.
        openEdit.finish()
        session.begin()
        search.stop()
        undoSteps.dropAll(for: self)
        library = nil
        descriptor = nil
        index = nil
        loader = nil
        importModel = nil
        onlineMetadata = nil
        fillMissingFields?.reset()
        fillMissingFields = nil
        entries = []
        visible = []
        filter = .everything
        selectedBookID = nil
        coversOnDisk = []
        coverCacheBytes = 0
        savedDevices = []
        devices.forgetLibrary()
        forgetSheets()
        errorMessage = nil
        syncWarning = nil
        totals = LibraryIndex.Totals()
        tagFacets = []
        authorFacets = []
        seriesFacets = []
        publisherFacets = []
        formatFacets = []
        duplicateReasons = [:]
        duplicateGroups = .none
        warmer.reset()
    }

    private func forgetSheets() {
        isImportSheetPresented = false
        isFetchMetadataSheetPresented = false
        isFillMissingFieldsSheetPresented = false
        isOrphanSheetPresented = false
        orphanedFolders = []
        syncingSavedDeviceID = nil
        pendingBookRemoval = nil
        mergeReport = nil
        organizeSuggestion = nil
        mergePhase = nil
        organizePhase = nil
        epubWritePhase = nil
        similarSpellingsPhase = nil
        fieldStandardizationPhase = nil
        // An export only reads the library it is leaving, and it may finish.
        if case .running = exportPhase { return }
        exportPhase = nil
    }
}
