# Graspium for KOReader (`graspium.koplugin`)

A [KOReader](https://koreader.rocks) plugin that connects your e-reader to
[Graspium](https://graspium.com), an intelligent reading companion. You need a Graspium account; the plugin
talks to Graspium's servers and does nothing without one.

After connecting once (a QR code you scan with your phone, a plugin download that arrives
connected, or a code you type), with nothing else to switch on:

- your Graspium books are downloaded to the reader, into a folder `Graspium`
- your reading position is sent to Graspium, and the reader moves to where you read in Graspium
  when that is further
- highlights sync both ways
- you can ask Graspium about selected text ("Explain this", "Ask a question…"), about the book, or
  for a recap up to your position ("The story so far"); your position is sent with every question
  as the spoiler boundary
- an answer about a selection can be saved as the note of a highlight
- a book Graspium does not have yet (EPUB, at most 30 MB) can be sent from the reader, only after
  you say yes
- while Graspium answers, the waiting strip shows the book's own small animation (the same one the
  Graspium app shows), once it is on the reader; until then a stepping dot

Version 0.7.0.

## Requirements and what is tested

- KOReader. Developed and checked against **KOReader v2026.07.1**; older versions are untested.
- On a real device so far: **one Kobo Clara BW on KOReader v2026.07.1**. Pairing, the book
  download and sending the reading position were seen working there on 2026-11-25.
- Everything else (highlight sync, asking, uploads, Wi-Fi before sleep, the position pull, other
  devices: Kindle, PocketBook, Android, desktop) is covered by the automated tests below but has
  **not been tried on a real device yet**. The [checklist](#checklist-for-a-real-device) lists what
  to try.
- The certificate check needs KOReader's CA bundle `data/ca-bundle.crt`, which KOReader ships
  in its own folder. It was not yet checked on a real device (0.3.0 to 0.4.0); if the file
  is missing, every request fails with "Could not reach Graspium" instead of going out unchecked.

## Install

Download `graspium.koplugin-<version>.zip` from the releases page, unzip it, and copy the folder
`graspium.koplugin` (the whole folder, with that name) into KOReader's `plugins` folder. Restart
KOReader.

| Reader | Where the `plugins` folder is |
|---|---|
| Kobo | `.adds/koreader/plugins/` on the reader's USB drive (the folder `.adds` is hidden) |
| Kindle | `koreader/plugins/` on the reader's USB drive |
| PocketBook | `applications/koreader/plugins/` on the reader's USB drive |
| Android | `koreader/plugins/` in the device storage |
| macOS / Linux desktop builds | `~/Library/Application Support/koreader/plugins/` (macOS), `~/.config/koreader/plugins/` (Linux AppImage) |

**Kobo from a Mac:** plug the Kobo in, tap *Connect* on its screen, then run `bash install-kobo.sh`
from a checkout of this repository. It copies the plugin's files to
`/Volumes/KOBOeReader/.adds/koreader/plugins/graspium.koplugin` (another volume:
`KOBO_VOLUME=/Volumes/NAME bash install-kobo.sh`). It refuses when the volume or KOReader's folder
is missing, replaces only the files of this plugin and deletes nothing; a file removed from the
plugin in a newer version stays on the reader until you delete it. Eject the Kobo, then restart
KOReader (top menu > the last tab > *Exit* > *Restart KOReader*).

After the restart, **Graspium** is in the top menu under the tools tab (the wrench icon). If it is
missing: tools > *More tools* > *Plugin management*, and check that Graspium is on.

## Connect the reader

Three ways, pick one:

- **Download it already connected.** In **graspium.com > Settings > KOReader** tap **Download plugin
  (already paired)** and install that zip as above. At its first start with Wi-Fi on, the plugin
  connects itself to your account and deletes the file `graspium_claim.json` that came in the zip.
  That file holds a one-time secret, valid 7 days, that works once: do not share the zip. Until it is
  used, Settings lists it under *Waiting for a reader*, where you can remove it.
- **Scan a QR code.** On the reader: tools > **Graspium** > **Connect to Graspium…**. The connect
  screen opens with a QR code, an address and a short code, and stays until the reader is connected
  or you press **Cancel**. Scan the QR code with a phone signed in to Graspium (or open the address
  shown and enter the code), check that the phone shows the same code, and tap **Connect this
  reader**. The reader connects within a few seconds. Approve only a reader you are holding: whoever
  holds the reader that shows a code gets into your library when you approve it. The code is valid
  10 minutes.
- **Type a code.** In Graspium tap **Show pairing code** (8 letters and digits, valid 10 minutes,
  usable once). On the reader's connect screen: **Type a code from Graspium instead**, type it, tap
  **Connect**.

The menu then shows *Connected as …*, your books start downloading, and the open book's position
and highlights sync. KOReader's own *Progress sync* and *OPDS catalog* are not needed.

The reader keeps a long-lived token. Graspium > Settings > KOReader lists every paired reader and
removes one. **Graspium > Disconnect** on the reader forgets the token and asks Graspium to revoke
it. Pairing with a different Graspium account later starts each book's highlight sync over for
that account; no highlight on the reader is deleted by the switch.

## What syncs, when, and how to turn it off

Everything below is on from the start; **Graspium > Settings** turns each part off. One lookup
stays on while the reader is connected: opening a book sends its fingerprint so the plugin knows
whether Graspium has that book (see [Privacy](#privacy-what-leaves-your-reader)).

| What | When | Setting (default) |
|---|---|---|
| Your Graspium books onto the reader | right after pairing, when the reader wakes up or Wi-Fi connects (at most every 10 minutes), and with *Sync now*. In batches of up to 10 books / 300 MB, one after the other until all are on the reader, planned so that at least 100 MB stay free | *Download my Graspium books automatically* (on), *Download folder* (`<KOReader home>/Graspium`) |
| Your position to Graspium | when you close the book, when the reader goes to sleep, and while you read (10 seconds after a page turn, once 20 pages or 5 minutes have passed) | *Sync reading position* (on) |
| Graspium's position to the reader | when you open a book, wake the reader or Wi-Fi connects: if you read further in Graspium since, the reader moves there and says "Moved to page N, where you read in Graspium"; KOReader's *Go back to previous location* returns. After waking, Wi-Fi needs a few seconds to come back: the plugin looks every 2 seconds for up to a minute and pulls as soon as the connection works. It never turns Wi-Fi on for this | *Sync reading position* (on), *Ask before jumping* (off) |
| Highlights, both ways | to Graspium: about 3 seconds after you make, change or delete a highlight or note (several changes in a row go as one), and on opening, closing, before sleep and *Sync now*. Offline they wait and go with the next sync, also after a restart. From Graspium: opening a book, *Sync now* | *Sync highlights automatically* (on) |
| Wi-Fi | when you close a book or the reader goes to sleep with Wi-Fi off and something to send: Wi-Fi on for at most 10 seconds, send, Wi-Fi off again. If it does not connect in time, it waits until you are online and does not try again for 30 minutes. Only on devices where KOReader can switch Wi-Fi itself (not Android) | *Turn Wi-Fi on to sync* (on) |
| A book Graspium does not have | the first time you open it, one question: **Send book**, **Not this book** (never asked again for that book), or **Always send books I open** | *Always send books I open* (off) |

- A book you delete in Graspium stays on the reader. The plugin never deletes a file.
- A downloaded book never overwrites a file: a name that is taken gets ` (2)`, ` (3)`, …
- When KOReader's own *Progress sync* is logged in and set to sync automatically, it carries the
  position and the plugin leaves positions alone (the status line says so).
- PDFs keep KOReader's own page, and PDF highlights are not synced in this version.
- Highlights made in Graspium are placed by finding their text in the book, up to 25 per sync (the
  rest follow with the next sync). Any whose text is not found are skipped and not searched again.
- A highlight deleted in Graspium is deleted on the reader, and the other way round. This applies
  to text highlights in EPUB and other reflowable books; bookmarks and PDF highlights are never
  touched.

## The Graspium menu

| Entry | What it does |
|---|---|
| *Connected as …* / *Connect to Graspium…* | your account, plan and questions left today / pairing |
| *Last sync 14:05 · 12 books · 40 highlights* | the status; tap for details (where the position syncs, the download folder, what waits to be sent) |
| *Ask about this book…*, *The story so far* | ask Graspium; with text selected: **Ask Graspium** > *Explain this* / *Ask a question…* in the highlight menu |
| *Sync now* | position, highlights and new books at once, with one summary |
| *Settings* | the switches above, *Server address…*, *What is sent to Graspium* |
| *Disconnect* | forget this reader's connection |

Requests run in the background, so the reader stays usable; a tap on the "please wait" message
cancels. An answer that takes longer than about two minutes is given up with a message.

## Privacy: what leaves your reader

The plugin talks to one host: the server address in Graspium > Settings, `https://graspium.com`
unless you changed it. Every request goes over **https**, the server's certificate is checked
against KOReader's CA bundle and must name that host, and redirects are not followed. Plain
`http://` is used only when you set a server address on your own machine or local network
(`localhost`, `*.localhost`, `*.local`, `[::1]`, `127.*`, `10.*`, `172.16-31.*`, `192.168.*`). Changing the
server address disconnects the reader, and the token is only ever sent to the server it was paired
with.

What is sent, and when:

| When | What |
|---|---|
| Pairing | the code you typed, the QR request's secret while it waits for your approval, or the one-time secret from a downloaded zip; the reader model (for example `Kobo_spaBW`) as device name and model, the plugin version; for a QR code also the UI language code (the approval page then opens in that language) |
| Every request | the token (header `X-Graspium-Token`) and KOReader's standard User-Agent (KOReader version, reader model, OS) |
| Opening any book (always, while connected) | the book's fingerprint, so the plugin knows whether Graspium has the book and where you are in it there |
| Opening, reading, closing a book (position sync on) | the book's fingerprint (KOReader's partial MD5 of the file, the same value KOReader's own progress sync uses) and your position: percent, page, page count, the position marker (xpointer) of the top of the screen; for a position sent later, how many seconds ago you were there |
| Asking | the fingerprint and position as above, the mode (explain / ask / recap), the selected text and/or your typed question, the UI language code |
| Opening a book, and after an answer (only when already online, at most once a day per book once it is there) | the book's fingerprint and the version of its wait animation the reader has, to get the book's animation |
| Highlight sync (on) | for every highlight in the open book: text, note, chapter, start and end position marker, page, colour, creation and change time (with your time zone offset), Graspium's id for highlights that came from Graspium, which highlights you deleted, and the time of the last sync |
| Sending a book (only after you agreed) | the unchanged EPUB file, its fingerprint, title, authors; while Graspium prepares it, the fingerprint, title, authors, file size and position |
| Downloading your books (on) | only the requests for the list and for each file |

Not sent: reading statistics, KOReader settings, other files, the contents of books you did not
agree to send.

Stored on the reader, in KOReader's settings folder (`settings/graspium.lua`): the token, the
server address, the per-book position state, the list of downloaded books and what waits to be
sent. The books' wait animations (a few small black-and-white pictures per book, and when they
were fetched) are in KOReader's `cache/graspium/wait/` folder; deleting it is safe. The per-book highlight sync state is stored in the book's own KOReader metadata. These files
are plain text: anyone with access to the reader's files (for example over USB) can read the
token. If you lose the reader, remove it in Graspium > Settings > KOReader.

What Graspium does with the data on its side is described in Graspium's privacy policy on
graspium.com.

## Troubleshooting

| Problem | What to do |
|---|---|
| No *Graspium* in the menu | The folder must be named exactly `graspium.koplugin` and contain `main.lua` and `_meta.lua` directly. Restart KOReader. Check *Plugin management*. |
| "That code did not work" | Codes are valid 10 minutes and once. Make a new one in Graspium > Settings > KOReader. |
| "This reader is no longer connected" | The token was removed in Graspium. Connect again with a new code. |
| "Could not reach Graspium" | Wi-Fi is off or has no internet, or the server's certificate could not be checked (see below). |
| Every request fails right after installing 0.4.0 | KOReader's CA bundle `data/ca-bundle.crt` (in the KOReader folder) may be missing on your device. `crash.log` then has a line `graspium: request failed: certificate bundle missing`. Please report it with your device and KOReader version. |
| "You have reached your Graspium limit" | Your plan's limit is used up; the message says which. |
| Books do not arrive | They download when the reader is online (on wake, or *Sync now*), 10 at a time, batch after batch. The status line says how many are on the reader; *Sync now* says how many are waiting and why (for example not enough free space). |
| The reader jumped to another page | You read further in Graspium. *Go back to previous location* returns; turn on *Ask before jumping* to be asked first. |
| The position does not sync | Check the status line: when KOReader's own *Progress sync* runs automatically, it carries the position instead. |
| Highlights from Graspium skipped | Their text was not found in this edition of the book. |

KOReader's log (`crash.log` in the KOReader folder) has lines starting with `graspium:` when
something failed in the background. They never contain the token.

## Checklist for a real device

What the automated tests cannot prove. Most uncertain first:

1. Certificate check: pair and sync on the device; `crash.log` has no `certificate` line.
2. Wi-Fi before sleep: Wi-Fi off, open a book, turn a few pages, press the power button. Within
   about 10 seconds *Connecting to Wi-Fi…* may show, then the reader sleeps, and Graspium shows the
   new page. With no known Wi-Fi nearby the reader still sleeps within about 15 seconds.
3. Wi-Fi on close: Wi-Fi off, close a book after turning pages: Wi-Fi comes on briefly and goes off
   again.
4. Position from Graspium: read further in Graspium, wake the reader with the book open: it moves
   there as soon as Wi-Fi is back (within a minute after waking); *Go back to previous location*
   returns.
5. A book Graspium does not have: the question on first open; *Not this book* is not asked again.
6. Select text > *Ask Graspium* > *Explain this*: the screen does not freeze, a tap cancels; *Save as
   note* keeps the answer.
7. Highlights both ways, including deleting on either side. A new highlight, a note edited in
   place and a deletion reach Graspium within a few seconds while the book stays open.
8. A large upload and download: free memory (tools > *More tools* > *System statistics*) does not
   grow by the size of the book.
9. A book with more than 1,000 pages: placing Graspium highlights does not freeze the reader.
10. With KOReader's *Progress sync* logged in and automatic: the reader is never moved twice.
11. The wait animation (0.6.0): ask twice about a book that has one in Graspium. The second wait
    shows the picture moving about every 0.6 s, without a flash of the whole strip and without grey
    ghosts left around it; with a keyboard or menu over the strip it stays still.

## Reporting a security issue

Please do not open a public issue. See [SECURITY.md](SECURITY.md).

## Development

```
bash tests/run.sh
```

Needs `luajit`, `node`, `curl`, `zip` and `md5` (or `md5sum`). It runs a LuaJIT syntax check of
every file and a check that every message has a German translation; unit tests of the pure modules
(requests and replies, the download plan, the position rules, the Wi-Fi helper, the wake loop, the certificate
name check, the size caps, the wait animation's checks, frame order and disk cache); the background-job loop with a simulated fork; every plugin flow
against the mock server `tests/mock/server.mjs` (listens on 127.0.0.1 only) with KOReader stubbed;
and the protocol check.

`tests/protocol-check.lua` runs the whole API against a server, one line per endpoint, with the
plugin's own request builders and reply parser. The token and the pairing code are never printed.

```
node tests/mock/server.mjs 8787 &
luajit tests/protocol-check.lua --base http://127.0.0.1:8787 --code K7M2Q9XA --stream --unpair
```

By default the bytes go through curl. `--transport luasocket` sends them through the plugin's own
transport `graspium_http.lua` on LuaSocket + LuaSec, the stack KOReader ships. To install both for
LuaJIT on a Mac:

```
brew install luarocks
luarocks --lua-version=5.1 --lua-dir=/opt/homebrew/opt/luajit --tree ~/.luajit-rocks install luasocket
luarocks --lua-version=5.1 --lua-dir=/opt/homebrew/opt/luajit --tree ~/.luajit-rocks install luasec OPENSSL_DIR=$(brew --prefix openssl@3)
export LUA_PATH="$HOME/.luajit-rocks/share/lua/5.1/?.lua;$HOME/.luajit-rocks/share/lua/5.1/?/init.lua;;"
export LUA_CPATH="$HOME/.luajit-rocks/lib/lua/5.1/?.so;;"
```

Outside KOReader, point the certificate check at a CA bundle by setting `Http.CA_FILE`.

| File | What it is |
|---|---|
| `graspium.koplugin/_meta.lua` | Plugin name, description and version for KOReader's plugin list |
| `graspium.koplugin/main.lua` | The plugin: menu, highlight-dialog entry, pairing, asking, save as note, book upload, highlight sync, position sync, library download, the queue of things to send, automatic sync |
| `graspium.koplugin/graspium_api.lua` | The API client without KOReader: builds every request, reads replies and errors, SSE, the streamed multipart upload |
| `graspium.koplugin/graspium_http.lua` | The network transport (LuaSocket/LuaSec with KOReader's timeouts, certificate and host name check, size caps; downloads streamed to `<file>.part` and renamed when complete) |
| `graspium.koplugin/graspium_pairing.lua` | Connecting without typing: the QR code request and its polling (approve, refuse, expire, slow down), the claim file of a downloaded zip |
| `graspium.koplugin/graspium_panel.lua` | The answer panel: half the screen, waiting state with a stepping indicator or the book's animation, the answer with bold and italics, errors; gestures outside it go to the book |
| `graspium.koplugin/graspium_waitanim.lua` | The book's wait animation: checks the server's frames (count, PNG, size), the per-book disk cache, the ping-pong frame order, when to ask again |
| `graspium.koplugin/graspium_rich.lua` | The answer as HTML without KOReader: the allowlist check of the server's `answer_html`, plain text as HTML, panel placement, the waiting line |
| `graspium.koplugin/graspium_bgjob.lua` | Runs a request in a background subprocess with progress, cancel and a deadline |
| `graspium.koplugin/graspium_library.lua` | Which Graspium books to download: already on the reader, file names, caps, free space |
| `graspium.koplugin/graspium_position.lua` | When to send the position and when to move to Graspium's |
| `graspium.koplugin/graspium_annotations.lua` | KOReader annotations to and from Graspium highlights |
| `graspium.koplugin/graspium_wifi.lua` | Wi-Fi on for one sync with a deadline and a backoff |
| `graspium.koplugin/graspium_retry.lua` | After wake: look for a working network every 2 s for up to 60 s, then catch up once |
| `graspium.koplugin/graspium_json.lua` | JSON: KOReader's `rapidjson` on the reader, a small pure-Lua codec elsewhere |
| `graspium.koplugin/graspium_l10n.lua` | Translations: German table, then KOReader's gettext |
| `install-kobo.sh` | Copies the plugin onto a Kobo mounted on a Mac |
| `tests/` | Test runner, unit, background-job and flow tests, the protocol check, the mock server |

KOReader runs LuaJIT (Lua 5.1 semantics). Plugin modules are named `graspium_*` because every
plugin shares one module namespace.

## Licence

Copyright (C) 2026 Graspium. Licensed under the **GNU Affero General Public License v3.0 or later**
(`AGPL-3.0-or-later`, see [LICENSE](LICENSE)), the same licence family as KOReader. Two files
adapted from KOReader are `AGPL-3.0-only`, as KOReader's own code; one function is adapted from
LuaSec (MIT). [NOTICE](NOTICE) lists every adapted part and its origin.
