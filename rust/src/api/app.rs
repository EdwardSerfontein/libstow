//! Functions callable from Dart. Each one is exposed by flutter_rust_bridge.

use std::path::Path;

use anyhow::{bail, Result};

use crate::api::types::*;
use crate::engine::{ai, ask, catalog, library, paths, search, server, share, tools};
use crate::frb_generated::StreamSink;

#[flutter_rust_bridge::frb(init)]
pub fn init_app() {
    flutter_rust_bridge::setup_default_user_utils();
}

/// Open the library and start the download queue. Call once at startup.
pub fn start() -> Result<AppSettings> {
    let lib = library::get()?;
    std::thread::spawn(|| {
        if let Ok(lib) = library::get() {
            // Give the window time to appear before using the network.
            std::thread::sleep(std::time::Duration::from_secs(8));
            lib.check_updates_if_due();
        }
    });
    Ok(lib.settings())
}

pub fn watch_library(sink: StreamSink<LibraryEvent>) -> Result<()> {
    library::get()?.set_emitter(Box::new(move |e| {
        let _ = sink.add(e);
    }));
    Ok(())
}

pub fn data_dir() -> String {
    paths::data_dir().to_string_lossy().to_string()
}

// ---------------------------------------------------------------- reader program

pub fn reader_installed() -> bool {
    tools::installed()
}

pub fn reader_version() -> String {
    tools::KIWIX_VERSION.to_string()
}

pub fn install_reader(sink: StreamSink<ToolProgress>) {
    std::thread::spawn(move || {
        let _ = tools::install(&|p| {
            let _ = sink.add(p);
        });
    });
}

/// The local address pages are served from, starting the reader if needed.
pub fn server_url() -> Result<String> {
    server::base_url()
}

// ---------------------------------------------------------------- catalog

pub fn catalog_search(
    query: String,
    language: String,
    category: String,
    start: u32,
    count: u32,
) -> Result<CatalogPage> {
    catalog::search(&query, &language, &category, start, count)
}

pub fn catalog_featured() -> Vec<CatalogBook> {
    catalog::featured()
}

pub fn catalog_languages() -> Result<Vec<CatalogLanguage>> {
    catalog::languages()
}

pub fn flavour_label(flavour: String) -> String {
    catalog::flavour_label(&flavour).to_string()
}

// ---------------------------------------------------------------- library

pub fn books() -> Result<Vec<Book>> {
    Ok(library::get()?.books())
}

pub fn download_book(book: CatalogBook) -> Result<()> {
    library::get()?.download(book)
}

pub fn pause_download(id: String) -> Result<()> {
    library::get()?.pause(&id);
    Ok(())
}

pub fn resume_download(id: String) -> Result<()> {
    library::get()?.resume(&id)
}

pub fn pause_all() -> Result<()> {
    library::get()?.pause_all();
    Ok(())
}

pub fn resume_all() -> Result<()> {
    library::get()?.resume_all();
    Ok(())
}

/// Remove a book (and cancel its download). `delete_file` also deletes the .zim file.
pub fn remove_book(id: String, delete_file: bool) -> Result<()> {
    library::get()?.remove(&id, delete_file)
}

/// Pick .zim files with the Windows file dialog and add them. Returns problems, if any.
pub fn add_book_files() -> Result<Vec<String>> {
    let Some(files) = rfd::FileDialog::new()
        .set_title("Add books (ZIM files)")
        .add_filter("ZIM books", &["zim"])
        .pick_files()
    else {
        return Ok(vec![]);
    };
    let files: Vec<String> = files
        .into_iter()
        .map(|f| f.to_string_lossy().to_string())
        .collect();
    add_book_paths(files)
}

pub fn add_book_paths(paths: Vec<String>) -> Result<Vec<String>> {
    if !tools::installed() {
        bail!("The reader isn't installed yet.");
    }
    Ok(library::get()?.add_files(&paths))
}

/// Open .zim files given on the command line or from Explorer: new ones are added.
pub fn open_book_files(paths: Vec<String>) -> Result<OpenedFiles> {
    if !tools::installed() {
        bail!("The reader isn't installed yet.");
    }
    Ok(library::get()?.open_files(&paths))
}

pub fn check_updates() -> Result<u32> {
    Ok(library::get()?.check_updates()? as u32)
}

pub fn update_book(id: String) -> Result<()> {
    library::get()?.update(&id)
}

/// Re-check which book files exist (after the user moves files back).
pub fn refresh_library() -> Result<()> {
    let lib = library::get()?;
    lib.mark_missing();
    lib.write_library_xml()
}

// ---------------------------------------------------------------- reading

/// The address of a page of a book; an empty path opens the book's main page.
pub fn page_url(book_id: String, path: String) -> Result<String> {
    let base = server::base_url()?;
    let content = server::content_name(&book_id)?;
    library::get()?.touch(&book_id);
    Ok(format!("{base}/content/{content}/{}", path.trim_start_matches('/')))
}

/// The address of a random page of a book.
pub fn random_url(book_id: String) -> Result<String> {
    let base = server::base_url()?;
    let content = server::content_name(&book_id)?;
    Ok(format!("{base}/random?content={content}"))
}

/// Which book and page an address shows, if it's one of Libstow's.
pub fn locate(url: String) -> Option<PageRef> {
    let port = server::port()?;
    let prefix = format!("http://127.0.0.1:{port}/content/");
    let rest = url.strip_prefix(&prefix)?;
    let rest = rest.split('#').next().unwrap_or(rest);
    let (content, path) = match rest.find('/') {
        Some(i) => (&rest[..i], &rest[i + 1..]),
        None => (rest, ""),
    };
    let book_id = server::book_for_content(content)?;
    Some(PageRef {
        book_id,
        path: path.to_string(),
    })
}

/// Search every ready book (or the ones listed) for words; `per_book` results each.
pub fn search_books(query: String, book_ids: Vec<String>, per_book: u32) -> Result<Vec<SearchGroup>> {
    let q = query.trim().to_string();
    if q.is_empty() {
        return Ok(vec![]);
    }
    let books: Vec<Book> = library::get()?
        .books()
        .into_iter()
        .filter(|b| b.state == BookState::Ready)
        .filter(|b| book_ids.is_empty() || book_ids.contains(&b.info.id))
        .collect();
    server::base_url()?;
    let handles: Vec<_> = books
        .into_iter()
        .map(|b| {
            let q = q.clone();
            std::thread::spawn(move || search::search_book(&b.info.id, &b.info.title, &q, 0, per_book))
        })
        .collect();
    let mut groups: Vec<SearchGroup> = handles
        .into_iter()
        .filter_map(|h| h.join().ok())
        .filter(|g| g.total > 0 || !g.error.is_empty())
        .collect();
    groups.sort_by(|a, b| b.total.cmp(&a.total));
    Ok(groups)
}

/// More results from one book.
pub fn search_book(book_id: String, query: String, start: u32, count: u32) -> Result<SearchGroup> {
    let title = library::get()?
        .book(&book_id)
        .map(|b| b.info.title)
        .unwrap_or_default();
    server::base_url()?;
    Ok(search::search_book(&book_id, &title, query.trim(), start, count))
}

/// Page titles matching what's typed, in one book or (empty id) in every ready book.
pub fn suggest(book_id: String, term: String, count: u32) -> Result<Vec<Suggestion>> {
    let term = term.trim().to_string();
    if term.is_empty() {
        return Ok(vec![]);
    }
    let books: Vec<Book> = library::get()?
        .books()
        .into_iter()
        .filter(|b| b.state == BookState::Ready)
        .filter(|b| book_id.is_empty() || b.info.id == book_id)
        .collect();
    server::base_url()?;
    let per = if books.len() > 1 { (count / 2).max(3) } else { count };
    let handles: Vec<_> = books
        .into_iter()
        .map(|b| {
            let term = term.clone();
            std::thread::spawn(move || {
                search::suggest(&b.info.id, &b.info.title, &term, per).unwrap_or_default()
            })
        })
        .collect();
    let mut out: Vec<Suggestion> = handles
        .into_iter()
        .filter_map(|h| h.join().ok())
        .flatten()
        .collect();
    // Exact and starts-with matches first.
    let t = term.to_lowercase();
    out.sort_by_key(|s| {
        let title = s.title.to_lowercase();
        if title == t {
            0
        } else if title.starts_with(&t) {
            1
        } else {
            2
        }
    });
    out.truncate(count as usize);
    Ok(out)
}

/// A corrected spelling of a search that found nothing, or "".
pub fn did_you_mean(query: String) -> Result<String> {
    let ids: Vec<String> = library::get()?
        .books()
        .into_iter()
        .filter(|b| b.state == BookState::Ready)
        .map(|b| b.info.id)
        .collect();
    server::base_url()?;
    Ok(search::did_you_mean(&ids, query.trim()))
}

pub fn recent_searches() -> Result<Vec<String>> {
    Ok(library::get()?.recent_searches())
}

pub fn add_recent_search(query: String) -> Result<()> {
    library::get()?.add_recent_search(&query);
    Ok(())
}

pub fn clear_recent_searches() -> Result<()> {
    library::get()?.clear_recent_searches();
    Ok(())
}

pub fn record_visit(book_id: String, path: String, title: String) -> Result<()> {
    library::get()?.record_visit(&book_id, &path, &title);
    Ok(())
}

pub fn history(limit: u32) -> Result<Vec<SavedPage>> {
    Ok(library::get()?.history(limit))
}

pub fn clear_history() -> Result<()> {
    library::get()?.clear_history()
}

pub fn remove_history_entry(id: i64) -> Result<()> {
    library::get()?.remove_history_entry(id)
}

pub fn bookmarks() -> Result<Vec<SavedPage>> {
    Ok(library::get()?.bookmarks())
}

pub fn add_bookmark(book_id: String, path: String, title: String) -> Result<()> {
    library::get()?.add_bookmark(&book_id, &path, &title)
}

pub fn remove_bookmark(book_id: String, path: String) -> Result<()> {
    library::get()?.remove_bookmark(&book_id, &path)
}

pub fn is_bookmarked(book_id: String, path: String) -> Result<bool> {
    Ok(library::get()?.is_bookmarked(&book_id, &path))
}

// ---------------------------------------------------------------- highlights and notes

/// Save marked text (or, with no text, a note about the page). Returns its id.
pub fn add_highlight(
    book_id: String,
    path: String,
    page_title: String,
    text: String,
    note: String,
) -> Result<i64> {
    library::get()?.add_highlight(&book_id, &path, &page_title, &text, &note)
}

pub fn set_highlight_note(id: i64, note: String) -> Result<()> {
    library::get()?.set_highlight_note(id, &note)
}

pub fn remove_highlight(id: i64) -> Result<()> {
    library::get()?.remove_highlight(id)
}

pub fn highlights() -> Result<Vec<Highlight>> {
    Ok(library::get()?.highlights(None))
}

pub fn page_highlights(book_id: String, path: String) -> Result<Vec<Highlight>> {
    Ok(library::get()?.highlights(Some((&book_id, &path))))
}

// ---------------------------------------------------------------- sharing on the home network

pub fn start_sharing() -> Result<ShareStatus> {
    share::start()
}

pub fn stop_sharing() {
    share::stop();
}

pub fn sharing_status() -> ShareStatus {
    share::status()
}

// ---------------------------------------------------------------- settings, system

pub fn settings() -> Result<AppSettings> {
    Ok(library::get()?.settings())
}

pub fn save_settings(settings: AppSettings) -> Result<()> {
    library::get()?.save_settings(&settings)
}

pub fn choose_folder(current: String) -> Option<String> {
    let mut dialog = rfd::FileDialog::new().set_title("Choose where new books are saved");
    if Path::new(&current).is_dir() {
        dialog = dialog.set_directory(&current);
    }
    dialog.pick_folder().map(|p| p.to_string_lossy().to_string())
}

pub fn disk_space(path: String) -> DiskSpace {
    library::disk_space(Path::new(&path))
}

/// Open a web address in the default browser.
pub fn open_external(url: String) -> Result<()> {
    if !(url.starts_with("http://") || url.starts_with("https://") || url.starts_with("mailto:")) {
        bail!("Only web addresses can be opened.");
    }
    paths::hidden_command("rundll32")
        .args(["url.dll,FileProtocolHandler", &url])
        .spawn()?;
    Ok(())
}

/// Show a file in Explorer.
pub fn show_in_folder(path: String) -> Result<()> {
    let p = Path::new(&path);
    if p.exists() {
        std::process::Command::new("explorer")
            .arg(format!("/select,{}", p.display()))
            .spawn()?;
    } else if let Some(dir) = p.parent().filter(|d| d.exists()) {
        std::process::Command::new("explorer").arg(dir).spawn()?;
    }
    Ok(())
}

// ---------------------------------------------------------------- ask your library

pub fn ai_status() -> Result<AiStatus> {
    let model = library::get()?.settings().ai_model;
    Ok(AiStatus {
        engine_installed: ai::engine_installed(),
        engine_version: ai::LLAMA_VERSION.to_string(),
        models: ai::models(),
        ready: ai::engine_installed() && ai::model_installed(&model),
        model,
        memory: total_memory(),
    })
}

/// Download the AI engine and a model, and make that model the one used.
pub fn install_ai(model: String, sink: StreamSink<ToolProgress>) -> Result<()> {
    let lib = library::get()?;
    let mut s = lib.settings();
    s.ai_model = ai::spec(&model).key.to_string();
    lib.save_settings(&s)?;
    std::thread::spawn(move || {
        let _ = ai::install(&model, &|p| {
            let _ = sink.add(p);
        });
    });
    Ok(())
}

pub fn remove_ai_model(model: String) -> Result<()> {
    ai::remove_model(&model)
}

/// Answer a question from the books (all ready ones, or `book_ids`), or from one page
/// when `page_book_id` is given. Events stream to `sink`; a new question stops the last.
pub fn ask_library(
    question: String,
    book_ids: Vec<String>,
    page_book_id: String,
    page_path: String,
    sink: StreamSink<AskEvent>,
) {
    std::thread::spawn(move || {
        ask::ask(&question, &book_ids, &page_book_id, &page_path, &|e| {
            let _ = sink.add(e);
        });
    });
}

/// Start the AI in the background (when the Ask page opens).
pub fn warm_up_ai() -> Result<()> {
    ai::warm_up(&library::get()?.settings().ai_model);
    Ok(())
}

pub fn stop_answer() {
    ask::cancel();
}

#[cfg(windows)]
fn total_memory() -> i64 {
    use windows_sys::Win32::System::SystemInformation::{GlobalMemoryStatusEx, MEMORYSTATUSEX};
    unsafe {
        let mut m: MEMORYSTATUSEX = std::mem::zeroed();
        m.dwLength = std::mem::size_of::<MEMORYSTATUSEX>() as u32;
        if GlobalMemoryStatusEx(&mut m) != 0 {
            m.ullTotalPhys as i64
        } else {
            0
        }
    }
}

#[cfg(not(windows))]
fn total_memory() -> i64 {
    0
}
