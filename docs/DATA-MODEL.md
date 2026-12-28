# Data model

Three places hold data, and they are deliberately not equal: the **folders** are
the truth, the **OPF files** are the portable form of that truth, and the
**index** is a cache of both ([ADR 0001](adr/0001-folder-is-the-truth.md)).

## 1. The library folder

```
My Library/
  .shelf/
    library.sqlite          the index (deletable, rebuildable)
    library.sqlite-wal      SQLite's write-ahead log
    library.json            name, schema version, shelves, next book number
    library.json.bak        the same before its last write, for a repair
    covers/                 cover cache: <uuid>-<pixels>-<hash>.img
    Import-Report.txt       appended, one block per import
  Austen, Jane/                       ← AuthorSort.of(first author), sanitised
    Pride and Prejudice (17)/         ← title, sanitised, + the book number
      Pride and Prejudice - Jane Austen.epub
      Pride and Prejudice - Jane Austen.azw3
      cover.png                       ← named after what the bytes actually are
      metadata.opf
```

Calibre-compatible on purpose, so an import can take a tree over unchanged and a
return to Calibre stays possible.

### Names

`BookFolderName` owns every rule, and it is tested, because a wrong name is a
book that cannot be found again:

* **Forbidden characters** become one space: the union of three file systems'
  rules, because one name has to survive all of them — `/` and NUL (POSIX), `:`
  (HFS and the Finder), and `\ * ? " < > |` (FAT32/exFAT, which is what every
  e-reader is formatted with).
* **Trailing dots and spaces go.** FAT drops them silently, so "Vol. 2 ." and
  "Vol. 2" would be the same folder and one book would land on top of the other.
* **A leading dot goes**, so a book is not a hidden folder.
* **Names Windows reserves** (`CON`, `NUL`, `COM1`…) get an underscore.
* **255 *bytes* per component**, cut without splitting a character: the limit is
  bytes on ext4 and HFS+, and 255 emoji are 1 020 bytes.
* The **book number** (`(17)`) is what makes two books of one title distinct. It
  comes from `library.json`'s counter, never from the highest folder found.

## 2. `library.json`

```json
{
  "schemaVersion" : 1,
  "name" : "My Library",
  "createdAt" : "2026-09-16T20:56:30Z",
  "nextBookNumber" : 21,
  "shelves" : [
    { "id" : "…", "name" : "Fiction", "position" : 0 },
    { "id" : "…", "name" : "Science Fiction", "parentID" : "…", "position" : 0 }
  ],
  "customColumns" : [
    { "number" : 1, "label" : "read_date", "name" : "Date read",
      "kind" : "datetime", "isMultiple" : false, "isNormalized" : false }
  ],
  "view" : {
    "mode" : "table",
    "order" : { "field" : "author", "ascending" : false },
    "tableColumns" : "…"
  }
}
```

Pretty-printed, sorted keys, ISO-8601 dates — a file a person may well open in a
text editor, and one whose diffs should mean something. Written atomically.

`schemaVersion` is refused if it is higher than this Shelf understands: writing
such a library back could drop fields it does not know about.

### Shelves

This file holds the **shape**: what shelves exist, what is inside what, in what
order. *Which* shelves a book is on is in the book
([ADR 0008](adr/0008-shelves-membership-in-the-book-hierarchy-in-library-json.md)).

Hierarchical (CONCEPT §15, decision 3) through a `parentID`, so moving a shelf
is one field change and not a rewrite of its children. `ShelfTree.canMove`
refuses a move that would make a loop, and both tree walks carry a visited set
so a loop that already exists (from a corrupt file) cannot hang the app.

An **empty shelf lives only here**. No book can remember a shelf with nothing on
it, which is the clearest single reason the shape is kept in a file rather than
derived from what the books say.

`ShelfEdit` in the core owns the rules — what a name may be, what may go inside
what, and what happens to the books when a shelf is renamed, moved or removed.
The same rules run for a drag, a menu, a rebuild and somebody else's
`library.json`.

### `view`: how the library was last looked at

Grid or table, the sort field and its direction, and the table's column layout.
**Per library, not per app**: it describes this collection, so a library of
comics can want different columns from a library of novels, and it travels with
the folder the way the shelves do.

`tableColumns` is SwiftUI's own `TableColumnCustomization`, carried as an opaque
string. Deliberately not interpreted here — it is the framework's structure, and
a second reading of it would be a second thing to keep in step with something
that owns it. A value that cannot be decoded gives the default layout rather
than an error.

The whole `view` block may be **missing**: every `library.json` written before
Sprint 2c lacks it. The descriptor is decoded by hand so that absent means "the
default", because a new field that makes existing libraries unopenable would be
a migration, and this is not worth one.

Since 28 December 2026 a value in `view` that this version does not know gives
the default too, instead of closing the library.

**More than one writer.** An import registers shelves and columns while the window
is open. The window therefore changes its own part of the file as it is on the
disk (`Library.update`), and does not write back the copy it holds. A step on the
shelves, ⌘Z included, is made in the tree as the file has it (`ShelfEdit.carry`).
A file that a newer Shelf has written meanwhile is left alone and reported.

**A damaged file.** Every write first keeps the previous version as
`library.json.bak`, unless that version cannot be read itself. Opening a damaged
library writes nothing and offers a repair (`LibraryRepair`): the damaged file
stays as `library.json.damaged-<date>`, the `.bak` or else a fresh file takes its
place, and the index is rebuilt. A file from a newer Shelf is not damage and is
never repaired.

`hiddenSidebarSections` lists the sidebar sections somebody chose to hide. A
section that is not named is shown, so a new one is never hidden by accident.

### `savedDevices`: which books belong on which reader

```json
"savedDevices" : [
  { "id" : "…", "name" : "Kindle", "bookIDs" : [ "…" ],
    "removeUnselectedOnSync" : false, "deviceKey" : "volume:…", "syncedDigests" : [ "<book id>", "<sha-256>" ] }
]
```

A name and a chosen list of books. Any connected reader can be synced with it,
but only the one in `deviceKey`, the first it was synced with, is offered
deletions: `volume:` with the volume's identifier, `wifi:` or `name:` with the
name. `syncedDigests` is what was **verified** to be on the device after the last
sync, or read back from it since ("Check Now"); a book without one is "Not
checked" over Wi-Fi. A wireless reader reports neither sizes nor
hashes, so this is how a changed book is noticed. (Swift writes a dictionary
with UUID keys as a flat list of key, value, key, value.) Older libraries lack
the block, which means none.

## 3. `metadata.opf`

The Calibre OPF schema: Dublin Core plus `calibre:` metas, plus Shelf's own
fields as `shelf:` metas, which Calibre ignores silently.

```xml
<?xml version='1.0' encoding='utf-8'?>
<package xmlns="http://www.idpf.org/2007/opf" unique-identifier="uuid_id" version="2.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">
    <dc:title>The Dispossessed</dc:title>
    <dc:creator opf:role="aut" opf:file-as="Guin, Ursula K. Le">Ursula K. Le Guin</dc:creator>
    <dc:language>en</dc:language>
    <dc:publisher>Gollancz</dc:publisher>
    <dc:date>2001-09-09T00:00:00+00:00</dc:date>
    <dc:description>Two worlds, one wall.</dc:description>
    <dc:identifier id="uuid_id" opf:scheme="uuid">E5C7B22F-…</dc:identifier>
    <dc:identifier opf:scheme="ISBN">9780061054884</dc:identifier>
    <dc:subject>science fiction</dc:subject>
    <meta name="calibre:title_sort" content="Dispossessed, The"/>
    <meta name="calibre:series" content="Hainish Cycle"/>
    <meta name="calibre:series_index" content="6"/>
    <meta name="calibre:rating" content="5"/>
    <meta name="calibre:timestamp" content="2026-09-16T20:56:31+00:00"/>
    <meta name="shelf:read" content="true"/>
    <meta name="shelf:shelves" content="[&quot;Fiction/Science Fiction&quot;,&quot;To Read&quot;]"/>
  </metadata>
  <guide/>
</package>
```

### Which field goes where

Every editable field and the element it becomes. `BookField` in the core owns
the reading and writing of each one, so this table and the code are the same
list ([`Sources/ShelfCore/Library/BookFieldEdit.swift`](../Sources/ShelfCore/Library/BookFieldEdit.swift)).

| field in the inspector | in `metadata.opf` | notes |
|---|---|---|
| Title | `<dc:title>` | may not be empty: it names the folder |
| — (derived) | `<meta name="calibre:title_sort">` | follows the title, unless somebody set it by hand |
| Authors | one `<dc:creator opf:role="aut">` each | separated by ` & ` in the field, order kept |
| — (derived) | `opf:file-as` on each `dc:creator` | `AuthorSort.of(name)`, follows the author |
| Series | `<meta name="calibre:series">` | empty removes the series *and* its index |
| Series index | `<meta name="calibre:series_index">` | a decimal; `2,5` and `2.5` both mean 2.5 |
| Publisher | `<dc:publisher>` | |
| Published | `<dc:date>` | typed as a year, a month or a day |
| Language | `<dc:language>` | not validated: "eng" is what the file said |
| Description | `<dc:description>` | several lines; ⏎ is a line break, not a commit |
| Tags | one `<dc:subject>` each, sorted | a case-insensitive set |
| Identifiers | `<dc:identifier opf:scheme="ISBN">` … | an ISBN is checked against its check digit |
| Shelves | `<meta name="shelf:shelves">` | a JSON array of stored paths, sorted |
| Rating | `<meta name="calibre:rating">` | Calibre's 0…10, five stars × 2 |
| Read | `<meta name="shelf:read">` | Shelf's own |
| Calibre's own columns | `<meta name="shelf:custom">` | a JSON object, label → text; read-only (ADR 0010) |
| — (the cover, Sprint 9) | `<meta name="shelf:cover_generation">` | how often the picture has been replaced; **absent means 0** |

Rules that come with the table:

* **An empty field removes the element** rather than writing an empty one. A
  book with no publisher has no `<dc:publisher>`, not an empty one.
* **`shelf:cover_generation` is not written while it is 0**, which is every book
  that has never had its cover changed — so every book in every library written
  before Sprint 9, and every book imported from Calibre. Writing `content="0"`
  into every OPF would be a diff in five thousand folders that says nothing, and
  it would make an export of a Calibre library differ from the library Calibre
  reads. **For an export this means: a book whose cover has never been replaced
  exports an OPF with no trace of the field at all**, and one whose cover *has*
  been replaced exports one extra `<meta>` that Calibre ignores like every other
  `shelf:` meta. Neither is a field Calibre can lose, because the number is not
  about the book — it is about Shelf's own cache (§5), and a rebuild reads it
  straight back off the disk.
* **`shelf:shelves` is one meta holding a JSON array**, not one meta per shelf:
  `<meta name>` is looked up by name, and repeated names would collapse into
  one. JSON because a shelf name may contain a comma or a pipe, and because the
  obvious ASCII separators (the unit separator) are *not legal in XML 1.0* — a
  parser refuses the whole file. Slashes are **not** escaped (`Fiction/Sci-Fi`,
  not `Fiction\/Sci-Fi`): the argument for JSON here was that it is lossless
  *and readable*, and a decoder accepts either spelling.
* **`calibre:title_sort` follows the title, but only when nobody had set it.**
  "Nobody set it" is recognisable: the stored value is exactly what
  `TitleSort.of` produces for the old title. A hand-written "Dispossessed, The"
  survives the next typo fix, because overwriting it would be the app changing
  data nobody asked it to change.
* **The author sort form is never stored**, only derived — which is why it
  follows a changed author into `opf:file-as` and into the index's `name_sort`
  without anybody maintaining it.
* **Authors are separated by `&`, never by a comma.** `AuthorSort` reads a comma
  as "this name is already in sort form", so "Austen, Jane" is *one* author;
  splitting on commas would make it two.
* **Tags are sorted and case-folded.** The OPF writes them sorted, the index
  reads them back `ORDER BY name`, and `Book` sorts them on construction — three
  places, one order, so the same book read from its folder and read from the
  index cannot differ in a field nobody touched. Adding a tag that differs only
  in case keeps the spelling the library already uses, so a sidebar never lists
  "Science Fiction" and "science fiction" as two keywords.
* **A metadata change never renames the book's folder**
  ([ADR 0007](adr/0007-a-metadata-change-does-not-rename-the-folder.md)). The
  UUID holds the identity; a folder named after an old title is a name, not a
  defect. "Reorganize Library…" is a separate command with a preview.

Rules worth knowing:

* **Written atomically**, through a `metadata.opf.part` that is renamed into
  place. A crash leaves either the old file or the new one, never half of either.
* **A sidecar that cannot be understood is never silently written over.** One
  that does not parse is copied to `metadata.opf.damaged-<date>` beside it
  before the new one is written; one that cannot even be opened (locked, still
  in iCloud) refuses the edit. Shelf never reads a `.damaged-` file and never
  removes one.
* **Nonsense is dropped on reading.** A rating is held to 0…10; a series number
  that is not a number, or that no whole number can hold, is read as no number.
  XML nested deeper than 200 levels counts as unreadable.
* **Characters XML 1.0 forbids are left out on writing** — the control characters
  other than tab, newline and carriage return, U+FFFE and U+FFFF. One of them
  would make the whole file unreadable.
* **The UUID is the book's identity.** It is taken from Calibre on import and
  minted otherwise, and it is what makes a rebuild *reconstruct* a library
  rather than reinvent it: shelves and reading status still point at the same
  books afterwards.
* **Shelves are a JSON array**, not a joined string. An ASCII separator such as
  the unit separator is *not legal in XML 1.0* — the parser refuses the whole
  file — and a shelf name may contain a comma, a slash or a pipe. (The first
  version of this used `U+001F` and a test caught it.)
* **Rendering is stable**: the same book gives byte-identical output, so a diff
  in a library folder means a real change.
* **Text between tags and text inside an attribute are escaped differently.**
  Both get the five XML entities. An attribute also gets `&#9;`, `&#10;` and
  `&#13;` for tab, newline and carriage return, because XML *attribute-value
  normalisation* turns those into a space before the parser ever reports them —
  a sort title with a line break came back changed, and `calibre:title_sort`,
  `calibre:series`, `opf:file-as` and Calibre's custom columns are all
  attributes. Element text escapes the carriage return for the same kind of
  reason (*line-ending normalisation* turns a literal CR into LF) and leaves
  newlines and tabs as themselves, so a long description is still readable by
  eye in the file.
* **A value that looks like XML arrives as text.** A book titled
  `<meta name="calibre:rating" content="10"/>` keeps that title and keeps its
  rating of 0; it cannot set its own fields by being called the right thing.
* **A value is trimmed at both ends.** The XML reader trims an element's text,
  so a value stored with a leading space would not come back with one. The
  editor trims what is typed, which makes "what was stored" and "what comes
  back" the same string.

* **What Shelf has no field for is kept**, not dropped. Unknown `<meta name=…>`,
  Calibre's `user_metadata:*` custom columns among them, land in
  `unmappedMetas`. Since 28 December 2026 every other statement in `<metadata>`
  does too, as `unmappedElements`: contributors, creators who are not authors,
  rights, source, a second title, publisher or ISBN, EPUB 3 metas. Before that
  the first edit dropped them. They are written one way (attributes sorted, one
  line each), so the file is byte-stable from the first write on.
  **Not kept:** comments, what stands outside `<metadata>`, ids and other
  attributes on the elements Shelf writes itself, and a `refines` that points at
  one of those. A second value goes when its field is cleared, or it would step
  into the empty place.
* **`dc:date` is read loosely and written one way**: "2019", "2019-04",
  "2019-04-01" and full ISO-8601 stamps all turn up, and Calibre's
  `0101-01-01T00:00:00+00:00` placeholder is read as *no date* rather than as
  the year 101.
* **`opf:role` other than `aut` is not an author.** A translator is filed
  separately, as Calibre does.
* **`calibre:rating` is Calibre's ten-point scale**, not Shelf's five stars.
  `Book.rating` holds 0…10 and `Book.stars` is the conversion: stars × 2 on the
  way in, `(rating + 1) / 2` on the way out, so a book Calibre rated 7 shows
  four stars rather than three and a half, and four stars are written back as 8.
  The finer value is kept because a library that goes back to Calibre must not
  lose half stars somebody set there. The conversion lives in one place, on
  `Book`, so no view can invent a third answer.
* **`shelf:` metas are Shelf's own**, and Calibre ignores metas it does not
  know. Two so far: `shelf:read` (`true` / `false`) and `shelf:shelves` (the
  JSON array above).
* **`dcterms:modified` is written as well as read** since Sprint 2a. It was read
  from the first version and never written, so a rebuilt index dated every book
  to the moment of the rebuild. It is an EPUB 3 `<meta property=…>` rather than a
  `calibre:` meta, because that is where the reader already looked for it.
* **The modification date is stamped to whole seconds**, which is the precision
  the file has. A `Date` with a fractional part would come back from the file
  slightly different, and "undo restores exactly the previous state" would be
  false by a few microseconds — true enough to pass a careless test and false
  enough to make the folder and the index disagree.
* **An edit is a delta, laid over the file.** `MetadataEditor` reads the OPF
  that is there and copies across only the fields that actually changed, so
  Calibre's custom columns, the shelves and the identifiers survive an edit made
  from a window that never loaded them.

### Calibre's custom columns

`<meta name="shelf:custom" content="{&quot;pages&quot;:&quot;341&quot;}"/>` — one
meta holding a JSON object, keys sorted, for the two reasons `shelf:shelves` is
one meta holding an array: `<meta name=…>` is looked up by name, so a column
called `read` would collide with Shelf's own field, and a label is free-form
text a joined string cannot carry back.

*Which* columns a library has — their names and their kinds — is in
`library.json`, not here; a book carries only its values
([ADR 0010](adr/0010-calibre-custom-columns-are-read-only.md)).

**Calibre's own `calibre:user_metadata:#…` metas are untouched.** They carry
Calibre's JSON definition of the column, not a value, and Shelf writes its own
meta rather than pretending to speak that dialect. They survive an edit like
every meta Shelf does not model — which they had *not* until Sprint 3, because
the reader treated the whole `calibre:` prefix as understood and dropped them.
The metas Shelf models are named one by one now:

    calibre:title_sort · calibre:series · calibre:series_index
    calibre:rating · calibre:timestamp
    shelf:read · shelf:shelves · shelf:custom

## 4. The index (`.shelf/library.sqlite`)

GRDB.swift over SQLite, WAL mode, foreign keys on, schema through versioned
migrations (`IndexSchema`). Tables as CONCEPT §5.2 names them:

| table | holds | rebuildable from |
|---|---|---|
| `books` | id (UUID as text), number, folder, title, title_sort, series_id, series_index, rating, is_read, publisher, published, language, description, **cover_generation**, added_at, modified_at, last_seen_at | the OPFs |
| `authors`, `book_authors` | one row per name; `position` keeps the printed order | the OPFs |
| `series` | one row per name | the OPFs |
| `tags`, `book_tags` | one row per keyword | the OPFs |
| `shelves`, `book_shelves` | the hierarchy and its contents | `library.json` (shape) + `shelf:shelves` (membership) |
| `formats` | one row per file: format, file_name, byte_size, **sha256**, modified_at, drm | the files |
| `identifiers` | scheme → value, plus a normalised `isbn_normalised` row | the OPFs |
| `custom_columns`, `custom_values` | Calibre's custom columns (Sprint 3, read-only) | the OPFs' unknown metas |
| `devices`, `device_books` | what is on which reader (Sprint 5) | the devices |
| `search` | FTS5 over title, authors, series, tags, description, **ISBN** | everything above |

Notes:

* **The UUID is stored as text**, not as a blob, so the file can be read with any
  SQLite tool. A library nobody but Shelf can open would be the lock-in the
  Leitlinie forbids.
* **`formats.sha256` is indexed**, because it is how a duplicate is found and how
  a book already on a device will be recognised.
* **`identifiers` carries a second, normalised ISBN row** (`isbn_normalised`):
  the importer compares those, so `0-306-40615-x` and `030640615X` are one book.
* **`books.cover_generation` is a cache of the OPF's meta** and of nothing else.
  It is what the grid reads to build a cover's cache key without opening five
  thousand OPFs; `Rebuild Index from Folders` fills it from them. Migration
  **`v3-cover-generation`** adds the column with `NOT NULL DEFAULT 0`, which is
  the right answer for every book that existed before it — so there is nothing
  to refill and no reason to make somebody with an arranged library wait.
* **`search` is a plain FTS5 table**, not one with external content: the text
  searched spans six tables, so there is no single row to point at. Migration 2
  added the `isbn` column — FTS5 has no `ALTER TABLE … ADD COLUMN`, so the table
  is dropped, built again and *refilled* from the tables it summarises. The
  refill is not optional: without it an existing library loses its whole search
  index, not merely the ISBN, because nothing rewrites a book's row until
  somebody edits that book. Both spellings of an ISBN are indexed, hyphens and
  no hyphens, because neither prefix-matches the other.
  `LibraryIndex` writes that row whenever it writes a book — one place, rather
  than five triggers that have to stay in step. A book's search row is deleted
  and reinserted on every save, because FTS5 has no useful `UPDATE` and a stale
  search row shows up as "I renamed it and search still finds the old name".
  Its `rowid` is `books.number`, so it is found without reading the table; before
  migration 6, **`v6-search-row-is-the-book-number`**, every save read all of it.
  Not `books.rowid`: `VACUUM` may hand those out anew.
* **`formats.drm_examined`** says whether anybody looked for DRM in the file at
  all, so "not looked at" is not shown as "free". Migration 4,
  **`v4-drm-examined`**, adds it as true, and corrects it to false for KFX,
  which was never examined.
* **Names are stored in one Unicode spelling** (NFC), and the search table holds
  `ss` for `ß`. SQLite compares bytes, so two spellings of "Müller" were two
  authors. Migration 5, **`v5-spellings`**, joins up existing rows and refills
  the search table.
* **The device tables exist from migration 1** although Sprint 5 fills them, so
  a library already in use does not need migrating then.
* **`last_seen_at`** records when the folder was last found as expected. A
  mismatch between index and disk is shown, never resolved silently
  (CONCEPT §5.2).
* **`book_shelves` is written from the book, and invents nothing.** Saving a
  book resolves each of its stored paths against the `shelves` table — one level
  at a time, case-insensitively — and *skips* a path with no shelf behind it.
  A shelf conjured up in the cache would be one `library.json` never hears
  about. It follows that a rebuild must save the tree **before** the books, or
  every membership is silently dropped.
* **Reading them back is one recursive CTE**, walking each shelf to the root and
  joining the names, so 5 000 books on 20 shelves cost one statement rather than
  one per level. It has to work: `Book.shelves` is what the grid filters on and
  what *Not on any Shelf* is answered from.
* **Duplicates are three queries, not a column.** Same bytes (`GROUP BY sha256`),
  same ISBN (`GROUP BY value` over `isbn_normalised`), and same title-and-author
  — the last folded in Swift, because the folding drops accents, punctuation and
  runs of space and `DuplicateKey` is where that rule lives. Which rule matched
  is kept, because identical bytes is a fact and identical title-and-author is a
  guess that fits two editions and a translation.

### Sort orders

`BookSort` owns the SQL, so the sort menu, the table header and a stored
preference cannot disagree about what "by author" means. Six fields — title,
author, series, rating, date added, last changed — and the direction is a
separate thing (`BookOrder`), so every one of them works both ways round.

Rules that are easy to get wrong and are therefore written down:

* `sort_key(…)` wherever a person's eye reads the column — a library that puts
  "Zola" before "adams" or "Özdamar" is unscannable. It is a function Shelf adds
  to every connection (`SortKey`): no case, no accents, ß as ss. A function and
  not a collation, because SQLite calls it once per row and a collation once per
  comparison. It is not in the schema, so other SQLite tools still open the file.
* By series, books *without* one sort last **in both directions**: a `NULL`
  sorts before everything in SQLite, so a plain `DESC` would move them to the
  front.
* **Every order ends in the title**, so two books that tie keep a fixed order
  instead of reshuffling on every reload.
* A field decides which way round *one* click gives (`prefersDescending`): names
  A–Z, dates and ratings newest and best first. Both are always offered.
* The table's header sorts **through the model**, which re-queries. Four columns
  — Tags, Format, Read, Size — have no `BookSort` and therefore no arrow: a
  column that sorted only the rows in memory would put the table in one order
  and leave the grid and the menu in another.

## 5. The cover cache

`.shelf/covers/<uuid>-<pixels>-<8 hex>.img`

* The key is the **book's UUID, the pixel size asked for, and a generation
  number** (`CoverCacheKey`). Unlike Selector, which keys on a file's path, size
  and date, a cover belongs to the book and outlives any one of its files; the
  generation is what replaces size-and-date, so a replaced cover misses instead
  of matching something stale.
* **The generation lives in the book** — `shelf:cover_generation` in the OPF
  (§3), cached in `books.cover_generation` (§4) — and not in this folder. The
  folder is the truth and the index is a cache (ADR 0001): a number remembered
  only here would be thrown away with the cache it belongs to, and the grid
  would go straight back to a thumbnail of the picture somebody had just
  replaced. It was 0 for every book until Sprint 9, because until Sprint 9 a
  cover could not be replaced (ADR 0020).
* **Replacing a cover forgets that book's files by UUID prefix**, every size and
  every generation. The generation alone would make the next *read* miss, but
  the old files would sit there until the next trim; somebody trying four
  pictures in a row would leave three behind.
* The fingerprint is **spelled out**, not derived from Swift's `hashValue`: both
  are free to change between releases, and a changed fingerprint means every
  cached cover on every machine misses at once.
* The UUID is in the file name **in plain sight**, not only inside the digest:
  when one book's cover goes wrong, finding its file in the Finder is worth more
  than four saved characters. It is also how `cachedBookIDs()` answers "Missing
  Cover" with one directory read.
* `.img` whatever the format inside (HEIC where the system can write it, JPEG
  otherwise): ImageIO reads both from the content, and one extension keeps a
  file written by an older machine findable after an upgrade.
* Held under 1 GB by `CoverCachePolicy`, oldest first, down to the limit and no
  further — a cache that trims itself to half spends the next session rebuilding
  what it threw away.

## 6. Coming from Calibre

What `CalibreReader` reads out of `metadata.db`, and what it becomes. The
database is read **through a copy**, never in place
([ADR 0009](adr/0009-calibre-is-read-through-a-copy-of-metadata-db.md)).

| in `metadata.db` | in Shelf | in `metadata.opf` |
|---|---|---|
| `books.uuid` | `Book.id` — the identity (CONCEPT §5.3) | `dc:identifier opf:scheme="uuid"` |
| `books.title` | `Book.title` | `dc:title` |
| `books.sort` | `Book.titleSort` | `calibre:title_sort` |
| `books.timestamp` | `Book.addedAt` | `calibre:timestamp` |
| `books.last_modified` | `Book.modifiedAt` | `dcterms:modified` |
| `books.pubdate` | `Book.published` | `dc:date` |
| `authors` + `books_authors_link` | `Book.authors`, in link order | one `dc:creator` each |
| `series` + `books_series_link`, `books.series_index` | `Book.series` | `calibre:series`, `calibre:series_index` |
| `tags` + `books_tags_link` | `Book.tags`, sorted | one `dc:subject` each |
| `ratings` + `books_ratings_link` | `Book.rating`, Calibre's 0…10 kept whole | `calibre:rating` |
| `comments.text` | `Book.description` | `dc:description` |
| `identifiers` | `Book.identifiers`, scheme lower-cased | `dc:identifier opf:scheme=…` |
| `publishers` + link | `Book.publisher` | `dc:publisher` |
| `languages` + link, first by `item_order` | `Book.language` | `dc:language` |
| `data` | one `BookFormat` per file | — (the files themselves) |
| `custom_columns` | `LibraryDescriptor.customColumns` | — (`library.json`) |
| `custom_column_<n>` / `books_custom_column_<n>_link` | `Book.customValues` | `shelf:custom` |
| `books_plugin_data` | **ignored** (CONCEPT §7) | — |

Rules worth knowing:

* **Publishers and languages are read although CONCEPT §7 does not list them.**
  `Book` models both and every OPF gets a `dc:publisher` and a `dc:language`;
  an import that dropped a field the model has would not be the lossless one
  CONCEPT §2 promises.
* **Calibre writes a real comma in a name as a `|`.** `Le Guin|Ursula` is one
  name with a comma in it. Undone on the way in, before it can reach a folder
  name.
* **`books.isbn` is Calibre's legacy column** and the `identifiers` table wins
  where both have something.
* **A custom column has two shapes** and which one is Calibre's decision, not
  the datatype's: *normalized* keeps its values in their own table with a link
  table beside it (that is how one value is shared by many books), and a plain
  one keeps the value in the row. Both are read.
* **A `composite` column has no stored value** — Calibre computes it from a
  template — so there is nothing to import. A datatype this Shelf has never
  heard of is a line in the report and the other columns come in around it.
* **The cover comes from Calibre's `cover.jpg`**, not out of the book file:
  somebody who replaced a bad cover did it there. `CoverFile.name(for:)` then
  names the file after what the bytes actually are, so a PNG that Calibre calls
  `cover.jpg` arrives as `cover.png`.
* **The counting protocol counts the database *and* the disk**, because they
  disagree: `data` is what the library believes and the folder is what it has.
  A count from one of them alone is the one that makes an import look fine and
  then fail halfway.

## 6a. Where a book's metadata comes from, per format

One row per format: what is read out of the file, where the cover comes from,
which half of the program reads it, and what reaches `metadata.opf`.

The last column is the important one and it is the same for every row: **the OPF
gets the same fields whatever the file was**. That is what makes the folder the
truth (ADR 0001) — a rebuild reads the OPF and does not care that the book
arrived as an AZW3.

| Format | Metadata from | Cover from | Read by | Into `metadata.opf` |
|---|---|---|---|---|
| EPUB, KEPUB | `META-INF/container.xml` → OPF → Dublin Core, `calibre:series` | manifest's `cover-image`, else first image | core | every field |
| MOBI, AZW3 | PalmDB → record 0 → EXTH: 100 author, 101 publisher, 103 description, 104 ISBN, 105 subject, 106 date, 113 ASIN, 503 title, 524 language | EXTH 201 (an image record), else 202, else the first record that begins like an image | core | every field |
| PDF | `documentAttributes`: Title, Author, Subject, Keywords, CreationDate | page 1 rendered to PNG at 1 000 px | **app** (PDFKit) | every field |
| CBZ | `ComicInfo.xml` if present, else the file name (`ComicFileName`) | first page in natural order | core | every field |
| CBR | the same, through libarchive | the same | **app** (libarchive) | every field |
| KFX | nothing — the container is undocumented (ADR 0011) | nothing | nobody | title and author from the file name |

Two rules the table does not show:

* **A file that will not parse is still a book.** Every reader falls back to the
  file name and puts what went wrong in the import report. Nothing is refused
  for having odd metadata.
* **`fromTheFile` says which happened.** "The file says the title is X" and
  "Shelf guessed X from the name" are different claims, and the report makes the
  difference visible.

### Protection

`formats.drm` holds what protects *that file*, not that book — a book can be an
EPUB with Adobe's scheme and an AZW3 with Amazon's.

| Format | Recognised by |
|---|---|
| EPUB, KEPUB | `META-INF/encryption.xml` exists and names more than scrambled fonts (ADR 0012) → `adobeADEPT` |
| MOBI, AZW3 | EXTH 209, or a non-zero PalmDOC encryption byte → `kindle` |
| PDF | `PDFDocument.isEncrypted` at import, `/Encrypt` in the trailer on a rebuild → `unknown` |
| CBZ, CBR, KFX | nothing is claimed |

It is **not stored in the OPF** and is deliberately not: it is re-derived from
the file on every rebuild (`DRMProbe`), so a file whose protection is gone stops
being badged. See [ADR 0012](adr/0012-drm-is-recognised-and-nothing-else.md).

## 7. `Import-Report.txt`

Plain text, appended to, one block per import, because the history of what came
into a library and what was skipped is worth more than the last run alone. It
leads with what was verified, names every skipped file and why, names every
failure, and ends with "Nothing at the source was changed, moved or deleted."
Dates and durations are formatted with a fixed locale: a record that reads
differently on another Mac is a worse record.

## 8. Devices

Everything in this section is about a *volume*, not about the library. Nothing
here is written into `library.json`, into an OPF or into the index: a device is
true of the moment it is plugged in, and a library that remembered which books
were on a card somebody lent to a friend last year would be a library telling
lies.

### The profile (`Sources/ShelfCore/Devices/Profiles/*.json`)

One file per device, read at runtime
([ADR 0013](adr/0013-device-profiles-are-data-not-code.md)).

| Field | Type | What it is |
|---|---|---|
| `id` | string | Stable, lower case. Stored in the device's manifest. |
| `name` | string | What the sidebar calls it. |
| `markers` | [string] | Paths relative to the volume root that must **all** exist. |
| `volumeNames` | [string] | Volume names that say so on their own, compared case-insensitively. |
| `booksFolder` | string | Where books go, relative to the root. Empty means the root. |
| `formats` | [format] | What the device can open at all. Nothing else is ever written to it. |
| `preferredFormats` | [format] | Which to send when a book has several, best first. |
| `fileNamePattern` | string | `{author}` and `{title}`. Nothing else is substituted. |
| `readBack` | `fileList` \| `kobo` | What can be read back off it. |
| `note` | string \| null | One sentence the transfer sheet shows about this device. |

The four that ship are `kobo`, `kindle`, `tolino` and `pocketbook`, exactly as
CONCEPT §8.1 tabulates them.

**Two rules about markers, both of which cost a defect to find.** All of a
profile's markers must be present, because `system/` alone is a Kindle, a
PocketBook and half the USB sticks in the world. And a marker is matched
**case-exactly, against the directory's own listing** — APFS is
case-insensitive, so a Mac's boot disk answers a PocketBook's `system` and
`applications` with `/System` and `/Applications`, and the first run of
`shelf-tool devices` duly reported "Macintosh HD → PocketBook". A volume that
cannot be unplugged is also never a device.

Detection tries the profiles **most specific first** — most markers, then by
name — so a volume carrying the markers of two profiles gets the same answer
twice rather than whichever the directory listing happened to yield.

### The device manifest (`<volume>/.shelf/device-manifest.json`)

What Shelf has put on this device. A *cache of the card*, in the same sense the
index is a cache of the library folder: losing it costs speed, never data,
because the files are still there to be listed and matched by name.

```json
{
  "version": 1,
  "deviceID": "kindle",
  "entries": [
    {
      "path": "documents/Jane Austen - Emma.azw3",
      "bookID": "…UUID…",
      "title": "Emma",
      "author": "Jane Austen",
      "format": "azw3",
      "byteSize": 419234,
      "sha256": "…",
      "sentAt": "2026-09-18T16:04:11Z"
    }
  ]
}
```

`path` is relative to the **volume root**, not to the books folder, because that
is what deleting takes and what a listing produces. `sha256` is the digest of
the bytes **as they were read back off the device** — that is the whole of what
"verified" means, and it is what makes a second transfer a resume rather than a
repeat.

A manifest that is missing or will not parse comes back empty rather than
throwing. A row counts as "already on the device" only while a file of that size
is still at its path: a book deleted on the reader leaves its row behind.

### "On the device"

Two rules, strongest first, and **no hashing**: hashing a 32 GB card to draw a
badge would make plugging a reader in a two-minute operation.

| Rule | What it is | Shown as |
|---|---|---|
| Manifest | The file's path is in the manifest | "sent by Shelf" |
| Name | The file is called exactly what Shelf would call that book | "matched by name" |

The second is a guess and says so. Where two library books would get the same
name on the card, the first wins and the manifest is what tells them apart —
guessing between them would put the wrong badge on one of them.

Names are compared as Swift compares Strings, which is by **canonical
equivalence**. That is not incidental: macOS writes `Lefèvre` to a FAT32 card
decomposed, and the library's OPF holds it composed. A byte comparison would
lose the badge on every book with an accent in its author's name and nothing
would fail.

### What a Kobo says back (`<volume>/.kobo/KoboReader.sqlite`)

**Read only, through a copy with its WAL**, exactly as Calibre's `metadata.db`
is ([ADR 0009](adr/0009-calibre-is-read-through-a-copy-of-metadata-db.md)).
Nothing is ever written back.

| Shelf | Kobo | Notes |
|---|---|---|
| `path` | `content.ContentID` | `file:///mnt/onboard/…` with the prefix taken off, so it lines up with a listing of the volume. A `ContentID` under another mount point (an SD card) is left out rather than guessed at. |
| `title` | `content.Title` | |
| `author` | `content.Attribution` | |
| `percentRead` | `content.___PercentRead` | 0–100. Integer on current firmware, a real on older ones; both are read. |
| `status` | `content.ReadStatus` | 0 unread, 1 reading, 2 finished. A value this version has never seen is `unread`, not a crash. |
| `lastReadAt` | `content.DateLastRead` | A date that will not parse is no date rather than a wrong one. |
| `shelves` | `ShelfContent.ShelfName` | The **device's** shelves. Shown, never merged into the library's own tree (ADR 0008). |

Only `content.ContentType = 6` rows are read — that is a book, where the other
types are chapters and bookmarks inside one.

### The transfer report (`<volume>/.shelf/Send-Report.txt`)

Plain text, appended to, and written **on the device** rather than in the
library: it is about the card, and a card carried to another Mac should still
say what is on it and how it got there. It leads with
`Verified · n books · Skipped: n · Failed: n` and ends with "Nothing in the
library was changed, and nothing on the device was deleted."

### Names on the device

`{author} - {title}.{ext}` — the other way round from the library's own
`{title} - {author}`, because a reader sorts its file list by name and an
author-first list is the one people want there.

Cleaned for FAT, which every reader that takes a USB cable is formatted with:
the forbidden characters `/ : \ * ? " < > |` and control characters, no trailing
dot or space (FAT drops those, and two titles would become one file), Windows's
reserved names out of the way, and **both** length budgets — 255 bytes *and* 255
UTF-16 code units, because FAT counts the one and APFS counts the other and
neither can be derived from the other. A file of 4 GiB or more is refused before
the copy starts on FAT32 and allowed on exFAT.

## 9. Online metadata (Sprint 6)

Nothing here is a new store. An online lookup produces **proposals**, and a
proposal that a person ticks becomes an ordinary `MetadataChange` — the same
`metadata.opf` write and the same index update an inspector edit makes
([ADR 0015](adr/0015-online-metadata-two-sources-field-by-field.md)). The only
new files on disk are the response cache and, on an explicit action, a
`cover.jpg` beside a book.

### What is asked, and of whom

| the book has | the question | Open Library | Google Books |
|---|---|---|---|
| a valid ISBN | `.isbn` | `/search.json?q=isbn:…&limit=1` | `/volumes?q=isbn:…` |
| a title (and perhaps an author) | `.titleAuthor` | `/search.json?title=…&author=…&limit=10` | `/volumes?q=intitle:… inauthor:…&maxResults=10` |
| neither | nothing is asked | | |

An ISBN that fails its check digit is **not** used as the question: it is a
typo, and asking with it answers nothing while looking like "the services do not
have this book". `/api/books` is not used at all — it answered 404 to every
ISBN tried (ADR 0015).

### Which field comes from which source

`—` means the service does not carry the field at that endpoint at all, not that
it was empty for some book.

| Shelf's field | Open Library (`/search.json`) | Google Books (`/volumes`) |
|---|---|---|
| `title` | `docs[].title`, plus `subtitle` joined with `: ` | `volumeInfo.title`, plus `subtitle` the same way |
| `authors` | `docs[].author_name` | `volumeInfo.authors` |
| `series` | — | `volumeInfo.seriesInfo`, where it is there at all |
| `publisher` | `docs[].publisher[0]` **(work-level)** | `volumeInfo.publisher` |
| `published` | `docs[].first_publish_year` **(work-level)** | `volumeInfo.publishedDate` |
| `language` | `docs[].language[0]` **(work-level)**, 639-2 → 639-1 | `volumeInfo.language` |
| `description` | — | `volumeInfo.description` |
| `tags` | `docs[].subject`, first twelve | `volumeInfo.categories` |
| `identifiers["isbn"]` | `docs[].isbn`, see below | `industryIdentifiers`, ISBN_13 before ISBN_10 |
| `identifiers["openlibrary"]` | the last segment of `docs[].key` | — |
| `identifiers["google"]` | — | `items[].id` |
| cover image | `https://covers.openlibrary.org/b/id/<cover_i>-L.jpg` | `volumeInfo.imageLinks.thumbnail`, forced to https, `&edge=curl` removed |
| *(not a book field)* `pageCount` | `number_of_pages_median` | `volumeInfo.pageCount` |

**Work-level** marks the three fields that belong to a *printing* rather than to
a book. Open Library's search answers a work — every edition rolled together —
and hands out one edition's publisher, language and year. Those three are drawn
but never pre-ticked from such a record (`MetadataCandidate.describesOneEdition`).

**Which ISBN.** A search answers every ISBN of every edition — about two hundred
for *Dune*. When the question *was* an ISBN and the work carries it, that is the
one offered; otherwise the first 13-digit one; otherwise whatever there is.

### How a date is read

`OPFDate.parse` first — `2019-04-23`, `2019-04`, `2019` — and then the written
forms the services use: `October 1, 1988`, `Oct 1, 1988`, `October 1988`,
`1 October 1988`. **A date that is not understood is kept as text and offered as
nothing**: the comparison shows the service's own wording and has no box, which
is better than storing 1 January of a year nobody claimed.

### The response cache (`~/Library/Caches/Shelf/online/`)

```
~/Library/Caches/Shelf/online/
  openlibrary-3f2a…json     the body, exactly as it came back
  googlebooks-9c41…json
```

Outside the library, unlike the cover cache: the key is an ISBN or a folded
title, so one answer serves every library on this Mac, and unlike a cover it is
worth nothing on another machine. The file name is
`<service>-<first 32 hex of SHA-256 of "<service>/<question>">`, and the question
is folded (`DuplicateKey.fold`) so that two spellings of one title are one
question. An entry older than **30 days** is ignored. Deleting the folder costs
one more request; `Shelf ▸ Clear Downloaded Metadata` names its size and empties
it. In a sandboxed app the path is the container's own
`Library/Caches/Shelf/online/`, which is the same folder as far as the app is
concerned.

### A cover fetched from the net

Written beside the book as `cover.<ext>`, the extension taken from the **bytes**
(`CoverFile`, as for a cover extracted from a file), through a `.part` and a
rename. Refused when the bytes are not an image Shelf recognises. The book file
is never opened.

**It is no longer refused when the folder already has a cover** (Sprint 9,
[ADR 0020](adr/0020-a-cover-may-be-replaced-and-what-guards-it-instead.md)).
The download goes down the same path as `Set Cover…` and a dropped picture —
`CoverReplacement` — so the picture that was there goes to the Trash, the
generation moves, and ⌘Z puts the old one back. What guards it instead of a
refusal is the wording and the evidence: the button reads **Replace Cover**
rather than *Use This Cover*, above a preview of what it would write.

### What leaves this Mac

The ISBN, or the title and author, of the one book being looked up — and a
User-Agent naming the project and its repository. No library name, no folder
path, no identifier of the person or the machine, no telemetry, and no API key
because there is none.

## 10. Where a book's folder ought to be (Sprint 8)

Everything above says where a book *is*. This says where it **should** be, which
is a different question and only became one when `Organize Library…` arrived
([ADR 0018](adr/0018-renaming-merging-and-organising-are-deliberate-operations.md)).

### The target path

```
OrganizePlanner.target(for: entry)
  = BookFolderName.relativePath(for: entry.book, number: entry.number)
  = "<AuthorSort of the first author, sanitised>/<title, sanitised> (<number>)"
```

The very function the importer uses to name a *new* book's folder. One rule, so
an organised library and a freshly imported one are laid out alike rather than
by two rules that drift apart.

Three things about it decide everything else:

* **The number is part of the name, and it is `UNIQUE` in the index.** That is
  what makes every target path unique: two books can share an author and a
  title, and they cannot share a number. It is the reason the number is in the
  folder name at all ([ADR 0002](adr/0002-copy-verify-then-trust.md)).
* **Every component is cut to 255 bytes**, counted in bytes and never inside a
  character. All three components: the author's, the title's and the file's.
  The author's was not, until Sprint 8 asked a built path whether it was legal
  and it answered no — a `dc:creator` holding a sentence made a folder the file
  system refuses, which failed the *import* of such a book.
* **Nothing about it is stored.** It is recomputed from the metadata whenever
  it is asked for, so it cannot go stale.

### The collision rule

A book is **not moved** and is named in the preview when any of these is true.
They are checked in this order, and the first one wins:

| | What it means | Reachable? |
|---|---|---|
| `collision` | two books want the same path | only if the index is inconsistent: the number is unique |
| `caseOnlyCollision` | two books want paths differing only in capitals, on a volume that folds case | likewise |
| `nameTooLong` | a component would be over 255 bytes even after cutting | a guard; `BookFolderName` should make it impossible |
| `sourceMissing` | the book's own folder is not where the index says — **and it is not at its target either** | a folder moved by hand in the Finder |
| `destinationIsNotEmpty` | something is already at the target and it holds something | a folder a killed run left, or one made by hand |

**Nothing is ever resolved by choosing.** Two books wanting one folder are both
left alone: picking one of them is how a book ends up buried inside another
book's folder.

The row that is *missing* from that table is the interesting one. A book whose
folder is gone but which **is** sitting at its target is not a problem at all:
it is an organise that was killed between two index writes, and the index being
wrong about where a book is, is the cache being wrong (ADR 0001). The planner
recognises it — by the UUID in the `metadata.opf` there, never by title
(`OrganizeBookProbe`) — reports it as `relocated`, and the caller writes the
corrected path into the index.

### Capitals, and why the volume is asked

APFS is case-insensitive by default and case-*sensitive* if it was formatted
that way; HFS+ is the same story; an exFAT card folds; a network share is
whatever the server is. **`VolumeCase.folds(at:)` measures it** — it writes one
empty file with a mixed-case name, asks for it by the other spelling, and takes
the answer away with it. Guessing from the platform gets an external disk wrong.

It changes two things:

* **`Voss` → `voss` is not a move between two folders**, it is one folder
  being spelled differently, and a direct `moveItem` is a write into itself.
  Such a move goes through a third name in `.shelf/moving/`.
* **Two books whose paths differ only in capitals** are a collision here and
  two perfectly good folders on a case-sensitive disk.

When the question cannot be asked at all — a read-only folder, a volume that
has gone — the answer is **`true`**. That is the cautious way round: it costs a
detour through a temporary name, where `false` would attempt a move that can
destroy a folder.

### The one folder an organise makes go away

An organise moves a book out of `Atwood, Adrian/` into `Voss, Marek/`,
and what is left is an author folder no book in the library points at. Leaving
them means an organise that tidies the books and litters the library: the
closing run's merge of fifty-five spellings would have left fifty-five of them.

Two halves, kept apart so each can be tested:

| | |
|---|---|
| **whether** — `EmptiedFolder`, pure, runs on Linux | the path must be the parent of a folder *this run has just moved out of* (true by construction: nothing else is ever passed in), a direct child of the library root, not `.shelf`, really a directory, and hold **nothing but the file system's own residue** |
| **how** — `FolderDisposal`, a seam | on a Mac, `FileManager.trashItem`. There is no `removeItem` anywhere on this path |

**Residue is an allow-list**, never "anything beginning with a dot":

```
.DS_Store  .localized  .fseventsd  .Spotlight-V100*  .TemporaryItems*
.DocumentRevisions-V100  .apdisk  .VolumeIcon.icns
.com.apple.timemachine.donotpresent  ._*        (AppleDouble, from a FAT copy)
Thumbs.db  desktop.ini  .directory  .Trash-1000  (a library that has travelled)
```

A dot file is how a great many programs keep something that matters —
`.gitignore`, `.calibre`, a note somebody hid on purpose — so `.gitignore`
beside `.DS_Store` keeps the folder and `.DS_Store` alone does not. Before
this rule the test was `contents.isEmpty`, which meant one `.DS_Store` kept an
author folder for ever: the Finder writes one the moment somebody opens the
folder to look at it, so "looked at once" became "never tidied".

A disposal that **fails** leaves the folder where it is *and* keeps it out of
the report. A folder reported as gone that is still there is worse than one
that was never touched.

## 11. The organise manifest (`.shelf/organize-manifest.json`)

```json
{
  "version": 1,
  "startedAt": "2026-09-19T14:02:11Z",
  "finishedAt": "2026-09-19T14:02:13Z",
  "entries": [
    {
      "bookID": "3922C84C-…",
      "from": "Atwood, Adrian/Piranesi #34 (8)",
      "to":   "Voss, Marek/Piranesi #34 (8)",
      "digests": { "Piranesi #34 - Marek Voss.epub": "9f2a…", "metadata.opf": "1c4e…" },
      "movedAt": "2026-09-19T14:02:11Z"
    }
  ],
  "inFlight": null
}
```

Three jobs, and it is a cache like every other manifest here — losing it costs
the way back and nothing else, because the folders still say what they hold:

* **Resume.** A run cut off is resumed by skipping what is already in here —
  when the row names the same destination, nothing is left at the old path, and
  the folder at the new one is this book's. A row says where a book went *then*.
* **`Undo Organize`.** This file walked **backwards**, newest first: if
  `A → B` and then `B → C` both happened, undoing `B → C` first is what frees
  `B`. Forwards, the second step would find its destination occupied.
* **Saying where a book went**, tidily, for a run that died untidily.

`finishedAt` tells a run that was cut off from one that went through. Without
it (an interruption, *Stop*, or a manifest from before 28 December 2026) the
next run adds to the file, and a book it moves a second time keeps its first
`from`. With it, the next run that moves something starts a new file: the way
back is the last run's, and a run that moves nothing leaves it alone.
`.shelf/book-merge-manifest.json` follows the same rule, with one row per merge
rather than per surviving book. It is written after **every** group, because a
group's files are in the Trash by then and only this file knows where. A row
with an empty `absorbedFolderTrash` is a group that stopped halfway and could not
be put back at once; it stays until `Undo Merge` has finished it.

`digests` holds every file in the folder, keyed by name, **hashed after the
move**. That is the whole of "verified" here, as everywhere: a digest was
compared, not that a rename returned success (ADR 0002).

Written **every twenty moves** — often enough that an interruption costs
little, seldom enough that a library is not rewritten per book — and
additionally *immediately before* the one operation that has a halfway state.

`inFlight` is that operation. An ordinary move is a single rename, which the
file system either did or did not do; there is no halfway to record. A
**case-only** move is two renames through a third name, and a process killed
between them leaves a book's folder under a name nothing points at. So it is
written down before it happens, and the next run puts it back — to the
destination if that is free, otherwise where it came from — before it plans
anything.

## 12. The export manifest (`.shelf-export.json`, at the destination)

```json
{
  "version": 1,
  "writtenAt": "2026-09-19T15:40:02Z",
  "options": { "structure": "authorTitle", "namePattern": "{author} - {title}",
               "includesCover": true, "includesOPF": true,
               "mapsShelvesToTags": false, "prefersHardLinks": false },
  "entries": [
    { "path": "Austen, Jane/Emma (17)/Jane Austen - Emma.epub",
      "bookID": "…", "sha256": "9f2a…", "byteSize": 412334, "isHardLink": false }
  ]
}
```

A dot file, so a folder handed to somebody else does not look like Shelf left
rubbish in it. Saved every few seconds during a run and once at the end, whole
and atomically. What each field is for:

* **`sha256` is the digest of the bytes in the *library***, not of the exported
  file — that is what decides whether a second run needs to write it again. For
  an OPF it is the digest of the *rendered text*, so a metadata change shows up
  as `changed` with nothing hashed twice. For a cover, which the index does not
  hold a digest of, it is `<size>-<modification time>`, the same cheap question
  `IndexRebuilder` asks before it re-hashes a book file.
* **`options`** — because a run with *other* options describes a differently
  shaped destination, and then nothing in the manifest can be believed about
  this one. The plan says so (`optionsChanged`) rather than silently rewriting
  everything.
* **`entries` is also the record of what is Shelf's own.** A file at a planned
  path that no entry names is somebody else's: it is left alone and named. The
  one exception is a file with exactly the contents that would be written, which
  a run that was cut short leaves behind. Rows from a run with other options are
  kept for the same reason. A row whose `path` is not a plain relative path, or
  leads out of the destination through a symlink, is not believed.
* **`writtenSHA256`** is the digest of the bytes at the *destination* (since 28
  December 2026; optional, so older manifests still read). A file is replaced or
  moved away only while it still has it. In an older manifest `sha256` stands in
  for books and OPFs; a cover has nothing that can, and is left alone.
* **An entry whose file has a new name goes to the Trash.** A retitled book has a
  new file name; the old file must go, or the destination holds the book twice
  and the older copy wins the next import. Only when the whole library is
  exported, the same book gets a new file of the same kind, and every step of it
  worked. An entry that is merely not in the plan stays, and so does its file.

**The direction is one-way and stays one-way.** This file records what Shelf
*wrote*. It is never consulted to find out what a book is: somebody who edits
an exported OPF has edited a copy, which the next export leaves alone. That is the difference between an export and
a sync, and Shelf does not offer a sync (ADR 0019).

### What an export writes, per preset

| | book files | `cover.*` | `metadata.opf` | shelves + read as tags |
|---|---|---|---|---|
| **Archive** | yes | yes | yes | no |
| **Just the books** | yes | no | no | — |
| **For Calibre** | yes | yes | yes | **yes** |

The `metadata.opf` is what makes an export an archive, and the reason is in the
first table of this document: the rating, the read status, the tags and the
shelves are **only** there. They are not in any book file, because a book file
is never written.

**The Calibre mapping** adds `<dc:subject>` entries beside the real fields,
never instead of them:

| In Shelf | Also written as | Calibre shows it as |
|---|---|---|
| `shelf:shelves` = `["Fiction/Sci-Fi"]` | `<dc:subject>Shelf/Fiction/Sci-Fi</dc:subject>` | a hierarchical tag |
| `shelf:read` = `true` | `<dc:subject>Read</dc:subject>` | a tag |

A tag rather than a custom column because a custom column must be declared in
Calibre's own `metadata.db` before a value in an OPF means anything, and Shelf
never writes to `metadata.db` ([ADR 0009](adr/0009-calibre-is-read-through-a-copy-of-metadata-db.md)).

### Reading it back

`SidecarMetadata` is what makes the round trip work: an import **believes a
`metadata.opf` beside a book, outright**, including the fields it leaves empty.
Two shapes are looked for — `<stem>.opf` beside `<stem>.epub`, and a shared
`metadata.opf` in the folder. The shared one is believed **only when the
folder's book files are all different formats**, because then they are one
book; two files of the same format make it a pile, and believing the OPF would
give fifty books one UUID. All book files in the folder count, not only the
chosen ones. The cover beside a believed OPF (`cover.jpg`, or `<stem>.jpg`) wins
over the one in the book file.

The identity comes from the OPF too (`dc:identifier opf:scheme="uuid"`), which
is what makes a re-import *reconstruct* a library rather than reinvent it — and
what makes a second import of the same folder skip rather than double.
