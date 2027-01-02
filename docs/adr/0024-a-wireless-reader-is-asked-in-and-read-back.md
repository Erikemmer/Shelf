# ADR 0024 – A wireless reader is asked in, and read back

Date: 2026-12-27 · Status: accepted and implemented; not yet tried against a
real e-reader (see "What is not proven")

## Context

Version 1.3.0 lets KOReader connect with its "Connect to calibre" plugin: Shelf
listens on TCP 9090 and answers the UDP probes KOReader sends. That is the
first time anything outside this Mac can send Shelf bytes unasked. A review on
27 December 2026 found (the first point reproduced by a test, the others read
from the code):

- a frame of six bytes (`5[0,7]`) ended the app, through an Objective-C
  exception no Swift `catch` can stop; a book count of −1 would have trapped
  in the loop over it;
- the listener was on by default, let anybody in, and let every newcomer push
  the connected device out;
- a book counted as sent once its bytes had left, which is what ADR 0002 says
  is not enough;
- KOReader answers a deletion of N books with N + 1 frames; one was read, and
  every later answer then belonged to the question before it;
- a failed deletion was reported as done.

## What the protocol gives

Read from KOReader's `wireless.lua` and Calibre's `driver.py` on that day.
After a book's last byte KOReader says **nothing**: no acknowledgement, no size,
no checksum. The `size` it reports later is the number the server sent. It
overwrites a file of the same name without asking. It answers "deleted" for any
path, whether or not a file went.

It does implement `GET_BOOK_FILE_SEGMENT`: asked for a path, it sends the whole
file back, or a `NOOP` when it has none.

## Decision

1. **Every book is read back whole and hashed before it counts as sent.** This
   doubles the traffic. It is the only proof the protocol has, and ADR 0002
   does not have an exception for slow connections.
2. **A copy that came back different is deleted again**, and the report says so.
   It is Shelf's own copy, written seconds earlier. Left there, the next
   connection would match it by name and call it up to date. This is the only
   deletion without a confirmation of its own.
3. **A deletion counts once the device no longer has the file.**
4. **A file Shelf did not put there is not overwritten**, unless the sync plan
   names it as an older copy of the same book.
5. **Listening is off until somebody turns it on.** One device at a time; a
   newcomer is let in only when the current device no longer answers.
6. **A device is let in by a person, by name, in the window.** Not in the
   sidebar: its Devices section lies below every author. A refusal holds until
   Wi-Fi is turned off and on. Neither answer is stored, because name and
   address can both be made up.
7. **Everything from the network has a limit and a deadline**
   (`WirelessLimits`, 30 seconds of silence), and an exchange that fails half
   way ends the connection: the protocol numbers nothing, so there is no way to
   get back into step.

The conversation lives in the core (`WirelessConversation`), over a
`WirelessTransport` that is a socket in the app and `FakeKOReader` in the tests.

## Rejected

- **The protocol's password.** Real pairing, and the better answer to a hostile
  network: `sha1(password + challenge)`. It needs a password typed on the
  e-reader's keyboard and a place to keep it here. Worth its own decision.
- **Comparing sizes only.** The size the device reports is Shelf's own number.

## Addendum, 28 December 2026: limits that hold before anybody said yes

- **The book list has a limit of its own** (32 MB) and so does a path (1 KB).
  Before, only each message had one. A list that is longer ends the connection.
- **The greeting has 60 seconds in all**, a check on the connected device as long
  as it was given, not only per answer.
- **A refusal is for the address**, whatever name comes next. After three
  refusals nobody new is asked about and the sidebar says so; turning Wi-Fi off
  and on starts afresh. The price: a device of one's own that was refused by
  mistake needs that too.
- **A yes is for the device in the question.** If another one waits by then, it
  is sent away without an answer and can connect again.
- Not done: asking for the list only after the yes. It would be better still, but
  whether KOReader puts up with a silence there has to be tried on a real one.

## Addendum, 28 December 2026: what KOReader does not say

KOReader's list is its own, not the card's: a file copied over by cable is
missing from it. And it names no digest, so "there" does not mean "the same".

- **Before a new book is sent, its name is asked about** with the same
  `GET_BOOK_FILE_SEGMENT`. Nothing there: it is sent. The same bytes: it counts
  as there and is not sent again. The first part of this very book, or an empty
  file: what a lost connection leaves, and it is replaced. Anything else is
  somebody's file and stays (decision 4). A file in the way is read whole for
  this; a free name costs one question.
- **A digest is only believed if it was read off the device.** Shelf used to put
  the library's own in its place and then found the two alike. A book whose
  digest nobody knows is now "Not checked" in a sync: neither sent nor called
  unchanged, and read back on request.
- Digests noted before this change by "Add Books from Device" were the
  library's too, and cannot be told from real ones. A book that was changed on
  the device before then can still pass as unchanged.

## What is not proven

- No real e-reader has been connected to this version. The stand-in was written
  from KOReader's source, not recorded from a device.
- What is read back may come from the reader's memory rather than its flash.
- Name and address do not prove who a device is, and nothing is encrypted.
