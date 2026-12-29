# Libstow

An offline library for Windows: download Wikipedia, dictionaries, medical and repair guides,
programming documentation and more, then read and search them without an internet connection.
Flutter UI + Rust core, reading ZIM files with [kiwix-tools](https://github.com/kiwix/kiwix-tools).

## Works with Findstow

[Findstow](https://github.com/EdwardSerfontein/findstow) searches your highlights, notes, bookmarks and books together with the other Stow apps, and opens a result here at the exact spot through a `libstow://` link. If Libstow is already open, it comes forward and shows the page, with the highlight or the words found.

## Works with the other Stow apps (new in 1.3)

- A link that leaves a book offers **Save to Sitestow**, or **Download with Reelstow** for a video.
- The reader's menu has **Find the selection in Findstow** and **Add to a project** (in [Homestow](https://github.com/EdwardSerfontein/homestow)).

## Features

**Get books**
- Browse and search the [Kiwix library](https://library.kiwix.org) (about 3,700 books in
  hundreds of languages), filtered by language and topic.
- A **starter shelf** of the most useful books to have offline: Best of Wikipedia, all of
  Wikipedia, Wiktionary, a medical encyclopedia, wikiHow, Wikivoyage, iFixit repair guides,
  Super User, Wikibooks, Python docs, freeCodeCamp, PhET simulations.
- Each book is offered in its sizes side by side: introductions only, no pictures, or with
  pictures; the free space on the library drive is shown.
- **Downloads that hold up**: they resume after a pause, a dropped connection or a restart;
  a slow mirror is swapped for another one from Kiwix's mirror list; every file is checked
  against the SHA-256 Kiwix publishes before it's used.
- **Updates**: once a day Libstow looks for newer versions of your books. Updating downloads
  the new version, moves bookmarks and history over, and removes the old file.
- **Add ZIM files** you already have (from Kiwix or anywhere else); they stay where they are.
  Double-click a `.zim` file in Explorer and it opens in Libstow (added to the library first).
- A **download speed limit** (Settings) leaves room for everything else on the connection; a
  full disk stops the download with a clear message, and the library warns when space runs low.

**Ask your library** (new in 1.1)
- Ask a question in your own words: Libstow finds the passages in your books that answer it,
  and a small AI running on your PC writes a short answer with numbered links to the pages it
  used, so you can check it. It says so when your books don't cover the question.
- **Ask about this page** in the reader: summarise it, explain it simply, or ask anything about it.
- Fully offline and private. A one-time download: llama.cpp (28 MB) and a Qwen3.5 model,
  Careful (2B, 1.3 GB, recommended) or Quick (0.8B, 834 MB), both checked against pinned
  SHA-256s. The AI is loaded only while you use it and unloads after 10 minutes.
- On a modest laptop (2-core CPU, 6 GB memory) an answer takes about half a minute.

**Read**
- A reader with back/forward, main page, random page, and links to the web opened in your
  browser.
- **Continue reading** (new in 1.2): the library starts with the page you were on in each of
  your last few books.
- **Highlights and notes** (new in 1.2): select text and press the highlighter (Ctrl+H) to keep
  it, with an optional note; with nothing selected the same button writes a note about the
  page. Highlights show on the page when you come back, and all of them are listed, searchable,
  under Highlights & notes.
- **Read aloud** (new in 1.2) from where you are on the page, with the paragraph being read
  marked and followed; five speeds. Uses the voices built into Windows, offline.
- **Search in a book** as you type (page titles), or press Enter for every page that mentions
  your words, with the matches highlighted.
- **Search all books at once** from the sidebar, with a filter for each book, your recent
  searches, and "Did you mean…?" when a misspelled search finds nothing (new in 1.2).
- **Bookmarks** (Ctrl+D) and **history**, both searchable.
- Find on page (Ctrl+F), dark pages (Wikipedia uses its own dark colours), larger or smaller
  text, print or save as PDF.

**Share on your Wi-Fi** (new in 1.2)
- One button lets phones, tablets and other computers on the same Wi-Fi read and search your
  books in their web browser: scan the QR code or type the address. No app or internet needed
  on the other device. Read-only, off until you turn it on, and it stops when Libstow closes.
  Windows may ask once whether kiwix-serve may use the network: choose Allow (private networks).

## Download

Windows 10/11 (x64): get `Libstow-windows-x64.zip` from the
[latest release](../../releases/latest), unzip it anywhere and run `libstow.exe`. On first
start Libstow downloads the reader (kiwix-tools 4.0.0, 18 MB) and checks it against a pinned
SHA-256.

## Where things are kept

- Books: `Downloads\Libstow` by default. Change it in Settings; an external drive works well
  for big books (all of Wikipedia with pictures is over 100 GB).
- App data (database, reader, AI models, icons): `%LOCALAPPDATA%\Libstow`. Set `LIBSTOW_HOME` to keep
  them in another folder (portable use, tests).

## Architecture

```
Flutter (lib/)                       Rust (rust/src/)
  main.dart                            api/app.rs      functions exposed to Dart
  src/app_state.dart  ── FRB ──►       api/types.rs    shared data types
  src/ui/*                             engine/
    library_page.dart                    catalog.rs    Kiwix OPDS catalog: search, languages, starter shelf
    catalog_page.dart                    library.rs    books (SQLite), download queue, checksums, mirrors,
    reader_page.dart  (WebView2)                       updates, bookmarks, history, library.xml
    search_page.dart                     server.rs     runs kiwix-serve on 127.0.0.1 for the reader
    saved_pages.dart                     share.rs      a second kiwix-serve for the home network, QR code
    highlights_page.dart                 search.rs     full-text search, title suggestions, "did you mean"
    share_dialog.dart
                                         tools.rs      downloads and verifies kiwix-tools
    ask_page.dart                        ask.rs        finds passages for a question, builds the prompt
                                         ai.rs         downloads and runs llama-server (llama.cpp)
```

Libstow writes the list of ready books to `library.xml` (OPDS format); `kiwix-serve` reads it,
reloads it when it changes, and serves pages, search and suggestions to the reader on a local
port. Nothing is reachable from other computers unless you turn on Share on your Wi-Fi, which
starts a second, separate kiwix-serve on your network address only while it's on.

Libstow runs once: opening a `.zim` file while it's open hands the file to the open window
(`windows/runner/main.cpp`, WM_COPYDATA, then a method channel to Dart).

## Build

Requirements: Flutter (stable), Rust (MSVC toolchain), Visual Studio 2022 Build Tools with
the "Desktop development with C++" workload, and the WebView2 runtime (part of Windows 11).

```powershell
cargo install flutter_rust_bridge_codegen   # once
flutter_rust_bridge_codegen generate        # after changing rust/src/api/*
flutter run -d windows                      # debug
flutter build windows --release             # build\windows\x64\runner\Release\
```

Rust unit tests: `cd rust; cargo test`.

Try the engine against the real Kiwix library in a throwaway folder (installs the reader,
searches the catalog, downloads two small books, searches them and checks for updates):

```powershell
$env:LIBSTOW_HOME = "$env:TEMP\libcheck"; cd rust; cargo run --release --example lib_check
```

Try "Ask your library" from the command line (downloads the AI on first use):

```powershell
cd rust; cargo run --release --example ask_check -- "When was Ray Charles born?"
```

Try "did you mean" against your library:

```powershell
cd rust; cargo run --release --example spell_check -- "raay charlse"
```

Install the build on this PC with Desktop and Start menu shortcuts, and `.zim` files opening
in Libstow (only for your user; a program already chosen for `.zim` keeps it, and Libstow is
added to Open with): `powershell -ExecutionPolicy Bypass -File scripts\install-windows.ps1`.

## Roadmap ideas

Download scheduling (only at night or on unmetered connections), tabs in the reader, export
highlights and bookmarks, follow-up questions in Ask, make your own ZIM books from websites.

## License

Libstow is free software under the [GNU General Public License v3.0](LICENSE).

It downloads and runs [kiwix-tools](https://github.com/kiwix/kiwix-tools) (GPL-3.0) from
download.kiwix.org, and for answers [llama.cpp](https://github.com/ggml-org/llama.cpp) (MIT)
with [Qwen3.5](https://huggingface.co/Qwen) models (Apache-2.0) from Hugging Face. Books come from the Kiwix library; each book keeps its publisher's license
(Wikipedia and its sister projects: CC BY-SA). Libstow is not affiliated with Kiwix or the
Wikimedia Foundation.
