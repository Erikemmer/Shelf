# ADR 0021 – Metadata and a cover may be written into an EPUB, on request

Date: 2026-09-21 · Status: accepted and implemented — metadata in the
window since Sprint 10, Schritt E2 (21 September 2026), the cover since
Sprint 11, Schritt 3 (22 September 2026): both now live behind one command,
"Write into the Book File", one confirmation, one plan

## Context

Shelf's most visible promise, since Sprint 1, is CONCEPT §4 under "Won't":
**a book file is never written, deleted or overwritten.** Metadata goes into
`metadata.opf` beside the book and into the index — never into the book. It
is repeated in `CLAUDE.md` as one of "the rules that are not negotiable", and
it is why every path in `docs/RUNBOOK.md` is a copy, a read, or a write to an
OPF: "if a path ever seems to need a book file changed, it is the wrong
path."

The reason the rule existed is still true and this ADR does not touch it: a
book file is often something a person cannot get back — bought once, from a
shop that may not sell it again, or the one surviving copy of something
scanned by hand. Writing into it is the one mistake in this program that
cannot be undone by rebuilding an index or emptying a Trash a different way.

The reason to reverse it anyway is what the folder-is-the-truth model itself
keeps surfacing: `metadata.opf` is Shelf's record, and Calibre's, but it is
not the book's own. Open the EPUB anywhere else — another reader, another
Mac, a phone with no Shelf on it — and the title, the author and the cover
are whatever the file *itself* says, which for an import that took its
metadata from a folder name is nothing worth reading. Two sprints of
metadata editing widen that gap every time somebody corrects a title and
does not know the file they can hand to a Kindle still carries the old one.

## Decision

**A book's own metadata and cover may be written into its EPUB file,
on an explicit command, with `metadata.opf` as the source of truth.**

What the command does, once it exists (not part of this ADR's own writer —
see below):

1. **Nothing happens automatically.** No field edit, no cover replacement,
   no import writes an EPUB. This is a separate, named command a person asks
   for, book by book or for a selection — never a side effect of anything
   else Shelf already does.
2. **A confirmation names every file** it is about to touch, the same shape
   as ADR 0014's device-deletion confirmation and CLAUDE.md's own rule for
   it. Nothing runs unconfirmed.
3. **A new file is written beside the original**, never in place. The
   original is not touched until the new file exists, is verified, and the
   person has agreed to the swap.
4. **The person reviews before the swap.** What changed is shown — old
   metadata beside new, the same shape Sprint 6's online-metadata dialogue
   already uses — before anything is exchanged for anything.
5. **The original goes to the Trash**, through the same `FolderDisposal` seam
   a replaced cover and an emptied author folder already go through (ADR
   0020, ADR 0018). Never `removeItem`. A disposal that cannot take it means
   the swap does not happen and nothing is lost.
6. **DRM is refused**, not attempted and not worked around. A file
   `DRMProbe` marks as protected does not reach the writer at all — CONCEPT
   §12 is not negotiable and this ADR does not ask it to be.
7. **EPUB only.** MOBI, AZW3, PDF, CBZ and CBR are not in scope, now or
   implicitly later. Each of those formats has its own container quirks, its
   own risk of corruption, and its own ADR to earn if it is ever proposed —
   this decision is not a precedent for them.

**What this ADR itself builds is smaller than the command above: the
zip-level writer the command will eventually stand on**, proven against
archives this project generates itself, never against a book in a library.
No command exists yet. No confirmation, no swap, no Trash disposal of a real
book file happens until a later sprint builds the window part and Erik has
seen the bytes it produces.

**That command exists now.** "Write into the Book File" shipped for
metadata in Sprint 10, Schritt E2, and for the cover in Sprint 11, Schritt
3 — the confirmation naming every file and every field old → new, the new
file written and read back before anything is displaced, the original to
the Trash, no ⌘Z. Everything this paragraph describes as not yet built has
been built, against real EPUBs (`Scripts/real-epub-proof.sh`) as well as
synthetic ones.

## What is explicitly not decided here

- **`CLAUDE.md` and `docs/CONCEPT.md` §4 are not changed by this ADR.** The
  "never written" rule stays written down as it is until the command that
  replaces it actually exists to be pointed at. This document is the record
  that the change is planned and why; the rule itself falls when the window
  part ships, not before.
- **No automatic write-along.** A field changed in the inspector still only
  reaches `metadata.opf` and the index, exactly as today. Keeping the EPUB
  in step with every edit was considered and rejected: it would turn a
  reversible, cheap OPF write into an irreversible, expensive one on every
  keystroke's worth of change, for a promise ("the file matches what Shelf
  shows") that a deliberate, occasional command can keep just as well
  without that cost.
- **No format beyond EPUB.** See point 7 above.

## What this buys

- The most common reason to want this — "give me back a file I can hand to
  a device or a person, with the metadata I actually have" — is answered
  without asking Shelf to become a converter or a DRM-removal tool, neither
  of which this project has ever wanted to be (CONCEPT §12, "Won't").
- The book-file rule stays the strongest guarantee in the program for
  MOBI, AZW3, PDF, CBZ, CBR and every DRM-protected file, which is most of
  what a real library holds. It is narrowed for one format, on request, with
  a Trash under it — not dropped.

## What it costs

- − A rule that was previously absolute ("never" in every document that
  states it) becomes conditional ("never, unless asked, and only for an
  EPUB, and never on DRM"). Every place that rule is written has to be read
  again once the command ships, to say the new shape correctly rather than
  overstate or understate it.
- − A zip writer is new, real complexity in `ShelfCore` — offsets, headers, a
  format with rules a subtly wrong writer can violate while still producing
  a file most readers tolerate. That risk is exactly why this ADR splits the
  writer from the command: the writer is built and proven first, against
  synthetic archives, before anything is asked to trust it with a book.

## Addendum – 25 September 2026, Sprint 23, Teil B

**A whole selection, not only one book, could already be handed to "Write
into the Book File…"** — `EPUBWrite.plan(for:library:)` and `.run` took
`[LibraryEntry]`/`[BookPlan]` since Sprint 10, Schritt E2, and the sidebar's
own multi-selection context menu already called `beginEPUBWrite(for: books)`
for exactly this. What this addendum adds is not multi-selection itself, but
three things a run against hundreds of books, rather than a handful, turns
out to need:

1. **The first failure halts the run.** Before this, a refused or failed
   book was recorded and `run` pressed on through the rest of the selection.
   Now it stops there — every plan after it comes back `.notAttempted`,
   named rather than silently missing, and its file is exactly as it was,
   because `EPUBFileReplacement.replace` was never asked to touch it. A
   failure among 366 books is worth a person's own look before the other
   365 are written past it; nothing here changes what a *success* does.
2. **"Stop After This Book"**, during a run — the same shape as a first
   failure: the book already in flight (atomic, never interrupted
   mid-write) finishes, and everything after it is `.notAttempted`.
   `EPUBWrite.run` takes an injectable `isCancelled` closure, defaulting to
   `Task.isCancelled` — the same cooperative-cancellation idiom
   `OrganizeRunner` already checks, wired here for the first time to an
   actual button (`LibraryModel.stopEPUBWrite()` cancels the detached task
   `run` executes inside).
3. **`EPUBWriteManifest`** (`.shelf/epub-write-report.txt`, appended to,
   never overwritten — the same shape `Import-Report.txt` already uses):
   one line per book actually written, naming the hash it had, the hash it
   has now, and where the original went. **Never read back by `run`
   itself** — resuming an interrupted run needs no manifest at all, because
   a fresh plan already shows an already-written book as having no change
   left to make (`BookPlan.hasChange`), the same way `Organize`'s own
   folder-state repair works from the folders rather than from its
   manifest. This one is a record for a person, not a second source of
   truth, which is also why losing it is tolerated rather than thrown —
   the book it describes is already correct by the time a line would be
   written for it.

The confirmation sheet gained the numbers this addendum's own task asked
for — to write / already the same / cannot be written, each read back from
the same plan the list below shows — and the finished summary now names how
many succeeded, were already the same, failed, or were never attempted,
plus where the manifest lives. Every rule ADR 0021 itself states — EPUB
only, DRM refused, the confirmation naming every field, no ⌘Z, the original
to the Trash — is unchanged; this addendum is about what happens *around*
one book's own write when there are many of them, not about the write
itself. 4 new core tests (`EPUBWriteTests.swift`), `CHANGELOG.md` has the
numbers.

## Addendum – 27 December 2026

On 25 December, during the work on 1.3.0, a commit added what "No automatic
write-along" above rules out: every metadata edit and every cover rewrote the
EPUB, unconfirmed, with no mention of this ADR. Asked, Erik decided for the
rule as it stands: **on command only**. The code was removed.

It went unnoticed because `LibraryModel` has no test target. The rule now has a
test of its own, `BookFileOnCommandTests`: one place in the app may call
`EPUBWrite.run`, and only the confirmation sheet may lead there.

## Addendum – 28 December 2026: the original, whatever the Trash does

Point 5 above says a disposal that cannot take the original means the swap does
not happen. The code has not worked that way since Korrektur 1: the Trash comes
after the swap, because `trashItem` can take long and the book must not be
without a file meanwhile. What was missing was the other half. An original the
Trash refused — a network drive usually has none — stayed under a `.part` name,
and the next write in that folder swept it away for good. So:

1. **An original is never deleted by Shelf.** It is set aside in a hidden
   `.shelf-epub-original-…` folder under its own name, the arrangement ADR 0020
   uses for covers. The next write there offers it to the Trash again; refused
   again, it stays. On a drive without a Trash this keeps one file per write,
   and that is the price of the promise. The summary names each one instead of
   saying it is in the Trash.
2. **A crash between the two renames is repaired.** An original set aside beside
   a finished `.part` file means the swap was cut off. Opening the library,
   rebuilding the index, planning and writing all put it back. An original with
   no `.part` beside it is left alone: there the Trash refused, and the book may
   have been removed since.
3. **A file changed since the plan is refused.** The plan holds the hash of the
   file it was built from; it is compared immediately before the swap.
4. **The first EPUB of a book is the one written**, and only its own row in the
   index changes. A file written while the index refused is reported as exactly
   that, and stops the run.

## Addendum – 28 December 2026: what goes in is checked against the plan

Point 4 above asked whether a title, an author and a cover came back. A file can
pass that and still be wrong, so four things are stricter now:

1. **The result is compared with the plan.** Every field that was to be written
   reads back as planned, every other one as before, the cover is the planned
   one, and every other part of the book is there byte for byte. White space, the
   time of day in a date and characters XML cannot carry are not differences.
   Anything else is refused and the original has not moved.
2. **The package file is decoded as the encoding it declares**, or the book is
   refused by name. It is written as UTF-8 and says so.
3. **Only an image is a cover.** A book that names a page is read on to the real
   image, and its page is never written over. A file declared an image that holds
   none is refused.
4. **Only a declared cover is replaced.** This takes back the rule of Sprint 11
   that a write replaces whatever a read would show: the reader also guesses by
   name. Where the book declares none, the new cover is added and declared, and
   the guessed picture stays. A cover page of the book's own still shows the old
   picture then.

## Addendum – 28 December 2026: an empty field takes nothing out of a book

A field that is empty in Shelf and set in the file stays as the file has it. The
sheet says "stays as it is", and it does not count as a change. Until now it was
announced as one and never written, so every run moved another original to the
Trash. Removing a value from a book's own file stays out of scope.

## Addendum – 28 December 2026: only what changed is written

1. **A field the file already has the same value for is not written at all.** It
   used to be written again in Shelf's own form, so a new title also turned the
   date `1813` into a full timestamp that nobody had been shown.
2. **A changed author takes the sort form along.** `file-as` stayed as it was
   until now, and some readers filed the book under the old name. The new one is
   Shelf's rule (`AuthorSort`); a file without a sort form does not get one.
