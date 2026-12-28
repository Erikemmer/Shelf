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
    static let logger = Logger(subsystem: "de.erikemmer.shelf", category: "library")

    // MARK: What is open

    var library: Library?
    var descriptor: LibraryDescriptor?
    /// Every book in the library, in the current sort order. Held whole: 8 000
    /// entries are a few megabytes, and filtering them in memory is under a
    /// millisecond where a query per sidebar click would be a round trip.
    var entries: [LibraryEntry] = []
    var isLoading = false
    /// Reading the folders into the index. The window locks its books while it
    /// lasts: the result replaces the whole index, so a book added meanwhile
    /// would be in its folder and in no list.
    var isRebuilding = false
    /// Books whose cover is in the cache – what "Missing Cover" is answered from.
    /// Which books have a **cover file next to them**, which is what `Missing
    /// Cover` means.
    ///
    /// It used to be the books whose *decoded* cover was in the disk cache —
    /// one directory read, which is what made it cheap, and empty until
    /// something had been drawn. A freshly imported library therefore reported
    /// every book as missing a cover and corrected itself as the grid filled
    /// in. `CoverFile.booksWithACover` asks the folders instead.
    var coversOnDisk: Set<UUID> = []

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
    var savedDevices: [SavedDevice] = []

    /// The saved device whose sync sheet is currently open, if any.
    var syncingSavedDeviceID: UUID?

    @ObservationIgnored var isRestoringViewSettings = false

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
    func saveSettings(_ change: (inout LibraryDescriptor) -> Void) {
        guard var descriptor, let library else { return }
        do {
            descriptor = try library.update(descriptor, change)
        } catch {
            change(&descriptor)
            show(error, doing: Loc.string("save the settings of this library"))
        }
        self.descriptor = descriptor
    }

    // MARK: Saved devices

    /// The books the grid shows: `entries` after the filter and the search.
    var visible: [LibraryEntry] = []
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
    var selection: Set<UUID> = [] {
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
    var focusTarget: WindowFocus = .grid
    var focusRequest = 0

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

    var totals = LibraryIndex.Totals()
    var tagFacets: [LibraryIndex.Facet] = []
    var authorFacets: [LibraryIndex.Facet] = []
    var seriesFacets: [LibraryIndex.Facet] = []
    var publisherFacets: [LibraryIndex.Facet] = []
    var formatFacets: [LibraryIndex.Facet] = []
    /// Which books look like copies of another, and by which of the three
    /// rules. Asked of the index once per reload rather than per filter: it is
    /// three queries and a fold over every title, which is worth doing once for
    /// 5 000 books and not once per click.
    var duplicateReasons: [UUID: Set<DuplicateReason>] = [:]

    /// The same books, sorted into the two collections the sidebar shows:
    /// what is certainly a copy and what only looks like one
    /// (`DuplicateGroups`). Derived from `duplicateReasons` in one place so the
    /// counts and the filter cannot drift apart.
    var duplicateGroups = DuplicateGroups.none

    // MARK: Messages

    /// Shown as a banner over the content. Cleared by the next successful action.
    var errorMessage: String?
    /// The warning a library in a synced folder gets (CONCEPT §12).
    var syncWarning: String?

    // MARK: Import

    var isImportSheetPresented = false
    var importModel: ImportModel?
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
    var onlineMetadata: OnlineMetadataModel?
    /// "Fill Missing Fields…" (Sprint 18, Teil C4). Shares `onlineMetadata`'s
    /// own `MetadataFetcher` rather than opening a second one, so both
    /// features' calls are paced against each other.
    var fillMissingFields: FillMissingFieldsModel?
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
    var orphanedFolders: [OrphanedFolder] = []
    var isScanningForOrphans = false

    // MARK: Services

    let recents = RecentLibrariesStore()
    /// `UpdaterModel.availableUpdateVersion`; `Shelf ▸ Check for Updates…`
    /// calls `updater.checkForUpdates()`.
    let updater = UpdaterModel()
    let warmer = CoverWarmer()
    var loader: CoverLoader?
    @ObservationIgnored var index: LibraryIndex?
    /// Counts what is open, so that a late answer about one library is not
    /// shown in the next.
    @ObservationIgnored let session = LibrarySession()
    /// The same for the way there: of two libraries asked for in quick
    /// succession, the second is the one that opens.
    @ObservationIgnored let opening = LibrarySession()
    /// Every undo step this model makes goes through here (`record`, `registerUndo`).
    @ObservationIgnored let undoSteps = UndoSteps()
    /// The metadata and cover writes edits have started, one after another.
    @ObservationIgnored let pendingWrites = PendingWrites()
    /// Cleared 250 ms after the last scroll or key press, which is when warming
    /// may start again.
    @ObservationIgnored var interaction = InteractionWindow()
    @ObservationIgnored var interactionTask: Task<Void, Never>?
    @ObservationIgnored let search = LibrarySearch()

    // MARK: Opening and creating

    /// A library whose `library.json` is damaged, waiting for an answer to
    /// `LibraryRepairDialog`. Nothing in it is written before that.
    var pendingRepair: Library?

    // MARK: Selection

    /// One row down or up in the grid. The columns are decided by the view, so
    /// it tells the model how wide a row is.
    var gridColumns = 1

    // MARK: Sending one format file to the Trash

    /// What went wrong the last time a format file was sent to the Trash or
    /// brought back, shown under the formats list in the inspector. Cleared
    /// by the next attempt, in either direction.
    var formatDisposalMessage: (text: String, detail: String?)?

    // MARK: Sending a whole book to the Trash

    /// The book a "Move Book to Trash…" was clicked on, while the
    /// confirmation naming it and its files is on screen. `nil` the rest of
    /// the time.
    var pendingBookRemoval: LibraryEntry?

    // MARK: Merging books

    var mergePhase: MergePhase?
    /// Whether there is a manifest to undo, so a sheet can offer it.
    var canUndoMerge = false

    // MARK: Stopping a running import cleanly

    /// The `Task` running `runImport()`, while it is going — `nil` whenever
    /// nothing is copying. Tracked here, rather than left as the bare
    /// `Task { await model.runImport() }` at the call site it was until
    /// Sprint 13, so both the sheet's own Cancel button and the app's
    /// termination handling (`AppDelegate.applicationShouldTerminate`) have a
    /// real `Task` to cancel — before, `ImportModel.cancel()` cancelled a
    /// `task` property nothing had ever assigned, silently.
    @ObservationIgnored var importRunTask: Task<Void, Never>?

    /// Resumed by whichever of two triggers reaches it first: the run
    /// finishing on its own, or `forceQuitNow()`. `nil` whenever nothing is
    /// being waited for. Resuming a `CheckedContinuation` twice is a crash,
    /// and these two triggers genuinely race — both are only ever called on
    /// the main actor, so setting this to `nil` right after the first
    /// `resume()` is enough; no lock is needed.
    @ObservationIgnored var quitWaitContinuation: CheckedContinuation<Void, Never>?

    // MARK: Fill missing fields (Sprint 18, Teil C4)

    /// Bumped when a cover has changed under a book, so the views that hold a
    /// decoded image redraw. A counter for the same reason `focusRequest` is
    /// one: two fetches in a row are two events.
    var coverRefreshRequest = 0

    // MARK: Changing a cover

    /// What went wrong the last time somebody tried to set a cover, shown
    /// under the picture in the inspector. Cleared by the next attempt.
    var coverRefusal: CoverReplacement.Refusal?

    /// Displaced covers the Trash refused after a swap; the book is correct,
    /// the old picture sits in a hidden folder in its folder. Cleared by the
    /// next attempt, like `coverRefusal`.
    var coverLeftBehind: [String] = []

    /// What the stored answers take up, for the menu item that names it.
    var onlineCacheBytes: Int64 = 0

    // MARK: Editing the text fields

    var fieldRejection: FieldRejection?

    // MARK: The tag field

    /// What is being typed in the tag field. Held here because the completions
    /// are computed from it and the view should not own two copies.
    var tagDraft = ""

    // MARK: What a selection of several books shows

    /// Bumped by T. A counter, so pressing T twice focuses twice (the same
    /// reason `focusSearchRequest` is one).
    var focusTagFieldRequest = 0

    // MARK: Shelves

    /// Shelves whose children are folded away. Collapsed rather than expanded
    /// so a new shelf's children are visible the moment it has any.
    var collapsedShelves: Set<UUID> = []

    // MARK: Renaming and merging names (Sprint 8)

    /// What the last merge did, for the line under the sheet's button.
    var mergeReport: String?

    /// How many books a finished merge touched, so the window can ask "tidy the
    /// folders now?" once and then forget it. `nil` means nothing to offer.
    var organizeSuggestion: Int?

    // MARK: Similar spellings (Sprint 18, Teil C2)

    var similarSpellingsPhase: SimilarSpellingsPhase?

    // MARK: Standardize fields (Sprint 18, Teil C3)

    var fieldStandardizationPhase: FieldStandardizationPhase?

    // MARK: Organising the folders (Sprint 8)

    var organizePhase: OrganizePhase?
    /// Whether there is a manifest to undo, so the sheet can offer it.
    var canUndoOrganize = false

    // MARK: Exporting (Sprint 8)

    var exportPhase: ExportPhase?
    /// Where it would go. Chosen through an open panel, so the sandbox lets
    /// Shelf write there.
    var exportDestination: URL?
    var exportOptions = ExportPreset.archive.options
    /// Whether only the selected books go, rather than the whole library.
    var exportsSelectionOnly = false
    /// Lets only the plan that was asked for last reach the button.
    var exportGate = ExportPlanGate()

    // MARK: Stopping a run between two books

    /// The merge, organise, export or EPUB run in progress.
    @ObservationIgnored let bookRun = BookRun()
    /// "Stop" has been pressed and the book in hand is being finished.
    var isStoppingBookRun = false
    /// The run whose result is on screen was stopped, so the result says so.
    var wasBookRunStopped = false

    // MARK: Writing into a book's own file (Sprint 10, Schritt E2)

    var epubWritePhase: EPUBWritePhase?
    /// Whether "Stop After This Book" has been pressed for the run
    /// currently shown. Reset the moment a fresh run begins, so a flag
    /// left over from an earlier run can never disable the button before
    /// it has anything to cancel.
    var epubWriteStopRequested = false

    // MARK: The cover cache

    /// What the covers take up, for the menu item that names it.
    var coverCacheBytes: Int64 = 0

    // MARK: Rebuilding

    /// The part of a rebuild that takes its time, for quitting to stop.
    @ObservationIgnored var folderReading: Task<IndexRebuilder.Result, any Error>?
}
