# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

This is a KOReader plugin (Lua) that syncs book highlights and reading sessions to a Crossbill server. The plugin is installed by copying the `crossbill.koplugin` directory to KOReader's plugins folder.

## Development

**Testing on device**: Use the Makefile with a `.env` file containing the path to your device's KOReader plugins folder (`KOREADER_PLUGINS_PATH`): `make install` (production), `make install-test` (test version), `make install-all` (both). These wrap `scripts/copy_to_pocketbook.sh`, which builds the test plugin as a copy of the production one with a different `name` in `_meta.lua`, so both versions can run side by side. Everything the plugin keys itself by follows from that name through `modules/plugin_identity.lua` -- the settings key, the four database filenames, the menu key, the three dispatcher action ids, the three events and the labels a reader sees -- so a new key or database needs nothing added to the script. The derivations are pinned as literals in `spec/plugin_identity_spec.lua`, because for the name "Crossbill" every one of them has to stay byte-identical to what is already on readers' devices.

Two things cannot be derived and the script still does them by hand: the `modules/` directory and the copy of `_meta` the plugin requires are renamed, and everything that requires them rewritten to match. Lua caches a module by name, so a name both copies use means whichever plugin KOReader loads first answers for both, and the production plugin reports the test build's name and version as its own. Two guards run before anything is installed: one refuses a test build that still requires a name the production plugin uses, the other evaluates the built plugin's identity module and refuses a build that still derives the production namespace -- which is what catches an `_meta.lua` edit the rename no longer matches.

**Linting and formatting**: `make lint` runs luacheck (config in `.luacheckrc`), `make format` runs StyLua (config in `.stylua.toml`).

**Unit tests**: `make test` runs busted over `spec/` (config in `.busted`). Specs are named `<module>_spec.lua` and target Lua 5.1, matching the LuaJIT KOReader runs plugins on. Because the plugin's modules `require` KOReader internals that do not exist outside the reader, `spec/support/koreader/` holds thin stand-ins (`logger`, `docsettings`, `ffi/sha2`, `ffi/util`, `ffi/archiver`, `device`, `random`, `json`, `gettext`, the `ui/*` widgets, and — for `main.lua` — `dispatcher`, `datastorage` and the `lua-ljsqlite3` binding). `libs/libkoreader-lfs` hands over the real LuaFileSystem rather than a fake, and the `ffi/util` stand-in does real path and directory work, so the installer's staging and swap are tested against real directories — a swap with its arguments the wrong way round passes a mock and destroys a reader's plugin that `.busted` puts on `package.path` — so plugin sources never need test-only branches. `G_reader_settings` is a global rather than a module; `spec/support/global_settings_fake.lua` installs and restores it around a test. The SQLite binding is deliberately not stubbed into a working database: the modules over a store take it as a dependency, so `spec/support/fake_session_store.lua`, `spec/support/fake_snapshot_store.lua` and `spec/support/fake_flashcard_store.lua` stand in for the real one, and `SessionTracker` and `FlashcardService` take their clock the same way so a spec can move it past a gap. When one test needs different behaviour, prefer busted's `stub`/`spy` over growing a stub module.

`make check` runs lint, the formatting check and the tests. Keep `make check` green.

**Releases and the version**: never edit `version` in `crossbill.koplugin/_meta.lua`. The Release workflow owns it (`workflow_dispatch`, pick patch/minor/major): it bumps the line, commits it to main, tags it and publishes the plugin zip. CI fails any pull request whose `_meta.lua` evaluates to a different version than the one at its merge base (`scripts/check_version_unchanged.sh`, which compares the value rather than the text). Every request carries the version as `X-Crossbill-Client: koreader-plugin/<version>`, and the server refuses versions it no longer supports. `_meta.lua` also owns the project URL as `homepage`; the About menu item and the too-old-plugin message both read it from there, so never write that address out a second time. It owns `update_check_url` in the same way: `modules/update/check.lua` asks that address for the newest published release, so pointing the check at a different service is an edit to that one line. The Release workflow also signs the zip with the Ed25519 key in the `CROSSBILL_SIGNING_KEY` secret, publishes the detached signature as `crossbill.koplugin.zip.sig`, and fails if that signature matches no key in `crossbill.koplugin/modules/update/keys.lua` — so a release nobody could install never ships. Generate or rotate the key with `scripts/setup_signing_key.sh`.

**Updating the plugin from the device**: `modules/update/` holds the whole story — `check.lua` asks GitHub what the newest release is, `installer.lua` downloads and swaps it in, `signature.lua` verifies it, and `keys.lua` lists the public keys a release may be signed with. Nothing is installed that is not signed by one of those keys, and every way of being unable to check that refuses just as firmly; the reader is told to install by hand instead. `signature.lua` is the only `ffi.cdef` in the plugin, deliberately, so the rest stays testable — busted runs plain Lua 5.1, where `require("ffi")` fails and the module takes its fail-closed path.

The installer stages the new version as a sibling of the plugin directory and swaps it in with two renames, rather than writing over the plugin in place: a staging directory that fails halfway is thrown away, where a half-overwritten plugin would load and misbehave. It refuses when the archive's top-level directory does not match the plugin directory's name, which is what keeps the side-by-side test build from installing the production plugin over itself.

**No build step required** - Lua files are loaded directly by KOReader.

## Architecture

The plugin follows a modular architecture with dependency injection. The
modules are grouped below by the flow they belong to rather than by the order
`main.lua` happens to build them: the push, the pull, the digest, the
flashcard review, the updater, and the pieces every flow leans on.

```
main.lua (CrossbillSync) - KOReader event handlers, the menu, and the wiring of everything below

The push -- highlights and sessions out
    ├── BookMetadata       - Title, author and page count off the document
    ├── HighlightExtractor - Highlights from ReaderAnnotation's memory, or the sidecar on disk
    ├── SessionTracker     - Decides what a reading session is and records its Page Views
    ├── SessionStore       - Finished sessions and their Page Views as rows, and the queries the sync needs
    ├── SyncService        - Orders the sync: the book, the push, the pull, sessions, flashcards, digests
    ├── ApiClient          - Every server call, answering `code, data, error`
    └── Auth               - Login, refresh and token caching

The pull -- the server's highlights back, and the ledger that makes it safe
    ├── HighlightImporter      - Rebuilds the book's highlights from the server's copy
    ├── HighlightSnapshot      - Per book, the server highlights this file last applied
    ├── HighlightSnapshotStore - Those rows in SQLite: the schema and the queries
    └── NoteEdits              - Stamps notes edited since the last sync, which KOReader does not

The chapter digest
    ├── DigestService - Fetches, caches and matches the current chapter to a digest
    ├── DigestCache   - Digests in SQLite, so a chapter can be read offline
    ├── DigestFormat  - A digest item as title, HTML and plain text; no widgets
    ├── TitleMatch    - How a chapter title is normalized before it is compared
    └── DigestViewer  - The scrollable HTML dialog that shows one; no spec, by design

The flashcard review -- due cards at the start of a session, ratings back
    ├── FlashcardService - Uploads the review queue, caches a book's cards, decides what is due and when to open
    ├── FlashcardStore   - Cards with each rating's interval, each book's fetch time and review switch, the review queue and the last automatic open, in SQLite
    ├── FlashcardOutcome - The four ratings, in button order, and the suspend
    ├── FlashcardFormat  - The popup's title, a card as HTML, button labels and intervals; no widgets
    └── FlashcardViewer  - The review popup, one card at a time; no spec, by design

update/ -- checking for, verifying and installing a newer plugin
    ├── check.lua     - Asks the release service what the newest version is
    ├── installer.lua - Downloads, verifies and swaps in a new version
    ├── signature.lua - Ed25519 verification, the only FFI in the plugin
    └── keys.lua      - Public keys a release may be signed with

Shared by all of them
    ├── Settings        - Configuration persistence via KOReader's G_reader_settings
    ├── Network         - HTTP/HTTPS requests and the WiFi lifecycle
    ├── Log             - A logger bound to one module's name; the only caller of `logger`
    ├── PluginIdentity  - Every string the plugin keys itself by, derived from its name
    ├── DocumentSupport - Whether the open document is an EPUB, and so the plugin's business
    ├── DeviceIdentity  - A stable id for this device, shared by sessions and highlights
    ├── BookIdentity    - The client book id and file hash, the only copy of either formula
    ├── HtmlText        - Escapes plain text for the HTML the popups render
    ├── JsonValue       - A nullable response field as a string or nil
    ├── Iso8601         - ISO 8601 timestamps to and from Unix time in UTC: parsed by arithmetic, written with `os.date("!...")`
    ├── UpgradeRequired - Typed error: the server refuses this plugin version
    ├── AuthFailed      - Typed error: credentials the server would not accept
    ├── SqliteStore     - One database file: WAL, schema, migrations, statements
    └── UI              - KOReader dialogs and menu building
```

**Key patterns:**

- `main.lua` is the entry point, extending KOReader's `WidgetContainer`
- All modules use constructor injection: `Module:new(dependencies)`
- Nothing but `modules/log.lua` requires `logger` directly. A module takes its logger from `modules/log.lua` -- `local log = Log.forModule("SyncService")` -- and calls `log.dbg`, `log.info`, `log.warn` or `log.err` with the message alone. The prefix is built there as `<display name> <ModuleName>:` (so `Crossbill SyncService:`, and `Crossbill Test SyncService:` in the side-by-side test build), which is why a log prefix is never written out as a literal
- API methods return `code, data, error`; success is `code == 200`, and a `code` of nil means nothing answered at all. The data is whatever the server sent, nil when it sent nothing, and a caller that needs a body checks for one. A 200 whose body would not decode is no usable answer either, so it comes back with a nil code and a message saying which call it was
- A failure a caller acts on rather than merely reports travels as a typed error, never as prose to match on: `modules/upgrade_required.lua` for the server refusing this plugin version, `modules/auth_failed.lua` for credentials the server would not accept. Both carry `__tostring` and `__concat`, so a path that logs or appends the error still works. A plain network error stays a plain string.
- Every ApiClient call goes out through `_authorizedGet`, `_authorizedPost` or `_authorizedMultipart`, so a public method is a payload builder and one call. The two posts judge the answer in `_authorizedSend`, and all three share `_sendAuthorized`, which fetches the token and, when the server answers 401, forgets the stored tokens and sends the request once more: a token revoked before its recorded expiry would otherwise fail every call until that expiry passed. `Settings:getApiUrl()` owns the `/api/v1` prefix, so neither ApiClient nor Auth writes it out. The server's 426 refusal is raised as an `UpgradeRequired` error from the three wrappers those helpers send through, caught once in `SyncService:syncBook` and once in `DigestService:getForCurrentChapter`, so no call site has to check for it. `FlashcardService:refreshIfOnline` swallows it with everything else: its refresh at book open is silent, and the next sync tells the reader.
- Network module handles WiFi lifecycle (enable before sync, disable after if we enabled it)
- The SQLite-backed stores -- `session_store`, `digest_cache`,
  `highlight_snapshot_store`, `flashcard_store` -- are each a schema and its queries over a
  `SqliteStore`, which owns the connection, WAL mode, migrations, the
  not-open guard and the logging of anything that fails. Nothing there raises:
  every caller is a KOReader event handler. A bind list that can hold a nil is
  built with `SqliteStore.binds`, because `#` stops at the first one.
- `SessionTracker`, `HighlightSnapshot` and `FlashcardService` take their store
  as a dependency, so their specs run against an in-memory fake rather than the
  reader's SQLite binding
- KOReader's JSON decodes `null` to a sentinel that is not `nil`, and binding
  one in SQLite raises and rolls the transaction back, so every nullable field
  of a response passes a type check before it is bound or used as a string --
  `JsonValue.asText` for a text field
- A highlight crosses the wire in the server's field names and lives on the
  device in KOReader's: `HighlightExtractor` turns an annotation into a Push
  item (`drawer` -> `drawing_style`, `note` -> `highlight_note`,
  `datetime_updated` -> `ereader_updated_at`) and `HighlightImporter` turns a
  pulled item back. The SQLite stores keep their own column names

**Data flow:**

A sync is one ordered walk through `SyncService:syncBook`, and it is both a
push and a pull:

1. `BookMetadata` extracts title, author and page count from the document, and
   `BookIdentity` hashes title and author into the client book id the server knows the book by,
   which travels as `ereader_book_id`
2. `SyncService` asks the server for that book and, when it is new, uploads the
   EPUB in one call that creates it; a book the server already has is not sent
3. `NoteEdits` stamps the notes edited since the last sync, then
   `HighlightExtractor` reads the annotations from memory (preferred) or disk,
   and the push carries them together with what `HighlightSnapshot` says was
   deleted on this device
4. The server's copy comes back: `HighlightImporter` rebuilds the book's
   highlights from it, and `HighlightSnapshot` records what was placed, so the
   next sync can tell a deletion from a highlight that was never here
5. `SessionTracker` decides what a session is and records a Page View for each
   screen shown in page mode, keeping no session without one, which the server
   refuses; `SessionStore` keeps them in SQLite
   (`crossbill_sessions.sqlite3`) and the same sync uploads them. A session
   and its Page Views are written in one transaction, because the server
   ignores the Page Views of a session it already has. Synced sessions and
   their Page Views are never deleted from the device
6. `FlashcardService` uploads the ratings and suspends queued on the device,
   from every book and in chunks of 1000, then replaces this book's cached
   flashcards in `FlashcardStore` (`crossbill_flashcards.sqlite3`), each with
   its four rating intervals in seconds, measured from the server's fetch time
   so the device clock does not skew them. An uploaded
   entry keeps hiding its card until that replacement deletes it, since only
   the server can reschedule a card; a pending entry is never deleted by it
7. `DigestService` refreshes the book's chapter digests into `DigestCache`,
   which is what the digest menu item and gesture read from -- including offline

Steps 4, 6 and 7 are best-effort: they are run through `SyncService:_bookkeeping`
and a failure is logged rather than failing the sync. Only the server's refusal
to serve this plugin version travels out of them.

**The flashcard review:**

At book open, `FlashcardService` uploads the queue and refreshes the book the
same way, but only when the device is already online and, by the device clock,
the book was neither fetched (by a sync or an earlier book open) nor reviewed by
itself in the last 8 hours; a clock set back before either time holds nothing
off. It never turns Wi-Fi on, and any failure leaves the cache. It runs on the
UI thread, so its requests get the service's short `REFRESH_BLOCK_TIMEOUT` and
`REFRESH_TOTAL_TIMEOUT` rather than the sync's `Network` defaults. A sync is
never held off: it always uploads and fetches. The review then opens by itself,
a tick after the page paints, at book open or on waking from sleep, when the
book's `review_at_session_start` is on, a card is new or due by the device
clock, and no review opened by itself for that book in the last 8 hours. On
PocketBook, KOReader may send no Resume after the device's own sleep
(`frontend/device/pocketbook/device.lua` at v2026.07.1 emits Resume only for
EVT_FOREGROUND or EVT_SHOW after EVT_HIDE or EVT_BACKGROUND), so there the
review may open by itself only at book open. The "Review flashcards" menu entry
and gesture open the same popup on demand, whatever the switch says, and do not
start the 8 hours. Each rating or suspend is queued in SQLite the moment it is
pressed, with the device time as UTC ISO 8601; the committed write is durable in
the write-ahead log, so the store is checkpointed once, when the popup closes,
rather than after every tap.

**Book identification:**

`modules/book_identity.lua` owns both hashes, and is the only place either
formula is written:

- `client_book_id`: MD5 hash of "title|author" - used for server-side deduplication, sent to the server as `ereader_book_id`
- `book_file_hash`: MD5 hash of file path - used for local session tracking

They live together because the snapshot ledger decides whose highlights it is
looking at by comparing the file hash SyncService computed against the one
SessionTracker stored, so a second copy of either formula that drifts breaks
that silently. BookMetadata, SyncService and SessionTracker all call this
module rather than hashing anything themselves.

## KOReader Integration Points

- Event handlers: `onReaderReady`, `onPageUpdate`, `onSuspend`, `onResume`, `onBookMetadataChanged`, `onCloseDocument`, `onExit`
- Menu registration: `addToMainMenu` via `self.ui.menu:registerToMainMenu(self)`
- Settings storage: `G_reader_settings` global
- Document access: `self.ui.document`, `self.ui.annotation`, `self.ui.toc`
