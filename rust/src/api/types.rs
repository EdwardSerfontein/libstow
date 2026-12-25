//! Data shared with the Flutter side.

use serde::{Deserialize, Serialize};

/// A book offered in the Kiwix catalog (one size/flavour of a publication).
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct CatalogBook {
    /// The ZIM file's unique id (a UUID).
    pub id: String,
    /// Stable name of the publication, the same across versions (wikipedia_en_all).
    pub name: String,
    /// maxi (everything), nopic (no pictures), mini (introductions only) or "".
    pub flavour: String,
    pub title: String,
    pub summary: String,
    /// ISO 639-3 codes, comma separated (eng, fra,deu).
    pub language: String,
    pub category: String,
    pub tags: String,
    pub author: String,
    pub publisher: String,
    pub article_count: i64,
    pub media_count: i64,
    /// Download size in bytes.
    pub size: i64,
    /// Download address of the .zim file.
    pub url: String,
    /// Date of this version, YYYY-MM-DD.
    pub updated: String,
    /// Illustration address (or a data: URI).
    pub icon_url: String,
    pub pictures: bool,
    pub videos: bool,
    /// Can be searched word by word (has a full-text index).
    pub full_text: bool,
}

#[derive(Debug, Clone, Default)]
pub struct CatalogPage {
    pub total: i64,
    pub books: Vec<CatalogBook>,
}

#[derive(Debug, Clone, Default)]
pub struct CatalogLanguage {
    /// ISO 639-3 code.
    pub code: String,
    /// The language's own name (Deutsch, Français).
    pub name: String,
    pub count: i64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum BookState {
    #[default]
    Ready,
    Queued,
    Downloading,
    Paused,
    /// Verifying the download against the published checksum.
    Checking,
    Failed,
    /// The file was moved or deleted.
    Missing,
}

/// A book in the library: downloaded, downloading or added from disk.
#[derive(Debug, Clone, Default)]
pub struct Book {
    pub info: CatalogBook,
    pub state: BookState,
    /// Where the .zim file is (or will be).
    pub path: String,
    /// Picture shown for the book: a file on disk, or empty.
    pub icon_path: String,
    /// Added from a file on this PC rather than downloaded by Libstow.
    pub local: bool,
    pub downloaded: i64,
    /// Bytes per second while downloading.
    pub speed: i64,
    pub error: String,
    pub added_at: i64,
    pub last_opened: i64,
    /// A newer version in the catalog, if one was found.
    pub update: Option<CatalogBook>,
    /// The id of the older version this download replaces.
    pub replaces: String,
}

#[derive(Debug, Clone, Default)]
pub struct LibraryEvent {
    /// "books" (the list changed), "progress", "server" or "updates".
    pub kind: String,
    pub book_id: String,
    pub downloaded: i64,
    pub total: i64,
    pub speed: i64,
    pub message: String,
}

#[derive(Debug, Clone, Default)]
pub struct ToolProgress {
    /// "downloading", "installing", "done" or "error".
    pub stage: String,
    pub downloaded: i64,
    pub total: i64,
    pub message: String,
}

#[derive(Debug, Clone, Default)]
pub struct SearchHit {
    pub book_id: String,
    pub title: String,
    /// Address of the page inside the book.
    pub path: String,
    /// Text around the match; matched words are wrapped in [ ].
    pub snippet: String,
    pub word_count: i64,
}

#[derive(Debug, Clone, Default)]
pub struct SearchGroup {
    pub book_id: String,
    pub book_title: String,
    pub total: i64,
    pub hits: Vec<SearchHit>,
    /// Only titles were searched (the book has no full-text index).
    pub titles_only: bool,
    pub error: String,
}

#[derive(Debug, Clone, Default)]
pub struct Suggestion {
    pub book_id: String,
    pub book_title: String,
    pub title: String,
    pub path: String,
}

/// A page of a book: what the reader shows.
#[derive(Debug, Clone, Default)]
pub struct PageRef {
    pub book_id: String,
    pub path: String,
}

#[derive(Debug, Clone, Default)]
pub struct SavedPage {
    pub id: i64,
    pub book_id: String,
    pub book_title: String,
    pub path: String,
    pub title: String,
    pub at: i64,
}

#[derive(Debug, Clone, Default)]
pub struct AppSettings {
    /// Where new books are saved.
    pub library_dir: String,
    pub parallel_downloads: u32,
    /// Look for newer versions of books once a day.
    pub check_updates: bool,
    /// Show pages with dark colours.
    pub dark_pages: bool,
    /// Page zoom, 1.0 = 100 %.
    pub zoom: f64,
    /// Keep a history of pages read.
    pub keep_history: bool,
    /// Which AI model answers questions: "careful" or "quick".
    pub ai_model: String,
    /// Download speed limit for all downloads together, in bytes per second; 0 = no limit.
    pub speed_limit: i64,
}

#[derive(Debug, Clone, Default)]
pub struct DiskSpace {
    pub free: i64,
    pub total: i64,
}

/// A model the AI can use.
#[derive(Debug, Clone, Default)]
pub struct AiModel {
    pub key: String,
    pub name: String,
    pub description: String,
    /// Download size in bytes.
    pub size: i64,
    pub installed: bool,
}

#[derive(Debug, Clone, Default)]
pub struct AiStatus {
    /// The AI engine (llama.cpp) is downloaded.
    pub engine_installed: bool,
    pub engine_version: String,
    pub models: Vec<AiModel>,
    /// The chosen model's key.
    pub model: String,
    /// Ready to answer: engine and chosen model both downloaded.
    pub ready: bool,
    /// Memory in this PC, in bytes.
    pub memory: i64,
}

/// A passage the answer was written from.
#[derive(Debug, Clone, Default)]
pub struct AskSource {
    /// The number the answer cites it by: [1], [2]…
    pub number: u32,
    pub book_id: String,
    pub book_title: String,
    pub title: String,
    pub path: String,
    pub excerpt: String,
}

/// Progress of an answer.
#[derive(Debug, Clone, Default)]
pub struct AskEvent {
    /// "searching", "sources", "starting" (the AI is loading), "reading" (seconds = estimate),
    /// "writing" (the first words came; seconds = time taken to read), "text" (more of the
    /// answer), "done", "stopped" or "error".
    pub kind: String,
    pub text: String,
    pub sources: Vec<AskSource>,
    pub seconds: i64,
    pub message: String,
}

/// Text marked while reading, with an optional note. A note about a whole page has no text.
#[derive(Debug, Clone, Default)]
pub struct Highlight {
    pub id: i64,
    pub book_id: String,
    pub book_title: String,
    pub path: String,
    pub page_title: String,
    pub text: String,
    pub note: String,
    pub at: i64,
}

/// Sharing the library with phones and other computers on the home network.
#[derive(Debug, Clone, Default)]
pub struct ShareStatus {
    pub sharing: bool,
    /// The address to open on the other device (http://192.168.1.20:48180).
    pub url: String,
    /// QR code of the address: `qr_width` × `qr_width` modules, row by row, true = dark.
    pub qr: Vec<bool>,
    pub qr_width: u32,
    pub error: String,
}

/// What opening .zim files (from Explorer) did.
#[derive(Debug, Clone, Default)]
pub struct OpenedFiles {
    /// Books to show, added now or already in the library.
    pub book_ids: Vec<String>,
    pub problems: Vec<String>,
}
