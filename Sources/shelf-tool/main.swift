import Foundation
import ShelfCore
import ShelfFixtures

/// Command-line proof that the library, the EPUB reader and the importer agree
/// with the file system – before there is any window to click.
///
/// It is not a product; it is how a claim gets checked. `synthesise` builds the
/// library the performance run measures against, `import` really imports it
/// with SHA-256 verification, and `rebuild` throws the index away and rebuilds
/// it from the folders, which is the proof behind ADR 0001.
///
/// It uses `PortableSHA256Hasher`, so it runs on Linux too and its digests can
/// be compared with `/usr/bin/shasum` – a tool that knows nothing about this
/// code.

let usage = """
    shelf-tool – proof runs for ShelfCore

      synthesise <folder> [count]   write <count> synthetic EPUBs with real covers
      synthesise-mixed <folder> [count per format]
                                    write <count> each of EPUB, MOBI, AZW3, PDF
                                    and CBZ, plus DRM-marked and deliberately
                                    broken files. No CBR: nothing here can write
                                    a RAR
      import <source> <library>     import a folder into a library, verified
      calibre-synthesise <folder> [count]
                                    write a synthetic Calibre library – the
                                    folder layout and metadata.db Calibre has
      calibre-dry <calibre folder> [destination]
                                    read a Calibre library and print the
                                    counting protocol – nothing is written
      calibre-import <calibre folder> <library>
                                    import a Calibre library, verified. The
                                    Calibre folder is only ever read
      orphans <library>             list the folders no book points at – what a
                                    killed import leaves behind. Reads only
      duplicates <library>          list what the Duplicates collection shows,
                                    and which of the three rules found each
                                    one. Reads only
      merge-candidates <library>    list the groups "Merge Books…" would offer
                                    to merge, per B3's own rule (same valid
                                    ISBN, or same normalised title and author
                                    with no conflicting language or ISBN).
                                    Reads only
      similar-spellings <library>   list the groups "Similar Spellings…"
                                    would propose for authors and publishers,
                                    and the winning spelling for each. Reads
                                    only
      standardize-fields <library>  list what "Standardize Fields…" would
                                    change per book (title, language, ISBN,
                                    tags), per C3's own rules. Reads only
      rebuild <library>             erase the index and rebuild it from the folders
      shelve <library> <path> <count> [offset]
                                    put <count> books on the shelf at <path>,
                                    making the shelf if it is not there, and
                                    print how long one assignment takes
      unshelve <library>            remove every shelf and take every book off
                                    it – writes each metadata.opf, never a book
      edit <library> <title> <stars> <read>
                                    set one book's rating (0–5) and read status
                                    (yes/no) – writes metadata.opf, never the book
      show <library> <title>        print what the index holds about one book
      digest <file>                 SHA-256 of one file, to compare with shasum
      epub-roundtrip <folder> <output folder>
                                    every .epub in <folder>, read with
                                    ZipReader, every entry carried forward
                                    through EPUBArchiveWriter unchanged,
                                    written to <output folder>, and read
                                    again: same entry names, same decompressed
                                    bytes, same compression method, and the
                                    size before and after. Never touches
                                    <folder> itself (docs/adr/0021-…)
      epub-metadata-patch <folder> <output folder>
                                    every .epub in <folder>: title, authors
                                    and publisher patched in content.opf
                                    with EPUBOPFPatch, everything else
                                    carried forward unchanged, written to
                                    <output folder>. Prints, per book, the
                                    number of entries that differ from the
                                    original (must be exactly one — the OPF)
                                    and the size of that one entry, before
                                    and after. Never touches <folder> itself
      epub-cover-patch <folder> <output folder>
                                    every .epub in <folder>: a synthetic
                                    cover written in with EPUBCoverPatch —
                                    once in the same format the book's own
                                    cover already has (proving exactly one
                                    entry differs when the manifest already
                                    names a cover), and once in a different
                                    format when it does (proving exactly
                                    two: the image and the OPF, media-type
                                    corrected). Prints, per book, which of
                                    the two cases (a: already has a cover,
                                    b: does not) it fell into, the entry
                                    counts, and the size before and after,
                                    absolute and in percent. Shelf's own
                                    reader (EPUBMetadata) reads the new
                                    cover back from the result. Never
                                    touches <folder> itself (docs/adr/0021-…)
      epub-cover-real-size <cover source.epub> <folder> <output folder>
                                    every .epub in <folder>, patched with the
                                    REAL cover already inside <cover
                                    source.epub> (via EPUBMetadata, never a
                                    synthetic few-hundred-byte one) — so the
                                    size delta is what a real cover
                                    replacement actually costs, not an
                                    artifact of a tiny test image. Prints,
                                    per book, the cover's own byte size and
                                    the book's size before and after,
                                    absolute and in percent, and whether the
                                    cover turned out already identical (case
                                    b of EPUBCoverPatch.Result.changed) — the
                                    source book itself, patched with its own
                                    cover, is expected to land there. Never
                                    touches <folder> or <cover source.epub>
      epub-file-replace-proof <folder> <working folder>
                                    the whole EPUBFileReplacement path
                                    (docs/adr/0021-…) against copies of
                                    every .epub in <folder>, made in
                                    <working folder>: patched, written in
                                    place, read back, rehashed, the original
                                    to the Trash and hashed there too, not
                                    just trusted to have arrived — one book
                                    at a time, never concurrently — and then
                                    the four refusals, each proven to leave
                                    exactly the original file and nothing
                                    else, plus the disposal-failure fact: a
                                    Trash that declines does not undo a
                                    swap that already succeeded.
                                    <folder> itself is only ever read
      epub-write-fixture <library folder>
                                    a small library for
                                    Scripts/write-into-book-shot.sh: three
                                    ordinary EPUBs, one with Adobe DRM, one
                                    with no dc:title at all, and one book
                                    edited in Shelf so its publisher,
                                    language, date and description differ
                                    from its own file. Synthetic only
      epub-cover-write-fixture <library folder> <old.jpg> <new.jpg> <added.jpg>
                                    a small library for
                                    Scripts/write-into-book-cover-shot.sh
                                    (Sprint 11): "The Glass Almanac" has its
                                    own cover.<ext> changed to <new.jpg>
                                    since import (was <old.jpg>) plus a
                                    publisher edit, in the same sheet;
                                    "Cinders and Salt" has no cover in its
                                    EPUB at all but Shelf offers <added.jpg>;
                                    "The Quiet Harbour" is untouched since
                                    import, so its cover already matches.
                                    The three cover files are read from
                                    disk, never generated here — real,
                                    decodable images the caller supplies
                                    (Scripts/write-into-book-cover-shot.sh
                                    makes them from Shelf's own app icon
                                    with sips). Synthetic library only
      online-read <file>…           read stored answers from Open Library or
                                    Google Books the way the app does, and print
                                    the candidates with their match scores.
                                    Reads files, never the network — the network
                                    belongs to Scripts/online-proof.sh

    Devices (Sprint 5). Everything here works on a mounted volume, which in the
    proof run is a disk image made by `Scripts/device-images.sh` – so the whole
    of it can be measured without four e-readers on the desk.

      devices                       every mounted volume and which device
                                    profile, if any, it matches. Reads only
      device-contents <volume> [library]
                                    the book files on the volume, matched to the
                                    library's books where one is given
      send <library> <volume> [count]
                                    send the first <count> books to the volume:
                                    the plan, then the copy with SHA-256 read
                                    back off the device, then the report
      device-delete <volume> <path>…
                                    print the confirmation that names every file
                                    and, only with SHELF_CONFIRM_DELETE=yes,
                                    carry it out
      kobo-synthesise <volume> [count]
                                    write a synthetic KoboReader.sqlite naming
                                    the books already on the volume
      kobo-read <volume>            reading positions, shelves and read status,
                                    through a copy. Never writes

    The Sprint 2b proof run (Scripts/proof-run.sh section 7) uses these four.
    They all address "the first <count> books by book number", which is a stable
    order: the number is in the folder name and no edit changes it, where title
    order moves the moment a title is edited.

      bulk-tag-undo <library> <count> <tag>
                                    add a tag to <count> books as one undo
                                    group, undo it, and check that every OPF is
                                    byte for byte what it was and every EPUB
                                    untouched
      bulk-edit <library> <count>   change the title, tags and description of
                                    <count> books, one write each, and print how
                                    long a change takes including the search index
      epub-digests <library> <count>
                                    SHA-256 of each of those books' EPUBs
      search-time <library> <query> [rounds]
                                    how long a search takes over the whole library
      verify-edits <library> <count>
                                    whether every one of those changes is still
                                    there – run it after a rebuild

    Ordering the library (Sprint 8). Both of these change the folder tree or
    the metadata that names it, so both print what they would do before they do
    it — `merge` changes metadata only, `organize` moves folders.

      names <library> <kind>        every spelling of author|series|publisher|
                                    tag in the library, with its book count.
                                    Reads only
      merge <library> <kind> <target> <source>…
                                    fold every <source> spelling into <target>,
                                    writing one metadata.opf per book affected.
                                    No folder is moved. With no <source>, prints
                                    what it would do and writes nothing
      organize <library> [--run]    where every book's folder ought to be. The
                                    preview alone unless --run is given: old →
                                    new, how many are already right, every
                                    collision, everything it cannot touch.
                                    With --run it moves them, hashing each
                                    folder before and after, and writes a
                                    manifest it can be undone from
      organize-undo <library>       put every folder the manifest names back
                                    where it came from, verified the same way
      export <library> <destination> [archive|books|calibre] [--flat] [--links]
                                    write the library out as an ordinary folder
                                    of files. `archive` can be imported back
                                    with nothing lost, `books` is the book
                                    files alone, `calibre` adds the shelves and
                                    the read status as Calibre tags. A second
                                    run writes only the differences
      first-titles <library> <count>
                                    the titles of the first <count> books by
                                    book number — a stable order to drive the
                                    proof run from
      set-author <library> <title> <author>
                                    set one book's author, for building the
                                    "one person, three spellings" case
      make-collision <library> exact|case
                                    give two books the same target folder, or
                                    two that differ only in capitals — the
                                    traps the organise preview has to name
      compare <one library> <other library>
                                    whether two libraries hold the same books
                                    with the same ratings, tags, shelves,
                                    series and read status. Reads both

    SHELF_EXIT_AFTER=<n> makes `import`, `send` and `organize` leave the
    process after n files, the way a crash does – it is how the proof run
    produces an interrupted import, an interrupted transfer and an interrupted
    organise.

    Test material belongs under ~/Library/Caches/Shelf, never under ~/Documents.
    A proof command that changes a library (bulk-edit, bulk-tag-undo, edit, shelve,
    unshelve, set-author, make-collision, merge, the two epub-…-write-fixture)
    refuses one anywhere else unless --really is given. The epub-… commands never
    write into the folder they read, nor into a library.
    """

let given = Array(CommandLine.arguments.dropFirst())
if let command = given.first, let refusal = ProofGround.refusal(command, Array(given.dropFirst())) {
    print("refused: \(refusal)")
    exit(2)
}
let arguments = given.filter { $0 != ProofGround.override }

switch arguments.first {
case "synthesise": try Commands.synthesise(Array(arguments.dropFirst()))
case "synthesise-mixed": try Commands.synthesiseMixed(Array(arguments.dropFirst()))
case "import": try await Commands.importFolder(Array(arguments.dropFirst()))
case "calibre-synthesise": try Commands.calibreSynthesise(Array(arguments.dropFirst()))
case "calibre-dry": try Commands.calibreDry(Array(arguments.dropFirst()))
case "calibre-import": try await Commands.calibreImport(Array(arguments.dropFirst()))
case "orphans": try await Commands.orphans(Array(arguments.dropFirst()))
case "duplicates": try await Commands.duplicates(Array(arguments.dropFirst()))
case "merge-candidates": try await Commands.mergeCandidates(Array(arguments.dropFirst()))
case "similar-spellings": try await Commands.similarSpellings(Array(arguments.dropFirst()))
case "standardize-fields": try await Commands.standardizeFields(Array(arguments.dropFirst()))
case "rebuild": try await Commands.rebuild(Array(arguments.dropFirst()))
case "unshelve": try await Commands.unshelve(Array(arguments.dropFirst()))
case "shelve": try await Commands.shelve(Array(arguments.dropFirst()))
case "edit": try await Commands.edit(Array(arguments.dropFirst()))
case "show": try await Commands.show(Array(arguments.dropFirst()))
case "digest": try Commands.digest(Array(arguments.dropFirst()))
case "epub-roundtrip": try Commands.epubRoundtrip(Array(arguments.dropFirst()))
case "epub-metadata-patch": try Commands.epubMetadataPatch(Array(arguments.dropFirst()))
case "epub-cover-patch": try Commands.epubCoverPatch(Array(arguments.dropFirst()))
case "epub-cover-real-size": try Commands.epubCoverRealSize(Array(arguments.dropFirst()))
case "epub-file-replace-proof": try Commands.epubFileReplaceProof(Array(arguments.dropFirst()))
case "epub-write-fixture": try await Commands.epubWriteFixture(Array(arguments.dropFirst()))
case "epub-cover-write-fixture": try await Commands.epubCoverWriteFixture(Array(arguments.dropFirst()))
case "online-read": try Commands.onlineRead(Array(arguments.dropFirst()))
case "devices": Commands.devices()
case "device-contents": try await Commands.deviceContents(Array(arguments.dropFirst()))
case "send": try await Commands.send(Array(arguments.dropFirst()))
case "device-delete": Commands.deviceDelete(Array(arguments.dropFirst()))
case "kobo-synthesise": try Commands.koboSynthesise(Array(arguments.dropFirst()))
case "kobo-read": try Commands.koboRead(Array(arguments.dropFirst()))
case "bulk-edit": try await Commands.bulkEdit(Array(arguments.dropFirst()))
case "bulk-tag-undo": try await Commands.bulkTagUndo(Array(arguments.dropFirst()))
case "epub-digests": try await Commands.epubDigests(Array(arguments.dropFirst()))
case "search-time": try await Commands.searchTime(Array(arguments.dropFirst()))
case "verify-edits": try await Commands.verifyEdits(Array(arguments.dropFirst()))
case "names": try await Commands.names(Array(arguments.dropFirst()))
case "merge": try await Commands.merge(Array(arguments.dropFirst()))
case "organize": try await Commands.organize(Array(arguments.dropFirst()))
case "organize-undo": try await Commands.organizeUndo(Array(arguments.dropFirst()))
case "export": try await Commands.export(Array(arguments.dropFirst()))
case "compare": try await Commands.compare(Array(arguments.dropFirst()))
case "first-titles": try await Commands.firstTitles(Array(arguments.dropFirst()))
case "set-author": try await Commands.setAuthor(Array(arguments.dropFirst()))
case "make-collision": try await Commands.makeCollision(Array(arguments.dropFirst()))
default:
    print(usage)
    exit(2)
}

/// The commands, in a type rather than as top-level functions: top-level code
/// runs in order, and a function used before its declaration is a rule nobody
/// should have to remember while reading this file.
enum Commands {
}
