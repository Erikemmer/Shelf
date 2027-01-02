# Backlog

The sprints from CONCEPT §11, with what is actually done marked. A sprint is
done when its features work, its tests are green, its numbers are in
`CHANGELOG.md`, and the four checks pass.

## Sprint 0 – SlateKit · done (in Selector)

Selector's look moved into its own package, `~/Documents/SlateKit`, tagged
`0.1.0`. Proved by photographing six screens before and after: zero differing
pixels. See SlateKit's README and [ADR 0004](adr/0004-slatekit-shared-with-selector.md).

## Sprint 1 – Scaffolding and EPUB · done

- [x] Repo, `Package.swift`, `project.yml`, `Makefile`, `.swift-format`,
      `.gitignore`, CI (core on Linux **and** core + app on macOS)
- [x] `Scripts/`: `smoke.sh`, `window-count.swift`, `proof-run.sh`,
      `synthetic-clean.sh`
- [x] `Library` + `LibraryDescriptor`: create, open, refuse a newer schema, warn
      about a synced folder
- [x] Model: `Book`, `SeriesRef`, `BookFormat`, `BookFileFormat`, `Shelf` /
      `ShelfTree`, `SmartCollection` / `LibraryFilter`, `BookFolderName`,
      `TitleSort` / `AuthorSort`, `ShortcutReference`
- [x] `LibraryIndex` with GRDB: the schema from CONCEPT §5.2, FTS5, facets,
      totals, duplicate lookups, versioned migrations
- [x] `IndexRebuilder`: folders → index, with digest reuse
- [x] `ZipReader` + `Inflate` (plain Swift, checked against zlib's own output)
- [x] `XMLTree`, `OPFDocument` (read **and** write, atomic through `.part`),
      `EPUBMetadata`, `FileNameMetadata`, `CoverFile`
- [x] `ImportPlanner` (three duplicate tests) → `ImportRunner` (copy, verify,
      then trust) → `ImportReport`
- [x] App: welcome screen, three columns, sidebar with all sections visible,
      cover grid, read-only inspector, import sheet with the counting protocol
- [x] Cover pipeline with the disk cache **from the start**: `CoverLoader`,
      `CoverDiskCache` in `.shelf/covers/`, `CoverWarmer` in rings,
      `DecodeGate`, `InteractionWindow`
- [x] Docs: ARCHITECTURE, DATA-MODEL, this file, HANDOFF, CHANGELOG, ADRs 1–4
- [x] Proof run against 5 000 synthetic books; numbers in `CHANGELOG.md`

## Sprint 2 – Metadata editing

The inspector becomes editable. Everything is laid out for it already; this is a
change of controls, not of layout.

### 2a – one field all the way through · done

- [x] `MetadataChange` + `MetadataEditor` in the core: old book and new book in,
      an OPF delta and an index update out, with the file's own unknown metas,
      shelves and identifiers carried across
- [x] Undo/redo through the window's `UndoManager`, registered with the
      *previous value* before anything is written
- [x] Rating from the inspector and from 1–5 / 0; read status from the inspector
      and from R ([ADR 0006](adr/0006-editing-keys-are-not-menu-shortcuts.md))
- [x] `metadata.opf` written atomically on every change; the index follows; the
      book file is never opened for writing
- [x] "Unread" reacts to R at once
- [x] The proof in `Scripts/proof-run.sh`: ten changes, the EPUB's SHA-256
      unchanged, the OPF changed, the index erased and rebuilt finds the same
      rating and read status
- [x] Debouncing — done in 2b, and not as a timer: a field is written when it is
      *finished* (⏎ or focus lost). A timer would still write in the middle of a
      word and would have to be flushed before the window closed

### 2b – all the fields, tags, series, search · done

- [x] Every remaining field in the inspector: title, authors, series and its
      index, publisher, date, language, description, identifiers. The rules for
      each live in the core (`BookField`, `IdentifierEdit`, `TagEdit`, `ISBN`),
      not in a text field
- [x] Debouncing, in the form it turned out to need: **one write per finished
      field** (⏎ or focus lost), not a timer. Escape discards
- [x] Tags as chips with completion, T to focus the field, ⏎ adds, ⌫ removes
      the last, the chip's ✕ removes that one; the sidebar's counts move at once
- [x] Series: the sidebar filters, the grid is in series index order inside a
      series, the inspector says "Book 3 of 7"
- [x] Search over title, author, series, tags, description **and ISBN**
      (CONCEPT §4, Must) — migration 2, refilled from the tables it summarises
- [x] XML safety: the five entities, umlauts, emoji, tabs, Windows line breaks
      and a 20 KB description survive a round trip, the OPF stays well-formed,
      and a title that looks like markup lands as text
- [x] [ADR 0007](adr/0007-a-metadata-change-does-not-rename-the-folder.md) — a
      metadata change does not rename the book's folder
- [x] Proof run section 7: 200 books edited, timings, the book files unchanged,
      the new tag searched for across 5 000 books, the index thrown away and
      every change found again

### 2c – shelves, the table, and acting on many books · done

- [x] Shelves: create, rename in place, nest by dragging, drag books onto them,
      a context menu and an inspector row, removal behind a confirmation that
      names the shelf and the books. Membership in each book's OPF, the shape in
      `library.json`
      ([ADR 0008](adr/0008-shelves-membership-in-the-book-hierarchy-in-library-json.md))
- [x] The table view (⌘2): nine columns plus a hidden tenth, chosen and resized
      from the header's own menu, the layout kept in `library.json`
- [x] Multiple selection (⇧, ⌘, ⌘A) and editing across it as **one** undo step;
      the inspector shows shared values and `Mixed`
- [x] Sorting: six fields, both directions, the sort menu and the table header
      reading the same `BookOrder`, saved per library
- [x] **Duplicates** — the importer's own three rules asked of the whole
      library, with the rule that matched named in the inspector — and
      **Not on any Shelf**, answered from the book itself
- [x] Proof run section 8: twenty shelves in three levels, a thousand books
      distributed, the sidebar's arithmetic checked against SQL, fifty books
      tagged and undone with every file compared, the index thrown away and
      every shelving found again

### What 2c deliberately did not do

- [x] **Editing publisher, language or date across a selection.** Done
      (29 November 2026). The three fields are editable while several books are
      selected: the shared value when the books agree, an empty field reading
      "Different values" when they do not, written on ⏎ or focus loss as one
      undo step. Title, authors, series and description stay read-only — a title
      typed once into twelve books is a mistake with twelve copies. Clearing a
      field clears it everywhere only when the books shared the value; over
      different values an empty field does nothing. `BookField.applyAcross`
      (core), `AcrossFieldEditTests`
- [x] **Sorting by Tags, Format, Read or Size.** Done in Sprint 7. `BookSort`
      has ten cases now and the order still comes out of the index, so the
      table's arrow, the grid and the sort menu cannot disagree. Tags and
      Format sort by the very string their column draws; Size is the
      `SUM(byte_size)` join the entry expected; untagged books go last either
      way round, as books with no series already did. Five tests, one of which
      asks every field for both directions and counts the books back.
- [ ] **Reordering shelves among their sisters.** `Shelf.position` exists and is
      honoured; nothing in the window sets it yet, so shelves sit in the order
      they were made
- [x] **Scrolling 5 000 table rows, measured.** Done in Sprint 3:
      `Scripts/table-scroll.sh`, 4 996 rows, no decode and no file I/O on the
      main thread, 282 MB peak. Keyboard-driven — the SwiftUI `Table` does not
      move for a posted scroll-wheel event at all

### Still open, carried from 2b

- [ ] Combining filters with ⌘-click, as Selector's sidebar does
- [ ] Series view proper: missing volumes visible, not only the ones present
- [x] **"Reorganize Library…"** — done in Sprint 8 as **`Organize Library…`**,
      with a preview of every move, checksums on both sides, a manifest, a
      resume and `Undo Organize`
      ([ADR 0018](adr/0018-renaming-merging-and-organising-are-deliberate-operations.md)).
      It had sat here for seven sprints, and the absence had quietly become a
      working assumption that Shelf does not touch folders at all
- [x] **Clicking a cover does not take the keyboard back from the search field.**
      Closed in Sprint 7 as **not reproducible**, with the evidence rather than
      with an argument. `Scripts/keyboard-proof.sh` drives the real window —
      search, click a cover, press R, read the book's status back out of the
      index — and reads **5 of 5** for the click and 5 of 5 for Escape, on a
      third library (`measure-library-7b`, 26 books of six formats) and on a
      build whose key handling has since moved to `EditingKeyMonitor` entirely
      (ADR 0017). Sprint 2c already measured 5 of 5 both before and after its
      own change. An item that three measurements cannot make fail is not an
      open defect; if it ever comes back, that script is what will say so
- [ ] **Debouncing the search field**, if it turns out to be wanted. It already
      waits 120 ms after the last keystroke before asking FTS5, and a search
      over 5 000 books measured 0.6 ms, so there is nothing to fix yet — written
      down so the question is not asked twice

### Not a Shelf defect, but it wastes a sprint's evidence

- [x] **The Mac's screen lock silently breaks every window-driven script.**
      Confirmed with `ioreg` (`CGSSessionScreenIsLocked = Yes`) in the middle of
      the Sprint 2c screenshot run. While the screen is locked:
      `screencapture -l <window id>` keeps working and returns the window's
      *last drawn frame*, so shot after shot is byte-identical; System Events
      reports no windows; and the accessibility tree degenerates to an
      application element containing only itself, so every lookup answers
      "nothing" rather than failing. `Scripts/window-count.swift` reads `5 0 0`.

      This is almost certainly what Sprint 2b recorded as "one launch produced
      an app with no window, not reproducible, no crash report", and what
      happened twice more during 2c. The app is fine: it still creates and shows
      its window, and `make smoke` passes while locked.

      All four scripts had the guard (`Scripts/screen-awake.sh`) by the end of
      2c, and it asks *again* whenever one of them is about to blame the app —
      the version that only asked at the start let a run pass the guard and
      then lose the screen underneath it. `caffeinate -di` was not enough on
      this Mac either; it is `-dimsu`, since `-u` is what the screen saver
      watches.

      **What "the four scripts" left open, closed in Sprint 12, Teil C:**
      that sentence was already the twin of the stale-build finding
      (`current-shelf-app.sh`'s own "Follow-up") and had the same gap —
      calling the guard was a convention every script since 2c happened to
      follow, with nothing making a twenty-second script follow it too.
      `Scripts/check-screen-awake-guard.sh`, in `make lint` beside the other
      two guard checks, greps every script under `Scripts/` for
      `screencapture`, `ax-dump.swift`, `cell-point.swift` or
      `menu-point.swift` and fails, naming the file and the line, if
      `require_awake_screen` was never called first. All twenty(-odd)
      scripts that already needed it already called it — the check found
      nothing to fix, which is what a rule that was actually being followed
      should look like; demonstrated red (the call in `cover-shot.sh`
      commented out, in a copy) and green again (the file put back
      unchanged, `git diff` empty) rather than only run once and trusted.

## Sprint 3 – Calibre import · done, except against a real library

- [x] `CalibreReader`: `metadata.db` read **through a copy**, and its
      write-ahead log with it, schema version checked, unknown version a warning
      rather than an abort
      ([ADR 0009](adr/0009-calibre-is-read-through-a-copy-of-metadata-db.md))
- [x] Counting protocol before, in the sheet and as `shelf-tool calibre-dry`:
      books, formats per type, tags, series, authors, custom columns with their
      kinds, files in the DB missing on disk, files on disk missing from the DB,
      total size, free space × 1.05
- [x] Import through the importer that was already there, with resume over
      UUID + hash; `Import-Report.txt`
- [x] Custom columns read-only: values in the book's OPF, definitions in
      `library.json`, both cached in the index, shown in the inspector
      ([ADR 0010](adr/0010-calibre-custom-columns-are-read-only.md))
- [x] `shelf-tool calibre-synthesise`, so the fixtures and the proof run are
      built rather than borrowed
- [x] **Proof run against a synthetic Calibre library of 2 000 books**: counts
      before and after, resume after an abort, 6 001 source files byte for byte
      identical, ten sample digests against `shasum`. Numbers in `CHANGELOG.md`
- [ ] **Proof run against Erik's real Calibre library.** Not done, and not
      because it was forgotten: nothing above has met a library Calibre actually
      wrote. `~/Downloads/Calibre Library Erik` holds a `metadata.db` with no
      book folders, which exercises the schema and not the import. **Erik has to
      name the path.**

### What Sprint 3 found and did not finish

- [x] **An interrupted import copies up to 200 books twice.** Re-measured in
      Sprint 13, Teil A: the "copies twice" no longer reproduced — Sprint 4's
      own `OrphanedFolders` already reclaimed a same-source resume with zero
      duplication, proven there against a really killed process, not only a
      simulated one. What was real: up to `indexBatchSize - 1` books sat
      verified-but-unindexed until something reclaimed them. Sprint 13,
      Teil B/C closed that window for a clean quit (⌘Q, File ▸ Quit) and
      `SIGTERM` — proven twelve times in a row against a real, running,
      8 000-book import, real `SIGTERM`, real mid-copy — after finding and
      fixing three more bugs the fix's own first cut had (a presented sheet
      blocking `NSApp.terminate` from reaching the delegate at all, a
      `Task`-based wait deadlocking GCD's serial main queue, and the flush's
      own write being refused by GRDB because the very cancellation that
      triggered it also marked the write cancelled). `SIGKILL` cannot be
      caught by any process and stays open, bounded at the batch size,
      findable by `Find Orphaned Folders…`; **`Dock ▸ Quit` stays open too**
      — see the next entry (`CHANGELOG.md`, Sprint 13)
- [x] **`Dock ▸ Quit` no longer hangs.** Fixed in Sprint 13, Teil D/E: an
      `NSAppleEventManager` handler for the standard "quit" Apple Event
      (`kAEQuitApplication`) replaces `NSApplication`'s own default handling
      of it — the same event Dock ▸ Quit, Log Out and Shut Down all send —
      and routes it through the same `requestTermination()` the menu item
      and `SIGTERM` already used. Proven against the real app with real
      `osascript … quit` sends and real posted ⌘Q keystrokes
      (`CHANGELOG.md`, Sprint 13, Teil D/E)
- [ ] **`NSApp.terminate(nil)` can still fail to reach
      `applicationShouldTerminate(_:)` at all, for a reason as unidentified
      as Sprint 13, Teil C's own presented-sheet finding — reproduced with
      the sheet already dismissed.** Measured intermittently (roughly half
      of the runs at a few thousand books already on disk) right as a
      cancelled import's `LibraryModel.reload()` was about to redraw a grid
      that had just grown by thousands of entries — never fully explained,
      only bounded: a 15 s backstop in `AppDelegate.performTermination()`
      calls `exit(0)` directly if termination has not happened by then, so
      the app can no longer become unquittable the way it did in one
      measured run (65 s and rising, force-killed by the proof script
      itself). Worth a real investigation with Instruments, not another
      guess, if it recurs somewhere this backstop cannot reach it in time
- [x] **A visible "Could not read the library index" / `CancellationError`
      banner can appear right after quitting cancels an import.** Fixed in
      Sprint 15, Teil A: `runImport()` now reloads through its own
      `Task.detached`, the same fix Sprint 13 Bug 3 used for the last short
      batch. Fixing it live surfaced a sibling: `ImportRunner`'s own
      *regular* mid-loop `saveBatch` call had the identical unguarded
      `try await`, and got the identical fix. `CHANGELOG.md`,
      `Tests/ShelfCoreTests/IndexCancellationTests.swift`,
      `Scripts/import-cancel-proof.sh`,
      `docs/screenshots/sprint-14-import-cancel/`
- [x] **`ImportModel`'s own `cancel()` cancels nothing.** Fixed: `examine()`
      and `examineCalibre()` now run as a `Task` the model keeps in `task`,
      and their slow work goes through `CancellableDetached.run`, which
      forwards a cancellation into the detached loop (a bare `Task.detached`
      never saw it). `cancel()` puts the sheet back to idle; a late result is
      dropped and a cancelled index read no longer shows the "Could not read
      the library index" banner. Limit: the Calibre `metadata.db` read is one
      synchronous call and finishes before the cancel takes effect.
      `Tests/ShelfCoreTests/CancellableDetachedTests.swift`; `ImportModel`
      itself has no app-side test target, so the wiring is not under test
- [x] **`Missing Cover` counts every book in a freshly imported library.**
      Fixed in Sprint 7: it is a question about the **folders**, and
      `CoverFile.booksWithACover` asks them. Measured against the 26-book
      library with its cover cache deleted — **15 four seconds after a cold
      start and 15 sixteen seconds later**, where the old answer read 26 and
      then 15. One or two `stat` calls per book, in `reload`, off the main
      actor and before the totals and the filter that read it. Four tests
- [x] **The inspector's `Mixed` values carry no visible label.** Fixed in
      Sprint 6: the title block is drawn only for one book, where the type size
      is the label. A selection of several shows Title, Authors and Series as
      named rows in *Details* instead
- [x] **`Published` reads blank across a selection.** Fixed in Sprint 7, in the
      field rule as the entry said it should be: `BookField.sharedValue` answers
      `.same`, `.noneHasOne` or `.mixed`, and the read-only rows draw "None of
      them" for the middle one. `sharedText` stays beside it, because an
      *editable* field wants exactly what it gives — a string for the box and an
      empty one to leave the placeholder showing. Six tests
- [x] **`ZipWriter`, `MinimalPNG` and now `SyntheticCalibreLibrary` still live
      in `ShelfCore`.** Moved in Sprint 7 — see the Housekeeping entry for what
      the API decision turned out to be

## Sprint 4 – The other formats

- [x] The app icon: Erik's package in `docs/icon/`, its macOS variant the app's
      `AppIcon` asset, all ten sizes checked with `sips`, `iconutil` as the
      cross-check
- [x] A killed import no longer doubles its own books: the resume adopts the
      folders it left (`OrphanedFolders`), and what nothing can claim is
      reported — `Library ▸ Find Orphaned Folders…`, two steps, every file
      named, and the Trash rather than a delete
- [x] MOBI/AZW3: PalmDB + EXTH (100 author, 503 title, 104 ISBN, 106 date,
      201 cover offset) in `ShelfCore/Formats/Mobi`
      ([ADR 0011](adr/0011-mobi-with-an-own-parser-kfx-as-a-file-only.md))
- [x] PDF: PDFKit `documentAttributes`, page 1 rendered — app layer, PDFKit is
      not Linux-capable
- [x] CBZ: file name by regex, optional `ComicInfo.xml`, first image as cover
- [x] CBR: libarchive in the app layer, RAR5 checked at runtime, file-name
      fallback ([ADR 0003](adr/0003-zip-in-the-core.md)). **No genuine RAR has
      been read** — nothing on this Mac can write one
- [x] Kindle DRM detection (EXTH 209); Adobe ADEPT and encrypted PDFs too; KFX
      listed by name and size only
      ([ADR 0012](adr/0012-drm-is-recognised-and-nothing-else.md))
- [x] `BookFileFormat.hasReadableMetadata` becomes true for these — it is the
      one place that changes
- [x] Several files on one book: a row per file in the inspector with its size
      and Show in Finder, `Add Format…` through the same planner
- [x] Quick Look (␣): the file itself for a PDF, the extracted cover otherwise
- [ ] **Open, for Erik:** a real MOBI, a real AZW3, a real CBR and a genuinely
      DRM-protected file to try the readers against. Everything above is
      measured against synthetic material only

- [x] **KFX DRM cannot be checked without reverse-engineering a format this
      project has deliberately never opened.** Sprint 17, Teil A, against a
      real Calibre library: 36 of its 78 files were KFX, and the import's own
      "DRM: 0" said nothing about any of them – `DRMProbe` never asks. KFX is
      Amazon's newer, undocumented Kindle container ([ADR
      0011](adr/0011-mobi-with-an-own-parser-kfx-as-a-file-only.md)); unlike
      MOBI/AZW3, its encryption announcement (if any) is not publicly
      documented anywhere this project found, so "read the flag and stop"
      (CONCEPT §12, the whole of what Shelf's DRM handling is) has nothing to
      read. **Not building a KFX parser or a KFX DRM probe here, per
      instruction.** What shipped instead: `BookFileFormat.drmIsExaminable`
      and `LibraryEntry.drmWasFullyExamined` say plainly when a file (or a
      book with one) was never asked, and the window shows "DRM unknown"
      rather than silence where it would otherwise have looked clean.
      `CHANGELOG.md`, Sprint 17, Teil A.

      **Superseded, narrowly, 24 September 2026, Sprint 18, Teil B4.** The
      instruction above changed: Erik authorised reading KFX's own container
      marker for DRM specifically — `DRMION`, a KFX-ZIP's `.voucher` entry, or
      a plain `CONT` container read as clean — while KFX content itself is
      still never decoded. See the addendum at the foot of [ADR
      0011](adr/0011-mobi-with-an-own-parser-kfx-as-a-file-only.md) for the
      three rules and what still counts as "not checked".

## Sprint 5 – Devices · done, against disk images

- [x] Detection through `NSWorkspace` volume notifications and marker paths;
      profiles as JSON data in `ShelfCore/Devices/Profiles/`
      ([ADR 0013](adr/0013-device-profiles-are-data-not-code.md))
- [x] Transfer with SHA-256 and read-back, format preference per device,
      "cannot be sent: no compatible format"
- [x] What is on the device, listed; Kobo reading progress and shelves read
      (read-only, through a copy of `KoboReader.sqlite`)
- [x] Deleting on the device only behind a confirmation that **names every file**
      ([ADR 0014](adr/0014-deleting-on-a-device-needs-a-named-confirmation.md))
- [x] Eject, only when no transfer is running
- [x] Proof run — `Scripts/proof-run.sh` section 11, against four disk images
      made by `Scripts/device-images.sh`
- [ ] Proof run with every device Erik owns → see below

### To check on real hardware

**Nothing in Sprint 5 was measured against a real e-reader.** The four devices
are `hdiutil` disk images, which is enough for every *rule* — markers, format
choice, file names, verification, resume, the 4 GB limit, the Kobo reader — and
is not enough for the list below. Each line says what would be learned and what
is currently assumed.

- [ ] **A real device, plugged in, detected by its marker alone.** This is the
      first one because the sandbox makes it genuinely uncertain.
      `com.apple.security.files.removable-volumes.read-write` is in the
      entitlements, and with it the app could read a mounted disk image's *name
      and free space* and could **not** list its directory — a card holding five
      books showed "0 books". Real removable media is exactly what that
      entitlement is for, so it is expected to work; it is not proven, and if it
      does not, auto-detection is decorative and every device has to be chosen
      through `Device ▸ Treat Volume as Device…`. **Check first, with a Kobo or
      a Kindle on a cable.**
- [ ] **The `NSWorkspace` mount notification.** The proof run lists `/Volumes`;
      the app subscribes to `didMount`/`didUnmount`. Those are different code
      paths and only the first is measured. A reader plugged in while the window
      is open should appear in the sidebar within a second.
- [ ] **A cable pulled out mid-transfer.** The nearest measured thing is a
      process killed mid-run, which stops *between* files. A cable pulled during
      a write is a partial file plus a volume that has gone: `copyAndVerify`
      should fail its digest check, the `.part` should be swept up — and the
      sweep itself runs on a volume that is no longer there, which is the part
      no test has exercised.
- [x] **A resumed transfer reports as failures the files it wrote itself.**
      **Fixed in Sprint 8.** The planner asks what is at a destination path
      before it plans a copy there (`DeviceFileProbe`): the size first, and the
      digest only if the size already matched — so a tidy card is asked
      nothing. A file whose bytes are the book's is skipped as
      `alreadyOnDevice` and carried in `TransferPlan.adopted`, which the runner
      records into the manifest before it copies anything, so the card
      describes itself completely again. A file of the same name whose bytes
      differ is neither claimed nor written over. Two tests, one for each half.
      What it looked like before:

      Measured on 19 September 2026 by `Scripts/runbook-proof.sh`, which is
      where the numbers in [docs/RUNBOOK.md](RUNBOOK.md) §9 come from: a
      transfer of 20 books killed after one second left **9 files on the card
      and 0 of them in the manifest**, and the same transfer run again reported
      `Verified · 11 books · Skipped: 0 · Failed: 9`, one line each saying "a
      file of that name is already on the device".

      Nothing is lost — all 20 are on the card afterwards, the `.part` was swept
      up, and `Device ▸ Show What Is on the Device…` finds the nine by name. But
      "Failed: 9" is the wrong word for "I had already done that", and the
      manifest stays behind by nine for the life of the card.

      **Why the proof run never saw it.** `Scripts/proof-run.sh` section 11
      interrupts a transfer with `SHELF_EXIT_AFTER=40`, which leaves the process
      *tidily*: the manifest is written on the way out, the resume reads it, and
      the run reports `Skipped: 40 · Failed: 0` — which is what it did again on
      19 September. A `kill -9` is the untested case, and the gap is arithmetic:
      `TransferRunner.manifestBatchSize` is **20**, so up to nineteen files can
      be on the card and in no manifest when a process dies without warning. A
      crash, a power cut and a pulled cable are all that case.

      The fix was in `TransferPlanner`, not in the runner, exactly as this
      entry predicted. What it did **not** predict is that the manifest could
      be made to catch up as well, which is what stops the card mis-describing
      itself for good.
- [ ] **A real `KoboReader.sqlite`.** `SyntheticKoboDatabase` writes the tables
      and columns Shelf reads; a real one has about a hundred more columns, a
      real WAL, and firmware differences in `___PercentRead` and `ReadStatus`.
      Wanted: that the reading positions come back, that the shelves come back,
      and that the file's digest is unchanged afterwards — the last one being
      the claim that matters.
- [ ] **A Kobo's `.kobo/` folder at full size.** It holds tens of thousands of
      files. The listing skips hidden folders, so it should cost nothing;
      measured only against a folder with one file in it.
- [ ] **A device that is nearly full, for real.** Measured with ballast on a
      40 MB image, because `hdiutil` refuses to make a FAT32 volume smaller than
      about 40 MB on this Mac.
- [ ] **A KEPUB on a Kobo.** The profile prefers KEPUB over EPUB and nothing has
      ever produced one: no fixture writes a `.kepub.epub`, so the preference is
      tested and the *file* is not.
- [ ] **exFAT.** Three images are FAT32 and one is HFS+. Newer readers are
      exFAT, which has no 4 GB limit — so a book over 4 GB should be refused on
      one and sent on the other, and only the refusal has been seen.
- [ ] **A book over 4 GB.** The limit is checked against a fabricated byte size.
      No file that big exists in any fixture here, and making one would put 4 GB
      of zeroes in the cache folder.

## Sprint 6 – Online metadata

- [x] **Duplicates split into what is certain and what is only likely.** Two
      collections, two counts, disjoint; `shelf-tool duplicates` prints both.
      Measured: 413 books, 0 certain, 396 suspicions
- [x] **The inspector names what is `Mixed`** across a selection, and `Added`
      and `Size` stop reporting the anchor book's values as the selection's
- [x] Open Library and Google Books, no API key, by ISBN then title + author.
      Open Library through `/search.json` for both questions: `/api/books`
      answered 404 to every ISBN tried ([ADR 0015](adr/0015-online-metadata-two-sources-field-by-field.md))
- [x] Candidate list with a match score, then field-by-field old/new with a
      checkbox each. Ticked only where it fills a gap — and not even then from a
      work-level record
- [x] Cover fetched from the net when the file has none, on its own button
- [x] Network errors are quiet: one line in the sidebar's footer, never modal.
      Photographed against a host that cannot resolve
- [x] Proof run against both services with ten ISBNs; its answers are the test
      fixtures. Numbers in `CHANGELOG.md`
- [x] Screenshots in `docs/screenshots/sprint-6/`, each looked at and judged
- [x] `Scripts/online-apply-proof.sh`: the real window, a real lookup, a box
      ticked, Apply pressed — then the EPUB's digest, the OPF's `<dc:date>` and
      ⌘Z read off the disk. It found that a sheet has no undo manager

### What Sprint 6 found and did not finish

- [ ] **Google Books has never answered.** Its shared anonymous quota was
      exhausted all day: HTTP 429 to all ten ISBNs, from both hostnames and with
      either `country` parameter. The reader is therefore tested against **one
      hand-written fixture** built from Google's documented shape, named as such
      in `Tests/ShelfCoreTests/Fixtures/online/README.md`. Re-run
      `Scripts/online-proof.sh` when the quota allows; it overwrites the
      fixtures with live answers. Until then, everything this repository knows
      about Google Books' JSON is read off a manual
- [ ] **The score is lenient with omnibuses.** "Earthsea & The Left Hand of
      Darkness" scores 94 against "The Left Hand of Darkness" — high enough to
      be clicked without thinking. A collection is recognisable (several titles
      joined by `&` or `/`), and recognising it is a rule worth its own test
      rather than a tweak to the weights
- [ ] **Open Library's speed varies by an order of magnitude**: 1.9 s to 24 s
      for the same kind of question, and three of ten proof-run requests timed
      out at 15 s before the retry was added. A 15-second limit and three
      attempts means a lookup can take 45 s with only a "Asking Open Library and
      Google Books" to look at. A first answer shown as soon as *either* service
      replies would fix it
- [ ] **Nothing has been measured about the response cache in use.** It is
      tested, and no run has yet asked the same book twice through the window to
      see the second lookup come back instantly
- [ ] **A real disagreement between the two services has never been seen**, so
      the proof run's "where the two disagree" table is one column of dashes.
      That is the same 429
- [x] **The Edit menu reads a bare "Undo" — after anything, not only a fetch.**
      **Closed in Sprint 12, Nachtrag (22 September 2026): a measurement
      artefact, not a defect.** A fresh remeasurement, ordered to check
      step (a) before writing any code, found that the *default* Edit ▸
      Undo item — never replaced — already reads "Undo Publisher" (English)
      and "Verlag widerrufen" (German, correct grammar) after a committed
      edit, when the menu is opened with a real click. Every earlier
      reading of a bare "Undo" traces to menus read without a genuine
      click — AppKit only updates the standard Undo/Redo item's title when
      the menu is truly opened and validated. `docs/screenshots/sprint-12-undo-naming/`
      has the pictures; `CHANGELOG.md`, Sprint 12, Nachtrag, has the full
      account, including why this does not contradict Sprint 12, Teil B's
      own finding that its *replacement* `CommandGroup` never worked (a
      different, and correctly abandoned, implementation).
      Sprint 6 wrote this down as a fetch's defect and added "an edit made in
      the inspector still names itself". **That second half is wrong**, measured
      on 19 September 2026 with the menu opened before it was read (macOS
      updates an item's title when its menu is shown, so a cold read gives the
      last title drawn — which is the trap this very entry fell into once):

      | what was done | did it edit? | the Edit menu offered |
      |---|---|---|
      | a fetch applied (`Scripts/online-apply-proof.sh`) | yes, `<dc:date>` appeared | `Undo` |
      | R pressed on a selected book | yes, read books 1 → 0 in the index | `Undo` |

      The undo itself works in both cases. So the question is not "why does a
      fetch differ" — nothing differs — but **why SwiftUI's own Undo item never
      carries the name**, when `setActionName` is called on the manager
      `registerUndo` was called on and that manager is the one ⌘Z reaches.

      The likely fix is `CommandGroup(replacing: .undoRedo)` with items that
      read the name themselves. It was **not** attempted before v1.0 on purpose:
      replacing the standard Undo puts the field editor's own undo — ⌘Z while
      typing in a text field — on the line, and that is a real regression risk
      for a cosmetic gain. It wants a test that types into a field, presses ⌘Z,
      and reads the field back

      **Attempted in Sprint 12, Teil B, and abandoned — the risk this entry
      named turned out to be real, and a second problem sits behind it that
      the risk was never about.** Measured directly, three letters typed into
      the title field with the group replaced and the action bound to
      `@Environment(\.undoManager).undo()`: ⌘Z did nothing, the letters
      stayed. That confirmed the field editor answers ⌘Z from a *different*
      manager than the one `LibraryModel` registers metadata undos on —
      `undoManager?.undo()` on the fixed environment reference simply has
      nothing on its stack while a field is mid-edit. Routing the action
      through `NSApp.sendAction(Selector(("undo:")), to: nil, from: nil)`
      instead — the same dynamic first-responder dispatch the *unreplaced*
      Edit ▸ Undo already uses — fixed exactly that: the same three-letter
      test now undoes correctly, byte for byte the same as before the group
      was ever replaced.

      **But the item's own title never updates, which is the entire point of
      doing this at all.** With the action fixed, the menu still read a bare
      "Undo, Redo" after a committed publisher edit and after removing a
      cover — two calls that definitely reached `setActionName` on the exact
      manager the item's title reads from. Three different ways of telling
      SwiftUI to redraw the item were tried and each looked plausible before
      being tried: a `@State` counter bumped from `NotificationCenter`
      observers on `.NSUndoManagerDidCloseUndoGroup` /
      `.NSUndoManagerDidUndoChange` / `.NSUndoManagerDidRedoChange`; and an
      `@Observable` counter on `LibraryModel` itself
      (`undoActivity`, bumped beside every `setActionName` call) read from
      the command item's own body, the same dependency shape that already
      works for every other `.disabled(model.library == nil)` in this same
      `.commands` block. Neither moved the displayed title at all, in any
      run. The working theory, not confirmed against Apple's own source: a
      `CommandGroup`'s content is realised into real `NSMenuItem`s once, and
      SwiftUI's ordinary state-driven view diffing — proven to reach `.disabled`
      on items in this exact file — does not extend to rewriting a menu
      item's *title* after that point, at least not on this SwiftUI/macOS
      combination.

      Reverted rather than kept half-working: shipping the action fix alone
      would add a `ShortcutAction` split, a new `View`, two new catalogue
      templates and an `undoActivity` counter for a menu that still reads
      "Undo" — dead complexity for zero visible change, worse than the
      status quo it would replace. If this is tried again, the SwiftUI
      `Commands` route is the one now known not to work; the open path is
      raw AppKit — a custom `NSMenuItem`/`NSMenuDelegate` hook
      (`menuNeedsUpdate(_:)`) that reads the name itself right before the
      menu opens, the same moment the *standard* Undo item already does it,
      outside SwiftUI's declarative title binding entirely.

## Sprint 7 – Polish and release

- [x] **German localisation.** 429 catalogue entries, English and German, eight
      with plural variations; every drawn word through `Loc`; `FormatStyle` for
      numbers, dates and sizes; five tests, one of which refuses a sentence
      drawn without the catalogue at all
      ([ADR 0016](adr/0016-the-core-answers-in-english-the-window-translates.md)).
      Photographed in German: `docs/screenshots/sprint-7/`
- [x] **Accessibility: keyboard, contrast, labels.** Ten accessibility trees in
      `docs/accessibility/`, judged by `Scripts/ax-judge.py` and green; 21
      findings in the library window before, none after. Every sidebar row is a
      button a keyboard can activate (SlateKit 0.4.0), every hand-drawn control
      draws a focus ring, the arrows are off the menu bar
      ([ADR 0017](adr/0017-the-arrow-keys-leave-the-menu-bar.md)), and
      `make contrast` checks every colour Shelf decides against WCAG AA — two
      failed and are fixed
- [x] **The shortcut table feeds the menu bar.** ⌥⌘I had been declared twice and
      ⌘A and ⇧⌘W were written down nowhere; a menu item reads its words and its
      key out of `ShortcutReference` now, with a test that refuses a key
      equivalent written by hand anywhere else
- [x] **`docs/RUNBOOK.md`**, twelve paths, every one of them run once by
      `make runbook` with its output quoted rather than described
- [x] **Signing and the release path.** `make release` — archive, sign,
      notarise, staple, assess — and `make release-dry`, which proves everything
      up to the step that needs Apple. Run at version 1.0.0 on 19 September
      2026: hardened runtime on, five entitlements read back out of the signed
      build, `Shelf-1.0.0.zip` 5 172 KB ([docs/RELEASE.md](RELEASE.md))
- [ ] **Notarisation, and a direct download.** Blocked on a Developer ID
      certificate and a notarytool keychain profile, both of which are Erik's to
      make and neither of which exists on this Mac. Steps 6 and 7 of
      `Scripts/release.sh` have never run. See `docs/HANDOFF.md`

### What the localisation did not cover

- [ ] **The device profiles' `note`** (`ShelfCore/Devices/Profiles/*.json`) is
      data, and still English. Translating a data file is a different decision
      from translating a program, and it wants its own line rather than a
      sentence smuggled into this one
- [ ] **Five sheets have never been photographed in German**: Send to Device,
      Delete from Device, the Calibre import protocol, Fetch Metadata and the
      orphaned-folders sheet. **Sprint 8's own five have been**, and doing it
      found that every count line in the window was English —
      `App/Shelf/Views/Summaries.swift` now builds those from the catalogue for
      all nine sheets, so what is left here is the *layout* question only.
      Their strings are in the catalogue and covered by
      the tests; nothing has looked at their *layout* in German, which is the
      only thing a picture can answer. `Scripts/online-shot.sh` and
      `Scripts/device-shot.sh` would take them with the same defaults-domain
      trick `german-shots.sh` uses

## Housekeeping, when it is next convenient

- [x] **`"${ARR[@]}"` on a genuinely empty array is an `unbound variable`
      error under `set -u` in this Mac's `/bin/bash` (3.2.57 — Apple ships
      the last GPLv2 release, never 4.4+, which fixed this).** Found live in
      Sprint 16, Teil C: `Scripts/release.sh`'s `GH_PRERELEASE_FLAG=()` on
      the stable channel crashed `gh release create` outright. Sprint 16,
      Teil F went through every other candidate `grep -l 'set -u'
      Scripts/*.sh` found, one by one: `ax-proof.sh`'s `DUMPED` and
      `proof-run.sh`'s `DELETE_PATHS` really could be empty at runtime,
      fixed with the same `${ARR[@]+"${ARR[@]}"}` idiom; `ax-proof.sh`'s
      `SKIPPED`, `device-images.sh`'s `DEVICES`, `online-proof.sh`'s
      `ISBNS`/`ROWS` and `proof-run.sh`'s `SHELF_PATHS`/`SPELLINGS` are
      either literal, reference-data arrays or provably non-empty by
      construction — left as the plain form, each with a comment at the
      declaration saying so ("never empty under set -u"). Every fixed case
      demonstrated under `/bin/bash` 3.2 itself, not another Bash, with an
      empty array, not crashing. `Scripts/check-array-guard.sh`, a fourth
      guard in `make lint` alongside the other three, now catches a plain
      `"${NAME[@]}"` in a future `set -u` script that has neither the guard
      nor the comment — shown red against a deliberately reintroduced
      unprotected case, then green again. Every script meant to run
      directly already used `#!/bin/bash`, never `#!/usr/bin/env bash` —
      checked, not assumed, across all 38 of them — so a newer Bash on
      another machine was never going to hide this again by accident
      either way; nothing needed changing there. `CHANGELOG.md`, Sprint 16,
      Teil F, has the full account.

- [x] **A KFX row's own unreadable-note caption never translated.** Done
      on 10 October 2026. `InspectorView.formatRow` now draws the note
      through `Loc.core`, the German sentence is in `Localizable.xcstrings`,
      and `LocalisationTests.coreSentences` walks
      `BookFileFormat.unreadableNote` so a missing translation fails the
      day a format gets a note. Found in Sprint 17, Teil A's German
      screenshot; the scan for literals could not see it because the note
      is a variable.

- [x] **Move the arrow keys off the menu bar.** Done in Sprint 7,
      [ADR 0017](adr/0017-the-arrow-keys-leave-the-menu-bar.md). Measured again
      by `Scripts/arrow-key-proof.sh`: 0.0 % of the main thread inside the menu
      machinery, against ADR 0006's 83 %.
- [x] **Sidebar rows have no role a keyboard user can activate.** Done in
      SlateKit 0.4.0: the combined element carries `.isButton` and a default
      action, and the accessibility tree in `docs/accessibility/grid.txt` shows
      33 `AXButton` rows where it showed none.

- [x] **`ZipWriter` and `MinimalPNG` belong in their own target, `ShelfFixtures`.**
      Done in Sprint 7, and it turned out to be seven files and **1 343 lines**
      rather than 385: `SyntheticEPUB`, `SyntheticMobi`, `SyntheticComic`,
      `SyntheticPDF`, `SyntheticCalibreLibrary` and `SyntheticKobo` went with
      them. The API decision the Sprint 3 entry warned about came to four
      symbols — `OPFDocument.escaped`, `OPFDocument.escapedAttribute` and
      `EPUBMetadata.containerPath` / `.encryptionPath` — published because a
      fixture has to write exactly what the reader reads, and a fixture holding
      its own copy of those strings is one that can quietly stop testing
      anything. `ShelfCoreTests` and `shelf-tool` depend on the new target and
      `App/Shelf` does not, so a `ZipWriter` in the window would not compile;
      two tests say the same thing by name, so a copy pasted in fails too.

- [x] **A single dead entry in "Recent" cannot be removed — only all of
      them at once.** `RecentLibrariesStore` (`App/Shelf/Services/
      RecentLibrariesStore.swift`) offers `record(_:bookCount:)` and
      `clear()` and nothing between: a folder that is gone is marked
      `unreachablePaths` and greyed out forever (deliberately, per the
      comment on that property), never dropped from the list itself, and
      neither the welcome screen nor File ▸ Open Recent's "Clear Menu"
      offers a per-row way out. Found in Sprint 16's real-library import
      session, where eight dead entries from earlier proof runs — all
      under `~/Library/Caches/Shelf/` — had to be cleared as one batch via
      "Clear Menu" because there was no other way to reach the same end
      state without also risking a live entry. Ships a `removeRecent(path:)`
      on the store, a row-level control in both places it is read from —
      not built here, per instruction for this session.
      Done 10 October 2026: `RecentLibrary.remove(from:path:)` in ShelfCore
      (tested), `RecentLibrariesStore.removeRecent(path:)`, a right-click
      "Remove from Recent" on each welcome-screen row, and a File ▸ Open
      Recent ▸ Remove from Recent submenu listing every entry. Only the list
      row goes, never the folder.

- [x] **A library's "Recent" book count goes stale the moment something is
      imported into it, and stays stale until the library is closed and
      opened again.** `recents.record(library, bookCount: entries.count)`
      (`App/Shelf/Services/LibraryModel.swift:328`) has exactly one call
      site, inside `open(_:)`, right after `reload()`. Nothing calls it
      again when the entry count changes under an already-open library —
      an import included. Seen live in Sprint 16's real-library import: a
      brand-new library recorded itself with `bookCount: 0` the moment it
      was created, 40 books were imported into it in the same session
      without ever closing it, and the welcome screen went on showing
      "0 books" next to it — correct only once, stale from the first
      import onward, until the next full close-and-reopen re-runs `open`.
      Not fixed here, per instruction for this session (measurement, not a
      building session) — a fix belongs where `ImportRunner`'s outcome is
      applied, re-recording the open library rather than waiting for the
      next `open(_:)`.

      **Done, 10 October 2026:** `reload()` — the one place every change to
      the entries passes through — now calls the new
      `RecentLibrariesStore.updateBookCount(path:to:)`, which corrects the
      count in place without moving the row or touching `lastOpened`.

## Sprint 8 – ordering the library, and the way out of it · done

- [x] **Rename and merge** an author, a series, a publisher or a tag, from the
      sidebar's context menu. One undo step named for what it did; the folders
      are left alone and an organise is *offered* afterwards. No automatic
      detection of similar spellings, deliberately
      ([ADR 0018](adr/0018-renaming-merging-and-organising-are-deliberate-operations.md))
- [x] **Publishers** gained a sidebar section and a facet, because the brief
      asks for the same four operations on them
- [x] **`Organize Library…`** — the preview, then the moves, hashed before and
      after; a manifest every twenty moves and before the one move with a
      halfway state; resume; `Undo Organize`; the "keep folders in step"
      setting, off by default
- [x] **`VolumeCase`** measures whether the volume folds case instead of
      guessing from the platform, because an external disk answers differently
- [x] **Export**, three presets, incremental second runs, hard links on one
      volume, and an import that believes a `metadata.opf` beside a book —
      which is what makes an archive re-importable at all
      ([ADR 0019](adr/0019-export-the-opf-decides-what-an-export-is.md))
- [x] Proof run section 12: the merge survives a rebuild, an organise killed
      with `SHELF_EXIT_AFTER` is resumed with every checksum intact, the undo
      puts it back, and an archive imported into an empty library compares
      equal book by book. Numbers in `CHANGELOG.md`

### What Sprint 8 found on the way

- [x] **`BookFolderName.authorComponent` never cut to the byte limit.** The
      title's and the file's did. A `dc:creator` holding a sentence — real
      EPUBs do this — made a folder the file system refuses, which failed the
      *import* of that book. Since Sprint 1. Found by asking every component of
      a built path whether it was legal
- [x] **Two defects only a round trip could find**, both in
      [ADR 0019](adr/0019-export-the-opf-decides-what-an-export-is.md):
      filling an OPF's gaps from the book file gave one book its title as its
      author, and an export that left its own stale files behind made the next
      import prefer them

### The closing run before v1.0 · 19 September 2026

- [x] **Sprint 8's tests on Linux.** 679 green in the `swift:6.1` container
      against the commit they are quoted for, build 58.4 s. Nothing was red
- [x] **The five new sheets photographed in German**, judged one by one in
      `docs/screenshots/sprint-8/de/README.md`. Two defects, both fixed: every
      count line in the window was English, and two labels were lower-cased
      (German capitalises its nouns — the same mistake `SidebarView` carries a
      comment about from Sprint 7)
- [x] **An emptied author folder goes to the Trash**, through `FolderDisposal`,
      and the rule for what counts as emptied is `EmptiedFolder` — an
      allow-list of the file system's own residue, tested on Linux. It was
      `removeItem` and `contents.isEmpty`
- [x] **CI runs again, and all three jobs are green.** Both repositories are
      public, so there are no Actions minutes to pay for and no token is needed
      to resolve SlateKit

### Left for later, deliberately

- [ ] **A rename does not offer to fix the *sort* name too.** `AuthorSort` is
      derived, so merging "Voss, Marek" into "Marek Voss" files it
      under F either way — but a name the rule gets wrong (a Dutch *van*, a
      Spanish double surname) still has no way to be corrected by hand. That is
      a stored `authorSort` per author, which is a schema change
- [ ] **The organise has no "move only these".** It is the whole library or
      nothing. A selection would want the preview to be filterable, which is a
      sheet-sized piece of work rather than a planner-sized one
- [ ] **An export cannot be resumed.** An interrupted one leaves a correct
      manifest of what it did write, so running it again writes the rest — but
      it re-plans from scratch, which on 5 000 books is a few seconds of
      hashing rather than nothing

## Wishes, after v1.0

Conversion through an installed Calibre's `ebook-convert`; an integrated reader;
Send-to-Kindle by e-mail; writing reading progress to a device; rule-based
shelves; iPad.

A local model, or an interface to a service like Claude, that **proposes**
spellings, duplicates and covers. The shape that makes it safe already exists:
a proposal fills the same preview list a person fills by hand today, and the
confirmation stays exactly where it is. A suggester never touches a file
(CONCEPT §11).

**The spelling half is done, for authors and publishers, 24 September 2026,
Sprint 18, Teil C2** — `SimilarSpellings`, "Similar Spellings…", the addendum
to [ADR 0018](adr/0018-renaming-merging-and-organising-are-deliberate-operations.md).
Not a model: a plain fold plus a narrow, evidence-gated rule for an initialed
name. Duplicates and covers are still open.

## Measurements still to take by hand

These need the window open and a person watching, so they are listed here rather
than claimed:

- [x] **Does the window look right?** Answered in Sprint 2b, once the Screen
      Recording permission existed. Five shots in `docs/screenshots/sprint-1/`,
      Shelf and Selector at 1440 × 877: the sidebar background, the inspector
      background and the selected sidebar row are identical to the byte
      (`#2B2B2B`, `#2B2B2B`, `#52472F`). The fourth probe point compares nothing
      — it sits in the content area, where Selector has a photograph and Shelf
      has the ground behind a cover grid — and is named as such rather than
      moved somewhere that would agree. Looking at the shots found five defects
      that no test could have; all five are fixed.
- [x] **Is there more than one window?** Settled: **no.** Shelf reports `5 1` –
      five layer-0 windows, one of them on screen – and the accessibility API,
      which counts real windows, reports **one**. Four of the five are
      1512 × 33 at (0, 0), never on screen, and belong to the system's menu bar:
      every app has them. Selector, read while it was running and never touched,
      reports the same four – and with a document window open it reports
      **six**, which is exactly the number Shelf was suspected for. Shelf has one
      fewer than a shipping app that works. Three quit-and-relaunch rounds and
      three kill-and-relaunch rounds stayed at one window; the "six, growing by
      one per launch" of Sprint 1 was restored window state from a saved-state
      folder that no longer exists and did not come back. `window-count.swift`
      and `smoke.sh` say so now.
- [x] Time from opening a 5 000-book library until every *visible* cover is on
      screen, cold and warm (CONCEPT §11 target: warm cache under 2 s).
      Measured with `SHELF_TIMING=1`: **852 ms cold, 768 ms warm**, twelve
      cells, window in the foreground.
- [x] A held arrow key for 10 s with `sample` running. No stall in Shelf's own
      code — and 58 % of the run inside AppKit's menu key-equivalent machinery
      ([ADR 0006](adr/0006-editing-keys-are-not-menu-shortcuts.md)).
- [x] Peak memory with the window in the foreground: **301 MB cold, 206 MB
      warm, 218 MB while the arrow key was held**, against the 1.5 GB the
      concept allows. The Sprint 1 figure of 312 MB was taken with the window
      occluded; it turns out to have been about right.
- [ ] Whether trackpad scrolling stays smooth while the cover cache is filling.
      Still open, and now known to need a hand: a posted scroll-wheel event does
      not reach the table at all, so no script can answer it.
      Warming no longer pauses for scrolling (ADR 0005, decision 6), which is
      the one deliberate regression against Selector's behaviour.

`Scripts/proof-run.sh` measures everything that does *not* need the window.

## Sprint 9 – a cover can be changed · done

Not in CONCEPT §11. It came out of using the program: the cover was the one
thing about a book that could not be corrected, which for a library manager is
the most visible hole in the grid.

- [x] **`Set Cover…`** from the open panel (PNG, JPEG, HEIC, TIFF, GIF, WebP),
      and a picture **dropped on the cover** in the inspector — from the Finder
      as a file, or out of a web page as bytes
- [x] **`Take Cover from Book File`**, again: EPUB/MOBI/AZW3 through the reader
      the import uses, a PDF as page 1 rendered, a CBZ as its first image. A
      book with several formats is *asked* which, because an EPUB and a PDF of
      one book carry two different pictures
- [x] **`Download Cover…` over an existing cover**, which Sprint 6 refused
      ([ADR 0020](adr/0020-a-cover-may-be-replaced-and-what-guards-it-instead.md))
- [x] **`Book.coverGeneration`** in `metadata.opf` and in the index
      (migration `v3-cover-generation`), which is what makes the grid and the
      inspector show the new picture at once, after a restart, and after
      `Rebuild Index from Folders`
- [x] **The old picture goes to the Trash** and ⌘Z puts it back, byte for byte;
      undoing the *first* cover on a book takes the file away again
- [x] **A size ceiling**, `CoverImageRule.maxEdgePixels` = 1 600 px, so a
      photograph from a camera does not land beside an 800 KB book at 40 MB.
      A cover already within it and in a format a book folder can name is
      written **byte for byte**

### What Sprint 9 found on the way

- [x] **`coverRefreshRequest` had no reader at all.** A cover fetched from the
      net since Sprint 6 changed the folder, and the inspector went on drawing
      what it held until the selection moved
- [x] **The grid cell's task key was book-and-size**, so a replaced cover never
      made the cell ask again
- [x] **Only the first `cover.*` was displaced.** A folder holding `cover.jpg`
      beside `cover.jpeg` kept the second, and `jpeg` is searched before `png`
- [x] **⇧⌘Z did nothing for a cover.** `registerUndo` was called from inside a
      `Task`, which runs after AppKit's `isUndoing` has already gone back to
      false, so every redo landed back on the undo stack. Found by suspicion
      and confirmed by driving the window, not by a test — `LibraryModel` has
      none of its own
- [x] **A failed picture write left the generation bumped for nothing.**
      Fixed by writing it back down (`CoverReplacement.commit`), which is also
      what gave the fix a test at all
- [x] **`make smoke` and eight other scripts could end a Shelf they did not
      start.** One shared guard now (`Scripts/no-foreign-shelf.sh`); it refuses
      and names the pid instead of trying to make an instance go away

### What Sprint 9 deliberately did not do

- [ ] **A cover for a multiple selection.** Every other text field in the
      inspector is locked across a selection for the reason in `lockedBlock` —
      a value typed once into twelve books is not an edit but a mistake with
      twelve copies — and a cover is the strongest case of that, not the
      weakest. If it is ever wanted it is *one picture onto many books*, which
      is a different gesture and wants its own confirmation
- [x] **`Remove Cover` as a menu item.** Done in Sprint 12, Teil A: the
      inspector's own Cover menu and the grid/table's context menu, both
      down the path that already existed for undo (`CoverReplacement
      .remove` through `LibraryModel.applyCover(nil, …)`). Disabled during
      a multiple selection and on a book that already has none, both
      photographed dimmed rather than merely asserted
- [x] **Tests for the picture half.** *(Done 11 Oct 2026: `ShelfAppTests`, ADR 0023.)* `CoverImage` — measuring a file, scaling
      it, writing it again as JPEG, and therefore everything specific to HEIC
      and TIFF — needs ImageIO, so it cannot run in `ShelfCoreTests`, which is
      the target that runs on Linux and the only test target this project has.
      What *is* tested is the rule it carries out (`CoverImageRule`, six tests
      on both platforms). What is not tested is the carrying out, and the only
      evidence for it is a run of `Scripts/cover-shot.sh`, which checks the
      pixel sizes it produced against the disk. **An app-side test target would
      fix this and is the honest answer**; it would be the first one in the
      project.

## Sprint 10, part 1 – a ZIP archive writer for EPUBs · done, not yet used

`docs/adr/0021-metadata-and-a-cover-may-be-written-into-an-epub.md`. Not a
command — the writer the command will need, proven against archives this
project generates itself.

- [x] `ZipArchiveWriter`: two ways to hand it an entry, `.raw` (bytes Shelf
      itself produced, always stored) and `.passthrough` (an entry carried
      forward from a source archive, its own compressed bytes and method
      never decompressed and never recompressed). Refuses to write an archive
      that would need ZIP64 (more than 65 535 entries, or a size or offset
      past a 32-bit field), or a path that is absolute or climbs out with
      `..`, rather than writing one that opens in some tools and not others
- [x] `EPUBArchiveWriter`: `mimetype` first, stored, or refused — the second
      check only became necessary once an entry could carry a source's own
      method forward, and it is checked explicitly rather than relied on as
      something the writer beneath happens to always do
- [x] The strict round trip: read, carry every entry forward unchanged, read
      again, same names, same decompressed bytes, and — since nothing is
      decompressed and re-stored any more — the two archives' *bytes* are
      identical, not merely equivalent. Proven against an EPUB 2, an EPUB 3,
      no cover, a cover the OPF names but the archive lacks, an OPF outside
      `OEBPS`, deep non-ASCII paths, a file no manifest mentions, a DRM
      announcement, and a genuinely DEFLATE-compressed entry (hand-built —
      neither writer in this codebase can produce one on purpose)
- [x] A ZIP-encrypted entry is refused when copying an archive forward, named,
      rather than carried through as something this writer cannot actually
      honour
- [x] A source entry whose bytes do not match its own recorded CRC is
      refused, named — the check unpacking used to give for free before
      `.passthrough` existed, restored explicitly
- [x] The same strict round trip against six real, public-domain EPUBs from
      Project Gutenberg — never generated by this project, so genuinely
      DEFLATE-compressed the way every real EPUB is. `Scripts/real-epubs.sh`
      fetches them to `~/Library/Caches/Shelf/real-epubs-10/` (never the
      repository), `shelf-tool epub-roundtrip` runs the round trip, and
      `Scripts/epub-crosscheck.py` checks the result with Python's own
      `zipfile` and `xml.etree` — an entirely different implementation of
      both formats agreeing with this one. All six byte-identical after the
      round trip, `CHANGELOG.md`.

### What Sprint 10, part 1 found on the way

- [x] **The first version stored every entry, always — decompressing a
      source archive's DEFLATEd text and storing it back uncompressed.**
      Roughly 2.7× the entry's own size for running text; a 4 MB EPUB became
      close to 10 MB. Found against a real EPUB, not by this test suite —
      none of the nine round-trip fixtures above was ever compressed to
      begin with, since all nine are authored by the writer itself, which
      only ever stored. Fixed the same day: `.passthrough` carries a
      source entry's compressed bytes forward unchanged. `CHANGELOG.md`.
- [x] **A ~60 MB entry that was already stored cost *more* memory after the
      fix above than before it: +420 MB, up from +300 MB.** Traced to
      `entries(rewriting:)` decompressing a stored entry twice — once to
      check its CRC, once for the bytes actually written, the same bytes
      both times. Fixed: the CRC is computed from the already-fetched
      compressed payload directly, reused rather than fetched again.
      Re-measured, three runs: **still +420 MB, unchanged.** The removed
      copy was real but was never the dominant cost here — checked directly,
      this test's own verification code decompresses the same 60 MB entry
      twice more (once per reader, to compare payloads), on top of
      `ZipReader` holding each archive whole as `[UInt8]` and the writer
      building each archive as a fresh `Data`. `CHANGELOG.md`.
- [x] **Correctness against a book-sized, genuinely compressed archive is now
      proven.** `Scripts/real-epubs.sh` + `shelf-tool epub-roundtrip` +
      `Scripts/epub-crosscheck.py` against six real Project Gutenberg books,
      up to 10 MB and 429 entries (387 of them DEFLATEd) — every one
      byte-identical after the round trip, `CHANGELOG.md`.
- [x] **Memory and timing against a realistic, mostly-stored real book are
      now measured**: 2.02–2.06 s, ~135 MB maximum resident set size against
      a real 24.8 MB, 187-entry illustrated EPUB (`/usr/bin/time -l`, no
      code changed) — a far smaller cost than the synthetic 60 MB entry's
      +420 MB, because a real illustrated EPUB mostly stores its images
      rather than deflating them. `CHANGELOG.md`.
- [ ] **Memory and timing against a book-sized, *mostly-deflated* archive are
      still not measured.** The 24 MB measurement above is realistic for an
      illustrated novel but is 22-of-187 entries deflated; Les Misérables
      (10 MB, 387-of-429 entries deflated — the opposite shape) is sitting
      in `~/Library/Caches/Shelf/real-epubs-10/` already and is the natural
      candidate to measure against next, rather than inventing a new large
      fixture.

## Sprint 10, part 2 – changing content.opf in place · done, not yet used

`EPUBOPFPatch`. Still not a command — the OPF-editing primitive the command
will need, parsing with `XMLTree` to find what to change and editing only
that text in the original bytes, never re-rendering.

- [x] Title, authors, language, publisher, the published date, description
      and identifiers change; everything else — manifest, spine, guide,
      unknown elements, element order, namespace prefixes — is untouched
      because it is never looked at, let alone written
- [x] Mostly never invents structure: `dc:publisher`, `dc:language`,
      `dc:date` and `dc:description` are created, as the last child of
      `<metadata>` in the file's own namespace prefix, when the book has
      none — a real Gutenberg EPUB usually has no `dc:publisher` at all.
      `dc:title` and `dc:creator` are still never invented; a field that
      still cannot be written, for any reason, is counted and returned in
      `Result.unwritten`, not swallowed
- [x] Refuses rather than guesses: a mismatched author count, a `dc:creator`
      whose role is not "author", or a local name spelled two ways in one
      file are all named refusals
- [x] A DRM-protected archive is refused before the OPF is even read, in
      `ShelfCore` — `EPUBOPFPatch.entries(patching:in:now:)` checks this
      itself, so nothing that calls it later has to remember to
- [x] The five traps named up front, each with its own test: the
      `unique-identifier` anchor; EPUB 2's `opf:file-as`/`opf:role` and
      EPUB 3's `id` + `refines` surviving a replaced author (the sort form
      itself is rewritten with the name since 28 December 2026); `dcterms:modified`
      updated when it exists, never invented when it does not; the cover
      meta/manifest property untouched; `xml:lang` and mixed namespace
      prefixes surviving. Against synthetic OPFs and, via
      `shelf-tool epub-metadata-patch` in `Scripts/real-epub-proof.sh`,
      against all six real Gutenberg books
- [x] The sharper proof: after a real change, exactly one entry of the
      archive differs from the original — proven for all six real books,
      not asserted

### What Sprint 10, part 2 found on the way

- [x] **The OPF growth from losing DEFLATE compression is a footnote, not a
      warning, once put beside the whole file it belongs to.** Absolute:
      ~1.2 KB to ~72.6 KB across six real books, tracking the *source*
      OPF's own size (Les Misérables' unusually large one, 429 manifest
      entries' worth, lost the most). Relative to the whole EPUB, which is
      the number that actually matters: **+0.10 % for both Pride and
      Prejudice editions, +0.72 % for Les Misérables, +2.5 % in the worst
      case (Alice)**. `CHANGELOG.md` has the per-book table, both ways —
      corrected there from a first version that quoted absolute bytes alone
      and read like a bigger deal than it is. Writing a DEFLATEd OPF back
      would need a compressor this project does not have; not worth one for
      a fraction of a percent.
- [x] **A field with no existing element was never written — fixed for the
      four simple fields, left refused for the two structural ones.**
      `dc:publisher`, `dc:language`, `dc:date` and `dc:description` are now
      created when missing, in the file's own namespace prefix, as the last
      child of `<metadata>` — real Gutenberg books usually have neither a
      publisher nor a description, and this is what made that go from
      silently doing nothing to actually writing it. `dc:title` and
      `dc:creator` stay refused on purpose, since a book always has one and
      a new author raises the `id`/`refines` question adding one already
      declines to answer. `CHANGELOG.md`.
- [x] **Two silent no-ops found while building the above, both fixed.** An
      empty-creators source archive with authors requested returned
      nothing instead of the `authorCountMismatch` it should have; an
      identifier scheme with no existing element to match was dropped
      instead of reported. Both now behave like every other "could not
      write this" case — a thrown refusal or a name in `Result.unwritten`.
- [ ] **Adding or removing an author is refused, not supported.** Doing it
      correctly needs a new `id` nothing else collides with and, in EPUB 3,
      new `refines` metas for role and sort form — real structural work,
      deliberately out of scope here. Today's authors field can only
      replace names one-for-one against however many `dc:creator` elements
      already exist.
- [ ] **A `dc:creator` written as CDATA, or containing nested markup, is not
      specially handled.** None of the six real books do this; if a future
      book does, the replacement text is written as plain escaped text, not
      preserved as CDATA. Not observed as a problem, named because it was
      never tested against.
- [ ] **A newly inserted element's indentation is fixed, not inferred from
      the file's own style.** Always well-formed XML as the last child of
      `<metadata>`, but two spaces every time rather than whatever the rest
      of the file uses — cosmetic, visible only in a diff someone reads by
      eye, not a correctness question.

## Sprint 10, Schritt E1 – a book's own file may be replaced · done

`EPUBFileReplacement`. The rule that a book file is never written falls
here for the first time, in the order `docs/adr/0021-…` describes — every
step able to refuse on its own, and a refusal leaving the original exactly
as it was.

- [x] Preflight before anything happens: readable EPUB, DRM-free
      (`META-INF/encryption.xml`, the same check `DRMProbe` makes), the
      folder's volume writable — a read-only volume named before a write is
      attempted, never discovered halfway through one
- [x] The new file is written under a `.shelf-epub-write-*.part` name, the
      same pattern `ImportRunner`, `ExportRunner` and `CoverReplacement`
      already use, and swept the same way
- [x] Read back with `EPUBMetadata.read` — title, author (if the original
      had one) and cover (if the original had one) all have to come back,
      and the archive has to open, before the new file counts
- [x] The written bytes are hashed and checked against what was meant to be
      written, `docs/adr/0002-…`'s "copy, verify, then trust" applied to a
      generated file
- [x] The swap is two renames inside the book's own folder — original
      aside, new file onto its path — with disposal to the Trash coming
      *after*, never a rename either side of a trip through `trashItem`
      (Korrektur 1, below): the book has a file throughout, and a disposal
      that refuses at that point is a fact (`Result.originalDisposal`),
      not a failure of the call
- [x] No ⌘Z — the Trash is the way back, the same answer a replaced cover
      already gives, stated as its own sentence in the type's doc comment
- [x] Only `LibraryIndex`'s `BookFormat.byteSize`/`.sha256`/`.modifiedAt`
      change; `metadata.opf` is untouched, because all three are
      re-derivable from the file itself (ADR 0001) — confirmed with Erik
      before writing it, not after
- [x] Several books' files replaced in one call are done sequentially,
      never concurrently — one book's memory cost as the batch's peak, not
      all of them at once
- [x] `shelf-tool epub-file-replace-proof`, in `Scripts/real-epub-proof.sh`
      section 7: the whole path against copies of all six real books, one
      after another, through the real Trash — hashed there and confirmed
      bit-identical, not just trusted to have arrived (Korrektur 2) —
      plus each of the four refusals proven once against a fresh real copy
      with a check that its folder holds exactly the original file
      afterwards, plus the disposal-failure fact proven the same way. Ten
      `EPUBFileReplacementTests`, synthetic, against fixtures built through
      `EPUBArchiveWriter` itself

### What Schritt E1 found on the way

- [x] **Korrektur 1: the swap had a gap where the book had no file at
      all.** Original into the Trash, then the new file renamed onto its
      path — `trashItem` is not a rename, and for however long it took, a
      process dying there left a `.part` on disk and an index that still
      claimed the book had an EPUB. Fixed by making the swap two renames
      inside the folder, with disposal coming last, after the book is
      already correct — a disposal that refuses at that point is reported
      as a fact, not thrown. `CHANGELOG.md`.
- [x] **Korrektur 2: "original in the Trash" rested on `dispose` not
      throwing, never on anyone looking.** `FolderDisposal.dispose` now
      returns where `trashItem` says it put the item, and
      `epub-file-replace-proof` hashes what is actually there against what
      the folder held before — 6 of 6 real books, this Mac. Mechanical
      follow-on: every `FolderDisposal { … }` closure in the test doubles
      (`CoverReplacementTests`, `OrganizeTests`, `EPUBFileReplacementTests`)
      needed one line to return the destination it already knew; the
      production callers that only use `dispose` for its side effect
      (`CoverReplacement.swift`, `OrganizeRunner.swift`) needed none, and
      now carry a harmless "result unused" warning apiece. `CHANGELOG.md`.
- [x] **`CoverReplacement` had the same trash-before-swap gap — fixed
      10 October 2026.** Renames aside, renames in, Trash last; a refusing
      Trash is `Result.leftBehind`, not a throw — surfaced in the window
      by the follow-up below. `CHANGELOG.md`.
- [x] **Cover swap: a refused Trash is shown, stranded covers are recovered**
      (10 October 2026). `Commit.wrote` carries `leftBehind`, the inspector
      says so; `recoverAsides` restores or re-trashes `.shelf-cover-aside-*`
      on the next replace; failure branches tested.
- [x] Run `recoverAsides` when a library opens, so a book a crash left without
      a cover is restored without a replace (29 November 2026): inside the
      existing cover walk, coverless folders only (`CoverReplacement.scan`,
      ADR 0020 addendum). A covered folder with a leftover holder is still
      only retried on the next replace; no selection hook.
- [x] **`FileManager.trashItem` fails reproducibly inside the `swift test`
      runner process, not in `shelf-tool` or the app.** Confirmed with two
      standalone `swift` scripts that ran the identical write-then-trash
      sequence outside the test harness and both succeeded; only the Swift
      Testing runner process fails, with a "couldn't be moved… because an
      item with the same name already exists" error that has nothing to do
      with `EPUBFileReplacement`'s own logic. `EPUBFileReplacementTests`
      works around it exactly the way `CoverReplacementTests` already does
      — a `Bin` that moves into a local sibling folder instead of asking
      the real Trash for anything. `CHANGELOG.md`.
- [x] **Schritt E2 — the confirmation sheet, the window's own command —
      done.** `CHANGELOG.md` has the full account.

## Sprint 10, Schritt E2 – "Write into the Book File" in the window · done

`EPUBWrite` (plan, then run — the same two-step shape `OrganizePlan` and
`TransferRunner` already have) plus `WriteIntoBookSheet`, wired into the
inspector's **Formats** section and the grid/table's own context menu
(`BookMenu`). The rule falls here, in the window, exactly as it fell in
the core in Schritt E1: on explicit instruction only.

- [x] Reachable from the inspector (`Write into the Book File…`, beside
      *Open in Default App* and *Show in Finder*) and from the grid/table
      context menu (`BookMenu`) — never the menu bar, the same reason a
      cover's commands aren't there either
- [x] A confirmation that names every book and every field, old → new:
      struck-through old value above the new one, "already the same" for
      what would not change, "cannot be written" — in the accent colour,
      on the very list, never dropped — for a field `EPUBOPFPatch` cannot
      place (`dc:title` with no element to replace, the one real case)
- [x] States plainly what will *not* happen beside what will: only the
      EPUB is written into, PDF/MOBI/AZW3 untouched; the original goes to
      the Trash; no ⌘Z, said twice — once before, once after
      (`DeleteFromDeviceSheet`'s own shape, reused for Shelf's second
      irreversible operation)
- [x] A mixed selection — some eligible, some not — writes into the ones
      that qualify and lists the rest under **"Left alone"**, by name and
      by reason (DRM, no EPUB, an author count that does not match); a
      DRM book alone offers no command at all, since `isEligible` says no
      before a sheet could ever be shown for it
- [x] Sequential, never concurrent, across a selection — `EPUBWrite.run`
      loops, never a `TaskGroup`, restated at the one caller that could
      otherwise reach for one
- [x] Every new sentence through `Loc.string`/`Loc.count`/`Loc.core`, both
      languages, enforced by `LocalisationTests` (26 new catalogue
      entries — the "%lld books" plural pair included) — no "English
      until Sprint 7" exception taken for this
- [x] VoiceOver: every field row's accessibility label reads as a
      sentence ("Publisher changes from nothing to Erik & Erik Press",
      "Title cannot be written") rather than the visual two-line layout
      read literally
- [x] Screenshots, both languages, `docs/screenshots/sprint-10/` (and
      `/de`) with a README carrying a verdict under each picture, in the
      Sprint 9 style — every claim checked against the book's own file on
      disk afterward, not against the screenshot
- [x] `CLAUDE.md` and `docs/CONCEPT.md` (§4, §5, §12) updated last, only
      once this was proven working — the old, unqualified wording of "a
      book file is never written" kept as a quoted sentence in each place,
      with the date and the reason it fell

### What Schritt E2 found on the way

- [x] **The inspector is one long `ScrollView`, and the new button is at
      the very bottom — well past the first screenful for any book with a
      description.** `AXScrollToVisible`, tried first on the theory that
      accessibility could scroll an off-screen control into view before
      clicking it, is a genuine no-op against this SwiftUI view. The fix
      is `Scripts/scroll-at.swift`, a real scroll-wheel `CGEvent`, already
      in the repository for the reason its own header names — this is the
      second script to need it. `Scripts/cell-point.swift` was tried and
      reverted rather than kept with dead code once the no-op was
      confirmed.
- [x] **"Write into the Book File" (the sheet's own button) is a prefix
      match away from "Write into the Book File…" (the inspector's,
      sitting dimmed behind the sheet) — and the dimmed one is found
      first.** `cell-point.swift`'s `desc=` matching is `hasPrefix`, on
      purpose, for the ellipsis case; here it meant a naive click on
      occurrence 0 would have hit the wrong button, silently, since a
      `CGEvent` click does not know which one a person meant. Fixed in the
      screenshot script by asking for occurrence 1 explicitly, with the
      reason written down rather than left for the next script to
      rediscover.
- [x] **`click-at.swift` gained a `cmd` word** (holds ⌘ for the click,
      extending a selection) — needed to demonstrate the DRM refusal
      inside a mixed selection from the grid, and general enough that any
      future script needing a multi-select can use it too.

### What the 22 September correction found on the way

- [ ] **`MobiMetadata.read` guesses a title and an author from the file
      name the same way `EPUBMetadata.read` did** — the read that turned
      out to be the whole bug once "Write into the Book File" started
      comparing a file's own value against Shelf's. Not reachable today:
      v1.0 writes only into EPUBs, and nothing yet reads a MOBI to compare
      it against anything. Worth remembering if a MOBI write is ever
      proposed, so the same fallback is not carried over into a place that
      compares rather than imports.
- [ ] **`DeleteFromDeviceSheet`'s own confirm button may have the same
      "`.disabled` alone is not visibly dimmed" gap** — it is a plain
      `Button` disabled by the same unticked-checkbox pattern this sheet
      used, and every use of that sheet starts with the button disabled.
      Not checked against a screenshot this time; `WriteIntoBookSheet`'s
      own button now gets an explicit `.opacity` alongside `.disabled`
      because the ambient style did not dim it on its own.

## Sprint 11, Schritt 1 – a cover into an EPUB's own archive, in the core · done

`EPUBCoverPatch`, the half of `docs/adr/0021-…` Sprint 10 left open. No
window yet — see Schritt 2 below.

- [x] A manifest that already names a cover: only the entry's bytes
      replaced, at its own path; a format change corrects `media-type`
      alone, never moves the file
- [x] A manifest with no cover at all: a new `<item>`, a cover
      declaration in whichever form the file itself uses — EPUB 2's
      `meta`, EPUB 3's `properties`, or both, read off the package
      version and a `<spine toc="…">` kept for backward compatibility
- [x] Stored, never deflated; no image decoded, scaled or re-encoded;
      DRM refused in the core
- [x] 10 core tests; the sharper proof (exactly one entry differs, or
      two across a format change) against all six real Gutenberg books,
      `shelf-tool epub-cover-patch` from `Scripts/real-epub-proof.sh`

### What Schritt 1 found on the way

- [x] **All six real Gutenberg books already have a cover.** Closed in
      Schritt 2: `Scripts/strip-epub-cover.py` removes a real book's
      cover, its manifest `<item>` and every cover declaration from a
      copy, so Fall b now runs against six real, cover-stripped books.
      No genuinely cover-less real EPUB was found to add to
      `Scripts/real-epubs.sh` instead — checked against a Gutenberg
      "no images" edition, which still carries a generated cover.
- [ ] **The "both forms" rule for a new cover declaration (`<spine
      toc="…">` naming an NCX, alongside `version="3.…"`) is grounded in
      exactly one real book**, `pride-and-prejudice-epub3-images.epub` —
      the only EPUB 3 among the six that would have needed the "no cover
      yet" branch to exercise it, and it already has a cover, so the rule
      itself has only ever been exercised by unit tests built to match
      what that one file's own `content.opf` showed. A second, differently
      -built EPUB 3 file (from a producer other than Gutenberg's own
      pipeline) would be worth checking against, before leaning on this
      rule for a real library.
- [ ] **`DeclarationForm` reads `<package version="…">` verbatim** —
      `hasPrefix("3")` for EPUB 3. A version string this project has
      never seen (`"3.0.1"`, a stray leading space, a missing attribute
      entirely) falls back to the EPUB 2 form rather than refusing, which
      is the same "harmless over-cautious default" choice `OPFDocument`
      already makes elsewhere in this file, not a gap found and left.

## Sprint 11, Schritt 2 – three gaps in Schritt 1's own proof, closed · done

- [x] Fall b against six real, cover-stripped books
      (`Scripts/strip-epub-cover.py`, `Scripts/real-epub-proof.sh`
      section 10) — see the closed item above
- [x] A real cover's own size measured against all six books
      (`shelf-tool epub-cover-real-size`, section 11), beside Schritt 1's
      own numbers, which stay in `CHANGELOG.md` marked as an artifact of
      the tiny synthetic test cover
- [x] `EPUBCoverPatch.Result.changed` — a cover bit-identical to what the
      manifest already holds touches nothing; one new core test, and the
      pride-and-prejudice self-application in section 11 is the same
      claim against a real book

### What Schritt 2 found on the way

- [x] **`shelf-tool epub-cover-patch`'s own case a/b label used
      `EPUBMetadata.read(…).cover != nil`**, which has a "no manifest
      cover → first image in the archive" fallback `EPUBCoverPatch`'s own
      manifest-only decision does not share. A stripped book with some
      other image still inside it (an SVG-wrapped cover page, an
      illustration) read back as "already has a cover" under the old
      label while `EPUBCoverPatch` correctly took the case b branch —
      found only because Fall b finally ran against real books. Fixed by
      reading `EPUBCoverPatch.Result.replacedExisting` itself.

## Sprint 11, Schritt 3 – the cover in the "Write into the Book File" sheet · done

- [x] `EPUBWrite.CoverPlan` (`beforeBytes`, `afterBytes`, `changed`) on
      `BookPlan`; `plan(for:library:)` patches the cover into the same
      archive the metadata patch already produced, so one book gets one
      consistent `newContent`
- [x] `hasChange` counts a changed cover the same as a changed field —
      "Nothing to write" and the disabled button both already follow
      from it, no window code needed beyond the row itself
- [x] The sheet's cover row: `CoverImage.describe(_:)` (app layer,
      `CGImageSource`, never in the core) turns bytes into "JPG,
      W × H"; "No cover in the book" on the left when the book has none;
      no row at all when Shelf has nothing of its own to offer
- [x] Screenshots in both languages, `docs/screenshots/sprint-11/`,
      against real, decodable JPEGs made from Shelf's own app icon —
      README has the judgement under each

### What Schritt 3 found on the way

- [x] **The shared "find the newest built `Shelf.app`" snippet** (in
      `write-into-book-shot.sh` and copied into
      `write-into-book-cover-shot.sh`) compares the app bundle
      *directory's* own mtime, which an incremental Xcode build does not
      always bump when it only rewrites files nested inside an existing
      bundle. A build from five days earlier was picked over one from a
      minute ago, and the symptom looked exactly like a missing German
      translation. `SHOT_APP=<path>` sidestepped it at the time; the real
      fix is below (a follow-up session, once Erik had counted how many
      scripts actually shared the same snippet).

## Follow-up — which `Shelf.app` did we actually photograph? · done

Twenty-one scripts under `Scripts/` shared the "newest built `Shelf.app`"
snippet above, so the same doubt sat behind every screenshot this project
has ever taken. `Scripts/current-shelf-app.sh` (sourced, the same shape
`no-foreign-shelf.sh` has) adds `verify_shelf_app_is_current`, which reads
`SHELF_BUILD_COMMIT` back out of a candidate's own `Info.plist` and
compares it with `git rev-parse HEAD`, run now — never a rebuild, never a
guess at which of several candidates was meant. `SHELF_BUILD_COMMIT` is a
build setting `project.yml` substitutes into `Info.plist` exactly the way
`MARKETING_VERSION` already is, set on the command line by `make app` /
`make app-debug` / `make bootstrap`'s own `xcodebuild … SHELF_BUILD_COMMIT=
"$(git rev-parse HEAD)"`.

**Not a build phase that edits the bundle after Xcode has already built
it** — that was tried first, and it silently broke the app's own code
signature (`codesign --verify` failed with "invalid Info.plist (plist or
signature have been modified)"), because a custom `postbuildScripts` phase
ran after Xcode's own signing step. A build setting is substituted into
`Info.plist` before signing ever happens, so nothing is ever touched
afterward.

All twenty-one scripts now call `verify_shelf_app_is_current` before
launching anything; `Scripts/check-current-app-guard.sh`
(`make lint`) fails the build if a twenty-second one is ever added without
it, the same way `check-shelf-guard.sh` already does for
`require_no_foreign_shelf`.

**Checked against two cheap, already-committed screenshots** (no foreign
hardware, no extra permission): `write-into-book-shot.sh` (Sprint 10)
re-shot with a build verified against current HEAD came back pixel-for-
pixel identical to the committed `1-menu.jpg` and `2-confirmation.jpg` —
the stale-build doubt does not touch Sprint 10's own pictures.
`orphan-shot.sh` (Sprint 4) re-shot came back genuinely different — plural
wording ("10 folder(s)" → "10 folders"), a byte-count unit style ("267.9
KB" → "274 kB") — but every difference is exactly the kind of wording and
formatting polish later sprints are known to have made
(`Loc.count`'s plural handling, `ByteCount` formatting), not evidence of a
wrong build photographed at the time. Not fixed here, per instruction —
only reported. `Scripts/current-shelf-app.sh`'s own doc comment has the
full reasoning.

**The practical cost this entry used to name here — discovery itself still
picking by the same unreliable directory mtime, so a stray old build could
win the sort and only then get correctly refused — is closed.**
`find_current_shelf_app` (`Scripts/current-shelf-app.sh`) replaced
discovery itself: it collects every built candidate, keeps only the ones
stamped with HEAD, and picks the newest of those — never a guess, since the
stamp already says which commit a candidate is. No match names every
candidate found and what each was built from, rather than aborting on the
first (possibly stale) one discovery happened to pick; more than one match
takes the newest and says so in one line. All twenty-one scripts call it.
`docs/CHANGELOG.md`, Sprint 11, Aufräum-Sitzung Teil A.

## Follow-up — the stamp proves the commit, not the working tree · done (29 November 2026)

Two worktrees on the same commit each have a DerivedData root stamped with the
same `HEAD`; `find_current_shelf_app` took the newest of them, so `make smoke`
in one tree could measure the other's build (seen 11 November 2026: "2 built
candidates are stamped with HEAD"). The stamp check itself stays. Added the
working tree: DerivedData's own `info.plist` carries `WorkspacePath`, the
`.xcodeproj` the root was made for, and a candidate counts only when that is
this checkout's `Shelf.xcodeproj` (physical paths compared). Chosen over
`xcodebuild -showBuildSettings` because that is a slow call per run and needs
the project generated; the plist is a read. Foreign candidates are named on
stderr with their workspace. `Scripts/test-current-shelf-app.sh` tests the rule
on a fixture; the real measurement (two worktrees, one commit, two builds) is in
`CHANGELOG.md`.

## Follow-up — the size the cover row left out · done

Sprint 11, Schritt 3's own cover row (above) described a cover as "JPG,
W × H" — format and pixel size, never the number that actually matters: a
cover written into a book can **triple** in size on the way in (194 % for
one real book, 129 % for another, measured in the Sprint 11 run itself),
and the row said nothing about it. `CoverImage.describe(_:)` now appends
the byte size to both sides of the arrow — `"JPG, 300 × 450, 17 kB → JPG,
400 × 600, 25 kB"` — through `Loc.size`, the same reader-language byte
formatting every other size in the window already uses (never the core's
own `ByteCount.format`, which is for reports scripts grep). No new
catalogue entries: the row was never routed through `Loc.string` as a
sentence, only format code and numbers glued together, and stays that way.

Screenshots re-taken through `Scripts/write-into-book-cover-shot.sh` (not
by hand), both languages; `docs/screenshots/sprint-11/README.md` updated
to quote the new row. `docs/CHANGELOG.md`, Sprint 11, Nachsitzung, Teil B.

## Sprint 12, Teil A – "Remove Cover" · done

The hole Sprint 9 left open on purpose (above): the core could take a
cover away since Sprint 9 (`CoverReplacement.remove`, built for undo), and
nothing offered it as a command. Whoever had set the wrong picture could
only ever replace it with another, never take it away.

- [x] `Remove Cover` in the inspector's own Cover menu (beside `Set
      Cover…`, `Take Cover from Book File` and `Download Cover…`) and in
      the grid/table's context menu (`BookMenu`) — both call
      `LibraryModel.applyCover(nil, …)` directly, the same function every
      other cover action already goes through, so the Trash-not-delete
      rule, the generation bump and ⌘Z/⇧⌘Z all come for free
- [x] Disabled during a multiple selection and on a book that already has
      no cover, in both places, photographed dimmed rather than merely
      asserted (`docs/screenshots/sprint-12/`)
- [x] `CoverChangeCommitTests.removingThroughCommit` — the one gap in
      Sprint 9's own test coverage: `CoverReplacement.remove` itself was
      tested, `commit(nil, …)` (what the menu item actually calls) was not
- [x] Screenshots in both languages, `docs/screenshots/sprint-12/` (and
      `/de`), with a verdict under each picture in the Sprint 9/11 style —
      every claim checked against the folder on disk and the sidebar's own
      "Missing Cover" count, not against the picture

## Sprint 18 — safeguards found while running the sprint · 25 September 2026

- **No technical, automated check yet that a batch run has a proven backup
  behind it.** `docs/RUNBOOK.md` §2 now states the rule in words — a run
  touching most or all of a library does not start without a proven backup
  in the report — but no `make` target enforces it. Worth a target (or a
  preflight the app itself runs) that refuses to start "Standardize
  Fields…", "Fill Missing Fields…" or a library-wide "Organize Library…"
  without one.
- **Two unexplained `Shelf.app` processes, observed 24–25 September 2026,
  both from the DerivedData Release build, both re-parented to `launchd`
  (PID 1) by the time they were found:** one seen at a start time not
  captured before it exited on its own; one started 2026-09-25 08:41:26,
  quit cleanly via its own `Shelf ▸ Beenden` five seconds after being asked
  to. Neither was a descendant of the driving Claude Code session's own
  process tree (checked by walking `pgrep -P` recursively from that
  session's top-level process), and a unified-log query for the second
  one's actual launch request returned nothing. Genuinely open: what
  launched them. Not investigated further, and no cause assumed.

## Sprint 18 — names left the public repo, and the history that still holds them · 25 September 2026

Read against the real library on 25 September 2026 (read-only), then
searched for across the whole working tree (`git grep`, whole words,
values under 5 characters and known-generic words skipped and counted):
**one real author's name in 5 kinds of place** (source comments, test
fixtures, four documentation files including an ADR, six screenshots in
two languages and their accessibility dumps, three shell scripts) — the
Sprint 8 merge/organize running example — **a second real author's name
and one of her real book titles**, used as a download-site filename test
fixture and named twice more elsewhere (a `CHANGELOG` entry, a code
comment) — **a third real author's name**, an example in one source
comment and one test — and **one unrelated real book title** named once
in a `CHANGELOG` entry describing a real import. 1 618 candidate values
checked (from titles, authors, sort names, publishers, series, tags,
shelves and folder names in the current index, plus top-level folder
names); 11 skipped as under 5 characters, 3 skipped as already
known-generic. A second full-repo pass afterwards found **0 remaining
hits** for any of the four. `git log -S` against `main`'s history — not
changed, only counted — still holds these commits: 9 for the first name,
3 for the second author's name, 2 each for her book title, the
download-site domain, the third author's name, and the unrelated book
title. History is not rewritten (`CLAUDE.md`); what the count means for a
public repository already known to a mirror or a clone is Erik's own
judgement, not this session's.

## The Dock and About-panel icon still show the old artwork · 25 September 2026

Not a build defect: `AppIcon.icns` inside the freshly built app is the new
icon (checked with `iconutil -c iconset`), and a fresh, uncached
`NSWorkspace.shared.icon(forFile:)` lookup against the built app's path
also draws the new one. What still shows the old bookshelf, after a
rebuild and a full quit-and-relaunch, is the Dock and the About panel —
LaunchServices' own icon cache, the same behaviour Sprint 4's own
`CHANGELOG` entry named, whose documented fix is `lsregister -f` on the
one bundle. This session's own permission guardrail refused that call as
a system-registration action outside a coding session's authorization,
correctly by its own rule even though the action is narrower than
resetting the icon cache outright. Erik running it himself
(`lsregister -f -R -trusted <path to Shelf.app>`, no `sudo` needed), or a
normal restart, is expected to clear it.

## `make smoke` failed twice, real, right after `make app` rebuilt the 1.2.0 binary — then passed clean · 25 September 2026

Not a code defect, checked rather than assumed: the same rebuilt bundle,
driven by hand with a longer wait (15 s instead of the script's own
4 s + 2 s + up to 5×1 s retry budget), showed a completely normal welcome
screen — every expected control present in the accessibility tree — and
a plain re-run of `make smoke` straight after that, no changes, passed
first try with no retries needed at all. The pattern (slow exactly once,
right after a fresh build, fast on every later launch of the identical
bytes) matches Gatekeeper/XProtect's first-run scan of a newly-written,
ad-hoc-signed executable rather than anything about the app itself —
`log show --predicate 'process == "Shelf"'` for the slow run shows the
process alive and answering the whole time, no crash, just a long gap
between launch and its first window. Not fixed here — `SMOKE_ALLOW_
OFFSCREEN=1` was not used, since the point was to find out whether a
window was really there, not to skip the question — and not enough
evidence yet to say the retry budget itself should grow; if it recurs
after `make app`/`make release`, that is the next thing to try before
assuming a real regression.

## Sprint 20, Teil A — two things found while asking "why 0 filled", neither fixed here · 25 September 2026

- **`OpenLibraryReader` treats every candidate as work-level
  (`describesOneEdition: false`), even one answering an ISBN question.**
  ADR 0015's own addendum already argues an ISBN search "names one edition
  by construction" — the same reasoning that lets the ISBN pass trust an
  ISBN candidate at all. Whether that reasoning should also extend to
  *trusting* the same candidate's publisher/date/language (not only its
  identity) is a real design question this session did not decide, only
  found: right now, with Google Books blocked or simply not asked, an
  ISBN-only Open Library answer can never fill any of the three
  edition-level fields, no matter how confident the ISBN match is. Worth a
  decision, not a quiet change — narrowing what `describesOneEdition`
  means is exactly the kind of thing ADR 0015 asks to be dated and reasoned
  about explicitly, not defaulted into.
- **A2 (Sprint 20, `docs/HANDOFF.md`): Open Library's `id_amazon` search
  field found 1 of 5 real ASINs, and that one cleanly.** Too small a sample
  to build "ASIN like an ISBN" (ADR 0015's own Teil B2) on. A fifteen-to-
  twenty-ASIN sample, still capped and cached, is what the next session
  needs before deciding either way — this one's own 5 answers are cached
  at `~/Library/Caches/Shelf/online/asin-proof-*.json` and can be read
  again rather than re-asked.
