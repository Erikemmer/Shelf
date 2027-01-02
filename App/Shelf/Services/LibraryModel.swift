import AppKit
import Dispatch
import Observation
import ShelfCore
import os

/// What in the window has the keyboard.
///
/// One value for the whole window rather than a `Bool` per control: see
/// `LibraryModel.focusTarget`.
enum WindowFocus: Hashable {
    case grid
    case search
    /// Something that owns its own focus — the inspector's fields and its tag
    /// field. Naming it is what lets the window's binding step aside instead of
    /// claiming a focus it is not holding.
    case elsewhere
}

/// What the window is looking at, and every action it can take.
///
/// `@MainActor` throughout, with the work handed to actors (`LibraryIndex`,
/// `CoverLoader`) and detached tasks. The rule from Selector: the view model
/// holds state and orchestrates; nothing slow happens on the main actor.
@MainActor
@Observable
final class LibraryModel {
    private static let logger = Logger(subsystem: "de.erikemmer.shelf", category: "library")

    // MARK: What is open

    private(set) var library: Library?
    private(set) var descriptor: LibraryDescriptor?
    /// Every book in the library, in the current sort order. Held whole: 8 000
    /// entries are a few megabytes, and filtering them in memory is under a
    /// millisecond where a query per sidebar click would be a round trip.
    private(set) var entries: [LibraryEntry] = []
    private(set) var isLoading = false
    /// Reading the folders into the index. The window locks its books while it
    /// lasts: the result replaces the whole index, so a book added meanwhile
    /// would be in its folder and in no list.
    private(set) var isRebuilding = false
    /// Books whose cover is in the cache – what "Missing Cover" is answered from.
    /// Which books have a **cover file next to them**, which is what `Missing
    /// Cover` means.
    ///
    /// It used to be the books whose *decoded* cover was in the disk cache —
    /// one directory read, which is what made it cheap, and empty until
    /// something had been drawn. A freshly imported library therefore reported
    /// every book as missing a cover and corrected itself as the grid filled
    /// in. `CoverFile.booksWithACover` asks the folders instead.
    private(set) var coversOnDisk: Set<UUID> = []

    // MARK: What is being shown

    var filter = LibraryFilter.everything {
        didSet {
            guard filter != oldValue else { return }
            // Asking for other books is leaving the one being typed about.
            openEdit.finish()
            refilter()
        }
    }
    /// How the library is ordered, and what the table's header arrow points at.
    ///
    /// Written back to `library.json` whenever it changes, so a library opens
    /// the way it was left. The re-sort is a query rather than a sort in
    /// memory: `BookSort` owns the SQL order, and a second sort here would be a
    /// second answer to "what does by author mean".
    var order: BookOrder = .byTitle {
        didSet {
            // While a library opens, its own load reads the entries.
            guard order != oldValue, !isRestoringViewSettings else { return }
            rememberView()
            reloadEntries()
        }
    }

    /// Grid or table. The same selection, the same keys, the same inspector –
    /// only the drawing differs.
    var viewMode: LibraryViewSettings.Mode = .grid {
        didSet { if viewMode != oldValue { rememberView() } }
    }

    /// SwiftUI's own record of which table columns are hidden and how wide they
    /// are. Kept opaque – see `LibraryViewSettings.tableColumns`.
    var tableColumns: String? {
        didSet { if tableColumns != oldValue { rememberView() } }
    }

    /// Raw identifiers (`SidebarSection.rawValue`) of sidebar sections the user
    /// chose to hide. Persisted per library in `library.json`.
    var hiddenSidebarSections: Set<String> = [] {
        didSet { if hiddenSidebarSections != oldValue { rememberView() } }
    }

    /// User-defined reader profiles with curated sync lists, persisted in
    /// `library.json`.
    private(set) var savedDevices: [SavedDevice] = []

    /// The saved device whose sync sheet is currently open, if any.
    var syncingSavedDeviceID: UUID?

    @ObservationIgnored private var isRestoringViewSettings = false

    /// Saves how the library is being looked at, without touching anything
    /// else in the descriptor.
    private func rememberView() {
        guard !isRestoringViewSettings else { return }
        guard let descriptor else { return }
        let settings = LibraryViewSettings(
            mode: viewMode,
            order: order,
            tableColumns: tableColumns,
            hiddenSidebarSections: hiddenSidebarSections.sorted())
        guard descriptor.view != settings else { return }
        saveSettings { $0.view = settings }
    }

    /// Writes one setting into `library.json` (`Library.update`), and says so
    /// when that fails: the window goes on showing the change, and only a
    /// message tells it from one that was saved.
    private func saveSettings(_ change: (inout LibraryDescriptor) -> Void) {
        guard var descriptor, let library else { return }
        do {
            descriptor = try library.update(descriptor, change)
        } catch {
            change(&descriptor)
            show(error, doing: Loc.string("save the settings of this library"))
        }
        self.descriptor = descriptor
    }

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

    // MARK: Saved devices

    func savedDevice(id: UUID) -> SavedDevice? {
        savedDevices.first { $0.id == id }
    }

    @discardableResult
    func createSavedDevice(name: String) -> SavedDevice {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let device = SavedDevice(name: trimmed.isEmpty ? Loc.string("Kindle") : trimmed)
        savedDevices.append(device)
        persistSavedDevices()
        return device
    }

    func renameSavedDevice(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = savedDevices.firstIndex(where: { $0.id == id }) else { return }
        savedDevices[idx].name = trimmed
        if filter.savedDeviceID == id { filter.savedDeviceName = trimmed }
        persistSavedDevices()
    }

    func deleteSavedDevice(_ id: UUID) {
        savedDevices.removeAll { $0.id == id }
        if filter.savedDeviceID == id {
            filter.savedDeviceID = nil
            filter.savedDeviceName = nil
        }
        if syncingSavedDeviceID == id { syncingSavedDeviceID = nil }
        persistSavedDevices()
    }

    func setRemoveUnselectedOnSync(_ enabled: Bool, for deviceID: UUID) {
        guard let idx = savedDevices.firstIndex(where: { $0.id == deviceID }) else { return }
        guard savedDevices[idx].removeUnselectedOnSync != enabled else { return }
        savedDevices[idx].removeUnselectedOnSync = enabled
        persistSavedDevices()
    }

    func addBooks(_ bookIDs: [UUID], toSavedDevice deviceID: UUID) {
        guard let idx = savedDevices.firstIndex(where: { $0.id == deviceID }) else { return }
        var existing = Set(savedDevices[idx].bookIDs)
        var changed = false
        for id in bookIDs where existing.insert(id).inserted {
            savedDevices[idx].bookIDs.append(id)
            changed = true
        }
        guard changed else { return }
        persistSavedDevices()
        if filter.savedDeviceID == deviceID { applyFilter(matching: nil) }
    }

    func removeBooks(_ bookIDs: [UUID], fromSavedDevice deviceID: UUID) {
        guard let idx = savedDevices.firstIndex(where: { $0.id == deviceID }) else { return }
        let removeSet = Set(bookIDs)
        let before = savedDevices[idx].bookIDs.count
        savedDevices[idx].bookIDs.removeAll { removeSet.contains($0) }
        guard savedDevices[idx].bookIDs.count != before else { return }
        persistSavedDevices()
        if filter.savedDeviceID == deviceID { applyFilter(matching: nil) }
    }

    func recordSyncedDigests(
        _ digests: [UUID: String],
        removedBookIDs: Set<UUID>,
        for deviceID: UUID
    ) {
        guard let idx = savedDevices.firstIndex(where: { $0.id == deviceID }) else { return }
        for (bookID, digest) in digests where !digest.isEmpty {
            savedDevices[idx].syncedDigests[bookID] = digest
        }
        for bookID in removedBookIDs {
            savedDevices[idx].syncedDigests.removeValue(forKey: bookID)
        }
        persistSavedDevices()
    }

    @discardableResult
    func importBooksFromConnectedDevice(_ device: ConnectedDevice, into deviceID: UUID) -> Int {
        guard let idx = savedDevices.firstIndex(where: { $0.id == deviceID }) else { return 0 }
        let files = devices.files(on: device)
        let known = Set(entries.map(\.id))
        var existing = Set(savedDevices[idx].bookIDs)
        var added = 0
        for file in files {
            guard let bookID = file.bookID, known.contains(bookID) else { continue }
            if existing.insert(bookID).inserted {
                savedDevices[idx].bookIDs.append(bookID)
                added += 1
            }
            if savedDevices[idx].syncedDigests[bookID] == nil,
                let digest = devices.knownDigest(of: file, on: device)
            {
                savedDevices[idx].syncedDigests[bookID] = digest
            }
        }
        if added > 0 {
            persistSavedDevices()
            if filter.savedDeviceID == deviceID { applyFilter(matching: nil) }
        }
        return added
    }

    private func persistSavedDevices() {
        saveSettings { $0.savedDevices = savedDevices }
    }
    /// The books the grid shows: `entries` after the filter and the search.
    private(set) var visible: [LibraryEntry] = []
    /// The book the inspector shows and the arrow keys move from.
    ///
    /// Also the *anchor* of a multiple selection: ⇧-click selects from here to
    /// there, and every selection has exactly one of these, so "the book being
    /// looked at" is never ambiguous even when twelve are highlighted.
    var selectedBookID: UUID? {
        didSet {
            guard selectedBookID != oldValue else { return }
            // A plain move of the anchor — arrow keys, a filter hiding the old
            // one — is a selection of one. Anything that means otherwise goes
            // through `select(_:extending:toggling:)` and sets both.
            selection = selectedBookID.map { [$0] } ?? []
            selectionChanged()
        }
    }

    /// Every selected book, the anchor included.
    ///
    /// A set and not an array: the order of a selection carries no meaning —
    /// what carries meaning is the order of the grid, which `selectedEntries`
    /// reads back off `visible`. Keeping an order here would invent a second
    /// one that only the selection knows about.
    private(set) var selection: Set<UUID> = [] {
        didSet {
            guard selection != oldValue else { return }
            // What was typed still belongs to the books it was typed for, and a
            // note about a refused value to nobody else either.
            openEdit.finish()
            fieldRejection = nil
            // A half-typed tag is nobody's yet. The field itself is emptied by
            // the inspector, which rebuilds it for another selection.
            tagDraft = ""
        }
    }

    /// The inspector field being typed into. Whatever is about to take the
    /// field away, or the book behind it, finishes it first.
    @ObservationIgnored let openEdit = OpenEdit()

    /// Cover size in points, driven by the slider and ⌘±.
    var coverSide: CGFloat = 160 {
        didSet { noteInteraction() }
    }
    static let coverSideRange: ClosedRange<CGFloat> = 90...320
    static let coverSideStep: CGFloat = 30

    var isInspectorShown = true {
        didSet { if !isInspectorShown { openEdit.finish() } }
    }

    // MARK: Who has the keyboard

    /// Where the keyboard should go. The window keeps *one* focus state and
    /// this is how anything asks it to move.
    ///
    /// Two independent `@FocusState` bindings — one on the grid, one on the
    /// search field — cannot hand the keyboard to each other: setting the
    /// grid's to `true` while the field's is still `true` asks SwiftUI to
    /// focus two things, and which one wins is a race. Sprint 2b lost that
    /// race often enough to ship with "clicking a cover does not reliably take
    /// the keyboard from the search field" in the backlog. One binding with an
    /// enum value has no such state: `.grid` is not `.search`, so moving to one
    /// *is* leaving the other.
    ///
    /// A counter beside it, because "focus the search field" has to work twice
    /// in a row — pressing ⌘F while the field already holds the keyboard is a
    /// request, not a no-op, and a value that is already what it should be
    /// produces no `onChange`.
    private(set) var focusTarget: WindowFocus = .grid
    private(set) var focusRequest = 0

    func focusSearch() {
        focusTarget = .search
        focusRequest += 1
    }

    /// Clicking a cover, Escape in the search field, ⏎ in the search field.
    /// After this the editing keys land on the book rather than in the box.
    func focusGrid() {
        focusTarget = .grid
        focusRequest += 1
    }

    // MARK: The sidebar's contents

    private(set) var totals = LibraryIndex.Totals()
    private(set) var tagFacets: [LibraryIndex.Facet] = []
    private(set) var authorFacets: [LibraryIndex.Facet] = []
    private(set) var seriesFacets: [LibraryIndex.Facet] = []
    private(set) var publisherFacets: [LibraryIndex.Facet] = []
    private(set) var formatFacets: [LibraryIndex.Facet] = []
    /// Which books look like copies of another, and by which of the three
    /// rules. Asked of the index once per reload rather than per filter: it is
    /// three queries and a fold over every title, which is worth doing once for
    /// 5 000 books and not once per click.
    private(set) var duplicateReasons: [UUID: Set<DuplicateReason>] = [:]

    /// The same books, sorted into the two collections the sidebar shows:
    /// what is certainly a copy and what only looks like one
    /// (`DuplicateGroups`). Derived from `duplicateReasons` in one place so the
    /// counts and the filter cannot drift apart.
    private(set) var duplicateGroups = DuplicateGroups.none

    // MARK: Messages

    /// Shown as a banner over the content. Cleared by the next successful action.
    private(set) var errorMessage: String?
    /// The warning a library in a synced folder gets (CONCEPT §12).
    private(set) var syncWarning: String?

    // MARK: Import

    var isImportSheetPresented = false
    private(set) var importModel: ImportModel?
    /// True from the moment a quit is asked for, while an import is running,
    /// until its short last batch has actually flushed (or a person has
    /// skipped the wait) — what `ImportSheet` shows in place of the ordinary
    /// running progress. `AppDelegate.performTermination()` is the only
    /// writer (`docs/BACKLOG.md`, Sprint 13, Teil A found the wait itself can
    /// run up to about twenty seconds against a large in-flight backlog, and
    /// a silent one just invites an impatient Force Quit).
    var isWaitingToQuitForImport = false

    // MARK: Online metadata

    var isFetchMetadataSheetPresented = false
    /// Made when a library is opened, because it needs the library's root to
    /// put a fetched cover beside the right book.
    private(set) var onlineMetadata: OnlineMetadataModel?
    /// "Fill Missing Fields…" (Sprint 18, Teil C4). Shares `onlineMetadata`'s
    /// own `MetadataFetcher` rather than opening a second one, so both
    /// features' calls are paced against each other.
    private(set) var fillMissingFields: FillMissingFieldsModel?
    var isFillMissingFieldsSheetPresented = false

    // MARK: Orphaned folders

    /// `Library ▸ Find Orphaned Folders…`. The list is what the sheet shows and
    /// what a confirmation names; it is never acted on by itself.
    // MARK: Devices

    /// What is plugged in, what is on it, and how far a transfer has got.
    ///
    /// Its own model, like `ImportModel`: a device appearing has nothing to do
    /// with the library's state, and a transfer has to survive the sheet being
    /// closed. What this model adds is the joining — a transfer needs the
    /// library's entries and its root, and those are here.
    let devices = DeviceModel()
    var isDeviceContentsSheetPresented = false

    var isOrphanSheetPresented = false
    private(set) var orphanedFolders: [OrphanedFolder] = []
    private(set) var isScanningForOrphans = false

    // MARK: Services

    let recents = RecentLibrariesStore()
    /// `UpdaterModel.availableUpdateVersion`; `Shelf ▸ Check for Updates…`
    /// calls `updater.checkForUpdates()`.
    let updater = UpdaterModel()
    let warmer = CoverWarmer()
    private(set) var loader: CoverLoader?
    @ObservationIgnored private var index: LibraryIndex?
    /// Counts what is open, so that a late answer about one library is not
    /// shown in the next.
    @ObservationIgnored private let session = LibrarySession()
    /// The same for the way there: of two libraries asked for in quick
    /// succession, the second is the one that opens.
    @ObservationIgnored private let opening = LibrarySession()
    /// Every undo step this model makes goes through here (`record`, `registerUndo`).
    @ObservationIgnored private let undoSteps = UndoSteps()
    /// The metadata and cover writes edits have started, one after another.
    @ObservationIgnored private let pendingWrites = PendingWrites()
    /// Cleared 250 ms after the last scroll or key press, which is when warming
    /// may start again.
    @ObservationIgnored private var interaction = InteractionWindow()
    @ObservationIgnored private var interactionTask: Task<Void, Never>?
    @ObservationIgnored private let search = LibrarySearch()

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

    /// Whether something is moving or writing books, or working out how to, and
    /// would go on in whatever library is open when it is done.
    var isWritingBooks: Bool {
        if isRebuilding || isImportRunning { return true }
        // Pressed, and still loading covers: leaving now would drop them
        // without a word.
        if fillMissingFields?.isApplying == true || onlineMetadata?.isFetchingCover == true { return true }
        // A run whose sheet is gone. An export only reads what it leaves.
        if bookRun.isRunning, exportPhase == nil { return true }
        switch organizePhase {
        case .planning, .running: return true
        case .ready, .done, nil: break
        }
        switch mergePhase {
        case .planning, .running: return true
        case .ready, .done, nil: break
        }
        switch epubWritePhase {
        case .planning, .running: return true
        case .ready, .done, nil: return false
        }
    }

    /// Asked by everything that opens or closes a library. A folder dropped on
    /// the Dock icon comes past every disabled menu item, so it says why not.
    private func mayLeaveLibrary() -> Bool {
        guard let library, isWritingBooks else { return true }
        errorMessage = Loc.string(
            "Shelf is still working on the books of “%@”. Wait until it is done, or stop it, and "
                + "try again.", library.name)
        return false
    }

    /// What is open or going in this library (`LibraryOccupancy`).
    private var occupancy: LibraryOccupancy {
        var open: Set<LibraryWork> = []
        if isRebuilding { open.insert(.rebuild) }
        if isImportSheetPresented || isImportRunning || importModel?.phase.isBusy == true {
            open.insert(.importing)
        }
        if organizePhase != nil { open.insert(.organize) }
        if mergePhase != nil { open.insert(.merge) }
        if epubWritePhase != nil { open.insert(.bookFileWrite) }
        if isOrphanSheetPresented { open.insert(.orphans) }
        return LibraryOccupancy(
            open: open, isRunning: isLoading || isRebuilding || isImportRunning || bookRun.isRunning)
    }

    /// For the menu items of the commands that move books or write the index.
    var isChangingBooks: Bool { !occupancy.mayOpen }

    /// Asked by every one of those commands before it opens anything.
    private func mayOpen() -> Bool { occupancy.mayOpen || refuseAsBusy() }

    /// Asked again by the button that carries a plan out.
    private func mayRun(_ work: LibraryWork) -> Bool { occupancy.mayRun(work) || refuseAsBusy() }

    private func refuseAsBusy() -> Bool {
        errorMessage = Loc.string(
            "“%@” is busy with something else. Finish or close that first, and try again.", library?.name ?? "")
        return false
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

    /// A library whose `library.json` is damaged, waiting for an answer to
    /// `LibraryRepairDialog`. Nothing in it is written before that.
    var pendingRepair: Library?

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

    /// Starts watching for devices. Called once, when the window appears: a
    /// reader plugged in before a library is open still belongs in the
    /// sidebar, and the section says so whether or not there is a library.
    func startWatchingDevices() {
        devices.start()
    }

    func stopWatchingDevices() {
        devices.stop()
    }

    // MARK: Sending books to a device

    /// The books the grid dragged onto a device.
    func sendToDevice(bookIDs: Set<UUID>, device: ConnectedDevice) {
        send(entries.filter { bookIDs.contains($0.id) }, to: device)
    }

    /// ⌘⇧S, and the device row's context menu.
    func sendSelectionToDevice(_ device: ConnectedDevice?) {
        guard let device = device ?? devices.selectedDevice else { return }
        send(selectedEntries, to: device)
    }

    private func send(_ books: [LibraryEntry], to device: ConnectedDevice) {
        guard let library, !books.isEmpty else { return }
        devices.selectedDeviceID = device.id
        Task { await devices.prepareTransfer(of: books, to: device, libraryRoot: library.root) }
    }

    /// Runs the transfer the sheet is showing.
    func runTransfer() {
        devices.runTransfer(entries: entries)
    }

    /// "Treat this volume as device…" — remembered for this session only.
    func treatVolumeAsDevice(_ volume: MountedVolume, as profileID: String) {
        if let refusal = devices.treat(volume, as: profileID, entries: entries, libraryRoot: library?.root) {
            errorMessage = refusal
        }
    }

    /// The same, through an open panel — and the only route that works for a
    /// volume the sandbox has not already let Shelf into.
    ///
    /// **Why there is a panel at all.** The app sandbox grants
    /// `files.removable-volumes` for real removable media; it does **not** cover
    /// a mounted disk image, and it is not a promise about every volume a person
    /// might plug in. Measured in Sprint 5: with the entitlement in place, the
    /// app could read a disk image's *name and free space* and could not list
    /// its directory, so a Kobo made out of an image showed "0 books" with five
    /// on it. Choosing the volume in an open panel is what the sandbox takes as
    /// permission, and it is the same act the library folder already needs.
    ///
    /// It is therefore not only the way in when no marker matches. It is also
    /// the way in when the sandbox will not let Shelf look.
    func presentDeviceVolumePanel(as profileID: String) {
        guard let profile = DeviceProfiles.profile(id: profileID) else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Volumes", isDirectory: true)
        panel.prompt = Loc.string("Use as %@", profile.name)
        panel.message = Loc.string("Choose the volume to treat as a %@.", profile.name)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        treatVolumeAsDevice(DeviceWatcher.volume(at: url), as: profileID)
    }

    func showDeviceContents(_ device: ConnectedDevice?) {
        guard let device = device ?? devices.selectedDevice else { return }
        devices.selectedDeviceID = device.id
        isDeviceContentsSheetPresented = true
    }

    /// Opens the confirmation. Nothing is deleted until its own button is
    /// pressed (ADR 0014).
    func askToDeleteFromDevice(_ files: [DeviceFile], on device: ConnectedDevice) {
        isDeviceContentsSheetPresented = false
        devices.askToDelete(files, on: device, entries: entries)
    }

    func confirmDeleteFromDevice() {
        devices.confirmDelete(entries: entries)
    }

    /// Books that are on a connected device — the grid's badge.
    var booksOnDevice: Set<UUID> { devices.booksOnDevice }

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
        pendingMerge = nil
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

    private func reloadEntries() {
        Task { await reload() }
    }

    /// Applies the filter and the search to `entries`.
    ///
    /// The facets are matched in memory; only the text search goes to the index,
    /// because only FTS5 can answer it.
    private func refilter() {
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

    private func applyFilter(matching ids: Set<UUID>?) {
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

    // MARK: Selection

    var selectedEntry: LibraryEntry? {
        guard let selectedBookID else { return nil }
        return visible.first { $0.id == selectedBookID } ?? entries.first { $0.id == selectedBookID }
    }

    var selectedIndex: Int? {
        guard let selectedBookID else { return nil }
        return visible.firstIndex { $0.id == selectedBookID }
    }

    /// The books an action applies to, in the order they are on screen.
    ///
    /// `visible` first so a rating applied to twelve books happens in the order
    /// somebody sees them, and `entries` afterwards for a book the filter has
    /// since hidden — a selection outliving a filter change is better than an
    /// action silently skipping part of it.
    var selectedEntries: [LibraryEntry] {
        guard !selection.isEmpty else { return [] }
        var found = visible.filter { selection.contains($0.id) }
        if found.count < selection.count {
            let missing = selection.subtracting(found.map(\.id))
            found += entries.filter { missing.contains($0.id) }
        }
        return found
    }

    /// Whether more than one book is selected — what the inspector asks before
    /// it decides between a value and "Mixed".
    var hasMultipleSelection: Bool { selection.count > 1 }

    func select(_ entry: LibraryEntry) {
        selectedBookID = entry.id
    }

    /// A click, with whatever was held down.
    ///
    /// ⇧ extends from the anchor, ⌘ adds or removes one, neither replaces the
    /// selection — the three gestures every list on this platform has. The
    /// anchor moves to the clicked book in all three cases: it is the book the
    /// inspector shows, and clicking a book while holding ⌘ is still a
    /// statement about which book you mean.
    func select(_ entry: LibraryEntry, extending: Bool, toggling: Bool) {
        if extending, let anchor = selectedBookID,
            let from = visible.firstIndex(where: { $0.id == anchor }),
            let to = visible.firstIndex(where: { $0.id == entry.id })
        {
            let range = from <= to ? from...to : to...from
            selection = Set(visible[range].map(\.id))
            // Set directly: going through `selectedBookID` would reset the
            // selection to one book, because that is what a plain move means.
            setAnchorKeepingSelection(entry.id)
            return
        }
        if toggling {
            if selection.contains(entry.id), selection.count > 1 {
                selection.remove(entry.id)
                if selectedBookID == entry.id {
                    setAnchorKeepingSelection(selection.first)
                }
                return
            }
            selection.insert(entry.id)
            setAnchorKeepingSelection(entry.id)
            return
        }
        selectedBookID = entry.id
    }

    /// The whole selection at once — what a table's own selection binding sets.
    ///
    /// The anchor is kept if it is still in there, and otherwise moved to
    /// whichever of the selected books comes first on screen: the inspector has
    /// to show one of the books that are selected, not one that is not.
    func replaceSelection(_ ids: Set<UUID>) {
        guard ids != selection else { return }
        if let anchor = selectedBookID, ids.contains(anchor) {
            selection = ids
            return
        }
        let first = visible.first { ids.contains($0.id) }?.id ?? ids.first
        selection = ids
        setAnchorKeepingSelection(first)
    }

    func selectAll() {
        guard !visible.isEmpty else { return }
        selection = Set(visible.map(\.id))
        if selectedBookID == nil || !selection.contains(selectedBookID ?? UUID()) {
            setAnchorKeepingSelection(visible.first?.id)
        }
    }

    /// Moves the anchor without collapsing the selection to it.
    ///
    /// `selectedBookID`'s own `didSet` means "one book is selected now", which
    /// is right for an arrow key and wrong for a ⇧-click. Both are needed, so
    /// the selection is put back after the anchor moves.
    private func setAnchorKeepingSelection(_ id: UUID?) {
        let keep = selection
        selectedBookID = id
        selection = keep.isEmpty ? (id.map { [$0] } ?? []) : keep
    }

    func selectNext() {
        move(by: 1)
    }

    func selectPrevious() {
        move(by: -1)
    }

    /// One row down or up in the grid. The columns are decided by the view, so
    /// it tells the model how wide a row is.
    var gridColumns = 1

    func selectRowBelow() {
        move(by: SelectionRule.rowStep(mode: viewMode, gridColumns: gridColumns))
    }

    func selectRowAbove() {
        move(by: -SelectionRule.rowStep(mode: viewMode, gridColumns: gridColumns))
    }

    func selectFirst() {
        selectedBookID = visible.first?.id
    }

    func selectLast() {
        selectedBookID = visible.last?.id
    }

    private func move(by offset: Int) {
        guard !visible.isEmpty else { return }
        noteInteraction()
        let current = selectedIndex ?? 0
        let next = min(max(current + offset, 0), visible.count - 1)
        selectedBookID = visible[next].id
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

    private func selectionChanged() {
        warmVisible()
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

    private func warmVisible() {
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

    // MARK: Adding books

    func presentAddBooksPanel() {
        guard let importModel, mayOpen() else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = Loc.string("Choose")
        panel.message = Loc.string("Choose books or a folder of books to add.")
        panel.allowedContentTypes = []
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        isImportSheetPresented = true
        Task { await importModel.examine(panel.urls) }
    }

    /// Adds another file to the book that is selected.
    ///
    /// The same operation as dragging a second file onto the window, and it
    /// goes through the same `ImportPlanner`, with one difference: the book is
    /// handed along. The person has already said which one it is, and a
    /// `scan.pdf` cannot. The file becomes an `.addFormat` into the folder that
    /// book has (ADR 0002, decision 8). Nothing here writes over a file that is
    /// there — a file of the same name in the folder is refused by the runner,
    /// not overwritten.
    ///
    /// A *second copy of a format the book already has* is skipped as a
    /// duplicate, and the sheet says so before anything is copied. That is the
    /// planner's judgement and not this method's, which is the point of not
    /// having a second path for it.
    func presentAddFormatPanel() {
        guard let importModel, let entry = selectedEntry, mayOpen() else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = Loc.string("Add")
        panel.message = Loc.string(
            "Choose another file for this book. It is copied in beside the ones that are there; "
                + "nothing is written over.")
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        isImportSheetPresented = true
        Task { await importModel.examine(panel.urls, addingTo: entry) }
    }

    /// Shows one of a book's files in the Finder – the file, not the folder.
    func revealInFinder(_ format: BookFormat, of entry: LibraryEntry) {
        guard let library else { return }
        let url = library.root
            .appendingPathComponent(entry.folder, isDirectory: true)
            .appendingPathComponent(format.fileName)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// Hands one particular file to whatever reads it. Shelf is not a reader
    /// (CONCEPT §1); the file is opened and never modified.
    func open(_ format: BookFormat, of entry: LibraryEntry) {
        guard let library else { return }
        let url = library.root
            .appendingPathComponent(entry.folder, isDirectory: true)
            .appendingPathComponent(format.fileName)
        NSWorkspace.shared.open(url)
    }

    // MARK: Sending one format file to the Trash

    /// What went wrong the last time a format file was sent to the Trash or
    /// brought back, shown under the formats list in the inspector. Cleared
    /// by the next attempt, in either direction.
    private(set) var formatDisposalMessage: (text: String, detail: String?)?

    func clearFormatDisposalMessage() { formatDisposalMessage = nil }

    /// Sends one of a book's format files to the Trash, keeping the book.
    ///
    /// The core refuses on its own when this would take the book's last file
    /// (`FormatDisposal.Refusal.lastFormat`) — the context menu also disables
    /// itself in that case (`InspectorView`), so reaching the refusal here
    /// would mean the two disagreed, not that a person did something wrong.
    /// Unlike a cover, the file's bytes are never held in memory: `restore`
    /// works from the Trash path `FormatDisposal.remove` reports, hashed
    /// before it is trusted (ADR 0002), which is what makes this undoable at
    /// all for a file that can be tens of megabytes.
    func removeFormat(_ format: BookFormat, from entry: LibraryEntry, undoManager: UndoManager?) {
        guard let library else { return }
        formatDisposalMessage = nil
        do {
            let result = try FormatDisposal.remove(format, from: entry, library: library)
            registerFormatRemovalUndo(result, undoManager: undoManager)
            startFormatRemoval(result, from: entry)
        } catch let refusal as FormatDisposal.Refusal {
            formatDisposalMessage = (Loc.core(refusal.message), refusal.detail)
        } catch {
            formatDisposalMessage = (error.localizedDescription, nil)
        }
    }

    /// Puts the matching restoration on the opposite stack, named the same
    /// way every other undo in this file is: synchronously, before the write
    /// itself is dispatched (`registerCoverUndo` explains why the order
    /// matters for ⇧⌘Z).
    private func registerFormatRemovalUndo(_ result: FormatDisposal.Result, undoManager: UndoManager?) {
        registerUndo(Loc.string("Move to Trash"), on: undoManager) { model in
            model.performFormatRestoration(result, undoManager: undoManager)
        }
    }

    /// The write half of `removeFormat`: takes the format out of the index
    /// and out of what the window shows. The file itself is already gone —
    /// `FormatDisposal.remove` moved it synchronously — so registering the
    /// undo before this runs can never race a write that has not happened
    /// yet.
    private func startFormatRemoval(_ result: FormatDisposal.Result, from entry: LibraryEntry) {
        startIndexing(
            doing: Loc.string("update the index after moving “%@” to the Trash", result.format.fileName)
        ) { model in
            if let now = model.entries.first(where: { $0.id == entry.id }) {
                model.replace(now.removing(result.format))
            }
        } index: { model, index in
            try await index.save(model.latest(entry, in: index).removing(result.format))
        }
    }

    /// Brings the index level with a file or a folder that has just been moved.
    ///
    /// In the line of the pending writes, because a rebuild may be reading the
    /// folders at this moment. What it found before the move replaces the whole
    /// index, and a book brought back with ⌘Z would be gone again.
    ///
    /// The window does not wait: the next step looks a book up in `entries`, and
    /// "is this its last file?" must not be answered from before this one. It is
    /// told a second time afterwards, because a rebuild reads `entries` anew.
    private func startIndexing(
        doing what: String, inWindow show: @escaping @MainActor (LibraryModel) -> Void,
        index write: @escaping @MainActor (LibraryModel, LibraryIndex) async throws -> Void
    ) {
        guard let index else { return }
        show(self)
        refilter()
        pendingWrites.enqueue {
            do {
                try await write(self, index)
                guard self.index === index else { return }
                show(self)
                self.totals = try await index.totals(coversOnDisk: self.coversOnDisk)
                self.refilter()
            } catch {
                self.show(error, doing: what)
            }
        }
    }

    /// What the registered undo calls: puts the file back into the book's
    /// folder — where that is today, not where it was — verified by hash
    /// against the Trash copy, and puts a matching redo (removing it again) on
    /// the opposite stack.
    private func performFormatRestoration(_ removed: FormatDisposal.Result, undoManager: UndoManager?) {
        guard let library else { return }
        formatDisposalMessage = nil
        guard let entry = entries.first(where: { $0.id == removed.format.bookID }) else {
            // The book itself is gone, merged or in the Trash. The file stays
            // in the Trash, and that is said rather than left to be noticed.
            let failure = FormatDisposal.RestoreFailure.cannotMove("")
            formatDisposalMessage = (Loc.core(failure.message), nil)
            return
        }
        let result = removed.movedAlong(to: entry.folder)
        do {
            try FormatDisposal.restore(result, library: library, makeHasher: SHA256Hasher.factory)
        } catch let failure as FormatDisposal.RestoreFailure {
            formatDisposalMessage = (Loc.core(failure.message), failure.detail)
            return
        } catch {
            formatDisposalMessage = (error.localizedDescription, nil)
            return
        }
        registerUndo(Loc.string("Move to Trash"), on: undoManager) { model in
            model.performFormatRemoval(result, undoManager: undoManager)
        }
        startFormatRestoration(result, to: entry)
    }

    /// The redo half of `performFormatRestoration`: removes the file again,
    /// the same write `removeFormat` does, without re-showing the
    /// confirmation — a redo is not a fresh request.
    private func performFormatRemoval(_ result: FormatDisposal.Result, undoManager: UndoManager?) {
        guard let library, let entry = entries.first(where: { $0.id == result.format.bookID }) else { return }
        formatDisposalMessage = nil
        do {
            let redone = try FormatDisposal.remove(result.format, from: entry, library: library)
            registerFormatRemovalUndo(redone, undoManager: undoManager)
            startFormatRemoval(redone, from: entry)
        } catch let refusal as FormatDisposal.Refusal {
            formatDisposalMessage = (Loc.core(refusal.message), refusal.detail)
        } catch {
            formatDisposalMessage = (error.localizedDescription, nil)
        }
    }

    private func startFormatRestoration(_ result: FormatDisposal.Result, to entry: LibraryEntry) {
        startIndexing(
            doing: Loc.string("update the index after bringing back “%@”", result.format.fileName)
        ) { model in
            if let now = model.entries.first(where: { $0.id == entry.id }) {
                model.replace(now.adding(result.format))
            }
        } index: { model, index in
            try await index.save(model.latest(entry, in: index).adding(result.format))
        }
    }

    // MARK: Sending a whole book to the Trash

    /// The book a "Move Book to Trash…" was clicked on, while the
    /// confirmation naming it and its files is on screen. `nil` the rest of
    /// the time.
    var pendingBookRemoval: LibraryEntry?

    /// Sends a book's whole folder to the Trash and takes it out of the
    /// index — the deliberate, explicit command CLAUDE.md's own list of what
    /// may ever be removed names narrowly (a duplicate, a stray "My
    /// Clippings", …), never a routine part of looking at a book.
    /// `FormatDisposal.removeFormat` is the other half: it removes one file
    /// and refuses when it would be the book's last one; this removes the
    /// book entirely, on purpose, and never as a side effect of that refusal.
    func removeBook(_ entry: LibraryEntry, undoManager: UndoManager?) {
        guard let library else { return }
        errorMessage = nil
        do {
            let result = try BookDisposal.remove(entry, library: library)
            // Without a folder nothing went to the Trash, and nothing can come
            // back out of it.
            if result.trashedAt != nil { registerBookRemovalUndo(result, undoManager: undoManager) }
            startBookRemoval(result)
        } catch let refusal as BookDisposal.Refusal {
            errorMessage = [Loc.core(refusal.message), refusal.detail].compactMap { $0 }.joined(separator: " ")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func registerBookRemovalUndo(_ result: BookDisposal.Result, undoManager: UndoManager?) {
        registerUndo(Loc.string("Move Book to Trash"), on: undoManager) { model in
            model.performBookRestoration(result, undoManager: undoManager)
        }
    }

    /// The write half of `removeBook`: takes the book out of the index and
    /// out of what the window shows. The folder itself is already gone —
    /// `BookDisposal.remove` moved it synchronously — so registering the
    /// undo before this runs can never race a write that has not happened
    /// yet.
    private func startBookRemoval(_ result: BookDisposal.Result) {
        startIndexing(
            doing: Loc.string("update the index after moving “%@” to the Trash", result.entry.book.title)
        ) { model in
            model.removeEntry(id: result.entry.id)
        } index: { _, index in
            try await index.delete(id: result.entry.id)
        }
    }

    /// What the registered undo calls: puts the folder back, every file
    /// verified by hash against the Trash copy, and puts a matching redo
    /// (removing it again) on the opposite stack.
    private func performBookRestoration(_ result: BookDisposal.Result, undoManager: UndoManager?) {
        guard let library else { return }
        errorMessage = nil
        do {
            try BookDisposal.restore(result, library: library, makeHasher: SHA256Hasher.factory)
        } catch let failure as BookDisposal.RestoreFailure {
            errorMessage = [Loc.core(failure.message), failure.detail].compactMap { $0 }.joined(separator: " ")
            return
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        registerUndo(Loc.string("Move Book to Trash"), on: undoManager) { model in
            model.performBookRemoval(result, undoManager: undoManager)
        }
        startBookRestoration(result)
    }

    /// The redo half of `performBookRestoration`: removes the book again,
    /// without re-showing the confirmation — a redo is not a fresh request.
    private func performBookRemoval(_ result: BookDisposal.Result, undoManager: UndoManager?) {
        guard let library, let entry = entries.first(where: { $0.id == result.entry.id }) else { return }
        errorMessage = nil
        do {
            let redone = try BookDisposal.remove(entry, library: library)
            registerBookRemovalUndo(redone, undoManager: undoManager)
            startBookRemoval(redone)
        } catch let refusal as BookDisposal.Refusal {
            errorMessage = [Loc.core(refusal.message), refusal.detail].compactMap { $0 }.joined(separator: " ")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func startBookRestoration(_ result: BookDisposal.Result) {
        startIndexing(
            doing: Loc.string("update the index after bringing back “%@”", result.entry.book.title)
        ) { model in
            // A rebuild may have found the folder first.
            guard !model.entries.contains(where: { $0.id == result.entry.id }) else { return }
            model.entries.append(result.entry)
        } index: { model, index in
            try await index.save(model.latest(result.entry, in: index))
        }
    }

    /// Takes one entry out of both arrays the window reads from. The
    /// opposite of `replace(_:)`, which every write until now only ever
    /// needed the "still here, different values" half of.
    ///
    /// The selection goes to the neighbour, and to the other selected books
    /// where there are any. Left to the filter it went to the first book of the
    /// library, which threw whoever was tidying a list back to its top.
    private func removeEntry(id: UUID) {
        let neighbour = SelectionRule.afterRemoving(id, from: visible.map(\.id))
        entries.removeAll { $0.id == id }
        visible.removeAll { $0.id == id }
        selection.remove(id)
        guard selectedBookID == id else { return }
        if let other = visible.first(where: { selection.contains($0.id) }) {
            setAnchorKeepingSelection(other.id)
        } else {
            selectedBookID = neighbour
        }
    }

    // MARK: Merging books

    enum MergePhase: Equatable {
        case planning
        /// The preview. Nothing has moved.
        case ready(BookMergePlan)
        case running(BookMergeRunner.Progress)
        case done(groupCount: Int, bookCount: Int, failures: [BookMergeRunner.GroupFailure])
    }

    var mergePhase: MergePhase?
    /// Whether there is a manifest to undo, so a sheet can offer it.
    private(set) var canUndoMerge = false

    /// Opens the preview for an explicit multi-selection — "Merge Books…".
    /// The lowest book number survives, the same default the bulk command
    /// uses; nothing here yet lets a person choose a different one on
    /// purpose (`docs/BACKLOG.md`).
    func beginMerge(_ selected: [LibraryEntry]) {
        guard selected.count > 1, mayOpen() else { return }
        mergePhase = .planning
        Task { await planMerge(groups: [MergeGroup(bookIDs: selected.map(\.id))]) }
    }

    /// Opens the preview for every group B3's own rule finds safe across the
    /// *whole* library — "Merge All Safe Groups…", offered from the
    /// Duplicates collection.
    func beginMergeAllSafeGroups() {
        guard mayOpen() else { return }
        mergePhase = .planning
        Task {
            guard let index else {
                mergePhase = nil
                return
            }
            do {
                let allEntries = try await index.allEntries()
                await planMerge(groups: MergeCandidates.certainGroups(among: allEntries))
            } catch {
                mergePhase = nil
                show(error, doing: Loc.string("look for books that are safe to merge"))
            }
        }
    }

    private func planMerge(groups: [MergeGroup]) async {
        await pendingWrites.finish()
        guard let library, let index else { return }
        do {
            let allEntries = try await index.allEntries()
            let entriesByID = Dictionary(uniqueKeysWithValues: allEntries.map { ($0.id, $0) })
            let plan = await Task.detached(priority: .userInitiated) {
                BookMergePlanner.plan(
                    groups: groups, entries: entriesByID, library: library,
                    quality: { url, format in MergeQuality.probe(url: url, format: format) },
                    hasCover: { folder in CoverFile.url(in: folder) != nil })
            }.value
            canUndoMerge = !BookMergeManifest.read(in: library).isEmpty
            mergePhase = .ready(plan)
        } catch {
            mergePhase = nil
            show(error, doing: Loc.string("work out which books can be merged"))
        }
    }

    /// Carries out the preview exactly as shown (ADR 0018) and writes the
    /// survivors' metadata through `BookMergeMetadata`, group by group, so
    /// that a run cut off halfway leaves whole groups behind it.
    func runMerge(_ plan: BookMergePlan) {
        guard let library, let index, mayRun(.merge) else { return }
        mergePhase = .running(BookMergeRunner.Progress(done: 0, total: plan.groups.count, currentTitle: ""))
        let manifest = BookMergeManifest.read(in: library)
        let entriesByID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        let metadata = BookMergeMetadata(library: library, index: index)
        bookRun.start { report in
            try await BookMergeRunner(makeHasher: SHA256Hasher.factory)
                .run(
                    .init(library: library, plan: plan, entries: entriesByID, manifest: manifest),
                    progress: report,
                    finished: { try await metadata.apply($0, entries: entriesByID) })
        } progress: { [weak self] in
            self?.mergePhase = .running($0)
        } finish: { [weak self] result in
            guard let self else { return }
            endBookRun()
            do {
                let outcome = try result.get()
                canUndoMerge = !outcome.manifest.isEmpty
                let bookCount = outcome.groups.reduce(0) { $0 + 1 + $1.absorbedIDs.count }
                mergePhase = .done(
                    groupCount: outcome.groups.count, bookCount: bookCount, failures: outcome.failures)
                await reload()
            } catch {
                mergePhase = nil
                show(error, doing: Loc.string("merge the books"))
            }
        }
    }

    /// Puts every merged group back: every absorbed book's folder and index
    /// entry, every moved or discarded file, and out of the survivor's
    /// metadata what the merge brought. A group that fails stays undoable.
    func undoMerge() {
        guard let library, let index, mayRun(.merge) else { return }
        mergePhase = .running(BookMergeRunner.Progress(done: 0, total: 0, currentTitle: ""))
        let manifest = BookMergeManifest.read(in: library)
        let folders = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.folder) })
        let metadata = BookMergeMetadata(library: library, index: index)
        bookRun.start { report in
            try await BookMergeRunner(makeHasher: SHA256Hasher.factory)
                .undo(
                    manifest, in: library, folders: folders, progress: report,
                    restored: { try await metadata.takeBack($0) })
        } progress: { [weak self] in
            self?.mergePhase = .running($0)
        } finish: { [weak self] result in
            guard let self else { return }
            endBookRun()
            do {
                let outcome = try result.get()
                canUndoMerge = !outcome.manifest.isEmpty
                mergePhase = nil
                await reload()
                if !outcome.failures.isEmpty {
                    errorMessage = Loc.string(
                        "Could not %1$@: %2$@", Loc.string("bring the merged books back"),
                        outcome.failures.map(Summaries.line(for:)).joined(separator: "; "))
                }
            } catch {
                mergePhase = nil
                show(error, doing: Loc.string("bring the merged books back"))
            }
        }
    }

    // MARK: An author's own sort form

    /// What an author's row currently says its sort form is, for an editor
    /// to show as a starting point. Falls back to the derived rule when
    /// nobody has corrected this name yet.
    func authorSort(for name: String) async -> String {
        guard let index else { return AuthorSort.of(name) }
        return (try? await index.authorSort(for: name)) ?? AuthorSort.of(name)
    }

    /// A person's own correction of how an author's name sorts —
    /// `AuthorSort.of` gets a Dutch *van*, a Spanish double surname wrong,
    /// and until this existed there was no way to say so (`docs/BACKLOG.md`).
    ///
    /// Written to `library.json` first — the index is a cache and a rebuild
    /// would otherwise drop the correction silently (ADR 0001) — then to the
    /// live index, so the sidebar and the table sort by it at once, without
    /// waiting for a rebuild nobody asked for.
    func setAuthorSort(_ sortForm: String, for name: String) {
        guard let library, var descriptor else { return }
        let trimmed = sortForm.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            descriptor = try library.update(descriptor) { $0.authorSortOverrides[name] = trimmed }
        } catch {
            show(error, doing: Loc.string("save the sort name for “%@”", name))
            return
        }
        self.descriptor = descriptor
        Task {
            guard let index else { return }
            do {
                try await index.applyAuthorSortOverrides([name: trimmed])
                await reload()
            } catch {
                show(error, doing: Loc.string("apply the sort name for “%@”", name))
            }
        }
    }

    /// Choose a Calibre library, count it, and show the counting protocol.
    ///
    /// The folder with `metadata.db` in it, which is what Calibre calls the
    /// library. **Only ever read** — and the database only through a copy
    /// (ADR 0009). Nothing is written anywhere until Import is pressed.
    func presentCalibrePanel() {
        guard let importModel, mayOpen() else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = Loc.string("Choose")
        panel.message = Loc.string(
            "Choose your Calibre library – the folder that holds metadata.db. Shelf only reads it.")
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        isImportSheetPresented = true
        Task { await importModel.examineCalibre(folder) }
    }

    /// Books dropped on the window. The same path as the panel, so the counting
    /// protocol appears either way – nothing is copied without being shown first.
    func handleDrop(_ urls: [URL]) {
        guard let importModel else {
            // Dropping a library folder onto the welcome screen opens it.
            if let first = urls.first, first.hasDirectoryPath { open(first) }
            return
        }
        guard !urls.isEmpty, mayOpen() else { return }
        isImportSheetPresented = true
        Task { await importModel.examine(urls) }
    }

    /// Runs the import the sheet is showing, then reloads.
    func runImport() async {
        guard let importModel, let library, let index else { return }
        await importModel.run()
        // **Re-read, do not write back what was cached.** The counter moved on
        // and has to be stored, but an import can put things in `library.json`
        // that this window's copy predates: a Calibre import writes the custom
        // columns' definitions there before it copies a single file. Writing
        // the cached copy back erased them — the import worked, the values were
        // in every book's OPF, and the inspector showed nothing because the
        // library no longer knew what the columns were called.
        do {
            var stored = try library.readDescriptor()
            stored.nextBookNumber = max(stored.nextBookNumber, importModel.nextBookNumber)
            if self.index === index { self.descriptor = stored }
            try library.write(stored)
        } catch {
            show(error, doing: Loc.string("save the settings of this library"))
        }
        // `runImport()` runs inside `importRunTask`, which a Cancel click or a
        // quit may have just cancelled (`cancelImportRun()`). GRDB's async
        // reads cooperatively check `Task.isCancelled` and throw
        // `CancellationError` before touching the database — the same check
        // Sprint 13, Teil C's Bug 3 found silently losing a write
        // (`CHANGELOG.md`). Reloading in that same cancelled task turned a
        // perfectly good index read into a false "Could not read the library
        // index" banner right after a person's own Cancel or Quit
        // (`docs/BACKLOG.md`) — the data were never at risk, only the message
        // was wrong. A detached task starts uncancelled regardless of what
        // cancelled the caller, so a *real* read failure (a locked or corrupt
        // index) still surfaces; only the false one from cancellation does not.
        await Task.detached { [weak self] in
            await self?.reload()
        }.value
    }

    // MARK: Stopping a running import cleanly

    /// The `Task` running `runImport()`, while it is going — `nil` whenever
    /// nothing is copying. Tracked here, rather than left as the bare
    /// `Task { await model.runImport() }` at the call site it was until
    /// Sprint 13, so both the sheet's own Cancel button and the app's
    /// termination handling (`AppDelegate.applicationShouldTerminate`) have a
    /// real `Task` to cancel — before, `ImportModel.cancel()` cancelled a
    /// `task` property nothing had ever assigned, silently.
    @ObservationIgnored private var importRunTask: Task<Void, Never>?

    /// Whether an import is between "Import" and "Done" — the only phase
    /// worth waiting for before the app quits. `.examining` has written
    /// nothing to disk yet; `.idle`, `.ready` and `.finished` have nothing
    /// left to lose either.
    var isImportRunning: Bool { importRunTask != nil }

    /// `ImportModel.copyFinishedSemaphore`, reached through here because
    /// `AppDelegate` only ever holds a `LibraryModel`. See that property's
    /// own comment for why a plain `Task` wait cannot stand in for this.
    var importCopyFinishedSemaphore: DispatchSemaphore? { importModel?.copyFinishedSemaphore }

    /// Starts the sheet's confirmed plan in its own tracked `Task`.
    func beginImportRun() {
        guard importRunTask == nil, mayRun(.importing) else { return }
        importRunTask = Task { [weak self] in
            await self?.runImport()
            self?.importRunTask = nil
        }
    }

    /// Cancels a running import the tidy way. `ImportRunner` already writes
    /// its short last batch on a cooperative cancellation
    /// (`ImportRunner.swift`'s own `saveBatch` doc comment), so everything
    /// already copied and verified stays exactly as safe as it was; only the
    /// one file being copied when this is called is not finished.
    func cancelImportRun() {
        importRunTask?.cancel()
    }

    /// Resumed by whichever of two triggers reaches it first: the run
    /// finishing on its own, or `forceQuitNow()`. `nil` whenever nothing is
    /// being waited for. Resuming a `CheckedContinuation` twice is a crash,
    /// and these two triggers genuinely race — both are only ever called on
    /// the main actor, so setting this to `nil` right after the first
    /// `resume()` is enough; no lock is needed.
    @ObservationIgnored private var quitWaitContinuation: CheckedContinuation<Void, Never>?

    /// Waits for a run in flight to actually stop — cancelled or finished on
    /// its own — or for `forceQuitNow()` to be called, whichever comes
    /// first. Returns at once when nothing is running — safe to call
    /// unconditionally.
    ///
    /// The race is the point: `importRunTask?.value` alone can take the
    /// worst case Sprint 13, Teil A measured (up to about twenty seconds
    /// against a large in-flight backlog), and a person watching a stuck
    /// quit should not have to reach for Force Quit to get past it.
    func waitForImportRunToFinishOrForceQuit() async {
        guard let task = importRunTask else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            quitWaitContinuation = continuation
            Task { @MainActor [weak self] in
                await task.value
                self?.resumeQuitWaitIfNeeded()
            }
        }
    }

    /// The escape hatch: whatever is still copying is abandoned exactly as a
    /// hard kill would abandon it — bounded at
    /// `ImportRunner.indexBatchSize - 1` books, found afterwards by `Find
    /// Orphaned Folders…` — a person's own choice instead of an impatient
    /// Force Quit that would leave the very same thing behind anyway.
    func forceQuitNow() {
        resumeQuitWaitIfNeeded()
    }

    private func resumeQuitWaitIfNeeded() {
        quitWaitContinuation?.resume()
        quitWaitContinuation = nil
    }

    /// Test-only automation hook, the same shape as `SHELF_TIMING` and
    /// `SMOKE_LIBRARY`: a proof script needs to start a real import in the
    /// running app without driving the Add Books panel through System
    /// Events. Silent unless `SHELF_AUTO_IMPORT_SOURCE` named a folder.
    private func autoImportForProof(from source: URL) async {
        guard let importModel else { return }
        isImportSheetPresented = true
        await importModel.examine([source])
        guard case .ready = importModel.phase else { return }
        beginImportRun()
    }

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

    /// Downloads the cover the sheet is showing and puts it beside the book.
    ///
    /// Down the same path as `Set Cover…` and the drop target since Sprint 9:
    /// the online model downloads and this writes, so a cover from the net
    /// goes to the Trash-and-generation chain like any other and is undone
    /// with ⌘Z like any other. Before that it wrote the file itself and could
    /// only ever write into an empty folder, which meant a cover fetched once
    /// could never be corrected.
    func fetchCoverFromTheNet(undoManager: UndoManager?) async {
        guard let library, let online = onlineMetadata, let entry = online.currentBook,
            let data = await online.fetchCoverData()
        else { return }
        // The folder is relative to a library, and the next one can have the
        // same: a copy of this one, for instance.
        guard self.library == library else { return }
        switch CoverImage.prepare(data) {
        case .success(let prepared):
            let current = entries.first { $0.id == entry.id } ?? entry
            await applyCover(prepared, to: current, undoManager: undoManager)
            online.coverWasWritten(as: CoverFile.name(for: prepared))
        case .failure(let refusal):
            coverRefusal = refusal
        }
    }

    /// Bumped when a cover has changed under a book, so the views that hold a
    /// decoded image redraw. A counter for the same reason `focusRequest` is
    /// one: two fetches in a row are two events.
    private(set) var coverRefreshRequest = 0

    // MARK: Changing a cover

    /// What went wrong the last time somebody tried to set a cover, shown
    /// under the picture in the inspector. Cleared by the next attempt.
    private(set) var coverRefusal: CoverReplacement.Refusal?

    /// Displaced covers the Trash refused after a swap; the book is correct,
    /// the old picture sits in a hidden folder in its folder. Cleared by the
    /// next attempt, like `coverRefusal`.
    private(set) var coverLeftBehind: [String] = []

    func clearCoverRefusal() { coverRefusal = nil }

    /// A picture that arrived as bytes rather than as a file: dragged out of a
    /// web page, or out of Preview.
    func setCover(of entry: LibraryEntry, fromImageData data: Data, undoManager: UndoManager?) async {
        switch CoverImage.prepare(data) {
        case .success(let prepared): await applyCover(prepared, to: entry, undoManager: undoManager)
        case .failure(let refusal): coverRefusal = refusal
        }
    }

    /// `Set Cover…`, and an image dropped on the inspector.
    ///
    /// The picture is prepared before anything on disk moves: a 6 000 px
    /// photograph is brought down to `CoverImageRule.maxEdgePixels`, a HEIC or
    /// a TIFF is written again as JPEG because a book folder cannot name
    /// either, and a cover that is already the right size and the right format
    /// comes through byte for byte.
    func setCover(of entry: LibraryEntry, fromFileAt url: URL, undoManager: UndoManager?) async {
        // The open panel hands back a URL the sandbox has opened for us; a URL
        // dropped on the window has to be asked for. Harmless for the first
        // case, which simply answers false.
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        switch CoverImage.prepare(contentsOf: url) {
        case .success(let data): await applyCover(data, to: entry, undoManager: undoManager)
        case .failure(let refusal): coverRefusal = refusal
        }
    }

    /// `Take Cover from Book File` — pull the picture out of the book again.
    ///
    /// Useful twice: when an earlier import took the cover from the wrong one
    /// of a book's formats, and when somebody wants back what the file itself
    /// carries after trying something else.
    ///
    /// The format is chosen, not guessed: a book with an EPUB and a PDF has two
    /// different pictures inside it, so the caller says which. Reading goes
    /// through `FileReader`, the same dispatch the importer uses, so a PDF is
    /// page 1 rendered and a CBZ is its first image without a second code path
    /// that could disagree with the first.
    func takeCoverFromBookFile(
        of entry: LibraryEntry, format: BookFormat, undoManager: UndoManager?
    ) async {
        guard let library else { return }
        let url = library.root
            .appendingPathComponent(entry.folder, isDirectory: true)
            .appendingPathComponent(format.fileName)
        let bookFormat = format.format
        // Off the main actor: a 400 MB PDF rendered on the window's thread is a
        // beach ball, and reading a book file is exactly what `ImportModel`
        // does in a detached task for the same reason.
        let read = await Task.detached(priority: .userInitiated) {
            FileReader.read(url: url, format: bookFormat)
        }.value
        // A large file takes a while, and another library may be open by now.
        guard self.library == library else { return }
        guard let cover = read.cover, !cover.isEmpty else {
            coverRefusal = .notAnImage
            return
        }
        switch CoverImage.prepare(cover) {
        case .success(let data): await applyCover(data, to: entry, undoManager: undoManager)
        case .failure(let refusal): coverRefusal = refusal
        }
    }

    /// The one path every direct cover action goes down — `Set Cover…`, a
    /// drop, `Take Cover from Book File`, a download. Awaited by its caller,
    /// so e.g. `fetchCoverFromTheNet`'s "Saved as…" note is not shown before
    /// the file has actually landed.
    ///
    /// Registers the undo synchronously, then awaits the write. See
    /// `beginCoverChange` for why the synchronous half is the whole of what
    /// makes ⇧⌘Z work at all.
    func applyCover(_ bytes: Data?, to entry: LibraryEntry, undoManager: UndoManager?) async {
        await beginCoverChange(bytes, to: entry, undoManager: undoManager)?.value
    }

    /// What a cover action has to decide before either write: whether there is
    /// anything to do, and what to keep in case it has to be undone.
    private enum CoverChangePreparation {
        /// The picture is already what is on disk, or the bytes are refused
        /// outright. `coverRefusal` is already set for the second case.
        case nothingToDo
        case proceed(previous: Data?)
    }

    /// Reads the current cover synchronously — one small file, off the fast
    /// path for every other edit — and refuses before anything moves. Shared
    /// by the awaited entry point and the one `registerUndo` calls, so the
    /// two agree about what counts as a change.
    private func prepareCoverChange(_ bytes: Data?, in folder: URL) -> CoverChangePreparation {
        let previous = CoverFile.url(in: folder).flatMap { try? Data(contentsOf: $0) }
        // Nothing to do, and nothing to put on the undo stack: choosing the
        // picture that is already there is not a change.
        guard previous != bytes else { return .nothingToDo }
        // Before either write, so a dropped text file never moves a generation.
        if let bytes, !CoverReplacement.accepts(bytes) {
            coverRefusal = .notAnImage
            return .nothingToDo
        }
        return .proceed(previous: previous)
    }

    /// The synchronous half of every cover change, and all that an undo or a
    /// redo calls. Returns the write it started, or `nil` when there was
    /// nothing to do. **Not `async`, and must not be.** The closure AppKit
    /// hands an undo/redo action cannot `await`, and only a `registerUndo`
    /// call made *while still inside* the current undo/redo invocation lands
    /// on the opposite stack — one made after a `Task` has let the run loop
    /// turn always goes back onto the undo stack, however it got there.
    ///
    /// That — and nothing about the write itself — is why ⇧⌘Z never worked
    /// before this: the previous shape wrapped this whole call in
    /// `Task { await model.applyCover(...) }`, which returns before
    /// `registerUndo` inside it ever runs, by which time `isUndoing` has
    /// already gone back to false. Every earlier redo landed on the undo
    /// stack instead — pressing ⌘Z a second time replayed the change forward
    /// again rather than doing nothing or a real redo. Confirmed by driving
    /// the real window before this fix: the Edit menu read a disabled
    /// "Redo", and a second ⌘Z moved the picture forward instead of leaving
    /// it alone.
    ///
    /// So this registers first, synchronously, exactly where `apply(_
    /// change:)` does for every other field, and only *then* fires the write
    /// in a `Task` without waiting for it.
    @discardableResult
    private func beginCoverChange(
        _ bytes: Data?, to entry: LibraryEntry, undoManager: UndoManager?
    ) -> Task<Void, Never>? {
        guard let library, let index else { return nil }
        coverRefusal = nil
        coverLeftBehind = []
        let folder = library.root.appendingPathComponent(entry.folder, isDirectory: true)
        guard case .proceed(let previous) = prepareCoverChange(bytes, in: folder) else { return nil }
        registerCoverUndo(previous: previous, bookID: entry.id, undoManager: undoManager)
        return pendingWrites.enqueue {
            await self.commitCoverChange(bytes, to: entry, library: library, index: index)
        }
    }

    /// Puts the inverse on the window's undo stack and names it in the Edit
    /// menu. Forwards and backwards both come through here, which is what keeps
    /// them agreeing about what the previous picture was.
    ///
    /// The previous value is the picture itself, held in memory on the undo
    /// stack. That is a few hundred kilobytes per step — a cover is capped at
    /// `CoverImageRule.maxEdgePixels` before it ever gets here — and it is the
    /// only way an undo can restore a file that has gone to the Trash without
    /// going and digging in the Trash for it. `nil` means "no cover", which is
    /// what undoing the *first* cover on a book has to restore. Anything else
    /// would leave the folder saying one thing and the book saying another.
    private func registerCoverUndo(previous: Data?, bookID: UUID, undoManager: UndoManager?) {
        registerUndo(Loc.core(MetadataChange.Field.cover.label), on: undoManager) { model in
            // The entry as it is *now*, not as it was captured: its folder may
            // have moved, and handing back a stale generation would write the
            // same number twice and leave the grid on a thumbnail of the
            // picture being undone.
            guard let current = model.entries.first(where: { $0.id == bookID }) else { return }
            model.beginCoverChange(previous, to: current, undoManager: undoManager)
        }
    }

    /// The actual writes, through `CoverReplacement.commit`: the generation
    /// first, then the picture, with the generation put back if the picture
    /// write fails.
    ///
    /// Was inline here until this had a name of its own in the core: the
    /// generation moving and staying moved when the picture write failed was
    /// a small, permanent lie in `metadata.opf` — a replacement the OPF
    /// claimed had happened and the folder said had not. Moved to
    /// `CoverReplacement.commit` both to fix that and because `LibraryModel`
    /// has no test target of its own (`docs/BACKLOG.md`): the fix could not
    /// otherwise be proven, only asserted.
    private func commitCoverChange(
        _ bytes: Data?, to asked: LibraryEntry, library: Library, index: LibraryIndex
    ) async {
        let startedAt = ContinuousClock.now
        let entry = latest(asked, in: index)
        do {
            switch try await CoverReplacement.commit(bytes, to: entry, library: library, index: index) {
            case .wrote(let updated, let leftBehind):
                TimingLog.shared.metadataWritten(MetadataChange.Field.cover.label, since: startedAt)
                replace(updated)
                errorMessage = nil
                coverLeftBehind = leftBehind
            case .refused(let refusal):
                coverRefusal = refusal
                return
            }
        } catch {
            show(error, doing: Loc.string("save the change to “%@”", entry.book.title))
            return
        }

        guard self.index === index else { return }
        if bytes == nil {
            coversOnDisk.remove(entry.id)
        } else {
            coversOnDisk.insert(entry.id)
        }
        await loader?.forget(entry.id)
        coverRefreshRequest += 1
        totals = (try? await index.totals(coversOnDisk: coversOnDisk)) ?? totals
    }

    /// What the stored answers take up, for the menu item that names it.
    private(set) var onlineCacheBytes: Int64 = 0

    func refreshOnlineCacheSize() async {
        onlineCacheBytes = await OnlineMetadataModel.cacheSize()
    }

    func clearOnlineCache() async {
        await OnlineMetadataModel.clearCache()
        await refreshOnlineCacheSize()
    }

    // MARK: Editing metadata

    /// Applies a change: register the undo first, then write the file, then the
    /// index.
    ///
    /// The order is Selector's, and the reason Sprint 2 starts here rather than
    /// bolting undo on afterwards. The *previous value* goes on the undo stack
    /// before anything is written, because once the file is written nobody can
    /// ask it what it used to say. The step keeps the change and the book's id
    /// and looks the entry up when it is used (`UndoScope`); `UndoSteps.record`
    /// is what gives redo.
    ///
    /// `undoManager` is the window's, handed in by the view from
    /// `@Environment(\.undoManager)` – so ⌘Z belongs to the window the change
    /// was made in, the way every other document app behaves.
    func apply(_ change: MetadataChange, to entry: LibraryEntry, undoManager: UndoManager?) {
        guard !change.isEmpty else { return }
        // `Loc.core`, not the bare name: `MetadataChange.actionName` is one of
        // the core's English words and the Edit menu draws whatever it is
        // given. A German window offered "Widerrufen Title".
        record(
            undo: change.inverse, redo: change, named: Loc.core(change.actionName), on: undoManager
        ) { model, scope, step in
            guard let current = scope.entry(entry.id, open: model.library, among: model.entries)
            else { return false }
            model.startWriting(step, to: current)
            return true
        }
        startWriting(change, to: entry)
    }

    /// The library is captured with the change: closing it or opening another
    /// one before the write's turn comes must not send it elsewhere.
    private func startWriting(_ change: MetadataChange, to entry: LibraryEntry) {
        guard let library, let index else { return }
        let startedAt = ContinuousClock.now
        pendingWrites.enqueue {
            await self.write(change, to: entry, library: library, index: index, startedAt: startedAt)
        }
    }

    /// Whether quitting now would lose something: text in a field, or a write
    /// that has not had its turn.
    var hasUnwrittenEdits: Bool { openEdit.isTouched || !pendingWrites.isEmpty }

    /// Finishes the field being typed in and waits until every edit is on disk.
    /// Answers `false` when a write got stuck and waiting was given up.
    ///
    /// A rebuild stands in the same line and can take minutes. It only fills a
    /// cache, so it is stopped and not waited for; the index stays as it was.
    func writeOutEdits() async -> Bool {
        openEdit.finish()
        folderReading?.cancel()
        return await pendingWrites.finish(givingUpAfter: .seconds(15))
    }

    /// What the window knows about a book now, after the writes before this
    /// one, or the entry as it was handed over when its library is closed.
    private func latest(_ entry: LibraryEntry, in index: LibraryIndex) -> LibraryEntry {
        guard self.index === index else { return entry }
        return entries.first { $0.id == entry.id } ?? entry
    }

    /// Puts a step on the window's undo stack, bound to the library that is
    /// open now. The one way in for a step whose redo is not simply its
    /// opposite; `step` registers that itself, synchronously.
    private func registerUndo(
        _ name: String, on undoManager: UndoManager?, _ step: @escaping @MainActor (LibraryModel) -> Void
    ) {
        guard let library else { return }
        let scope = UndoScope(library: library)
        undoSteps.register(for: self, named: name, on: undoManager) { model in
            guard scope.covers(model.library) else { return }
            step(model)
        }
    }

    /// The same for a step and its opposite. `perform` starts the write and
    /// answers whether there was anything to act on.
    private func record<Step: Sendable>(
        undo: Step, redo: Step, named name: String?, on undoManager: UndoManager?,
        perform: @escaping @MainActor (LibraryModel, UndoScope, Step) -> Bool
    ) {
        guard let library else { return }
        let scope = UndoScope(library: library)
        undoSteps.record(undo: undo, redo: redo, for: self, named: name, on: undoManager) { model, step in
            scope.covers(model.library) && perform(model, scope, step)
        }
    }

    /// Writes a metadata change: the file, then the index, then everything the
    /// window shows that could depend on it.
    ///
    /// The cover no longer goes through here (Sprint 9). It writes a second
    /// file besides `metadata.opf`, and a failure partway through that pair
    /// needs its own unwinding — `CoverReplacement.commit` does that in the
    /// core, where it can be tested, and `commitCoverChange` calls it
    /// directly instead.
    private func write(
        _ change: MetadataChange, to asked: LibraryEntry, library: Library, index: LibraryIndex,
        startedAt: ContinuousClock.Instant
    ) async {
        let editor = MetadataEditor(library: library)
        let entry = latest(asked, in: index)
        do {
            let updated = try await editor.apply(change, to: entry, in: index)
            TimingLog.shared.metadataWritten(change.actionName, since: startedAt)
            guard self.index === index else { return }
            replace(updated)
            // The sidebar's "Unread" has to be right the moment R is pressed;
            // it is one query, not a reload of 5 000 entries.
            totals = try await index.totals(coversOnDisk: coversOnDisk)
            if change.fields.contains(.tags) { tagFacets = try await index.tagFacets() }
            if change.fields.contains(.authors) { authorFacets = try await index.authorFacets() }
            if change.fields.contains(.series) { seriesFacets = try await index.seriesFacets() }
            if change.fields.contains(.publisher) { publisherFacets = try await index.publisherFacets() }
            // So a book that has just been marked read leaves "Unread" at once.
            refilter()
            errorMessage = nil
        } catch {
            show(error, doing: Loc.string("save the change to “%@”", entry.book.title))
        }
    }

    /// Replaces one entry in place.
    ///
    /// Not a reload: reading 5 000 entries back takes about 350 ms, and a key
    /// held down would queue one of those per press. The index is the authority
    /// and it has just been written; the row in memory is brought level with it.
    private func replace(_ updated: LibraryEntry) {
        if let position = entries.firstIndex(where: { $0.id == updated.id }) {
            entries[position] = updated
        }
        if let position = visible.firstIndex(where: { $0.id == updated.id }) {
            visible[position] = updated
        }
    }

    /// Stars from the inspector and from the keys 1–5. Clicking or pressing the
    /// rating a book already has clears it, which is how every rating control
    /// that is worth using behaves – otherwise there is no way back to unrated.
    func setStars(_ stars: Int, undoManager: UndoManager?) {
        let books = selectedEntries
        guard !books.isEmpty else { return }
        // Clicking the rating a book already has clears it, which is how every
        // rating control worth using behaves — otherwise there is no way back
        // to unrated. Across a selection the *shared* rating decides: twelve
        // books already at three stars go to unrated, a mixed twelve go to
        // three, because "make these all three" is the useful half.
        let shared = AcrossBooks.sharedStars(books.map(\.book))
        let wanted = shared == stars ? 0 : stars
        edit(books, actionName: Loc.string("Rating"), undoManager: undoManager) { $0.stars = wanted }
    }

    /// The 0 key: unrated, whatever it was.
    func clearRating(undoManager: UndoManager?) {
        edit(selectedEntries, actionName: Loc.string("Rating"), undoManager: undoManager) { $0.stars = 0 }
    }

    /// R, and the checkbox in the inspector.
    func toggleRead(undoManager: UndoManager?) {
        toggleRead(selectedEntries, undoManager: undoManager)
    }

    /// The same for the books a context menu acts on.
    func toggleRead(_ books: [LibraryEntry], undoManager: UndoManager?) {
        guard !books.isEmpty else { return }
        let wanted = AcrossBooks.readStatusAfterToggle(books.map(\.book))
        edit(books, actionName: Loc.string("Read Status"), undoManager: undoManager) { $0.isRead = wanted }
    }

    // MARK: Editing the text fields

    /// Why the last edit was refused, and which field refused it.
    ///
    /// Held here rather than in the view so the message survives the field
    /// losing focus — which is exactly when it appears.
    struct FieldRejection: Equatable {
        /// `BookField.rawValue`, or `identifier:<scheme>`.
        var key: String
        var message: String
    }

    private(set) var fieldRejection: FieldRejection?

    /// A finished field: ⏎ or focus lost.
    ///
    /// One write per completion, which is the whole of the debouncing this
    /// sprint needs. Sprint 2a measured 5–8 ms for a write and decided a rating
    /// did not need debouncing; a text field would have written a file per
    /// keystroke, and the answer is not a timer but the right event. A timer
    /// would still write a file in the middle of a word, and it would have to
    /// be flushed before the window closed.
    ///
    /// The rules are the core's (`BookField.apply`), so nothing about what an
    /// empty value means or how authors are separated is decided here.
    ///
    /// `books` are the ones the text was typed for. The selection may have moved
    /// on by now, so it is not asked.
    func commit(_ field: BookField, _ typed: String, for books: Set<UUID>, undoManager: UndoManager?) {
        // One book at a time. A title, a series or a description typed once and
        // written to twelve books is not an edit, it is a mistake with twelve
        // copies — so the inspector draws these read-only when several books
        // are selected, and this refuses them even if something else asks.
        //
        // Publisher, language and date are the exception (`isEditableAcrossSelection`):
        // facts a batch of books really does share.
        let edited = entries.filter { books.contains($0.id) }
        if books.count > 1 {
            commitAcrossSelection(field, typed, books: edited, undoManager: undoManager)
            return
        }
        guard let entry = edited.first else { return }
        handle(
            field.apply(typed, to: entry.book), of: typed, key: field.rawValue, entry: entry,
            undoManager: undoManager)
    }

    /// A finished field with several books selected: one write per changed
    /// book, one undo step for all of them, nothing at all when the core says
    /// the field was not really edited or any book refuses the value.
    private func commitAcrossSelection(
        _ field: BookField, _ typed: String, books: [LibraryEntry], undoManager: UndoManager?
    ) {
        switch field.applyAcross(typed, to: books.map(\.book)) {
        case .unchanged:
            if fieldRejection?.key == field.rawValue { fieldRejection = nil }
        case .rejected(let why):
            refuse(typed, key: field.rawValue, message: Loc.message(for: why), books: books)
        case .changed(let edited):
            fieldRejection = nil
            let byID = Dictionary(uniqueKeysWithValues: edited.map { ($0.id, $0) })
            edit(books, actionName: Loc.core(field.label), undoManager: undoManager) { book in
                if let new = byID[book.id] { book = new }
            }
        }
    }

    func commitIdentifier(scheme: String, value: String, for books: Set<UUID>, undoManager: UndoManager?) {
        // An ISBN belongs to one edition. Twelve books with the same one would
        // be twelve duplicates of each other.
        guard books.count == 1, let entry = entries.first(where: { books.contains($0.id) }) else { return }
        handle(
            IdentifierEdit.set(scheme: scheme, value: value, in: entry.book), of: value,
            key: "identifier:\(scheme.lowercased())", entry: entry, undoManager: undoManager)
    }

    /// Adds a tag to every selected book, in one undo step.
    ///
    /// Through `TagEdit` per book, so the canonical spelling of an existing tag
    /// wins ("Sci-Fi" typed where the library says "sci-fi") and a book that
    /// already has it is left alone rather than rewritten.
    func addTag(_ name: String, undoManager: UndoManager?) {
        let books = selectedEntries
        guard !books.isEmpty else { return }
        fieldRejection = nil
        // `TagEdit.add` per book, not a canonical spelling worked out once: the
        // rule for what a tag becomes ("Sci-Fi" typed where the library says
        // "sci-fi") lives there, and a second copy of it here would be a second
        // rule. A book that already has the tag comes back `.unchanged` and is
        // not rewritten.
        let known = knownTags
        edit(books, actionName: Loc.string("Tags"), undoManager: undoManager) { book in
            if case .changed(let edited) = TagEdit.add(name, to: book, knownTags: known) {
                book = edited
            }
        }
        tagDraft = ""
    }

    func removeTag(_ name: String, undoManager: UndoManager?) {
        edit(selectedEntries, actionName: Loc.string("Tags"), undoManager: undoManager) { book in
            book.tags.removeAll { $0 == name }
        }
    }

    /// Turns one outcome into a change, a message, or nothing at all.
    private func handle(
        _ outcome: BookFieldOutcome, of typed: String, key: String, entry: LibraryEntry,
        undoManager: UndoManager?
    ) {
        switch outcome {
        case .unchanged:
            // Not an error and not a write. Clearing the note is right: the
            // field now holds something acceptable.
            if fieldRejection?.key == key { fieldRejection = nil }
        case .rejected(let why):
            refuse(typed, key: key, message: Loc.message(for: why), books: [entry])
        case .changed(let edited):
            fieldRejection = nil
            apply(
                MetadataChange.make(from: entry.book) { $0 = edited }, to: entry,
                undoManager: undoManager)
        }
    }

    /// Says why a value was not saved: under the field while it still shows
    /// these books, and in the banner once it does not. There the text is gone
    /// with the field, so the banner repeats it.
    private func refuse(_ typed: String, key: String, message: String, books: [LibraryEntry]) {
        if isInspectorShown, selection == Set(books.map(\.id)) {
            fieldRejection = FieldRejection(key: key, message: message)
            return
        }
        let name = books.count == 1 ? books[0].book.title : Loc.count("%lld books", books.count)
        errorMessage = Loc.string("“%1$@” was not saved for %2$@: %3$@", typed, name, message)
    }

    /// Whether a field should show a note, and what it says.
    func rejection(for key: String) -> String? {
        fieldRejection?.key == key ? fieldRejection?.message : nil
    }

    // MARK: The tag field

    /// Every tag in the library, which is what completion is drawn from. The
    /// sidebar's facets already hold them, so this is not a second query.
    var knownTags: [String] { tagFacets.map(\.name) }

    /// What is being typed in the tag field. Held here because the completions
    /// are computed from it and the view should not own two copies.
    private(set) var tagDraft = ""

    func updateTagDraft(_ text: String) {
        tagDraft = text
    }

    var tagCompletions: [String] {
        // Excluding what *every* selected book already has: a tag only some of
        // them carry is still worth offering, because adding it is what
        // finishes the job.
        TagEdit.completions(
            for: tagDraft, among: knownTags,
            excluding: AcrossBooks.sharedTags(selectedEntries.map(\.book)))
    }

    // MARK: What a selection of several books shows

    /// The value every selected book shows, or `nil` for "Mixed".
    func sharedText(_ field: BookField) -> String? {
        field.sharedText(across: selectedEntries.map(\.book))
    }

    /// The same, told apart into a value, "none of them has one" and "Mixed" —
    /// which is what a row that is only read needs (`SharedValue`).
    func sharedValue(_ field: BookField) -> SharedValue {
        field.sharedValue(across: selectedEntries.map(\.book))
    }

    /// The rating every selected book has, or `nil` when they differ.
    var sharedStars: Int? { AcrossBooks.sharedStars(selectedEntries.map(\.book)) }

    var sharedReadStatus: Bool? { AcrossBooks.sharedReadStatus(selectedEntries.map(\.book)) }

    /// Tags on every selected book — removing one of these acts on all of them.
    var sharedTags: [String] { AcrossBooks.sharedTags(selectedEntries.map(\.book)) }

    /// Tags on some of them. Drawn apart from the shared ones, or removing one
    /// would quietly do nothing to most of the books.
    var mixedTags: [String] { AcrossBooks.mixedTags(selectedEntries.map(\.book)) }

    var sharedShelves: [String] { AcrossBooks.sharedShelves(selectedEntries.map(\.book)) }

    var mixedShelves: [String] { AcrossBooks.mixedShelves(selectedEntries.map(\.book)) }

    /// Bumped by T. A counter, so pressing T twice focuses twice (the same
    /// reason `focusSearchRequest` is one).
    private(set) var focusTagFieldRequest = 0

    func focusTagField() {
        // The inspector has to be open for its tag field to take focus, and T
        // is a reasonable way to ask for both at once.
        isInspectorShown = true
        // The tag field lives in the inspector and owns its own focus state,
        // so the window's binding has to let go or SwiftUI is being asked for
        // two focused fields again.
        focusTarget = .elsewhere
        focusRequest += 1
        focusTagFieldRequest += 1
    }

    // MARK: Shelves

    /// The shelves, as `library.json` holds them.
    ///
    /// Derived from the descriptor rather than kept beside it: two copies of a
    /// tree are two trees that will differ, and the descriptor is the one that
    /// gets written to disk.
    var shelfTree: ShelfTree { ShelfTree(descriptor?.shelves ?? []) }

    /// Shelves whose children are folded away. Collapsed rather than expanded
    /// so a new shelf's children are visible the moment it has any.
    var collapsedShelves: Set<UUID> = []

    func toggleCollapsed(_ id: UUID) {
        if collapsedShelves.contains(id) {
            collapsedShelves.remove(id)
        } else {
            collapsedShelves.insert(id)
        }
    }

    /// The rows the sidebar draws: every shelf whose parents are all open.
    var visibleShelfRows: [(shelf: Shelf, depth: Int, hasChildren: Bool)] {
        let tree = shelfTree
        var hidden: Set<UUID> = []
        return tree.inDrawnOrder().compactMap { row in
            if let parent = row.shelf.parentID, hidden.contains(parent) {
                hidden.insert(row.shelf.id)
                return nil
            }
            if collapsedShelves.contains(row.shelf.id) { hidden.insert(row.shelf.id) }
            return (row.shelf, row.depth, !tree.children(of: row.shelf.id).isEmpty)
        }
    }

    /// How many books stand on a shelf, counting the shelves inside it.
    ///
    /// Counted over the entries in memory rather than asked of the index. Every
    /// book already carries its shelves, so this is one pass over a few
    /// thousand values — measured well under a millisecond at 5 000 books — and
    /// it cannot lag behind an edit the way a cached count can. The sidebar's
    /// number is therefore right the moment a book is dropped on a shelf, which
    /// is the whole point of drawing it.
    func shelfCount(_ path: String) -> Int {
        entries.count { LibraryFilter.stands($0.book, on: path) }
    }

    func shelfCount(_ shelf: Shelf) -> Int {
        shelfTree.storedPath(of: shelf.id).map(shelfCount) ?? 0
    }

    /// Adds a shelf and answers its id, so the sidebar can put the new row
    /// straight into its rename field — the Finder's "untitled folder" gesture,
    /// and the reason there is no dialog to fill in first.
    ///
    /// `nil` when the name was refused; the reason is in `errorMessage`.
    @discardableResult
    func addShelf(named name: String, under parent: UUID? = nil) -> UUID? {
        switch ShelfEdit.add(name: name, under: parent, to: shelfTree) {
        case .failure(let why):
            errorMessage = Loc.message(for: why)
            return nil
        case .success(let made):
            // A new shelf inside a folded one would be invisible, which reads
            // as "nothing happened".
            if let parent { collapsedShelves.remove(parent) }
            guard write(ShelfStep(from: shelfTree, to: made.tree)) else { return nil }
            errorMessage = nil
            return made.id
        }
    }

    /// "New Shelf", "New Shelf 2", … – the first name that is free among the
    /// shelf's sisters, so adding two in a row is not a refusal.
    func freeShelfName(under parent: UUID?) -> String {
        let base = Loc.string("New Shelf")
        let tree = shelfTree
        if ShelfEdit.check(name: base, under: parent, in: tree) == nil { return base }
        for number in 2...99 where ShelfEdit.check(name: "\(base) \(number)", under: parent, in: tree) == nil {
            return "\(base) \(number)"
        }
        return base
    }

    /// Renames a shelf, and rewrites every book that stands on it or on one of
    /// its children.
    ///
    /// The books have to be rewritten because a stored path is only a name:
    /// nothing in `Fiction/Sci-Fi` says *which* shelf it is, so a rename that
    /// only changed `library.json` would leave every book pointing at a shelf
    /// that no longer exists — and the next rebuild would put them all back on
    /// the old one.
    func renameShelf(_ id: UUID, to name: String, undoManager: UndoManager?) {
        let before = shelfTree
        switch ShelfEdit.rename(id, to: name, in: before) {
        case .failure(let why):
            errorMessage = Loc.message(for: why)
        case .success(let after):
            apply(before, after, moving: id, actionName: Loc.string("Rename Shelf"), undoManager: undoManager)
        }
    }

    func moveShelf(_ id: UUID, under parent: UUID?, undoManager: UndoManager?) {
        let before = shelfTree
        switch ShelfEdit.move(id, under: parent, in: before) {
        case .failure(let why):
            errorMessage = Loc.message(for: why)
        case .success(let after):
            apply(before, after, moving: id, actionName: Loc.string("Move Shelf"), undoManager: undoManager)
        }
    }

    /// What a confirmation has to say before a shelf is removed: its name and
    /// how many books would come off it. **No book is deleted** — a shelf is a
    /// grouping, and removing one removes the grouping.
    func removalWarning(for id: UUID) -> (name: String, path: String, books: Int)? {
        let tree = shelfTree
        guard let shelf = tree.shelf(id), let path = tree.storedPath(of: id) else { return nil }
        return (shelf.name, path, shelfCount(path))
    }

    func removeShelf(_ id: UUID, undoManager: UndoManager?) {
        let before = shelfTree
        let after = ShelfEdit.remove(id, from: before)
        let affected = entries.filter { entry in
            ShelfEdit.pathsAfterRemoving(id, from: entry.book.shelves, in: before) != entry.book.shelves
        }
        let changes = affected.map { entry in
            (
                entry,
                MetadataChange.make(from: entry.book) {
                    $0.shelves = ShelfEdit.pathsAfterRemoving(id, from: $0.shelves, in: before)
                }
            )
        }
        commitShelfChange(
            tree: after, previousTree: before, changes: changes, actionName: Loc.string("Delete Shelf"),
            undoManager: undoManager)
    }

    /// A rename or a move: the tree changes, and every book whose path changed
    /// is rewritten with it.
    private func apply(
        _ before: ShelfTree, _ after: ShelfTree, moving id: UUID, actionName: String,
        undoManager: UndoManager?
    ) {
        let changes =
            entries
            .compactMap { entry -> (LibraryEntry, MetadataChange)? in
                let moved = ShelfEdit.pathsAfterMoving(
                    id, from: entry.book.shelves, before: before, after: after)
                guard moved != entry.book.shelves else { return nil }
                return (entry, MetadataChange.make(from: entry.book) { $0.shelves = moved })
            }
        commitShelfChange(
            tree: after, previousTree: before, changes: changes, actionName: actionName,
            undoManager: undoManager)
    }

    /// The tree and the books it moved, as one thing on the undo stack.
    ///
    /// One ⌘Z has to put both back. Undoing the tree without the books would
    /// leave the books on a shelf that is there again under a different name;
    /// undoing the books without the tree would leave them pointing at a shelf
    /// that is not.
    private func commitShelfChange(
        tree: ShelfTree, previousTree: ShelfTree, changes: [(LibraryEntry, MetadataChange)],
        actionName: String, undoManager: UndoManager?
    ) {
        // The books only if the tree was saved: they would name a shelf that is
        // gone with the next start.
        let step = ShelfStep(from: previousTree, to: tree)
        guard write(step) else { return }
        undoManager?.beginUndoGrouping()
        record(undo: step.reversed, redo: step, named: nil, on: undoManager) { model, _, step in
            model.write(step)
        }
        let named = Self.actionName(actionName, books: changes.count)
        beginBatch(changes, actionName: named, undoManager: undoManager)
        undoManager?.setActionName(named)
        undoManager?.endUndoGrouping()
        errorMessage = nil
    }

    /// A change to the shelves as what it changes, not as the tree it leads to:
    /// an import may add shelves between the step and its ⌘Z (`ShelfEdit.carry`).
    private struct ShelfStep: Sendable {
        var from: ShelfTree
        var to: ShelfTree
        var reversed: ShelfStep { ShelfStep(from: to, to: from) }
    }

    /// `library.json` first, then the index — the same order as everything
    /// else, because the file is the truth and the index is a cache of it.
    ///
    /// The index's turn comes in the same line as the books' writes, so that a
    /// renamed shelf is there before the first book that stands on it is saved.
    /// Answers whether the file was written.
    private func write(_ step: ShelfStep) -> Bool {
        guard var descriptor, let library, let index else { return false }
        do {
            descriptor = try library.update(descriptor) {
                $0.shelves = ShelfEdit.carry(from: step.from, to: step.to, into: $0.shelfTree).shelves
            }
        } catch {
            show(error, doing: Loc.string("save the shelves"))
            return false
        }
        self.descriptor = descriptor
        let written = descriptor.shelves
        pendingWrites.enqueue {
            // As they are when this has its turn: a rebuild before it may have
            // added a shelf that only the books remembered.
            let now = self.index === index ? self.descriptor?.shelves : nil
            do {
                try await index.saveShelves(now ?? written)
            } catch {
                self.show(error, doing: Loc.string("save the shelves"))
            }
        }
        return true
    }

    // MARK: Putting books on shelves

    /// Adds books to a shelf. One undo step for however many books it is.
    func addToShelf(_ shelfID: UUID, books: [LibraryEntry], undoManager: UndoManager?) {
        guard let path = shelfTree.storedPath(of: shelfID) else { return }
        edit(books, actionName: Loc.string("Add to Shelf"), undoManager: undoManager) { book in
            guard !book.shelves.contains(path) else { return }
            book.shelves = (book.shelves + [path]).sorted()
        }
    }

    func removeFromShelf(_ path: String, books: [LibraryEntry], undoManager: UndoManager?) {
        edit(books, actionName: Loc.string("Remove from Shelf"), undoManager: undoManager) { book in
            book.shelves.removeAll { $0 == path }
        }
    }

    /// One edit across any number of books, as one thing on the undo stack.
    ///
    /// The shape every multiple-selection action uses: build a change per book,
    /// skip the ones it changes nothing for, and write the lot as one batch,
    /// named for how many books it touched — "Add to Shelf (12 books)" says
    /// what ⌘Z is about to undo.
    func edit(
        _ books: [LibraryEntry], actionName: String, undoManager: UndoManager?,
        _ change: (inout Book) -> Void
    ) {
        let changes = books.compactMap { entry -> (LibraryEntry, MetadataChange)? in
            let made = MetadataChange.make(from: entry.book, change)
            return made.isEmpty ? nil : (entry, made)
        }
        beginBatch(
            changes, actionName: Self.actionName(actionName, books: changes.count), undoManager: undoManager)
    }

    /// "Rating", or "Rating (12 books)": what ⌘Z is about to undo.
    private static func actionName(_ name: String, books: Int) -> String {
        books > 1 ? Loc.string("%1$@ (%2$@)", name, Loc.count("%lld books", books)) : name
    }

    // MARK: Renaming and merging names (Sprint 8)

    /// The merge the sheet is showing, or `nil` when no sheet is open.
    var pendingMerge: NameMerge?
    /// What the last merge did, for the line under the sheet's button.
    private(set) var mergeReport: String?

    /// Opens the sheet on one spelling. `merging` decides whether it comes up
    /// as a rename of that one or as a merge with it already chosen.
    func beginRename(_ kind: NameKind, of name: String, merging: Bool = false) {
        mergeReport = nil
        pendingMerge = NameMerge(
            kind: kind, sources: [name], target: merging ? "" : name)
        // A merge starts with nothing typed, because the target is a choice;
        // a rename starts with the name itself, because it is a correction.
        if merging { pendingMerge?.sources = [name] }
    }

    /// Every spelling of a kind, for the sheet's list. Read off the facets the
    /// sidebar already loaded, so the sheet costs no query.
    func allNames(of kind: NameKind) -> [LibraryIndex.Facet] {
        switch kind {
        case .author: return authorFacets
        case .series: return seriesFacets
        case .publisher: return publisherFacets
        case .tag: return tagFacets
        }
    }

    /// What the merge would do, computed against the loaded entries. The sheet
    /// shows this and `applyMerge` executes this — one value, as every other
    /// plan in this program works (ADR 0002, decision 6).
    func plan(for merge: NameMerge) -> NameMergePlan {
        NameEdit.plan(merge, over: entries)
    }

    /// Writes the merge: one `metadata.opf` per book and one index row per
    /// book, through the ordinary editing chain, wrapped in a single undo step
    /// named for what it did.
    ///
    /// **It does not move a folder** (ADR 0007). What it does is offer to,
    /// afterwards, through `organizeSuggestion`.
    func applyMerge(_ merge: NameMerge, undoManager: UndoManager?) async {
        guard merge.refusal == nil else { return }
        let plan = plan(for: merge)
        guard !plan.isEmpty else {
            mergeReport = Loc.string("Nothing to change")
            return
        }

        pendingMerge = nil
        // The same frame every edit across a selection uses, so the count is
        // pluralised by the catalogue and the sentence is German in a German
        // window (ADR 0016).
        await beginBatch(
            plan.changes,
            actionName: plan.bookCount > 1
                ? Loc.string(
                    "%1$@ (%2$@)", Loc.core(merge.actionName),
                    Loc.count("%lld books", plan.bookCount))
                : Loc.core(merge.actionName),
            undoManager: undoManager)?.value
        mergeReport = Loc.count("%lld books changed", plan.bookCount)
        organizeSuggestion = plan.bookCount
    }

    /// Writes a batch of changes one after another, as **one** step on the undo
    /// stack.
    ///
    /// Not one `apply` per book. Each of those asks the index for the totals and
    /// filters the whole library again when it lands, which over 5 000 books is
    /// 5 000 times the work. Here the writes are sequential, and the index is
    /// asked and the window filtered once, at the end.
    ///
    /// Undo is registered **before** the first write, as everywhere else — once
    /// the file is written nobody can ask it what it used to say — and its redo
    /// the moment ⌘Z is pressed. It used to be registered from the `Task` that
    /// does the writing, which is too late: ⇧⌘Z did nothing (`UndoSteps`).
    ///
    /// Returns the write it started, for a caller that has to wait for it. Not
    /// `async` itself: `Fill Missing Fields` calls it inside an open undo group.
    @discardableResult
    private func beginBatch(
        _ changes: [(entry: LibraryEntry, change: MetadataChange)], actionName: String,
        undoManager: UndoManager?
    ) -> Task<Void, Never>? {
        guard !changes.isEmpty else { return nil }
        // The name is translated by the caller already: it is a finished
        // sentence, because the count in it has to be pluralised where the
        // count is known.
        record(
            undo: changes.map { (entry: $0.entry, change: $0.change.inverse) }, redo: changes,
            named: actionName, on: undoManager
        ) { model, scope, step in
            let current = scope.current(step, open: model.library, among: model.entries)
            guard !current.isEmpty else { return false }
            model.startWriting(current)
            return true
        }
        return startWriting(changes)
    }

    @discardableResult
    private func startWriting(
        _ changes: [(entry: LibraryEntry, change: MetadataChange)]
    ) -> Task<Void, Never>? {
        guard let library, let index else { return nil }
        return pendingWrites.enqueue { await self.write(changes, library: library, index: index) }
    }

    private func write(
        _ changes: [(entry: LibraryEntry, change: MetadataChange)], library: Library, index: LibraryIndex
    ) async {
        let editor = MetadataEditor(library: library)
        let startedAt = ContinuousClock.now
        var failed = false
        for (entry, change) in changes {
            do {
                // The entry may be stale by a field, and that is safe: the
                // editor reads the `metadata.opf` that is there and lays only
                // the changed fields over it.
                let updated = try await editor.apply(change, to: latest(entry, in: index), in: index)
                if self.index === index { replace(updated) }
            } catch {
                failed = true
                show(error, doing: Loc.string("save the change to “%@”", entry.book.title))
            }
        }
        if changes.count == 1, !failed {
            TimingLog.shared.metadataWritten(changes[0].change.actionName, since: startedAt)
        }
        guard self.index === index else { return }
        if !failed { errorMessage = nil }
        totals = (try? await index.totals(coversOnDisk: coversOnDisk)) ?? totals
        await refreshFacets()
        refilter()
    }

    /// How many books a finished merge touched, so the window can ask "tidy the
    /// folders now?" once and then forget it. `nil` means nothing to offer.
    var organizeSuggestion: Int?

    // MARK: Similar spellings (Sprint 18, Teil C2)

    enum SimilarSpellingsPhase: Equatable {
        case ready([SimilarSpellingGroup])
        case done(mergedGroups: Int, mergedBooks: Int)
    }

    var similarSpellingsPhase: SimilarSpellingsPhase?

    /// Opens the preview with every group `SimilarSpellings` proposes across
    /// the whole library, authors and publishers together. Nothing is
    /// merged by this — a proposal fills the same preview list a person
    /// fills by hand (`docs/BACKLOG.md`'s own "Wishes" entry), and the
    /// confirmation stays exactly where "Merge into…" already put it.
    func beginSimilarSpellings() {
        similarSpellingsPhase = .ready(
            SimilarSpellings.authorGroups(among: entries) + SimilarSpellings.publisherGroups(among: entries))
    }

    /// Merges every accepted group as **one** undo step, through the same
    /// `NameEdit.replacing` "Merge into…" already executes — a proposal
    /// this sure of itself is still carried out by the one command Shelf
    /// already trusted to fold spellings together, not by a second path.
    func applySimilarSpellings(_ groups: [SimilarSpellingGroup], undoManager: UndoManager?) {
        let merges = groups.map(\.asMerge)
        guard !merges.isEmpty else {
            similarSpellingsPhase = nil
            return
        }
        let affected = entries.filter { entry in
            merges.contains { merge in
                merge.kind.names(of: entry.book).contains(where: Set(merge.sources).contains)
            }
        }
        guard !affected.isEmpty else {
            similarSpellingsPhase = .done(mergedGroups: 0, mergedBooks: 0)
            return
        }
        edit(affected, actionName: Loc.string("Merge Similar Spellings"), undoManager: undoManager) { book in
            for merge in merges {
                if let updated = NameEdit.replacing(merge, in: book) { book = updated }
            }
        }
        similarSpellingsPhase = .done(mergedGroups: merges.count, mergedBooks: affected.count)
        organizeSuggestion = affected.count
    }

    // MARK: Standardize fields (Sprint 18, Teil C3)

    enum FieldStandardizationPhase: Equatable {
        case ready(FieldStandardizationPlan)
        case done(Int)
    }

    var fieldStandardizationPhase: FieldStandardizationPhase?

    /// Computes C3's plan over the whole library and holds it fixed for the
    /// sheet to show. Nothing is written by this — every rule underneath it
    /// is a pure function with exactly one right answer, but the write
    /// itself is still a deliberate, previewed command like every other one
    /// (ADR 0018), not something that happens on opening a menu.
    func beginFieldStandardization() {
        fieldStandardizationPhase = .ready(FieldStandardization.plan(over: entries))
    }

    /// Writes exactly the plan that was shown — not a recomputation of it —
    /// as one undo step regardless of how many books or fields it touches.
    func applyFieldStandardization(_ plan: FieldStandardizationPlan, undoManager: UndoManager?) {
        guard !plan.isEmpty else {
            fieldStandardizationPhase = nil
            return
        }
        beginBatch(
            plan.changes,
            actionName: Self.actionName(Loc.string("Standardize Fields"), books: plan.bookCount),
            undoManager: undoManager)
        fieldStandardizationPhase = .done(plan.bookCount)
        organizeSuggestion = plan.bookCount
    }

    private func refreshFacets() async {
        guard let index else { return }
        do {
            let read = try await session.result(of: {
                (
                    try await index.tagFacets(), try await index.authorFacets(),
                    try await index.seriesFacets(), try await index.publisherFacets()
                )
            })
            guard let read else { return }
            (tagFacets, authorFacets, seriesFacets, publisherFacets) = read
        } catch {
            show(error, doing: Loc.string("read the library index"))
        }
    }

    // MARK: Organising the folders (Sprint 8)

    /// Where the `Organize Library…` sheet has got to.
    enum OrganizePhase: Equatable {
        case planning
        /// The preview. Nothing has moved.
        case ready(OrganizePlan)
        case running(OrganizeRunner.Progress)
        case done(OrganizeReport)
    }

    var organizePhase: OrganizePhase?
    /// Whether there is a manifest to undo, so the sheet can offer it.
    private(set) var canUndoOrganize = false
    /// Whether the app should keep folders in step with metadata changes.
    ///
    /// **Off by default** (ADR 0018). A path can be referenced from outside
    /// Shelf — a script, a hardlink backup, a Finder alias — and somebody who
    /// has those must not be surprised. With it on, a metadata change only
    /// *offers* an organise; nothing moves inside a keystroke either way.
    var keepFoldersInStep: Bool {
        get { UserDefaults.standard.bool(forKey: Self.keepFoldersKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.keepFoldersKey) }
    }

    static let keepFoldersKey = "de.erikemmer.shelf.keepFoldersInStep"

    /// Opens the sheet on a fresh preview. Nothing is moved by this.
    func beginOrganize() {
        guard mayOpen() else { return }
        organizeSuggestion = nil
        organizePhase = .planning
        Task { await planOrganize() }
    }

    private func planOrganize() async {
        // The folder names are planned from what the books say, and an edit may
        // still be on its way to the disk.
        await pendingWrites.finish()
        guard let library, let index else { return }
        do {
            let entries = try await index.allEntries()
            let root = library.root
            let plan = await Task.detached(priority: .userInitiated) {
                OrganizePlanner.plan(
                    entries: entries, foldsCase: VolumeCase.folds(at: root),
                    folderExists: { OrganizeBookProbe.exists($0, under: root) },
                    folderIsEmpty: { OrganizeBookProbe.isEmpty($0, under: root) },
                    folderHoldsBook: { OrganizeBookProbe.holdsBook(at: $0, id: $1, under: root) })
            }.value
            // A stale cache is the cache's problem, and it is put right before
            // the person is shown anything (ADR 0001).
            if !plan.relocated.isEmpty {
                await writeFolders(plan.relocated.map { ($0.bookID, $0.folder) })
                // The window too: an edit is refused when the folder it knows
                // for the book is not there.
                await reload()
            }
            canUndoOrganize = !OrganizeManifest.read(in: library).isEmpty
            organizePhase = .ready(plan)
        } catch {
            organizePhase = nil
            show(error, doing: Loc.string("work out where the folders should be"))
        }
    }

    /// Moves the folders the preview named — and only those.
    func runOrganize(_ plan: OrganizePlan) {
        guard let library, mayRun(.organize) else { return }
        organizePhase = .running(OrganizeRunner.Progress(done: 0, total: plan.moves.count, currentTitle: ""))
        let manifest = OrganizeManifest.read(in: library)
        bookRun.start { report in
            try await OrganizeRunner(makeHasher: SHA256Hasher.factory)
                .run(.init(library: library, plan: plan, manifest: manifest), progress: report)
        } progress: { [weak self] in
            self?.organizePhase = .running($0)
        } finish: { [weak self] result in
            guard let self else { return }
            endBookRun()
            do {
                let outcome = try result.get()
                // The folder first, the index second — always.
                await writeFolders(outcome.moved)
                save(outcome.report, in: library)
                canUndoOrganize = !outcome.manifest.isEmpty
                organizePhase = .done(outcome.report)
                await reload()
            } catch {
                organizePhase = nil
                show(error, doing: Loc.string("move the folders"))
            }
        }
    }

    /// Puts every folder the manifest names back where it came from.
    func undoOrganize() {
        guard let library, mayRun(.organize) else { return }
        organizePhase = .running(OrganizeRunner.Progress(done: 0, total: 0, currentTitle: ""))
        let manifest = OrganizeManifest.read(in: library)
        bookRun.start { report in
            try await OrganizeRunner(makeHasher: SHA256Hasher.factory).undo(manifest, in: library, progress: report)
        } progress: { [weak self] in
            self?.organizePhase = .running($0)
        } finish: { [weak self] result in
            guard let self else { return }
            endBookRun()
            do {
                let outcome = try result.get()
                await writeFolders(outcome.moved)
                save(outcome.report, in: library)
                canUndoOrganize = !outcome.manifest.isEmpty
                organizePhase = .done(outcome.report)
                await reload()
            } catch {
                organizePhase = nil
                show(error, doing: Loc.string("put the folders back"))
            }
        }
    }

    private func save(_ report: OrganizeReport, in library: Library) {
        do {
            try report.append(in: library)
        } catch {
            show(error, doing: Loc.string("write the report"))
        }
    }

    /// Brings the index level with where the folders now are.
    private func writeFolders(_ moved: [(bookID: UUID, folder: String)]) async {
        guard let index else { return }
        for (bookID, folder) in moved {
            do {
                guard var entry = try await index.entry(id: bookID) else { continue }
                entry.folder = folder
                try await index.save(entry)
            } catch {
                show(error, doing: Loc.string("save the change to “%@”", folder))
            }
        }
    }

    // MARK: Exporting (Sprint 8)

    enum ExportPhase: Equatable {
        case choosing
        /// The chosen folder must not be written into, and why.
        case refused(ExportDestination.Refusal)
        case planning
        case ready(ExportPlan)
        case running(ExportRunner.Progress)
        case done(ExportReport)
    }

    var exportPhase: ExportPhase?
    /// Where it would go. Chosen through an open panel, so the sandbox lets
    /// Shelf write there.
    var exportDestination: URL?
    var exportOptions = ExportPreset.archive.options
    /// Whether only the selected books go, rather than the whole library.
    var exportsSelectionOnly = false
    /// Lets only the plan that was asked for last reach the button.
    private var exportGate = ExportPlanGate()

    func beginExport(selectionOnly: Bool) {
        exportsSelectionOnly = selectionOnly && !selectedEntries.isEmpty
        exportPhase = .choosing
    }

    /// What would be written. Asked again whenever an option changes, because
    /// the count under the button has to be the count the button executes.
    ///
    /// Not `async`: the old plan has to be gone before this returns, or ⏎ still
    /// runs it.
    func planExport() {
        guard let library, let destination = exportDestination else { return }
        guard let ticket = exportGate.begin(exportOptions) else {
            exportPhase = .choosing
            return
        }
        if let refusal = ExportDestination.refusal(for: destination, libraryRoot: library.root) {
            exportPhase = .refused(refusal)
            return
        }
        exportPhase = .planning
        let selectionOnly = exportsSelectionOnly
        let entries = selectionOnly ? selectedEntries : self.entries
        let options = exportOptions
        let root = library.root
        Task {
            let plan = await Task.detached(priority: .userInitiated) {
                ExportPlanner.plan(
                    entries: entries, libraryRoot: root, destination: destination, options: options,
                    manifest: ExportManifest.read(at: destination),
                    coversWholeLibrary: !selectionOnly)
            }.value
            // The sheet may have been closed meanwhile, or asked for another.
            guard exportGate.admits(ticket), exportPhase == .planning else { return }
            exportPhase = .ready(plan)
        }
    }

    func runExport(_ plan: ExportPlan) {
        guard let library, let destination = exportDestination, !bookRun.isRunning else { return }
        exportPhase = .running(
            ExportRunner.Progress(
                filesDone: 0, filesTotal: plan.toWrite.count, bytesDone: 0,
                bytesTotal: plan.bytesToWrite, currentTitle: ""))
        let name = library.name
        bookRun.start { report in
            try await ExportRunner(makeHasher: SHA256Hasher.factory)
                .run(
                    .init(destination: destination, plan: plan, libraryName: name),
                    manifest: ExportManifest.read(at: destination), progress: report)
        } progress: { [weak self] in
            self?.exportPhase = .running($0)
        } finish: { [weak self] result in
            guard let self else { return }
            endBookRun()
            do {
                let outcome = try result.get()
                exportPhase = .done(outcome.report)
            } catch ExportRunner.Failure.unsuitableDestination(let refusal) {
                exportPhase = .refused(refusal)
            } catch {
                exportPhase = nil
                show(error, doing: Loc.string("export the library"))
            }
        }
    }

    // MARK: Stopping a run between two books

    /// The merge, organise, export or EPUB run in progress.
    @ObservationIgnored let bookRun = BookRun()
    /// "Stop" has been pressed and the book in hand is being finished.
    private(set) var isStoppingBookRun = false
    /// The run whose result is on screen was stopped, so the result says so.
    private(set) var wasBookRunStopped = false

    func stopBookRun() {
        bookRun.stop()
        isStoppingBookRun = bookRun.isStopping
    }

    private func endBookRun() {
        wasBookRunStopped = bookRun.isStopping
        isStoppingBookRun = false
    }

    // MARK: Writing into a book's own file (Sprint 10, Schritt E2)

    /// Where the `Write into the Book File…` sheet has got to.
    enum EPUBWritePhase: Equatable {
        case planning
        /// The preview. Nothing has been written.
        case ready(EPUBWrite.Plan)
        case running(EPUBWrite.Progress)
        case done(EPUBWrite.Report)
    }

    var epubWritePhase: EPUBWritePhase?
    /// Whether "Stop After This Book" has been pressed for the run
    /// currently shown. Reset the moment a fresh run begins, so a flag
    /// left over from an earlier run can never disable the button before
    /// it has anything to cancel.
    private(set) var epubWriteStopRequested = false
    /// Opens the sheet on a fresh plan for `entry` — the whole selection if
    /// `entry` is part of it and there is more than one book selected,
    /// otherwise just `entry` alone, the same "book or selection" rule
    /// `BookMenu.subject` already uses.
    func beginEPUBWrite(for entry: LibraryEntry) {
        let books = selection.contains(entry.id) && selection.count > 1 ? selectedEntries : [entry]
        beginEPUBWrite(for: books)
    }

    func beginEPUBWrite(for books: [LibraryEntry]) {
        guard mayOpen() else { return }
        epubWritePhase = .planning
        Task { await planEPUBWrite(books) }
    }

    private func planEPUBWrite(_ asked: [LibraryEntry]) async {
        await pendingWrites.finish()
        let books = asked.compactMap { book in entries.first { $0.id == book.id } }
        guard let library else { return }
        let plan = await Task.detached(priority: .userInitiated) {
            EPUBWrite.plan(for: books, library: library, makeHasher: SHA256Hasher.factory)
        }.value
        epubWritePhase = .ready(plan)
    }

    /// Writes every book the plan names, one at a time — `EPUBWrite.run`'s
    /// own rule, never a `TaskGroup` here either. The plan handed in is the
    /// exact plan `beginEPUBWrite` showed; nothing is replanned first.
    func runEPUBWrite(_ plan: EPUBWrite.Plan) {
        guard let library, let index, mayRun(.bookFileWrite) else { return }
        epubWritePhase = .running(EPUBWrite.Progress(done: 0, total: plan.books.count, currentTitle: ""))
        epubWriteStopRequested = false
        let ids = Set(plan.books.map(\.entryID))
        let entriesByID = Dictionary(uniqueKeysWithValues: entries.filter { ids.contains($0.id) }.map { ($0.id, $0) })
        bookRun.start { report in
            await EPUBWrite.run(
                plan.books, entries: entriesByID, library: library, index: index,
                makeHasher: SHA256Hasher.factory, progress: report)
        } progress: { [weak self] in
            self?.epubWritePhase = .running($0)
        } finish: { [weak self] result in
            guard let self, let report = try? result.get() else { return }
            endBookRun()
            epubWritePhase = .done(report)
            await reload()
        }
    }

    /// "Stop After This Book" — the write already in flight finishes (it is
    /// atomic and is never interrupted partway through, ADR 0021), and every
    /// book after it is left exactly as it was, reported as not attempted
    /// rather than silently missing.
    func stopEPUBWrite() {
        stopBookRun()
        epubWriteStopRequested = true
    }

    /// Why this book is in *Duplicates*, in one line — or nothing when it is
    /// not. The best-founded rule when several matched: identical bytes is a
    /// fact and identical title-and-author is a guess, and the guess is the one
    /// somebody might act on by deleting a book.
    func duplicateReason(for id: UUID) -> DuplicateReason? {
        DuplicateReason.strongest(of: duplicateReasons[id] ?? [])
    }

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

    // MARK: Actions on the selection

    func revealSelectedInFinder() {
        if let selectedEntry { revealInFinder(selectedEntry) }
    }

    func revealInFinder(_ entry: LibraryEntry) {
        guard let library else { return }
        let folder = library.root.appendingPathComponent(entry.folder, isDirectory: true)
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: folder.path)
    }

    /// Opens the book in whatever app the system uses for its format.
    ///
    /// Shelf is not a reader (CONCEPT §1), so this hands the file to Books,
    /// Preview or whatever the user prefers. The file is opened, never modified.
    func openSelectedInDefaultApp() {
        guard let library, let entry = selectedEntry, let format = entry.preferredFormat else { return }
        let url = library.root
            .appendingPathComponent(entry.folder, isDirectory: true)
            .appendingPathComponent(format.fileName)
        NSWorkspace.shared.open(url)
    }

    /// Quick Look over the selected book (␣).
    ///
    /// The *first* of a multiple selection: a space bar over twenty books is a
    /// question about one of them. What it shows is `QuickLookPreview`'s
    /// decision — the file itself for a PDF or a comic, the cover already on
    /// disk for an EPUB or a MOBI, which macOS cannot preview at all.
    func quickLookSelection() {
        guard let library, let entry = selectedEntry else { return }
        QuickLookPreview.shared.toggle(entry, in: library)
    }

    // MARK: The cover cache

    /// What the covers take up, for the menu item that names it.
    private(set) var coverCacheBytes: Int64 = 0

    /// The folder is walked on the cache's own actor, not here.
    private func refreshCoverCacheSize() async {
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

    // MARK: Orphaned folders

    /// Opens the sheet and walks the library for folders nothing points at.
    ///
    /// A folder is an orphan when the index holds no book that lives in it —
    /// what an import killed between two index writes leaves behind. The walk
    /// only *reads*: names, sizes and each folder's `metadata.opf`. Nothing is
    /// moved, and the sheet shows every file by name before anything can be.
    func findOrphanedFolders() async {
        guard let library, let index, mayOpen() else { return }
        isOrphanSheetPresented = true
        isScanningForOrphans = true
        defer { isScanningForOrphans = false }
        do {
            let found = try await session.result(of: {
                let books = Dictionary(
                    try await index.allEntries().map { ($0.id, $0.folder) }, uniquingKeysWith: { first, _ in first })
                return try await Task.detached(priority: .userInitiated) {
                    try OrphanedFolders.findForCleanup(
                        in: library, knownFolders: Set(books.values), knownBooks: books)
                }.value
            })
            if let found { orphanedFolders = found }
        } catch {
            orphanedFolders = []
            // An empty sheet would say that every folder belongs to a book.
            isOrphanSheetPresented = false
            show(error, doing: Loc.string("look for orphaned folders"))
        }
    }

    /// Moves the listed folders to the Trash, after the user confirmed a list
    /// that named every file in them.
    ///
    /// The Trash and never a delete: Shelf's judgement that a folder is debris
    /// is a judgement, and the difference between a mistake and a disaster is
    /// whether the folder can be dragged back out. The library's own books are
    /// never in this list — it is built from what the index does *not* hold.
    func trashOrphanedFolders(_ asked: [OrphanedFolder]) async {
        guard let library, let index, !asked.isEmpty, mayRun(.orphans) else { return }
        let folders: [OrphanedFolder]
        do {
            // An undo may have brought a book back into one of them since.
            await pendingWrites.finish()
            let known = Set(try await index.allEntries().map(\.folder))
            folders = OrphanedFolders.stillOrphaned(asked, knownFolders: known)
            guard self.index === index else { return }
        } catch {
            show(error, doing: Loc.string("look for orphaned folders"))
            return
        }
        let gone = Set(asked.map(\.path)).subtracting(folders.map(\.path))
        orphanedFolders.removeAll { gone.contains($0.path) }
        guard !folders.isEmpty else { return }
        let failures = await Task.detached(priority: .userInitiated) {
            OrphanedFolders.moveToTrash(folders, in: library)
        }.value

        let moved = folders.count - failures.count
        orphanedFolders.removeAll { folder in
            failures.allSatisfy { $0.path != folder.path } && folders.contains { $0.path == folder.path }
        }
        if failures.isEmpty {
            errorMessage = nil
        } else {
            errorMessage =
                Loc.string(
                    "%1$@ moved to the Trash, %2$lld could not be: %3$@", Plural.folders(moved),
                    failures.count,
                    failures.map { "\($0.path) – \($0.message)" }.joined(separator: "; "))
        }
        await reload()
    }

    // MARK: Rebuilding

    /// Throws the index away and rebuilds it from the folders.
    ///
    /// Offered in the menu because it is the answer to every "the index and the
    /// folders disagree" – and it is safe to offer precisely because the folder
    /// is the truth (ADR 0001). It never writes or deletes a book file.
    func rebuildIndex() async {
        guard let library, let descriptor, let index, mayOpen() else { return }
        await rebuild(library, descriptor: descriptor, index: index, setAside: nil)
        focusGrid()
    }

    /// In the line of the pending writes: an edit started before it is on disk
    /// when the folders are read, and one started after it (⌘Z) is written into
    /// the new index and not swept away with the old one.
    private func rebuild(
        _ library: Library, descriptor: LibraryDescriptor, index: LibraryIndex, setAside: URL?
    ) async {
        isRebuilding = true
        isLoading = true
        defer {
            isRebuilding = false
            isLoading = false
        }
        await pendingWrites.enqueue {
            do {
                let result = try await self.readFolders(of: library)
                let stored = try await IndexRebuilder.store(
                    result, in: library, descriptor: descriptor, index: index)
                guard self.index === index else { return }
                self.descriptor = stored
                self.warmer.reset()
                await self.reload()
                self.errorMessage = Self.rebuildNotes(result, setAside: setAside)
            } catch is CancellationError {
                return
            } catch {
                await self.reload()
                self.show(error, doing: Loc.string("rebuild the index"))
            }
        }.value
    }

    /// The part of a rebuild that takes its time, for quitting to stop.
    @ObservationIgnored private var folderReading: Task<IndexRebuilder.Result, any Error>?

    private func readFolders(of library: Library) async throws -> IndexRebuilder.Result {
        // Reuse the digests of files that have not changed: hashing a whole
        // library again is minutes of disk for no new information.
        var digests: [String: String] = [:]
        var folders: [UUID: String] = [:]
        for entry in entries {
            folders[entry.id] = entry.folder
            for format in entry.formats {
                let key = IndexRebuilder.digestKey(
                    folder: entry.folder, fileName: format.fileName, byteSize: format.byteSize,
                    modifiedAt: format.modifiedAt)
                digests[key] = format.sha256
            }
        }
        let reading = Task.detached(priority: .userInitiated) { [digests, folders] in
            try IndexRebuilder(makeHasher: SHA256Hasher.factory)
                .rebuild(library, knownDigests: digests, knownFolders: folders)
        }
        folderReading = reading
        defer { folderReading = nil }
        return try await reading.value
    }

    /// What a person has to know after a rebuild, or `nil` when it went as it
    /// should.
    private static func rebuildNotes(_ result: IndexRebuilder.Result, setAside: URL?) -> String? {
        var notes: [String] = []
        if let setAside {
            notes.append(
                Loc.string(
                    "The library’s index was damaged and has been built again from the folders. The "
                        + "books were not touched. The old index is kept as %@.", setAside.lastPathComponent))
        }
        if !result.duplicateFolders.isEmpty {
            let named = result.duplicateFolders.prefix(3).map(\.folder).joined(separator: ", ")
            notes.append(
                Loc.string(
                    "%1$lld folder(s) are copies of a book that is in another folder, and are not "
                        + "shown: %2$@. Nothing was changed.", result.duplicateFolders.count,
                    result.duplicateFolders.count > 3 ? named + " …" : named))
        }
        if !result.vanished.isEmpty {
            let named = result.vanished.prefix(3).joined(separator: ", ")
            notes.append(
                Loc.string(
                    "%1$lld file(s) or folder(s) went away while the library was being read, and were "
                        + "left out: %2$@.", result.vanished.count,
                    result.vanished.count > 3 ? named + " …" : named))
        }
        if !result.unreadableFolders.isEmpty {
            notes.append(
                Loc.string(
                    "%1$lld folder(s) hold no readable book. Nothing was changed or removed – "
                        + "see %2$@.", result.unreadableFolders.count, ImportReport.fileName))
        }
        return notes.isEmpty ? nil : notes.joined(separator: " ")
    }

    // MARK: Errors

    /// Says what happened and what to do, never only that something failed.
    private func show(_ error: any Error, doing what: String) {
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
