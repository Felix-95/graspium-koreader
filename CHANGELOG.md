# Changelog

## 0.4.0 (first public release, not yet published)

- Connect with a QR code: *Connect to Graspium…* > *Show a QR code* shows the approval link as a QR
  code and a short code below it; a phone signed in to Graspium approves, and the reader connects
  by itself. Refusal and expiry end the wait with a message; the reader slows down when asked.
- A plugin downloaded from Graspium already connected: at its first start with a network it trades
  the one-time secret in `graspium_claim.json` for its token and deletes the file. A used, expired
  or removed download says so and deletes the file; without a network the file waits.
- The typed code stays, under *Connect to Graspium…* > *Type a code*.

## 0.3.1 (not published)

- After waking, the position is pulled as soon as the network really works: the plugin looks
  every 2 seconds for up to a minute (Wi-Fi connected, a default route, names resolve) and stops
  at the first success, when the book closes or when the reader sleeps again. Before, it looked
  once, 2 seconds after waking, and often found Wi-Fi not back yet. It never turns Wi-Fi on for
  this.
- Highlights and notes go to Graspium about 3 seconds after you make, change or delete them
  (several changes in a row as one request), through the queue, so offline they wait for the next
  sync, also across a restart. Before, they waited for closing the book, sleep or the next open.
- A note edited in place, which KOReader changes without telling plugins, is now noticed (on the
  next page turn, and before close or sleep) and sent; before, it waited for the next open.
- A highlight made while a highlight sync was running is no longer marked as sent when that sync
  finishes.

## 0.3.0 (not published)

- Licence: AGPL-3.0-or-later (was GPL-3.0-or-later). The two files adapted from KOReader are
  AGPL-3.0-only, like KOReader. NOTICE lists every adapted part.
- Security: every https request now checks the server's certificate against KOReader's CA bundle
  (`data/ca-bundle.crt`) and that it names the server's host. Before, LuaSec's default accepted any
  certificate. Without the bundle, requests fail instead of going out unchecked.
- Security: the token is sent only to the server it was paired with.
- Security: replies are capped at 16 MB in memory, and a book download at twice its listed size
  or that plus 8 MB, whichever is larger (at most 200 MB, never into half of the 100 MB free-space
  reserve). JSON nested deeper than 64 levels is refused.
- Downloads: a name that is taken up to ` (99)` is skipped instead of overwriting a file; two
  books whose names differ only in case get different files (FAT is case-insensitive).
- A server address with user info (`http://10.0.0.1@evil.example`) is never treated as local.
- *What is sent to Graspium* describes exactly what the plugin sends.

## 0.2.0

- Books, reading position and highlights sync by default after pairing; the Graspium library
  downloads to the reader; the position is pulled as well as pushed; Wi-Fi is turned on briefly
  to send before sleep.

## 0.1.0

- Pairing with a one-time code, asking about a selection or the book, the story so far, save as
  note, sending a book Graspium does not have, highlight sync both ways.
