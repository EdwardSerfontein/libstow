//! The library: books on this PC, their downloads and updates, bookmarks and history.
//! Kept in libstow.db; ready books are also listed in library.xml for kiwix-serve.

use std::collections::HashMap;
use std::fs::{File, OpenOptions};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU8, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::time::{Duration, Instant};

use anyhow::{bail, Context, Result};
use base64::Engine as _;
use rusqlite::{params, Connection, OptionalExtension};
use sha2::{Digest, Sha256};

use crate::api::types::*;
use crate::engine::{catalog, paths, server, tools};

type Emitter = Box<dyn Fn(LibraryEvent) + Send + Sync>;

const RUN: u8 = 0;
const PAUSE: u8 = 1;
const CANCEL: u8 = 2;

pub struct Library {
    conn: Mutex<Connection>,
    emitter: Mutex<Option<Emitter>>,
    running: Mutex<HashMap<String, Arc<AtomicU8>>>,
    progress: Mutex<HashMap<String, (i64, i64)>>,
    wake: (Mutex<bool>, Condvar),
}

static LIBRARY: OnceLock<Library> = OnceLock::new();
static INIT: Mutex<()> = Mutex::new(());

pub fn get() -> Result<&'static Library> {
    if let Some(l) = LIBRARY.get() {
        return Ok(l);
    }
    let _guard = INIT.lock().unwrap();
    if let Some(l) = LIBRARY.get() {
        return Ok(l);
    }
    let lib = Library::open(&paths::data_dir().join("libstow.db"))?;
    let _ = LIBRARY.set(lib);
    let lib = LIBRARY.get().unwrap();
    lib.after_open();
    Ok(lib)
}

const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS books(
    id TEXT PRIMARY KEY,
    info TEXT NOT NULL,
    state TEXT NOT NULL,
    path TEXT NOT NULL DEFAULT '',
    icon_path TEXT NOT NULL DEFAULT '',
    local INTEGER NOT NULL DEFAULT 0,
    downloaded INTEGER NOT NULL DEFAULT 0,
    error TEXT NOT NULL DEFAULT '',
    added_at INTEGER NOT NULL,
    last_opened INTEGER NOT NULL DEFAULT 0,
    replaces TEXT NOT NULL DEFAULT ''
);
CREATE TABLE IF NOT EXISTS updates(
    book_id TEXT PRIMARY KEY,
    info TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS bookmarks(
    id INTEGER PRIMARY KEY,
    book_id TEXT NOT NULL,
    path TEXT NOT NULL,
    title TEXT NOT NULL,
    at INTEGER NOT NULL,
    UNIQUE(book_id, path)
);
CREATE TABLE IF NOT EXISTS history(
    id INTEGER PRIMARY KEY,
    book_id TEXT NOT NULL,
    path TEXT NOT NULL,
    title TEXT NOT NULL,
    at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS history_at ON history(at);
CREATE TABLE IF NOT EXISTS settings(key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS highlights(
    id INTEGER PRIMARY KEY,
    book_id TEXT NOT NULL,
    path TEXT NOT NULL,
    page_title TEXT NOT NULL,
    text TEXT NOT NULL,
    note TEXT NOT NULL DEFAULT '',
    at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS highlights_page ON highlights(book_id, path);
";

/// Shown when a download stops because the disk is full (not retried).
const DISK_FULL: &str = "The disk is full. Free up space (or choose another library folder in Settings), then press Try again.";

fn state_str(s: BookState) -> &'static str {
    match s {
        BookState::Ready => "ready",
        BookState::Queued => "queued",
        BookState::Downloading => "downloading",
        BookState::Paused => "paused",
        BookState::Checking => "checking",
        BookState::Failed => "failed",
        BookState::Missing => "missing",
    }
}

fn parse_state(s: &str) -> BookState {
    match s {
        "queued" => BookState::Queued,
        "downloading" => BookState::Downloading,
        "paused" => BookState::Paused,
        "checking" => BookState::Checking,
        "failed" => BookState::Failed,
        "missing" => BookState::Missing,
        _ => BookState::Ready,
    }
}

impl Library {
    fn open(db: &Path) -> Result<Library> {
        let conn = Connection::open(db).context("opening the library database")?;
        conn.pragma_update(None, "journal_mode", "WAL")?;
        conn.execute_batch(SCHEMA)?;
        Ok(Library {
            conn: Mutex::new(conn),
            emitter: Mutex::new(None),
            running: Mutex::new(HashMap::new()),
            progress: Mutex::new(HashMap::new()),
            wake: (Mutex::new(false), Condvar::new()),
        })
    }

    /// Fix up states left by a previous run and start the download queue.
    fn after_open(&'static self) {
        {
            let conn = self.conn.lock().unwrap();
            // Downloads that were running continue; checks start again.
            let _ = conn.execute(
                "UPDATE books SET state='queued' WHERE state IN ('downloading','checking')",
                [],
            );
        }
        self.mark_missing();
        let _ = self.write_library_xml();
        std::thread::spawn(move || self.dispatcher());
    }

    pub fn set_emitter(&self, f: Emitter) {
        *self.emitter.lock().unwrap() = Some(f);
    }

    fn emit(&self, e: LibraryEvent) {
        if let Some(f) = self.emitter.lock().unwrap().as_ref() {
            f(e);
        }
    }

    fn emit_books(&self, book_id: &str) {
        self.emit(LibraryEvent {
            kind: "books".into(),
            book_id: book_id.into(),
            ..Default::default()
        });
    }

    pub fn wake(&self) {
        let (lock, cv) = &self.wake;
        *lock.lock().unwrap() = true;
        cv.notify_all();
    }

    // ------------------------------------------------------------ settings

    fn setting(&self, key: &str) -> Option<String> {
        self.conn
            .lock()
            .unwrap()
            .query_row("SELECT value FROM settings WHERE key=?1", [key], |r| r.get(0))
            .optional()
            .ok()
            .flatten()
    }

    fn set_setting(&self, key: &str, value: &str) -> Result<()> {
        self.conn.lock().unwrap().execute(
            "INSERT INTO settings(key,value) VALUES(?1,?2) ON CONFLICT(key) DO UPDATE SET value=?2",
            params![key, value],
        )?;
        Ok(())
    }

    pub fn settings(&self) -> AppSettings {
        let get = |k: &str| self.setting(k);
        AppSettings {
            library_dir: get("library_dir")
                .filter(|d| !d.is_empty())
                .unwrap_or_else(|| paths::default_library_dir().to_string_lossy().to_string()),
            parallel_downloads: get("parallel_downloads")
                .and_then(|v| v.parse().ok())
                .unwrap_or(2)
                .clamp(1, 4),
            check_updates: get("check_updates").map(|v| v == "1").unwrap_or(true),
            dark_pages: get("dark_pages").map(|v| v == "1").unwrap_or(false),
            zoom: get("zoom").and_then(|v| v.parse().ok()).unwrap_or(1.0),
            keep_history: get("keep_history").map(|v| v == "1").unwrap_or(true),
            ai_model: get("ai_model")
                .filter(|k| crate::engine::ai::MODELS.iter().any(|m| m.key == k))
                .unwrap_or_else(|| crate::engine::ai::MODELS[0].key.to_string()),
            speed_limit: get("speed_limit")
                .and_then(|v| v.parse().ok())
                .unwrap_or(0i64)
                .max(0),
        }
    }

    pub fn save_settings(&self, s: &AppSettings) -> Result<()> {
        let b = |v: bool| if v { "1" } else { "0" };
        self.set_setting("library_dir", &s.library_dir)?;
        self.set_setting("parallel_downloads", &s.parallel_downloads.clamp(1, 4).to_string())?;
        self.set_setting("check_updates", b(s.check_updates))?;
        self.set_setting("dark_pages", b(s.dark_pages))?;
        self.set_setting("zoom", &format!("{:.2}", s.zoom.clamp(0.5, 3.0)))?;
        self.set_setting("keep_history", b(s.keep_history))?;
        if !s.ai_model.is_empty() {
            self.set_setting("ai_model", &s.ai_model)?;
        }
        self.set_setting("speed_limit", &s.speed_limit.max(0).to_string())?;
        if !s.keep_history {
            self.clear_history()?;
            self.clear_recent_searches();
        }
        self.wake();
        Ok(())
    }

    // ------------------------------------------------------------ books

    pub fn books(&self) -> Vec<Book> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn
            .prepare(
                "SELECT b.id, b.info, b.state, b.path, b.icon_path, b.local, b.downloaded, b.error,
                        b.added_at, b.last_opened, b.replaces, u.info
                 FROM books b LEFT JOIN updates u ON u.book_id = b.id
                 ORDER BY b.added_at",
            )
            .unwrap();
        let progress = self.progress.lock().unwrap().clone();
        let rows = stmt
            .query_map([], |r| {
                let id: String = r.get(0)?;
                let info: String = r.get(1)?;
                let update: Option<String> = r.get(11)?;
                let mut downloaded: i64 = r.get(6)?;
                let mut speed = 0;
                if let Some((d, s)) = progress.get(&id) {
                    downloaded = *d;
                    speed = *s;
                }
                Ok(Book {
                    info: serde_json::from_str(&info).unwrap_or_default(),
                    state: parse_state(&r.get::<_, String>(2)?),
                    path: r.get(3)?,
                    icon_path: r.get(4)?,
                    local: r.get::<_, i64>(5)? != 0,
                    downloaded,
                    speed,
                    error: r.get(7)?,
                    added_at: r.get(8)?,
                    last_opened: r.get(9)?,
                    replaces: r.get(10)?,
                    update: update.and_then(|u| serde_json::from_str(&u).ok()),
                })
            })
            .unwrap();
        rows.filter_map(|r| r.ok()).collect()
    }

    pub fn book(&self, id: &str) -> Option<Book> {
        self.books().into_iter().find(|b| b.info.id == id)
    }

    fn set_state(&self, id: &str, state: BookState, error: &str) {
        let _ = self.conn.lock().unwrap().execute(
            "UPDATE books SET state=?2, error=?3 WHERE id=?1",
            params![id, state_str(state), error],
        );
        self.emit_books(id);
    }

    /// Ready books whose file is gone become Missing (and back, when it returns).
    pub fn mark_missing(&self) {
        let books = self.books();
        let conn = self.conn.lock().unwrap();
        for b in books {
            let exists = Path::new(&b.path).is_file();
            if b.state == BookState::Ready && !exists {
                let _ = conn.execute("UPDATE books SET state='missing' WHERE id=?1", [&b.info.id]);
            } else if b.state == BookState::Missing && exists {
                let _ = conn.execute("UPDATE books SET state='ready' WHERE id=?1", [&b.info.id]);
            }
        }
    }

    pub fn touch(&self, id: &str) {
        let _ = self.conn.lock().unwrap().execute(
            "UPDATE books SET last_opened=?2 WHERE id=?1",
            params![id, paths::now_millis()],
        );
    }

    /// Write library.xml for kiwix-serve: every ready book.
    pub fn write_library_xml(&self) -> Result<()> {
        let mut xml = String::from(server::library_header());
        for b in self.books() {
            if b.state != BookState::Ready {
                continue;
            }
            let i = &b.info;
            xml.push_str(&format!(
                "  <entry>\n    <id>urn:uuid:{}</id>\n    <title>{}</title>\n    <updated>{}T00:00:00Z</updated>\n    \
                 <summary>{}</summary>\n    <language>{}</language>\n    <name>{}</name>\n    <flavour>{}</flavour>\n    \
                 <category>{}</category>\n    <tags>{}</tags>\n    <articleCount>{}</articleCount>\n    <mediaCount>{}</mediaCount>\n    \
                 <author><name>{}</name></author>\n    <publisher><name>{}</name></publisher>\n    <dc:issued>{}T00:00:00Z</dc:issued>\n    \
                 <link rel=\"http://opds-spec.org/acquisition/open-access\" href=\"{}\" type=\"application/x-zim\" length=\"{}\"/>\n  </entry>\n",
                esc(&i.id),
                esc(&i.title),
                esc(&i.updated),
                esc(&i.summary),
                esc(&i.language),
                esc(&i.name),
                esc(&i.flavour),
                esc(&i.category),
                esc(&i.tags),
                i.article_count,
                i.media_count,
                esc(&i.author),
                esc(&i.publisher),
                esc(&i.updated),
                esc(&b.path),
                i.size,
            ));
        }
        xml.push_str("</feed>\n");
        let target = paths::library_xml();
        let tmp = target.with_extension("xml.new");
        std::fs::write(&tmp, xml)?;
        if target.exists() {
            let _ = std::fs::remove_file(&target);
        }
        std::fs::rename(&tmp, &target)?;
        server::library_changed();
        Ok(())
    }

    // ------------------------------------------------------------ adding books

    /// Queue a book from the catalog for download.
    pub fn download(&self, info: CatalogBook) -> Result<()> {
        self.queue(info, "")
    }

    fn queue(&self, info: CatalogBook, replaces: &str) -> Result<()> {
        if info.id.is_empty() || info.url.is_empty() {
            bail!("This book has no download address.");
        }
        if let Some(existing) = self.book(&info.id) {
            match existing.state {
                BookState::Ready => bail!("“{}” is already in your library.", info.title),
                BookState::Failed | BookState::Paused | BookState::Missing => {
                    return self.resume(&info.id);
                }
                _ => return Ok(()),
            }
        }
        let dir = PathBuf::from(self.settings().library_dir);
        std::fs::create_dir_all(&dir)
            .with_context(|| format!("creating the library folder {}", dir.display()))?;
        let free = disk_space(&dir).free;
        if free > 0 && info.size > 0 && free < info.size + 200 * 1024 * 1024 {
            bail!(
                "Not enough free space in {}: “{}” needs {}, and {} is free. Free up space or choose another library folder in Settings.",
                dir.display(),
                info.title,
                human_size(info.size),
                human_size(free)
            );
        }
        let file_name = info
            .url
            .rsplit('/')
            .next()
            .filter(|n| n.ends_with(".zim"))
            .map(|n| n.to_string())
            .unwrap_or_else(|| format!("{}.zim", safe_name(&info.title)));
        let mut path = dir.join(&file_name);
        let mut n = 2;
        while path.exists() {
            path = dir.join(format!("{} ({n}).zim", file_name.trim_end_matches(".zim")));
            n += 1;
        }
        let json = serde_json::to_string(&info)?;
        self.conn.lock().unwrap().execute(
            "INSERT INTO books(id, info, state, path, added_at, replaces) VALUES(?1,?2,'queued',?3,?4,?5)",
            params![info.id, json, path.to_string_lossy(), paths::now_millis(), replaces],
        )?;
        self.emit_books(&info.id);
        let id = info.id.clone();
        let icon = info.icon_url.clone();
        std::thread::spawn(move || {
            if let Ok(lib) = get() {
                lib.save_icon(&id, &icon);
            }
        });
        self.wake();
        Ok(())
    }

    fn save_icon(&self, id: &str, url: &str) {
        if url.is_empty() {
            return;
        }
        let bytes = if let Some(data) = url.strip_prefix("data:") {
            data.split_once("base64,")
                .and_then(|(_, b)| base64::engine::general_purpose::STANDARD.decode(b.trim()).ok())
        } else {
            tools::quick_client()
                .ok()
                .and_then(|c| c.get(url).send().ok())
                .filter(|r| r.status().is_success())
                .and_then(|r| r.bytes().ok())
                .map(|b| b.to_vec())
        };
        let Some(bytes) = bytes.filter(|b| !b.is_empty()) else {
            return;
        };
        let path = paths::icons_dir().join(format!("{id}.png"));
        if std::fs::write(&path, bytes).is_ok() {
            let _ = self.conn.lock().unwrap().execute(
                "UPDATE books SET icon_path=?2 WHERE id=?1",
                params![id, path.to_string_lossy()],
            );
            self.emit_books(id);
        }
    }

    /// Add .zim files already on this PC. Returns a message for each file that couldn't be added.
    pub fn add_files(&self, files: &[String]) -> Vec<String> {
        let mut problems = Vec::new();
        let mut added = false;
        for f in files {
            match self.add_file(Path::new(f)) {
                Ok(_) => added = true,
                Err(e) => problems.push(format!(
                    "{}: {e:#}",
                    Path::new(f).file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_default()
                )),
            }
        }
        if added {
            let _ = self.write_library_xml();
            self.emit_books("");
        }
        problems
    }

    /// Open .zim files given to Libstow (from Explorer): add the new ones, and find the
    /// ones already in the library.
    pub fn open_files(&self, files: &[String]) -> OpenedFiles {
        let mut out = OpenedFiles::default();
        let mut added = false;
        for f in files {
            let file = Path::new(f);
            let name = file
                .file_name()
                .map(|n| n.to_string_lossy().to_string())
                .unwrap_or_else(|| f.clone());
            let known = self
                .books()
                .into_iter()
                .find(|b| b.path.eq_ignore_ascii_case(f));
            if let Some(b) = known {
                out.book_ids.push(b.info.id);
                continue;
            }
            match read_zim_info(file).map(|i| self.book(&i.id)) {
                Ok(Some(b)) if b.state == BookState::Ready => {
                    out.book_ids.push(b.info.id);
                    continue;
                }
                _ => {}
            }
            match self.add_file(file) {
                Ok(id) => {
                    added = true;
                    out.book_ids.push(id);
                }
                Err(e) => out.problems.push(format!("{name}: {e:#}")),
            }
        }
        if added {
            let _ = self.write_library_xml();
            self.emit_books("");
        }
        out
    }

    fn add_file(&self, file: &Path) -> Result<String> {
        if !file.is_file() {
            bail!("file not found");
        }
        if !file
            .extension()
            .map(|e| e.eq_ignore_ascii_case("zim"))
            .unwrap_or(false)
        {
            bail!("not a ZIM file");
        }
        let path_str = file.to_string_lossy().to_string();
        if self.books().iter().any(|b| b.path.eq_ignore_ascii_case(&path_str)) {
            bail!("already in your library");
        }
        let mut info = read_zim_info(file)?;
        if let Some(b) = self.book(&info.id) {
            bail!("already in your library as “{}”", b.info.title);
        }
        let icon = std::mem::take(&mut info.icon_url);
        info.url.clear();
        info.size = std::fs::metadata(file).map(|m| m.len() as i64).unwrap_or(info.size);
        let json = serde_json::to_string(&info)?;
        self.conn.lock().unwrap().execute(
            "INSERT INTO books(id, info, state, path, local, added_at) VALUES(?1,?2,'ready',?3,1,?4)",
            params![info.id, json, path_str, paths::now_millis()],
        )?;
        self.save_icon(&info.id, &icon);
        Ok(info.id)
    }

    /// Remove a book from the library, and optionally delete its file.
    pub fn remove(&self, id: &str, delete_file: bool) -> Result<()> {
        let Some(book) = self.book(id) else {
            return Ok(());
        };
        if let Some(flag) = self.running.lock().unwrap().get(id) {
            flag.store(CANCEL, Ordering::SeqCst);
        }
        {
            let conn = self.conn.lock().unwrap();
            conn.execute("DELETE FROM books WHERE id=?1", [id])?;
            conn.execute("DELETE FROM updates WHERE book_id=?1", [id])?;
            conn.execute("DELETE FROM bookmarks WHERE book_id=?1", [id])?;
            conn.execute("DELETE FROM history WHERE book_id=?1", [id])?;
            conn.execute("DELETE FROM highlights WHERE book_id=?1", [id])?;
        }
        self.write_library_xml()?;
        let _ = std::fs::remove_file(&book.icon_path);
        let part = part_path(&book.path);
        // A partial download is always removed; a finished file only when asked.
        let _ = std::fs::remove_file(&part);
        if delete_file && book.state == BookState::Ready && Path::new(&book.path).exists() {
            delete_served_file(Path::new(&book.path))?;
        }
        self.emit_books(id);
        Ok(())
    }

    pub fn pause(&self, id: &str) {
        if let Some(flag) = self.running.lock().unwrap().get(id) {
            flag.store(PAUSE, Ordering::SeqCst);
        }
        let state = self.book(id).map(|b| b.state);
        if state == Some(BookState::Queued) {
            self.set_state(id, BookState::Paused, "");
        }
    }

    pub fn resume(&self, id: &str) -> Result<()> {
        let Some(b) = self.book(id) else {
            bail!("This book is no longer in the library.");
        };
        match b.state {
            BookState::Paused | BookState::Failed => self.set_state(id, BookState::Queued, ""),
            BookState::Missing if !b.local && !b.info.url.is_empty() => {
                self.set_state(id, BookState::Queued, "")
            }
            BookState::Missing => bail!("The file was moved or deleted: {}", b.path),
            _ => {}
        }
        self.wake();
        Ok(())
    }

    pub fn pause_all(&self) {
        for b in self.books() {
            if matches!(b.state, BookState::Queued | BookState::Downloading) {
                self.pause(&b.info.id);
            }
        }
    }

    pub fn resume_all(&self) {
        for b in self.books() {
            if matches!(b.state, BookState::Paused | BookState::Failed) {
                let _ = self.resume(&b.info.id);
            }
        }
    }

    // ------------------------------------------------------------ downloads

    fn dispatcher(&'static self) {
        loop {
            {
                let (lock, cv) = &self.wake;
                let mut woken = lock.lock().unwrap();
                if !*woken {
                    woken = cv.wait_timeout(woken, Duration::from_secs(5)).unwrap().0;
                }
                *woken = false;
            }
            let limit = self.settings().parallel_downloads as usize;
            let queued: Vec<Book> = self
                .books()
                .into_iter()
                .filter(|b| b.state == BookState::Queued)
                .collect();
            for b in queued {
                let mut running = self.running.lock().unwrap();
                if running.len() >= limit || running.contains_key(&b.info.id) {
                    continue;
                }
                let flag = Arc::new(AtomicU8::new(RUN));
                running.insert(b.info.id.clone(), flag.clone());
                drop(running);
                std::thread::spawn(move || {
                    let id = b.info.id.clone();
                    self.run_download(b, flag);
                    self.running.lock().unwrap().remove(&id);
                    self.progress.lock().unwrap().remove(&id);
                    self.wake();
                });
            }
        }
    }

    fn run_download(&self, book: Book, flag: Arc<AtomicU8>) {
        let id = book.info.id.clone();
        self.set_state(&id, BookState::Downloading, "");
        let result = self.download_file(&book, &flag);
        match flag.load(Ordering::SeqCst) {
            CANCEL => {
                let _ = std::fs::remove_file(part_path(&book.path));
                return;
            }
            PAUSE => {
                self.save_downloaded(&id);
                self.set_state(&id, BookState::Paused, "");
                return;
            }
            _ => {}
        }
        if let Err(e) = result {
            self.save_downloaded(&id);
            self.set_state(&id, BookState::Failed, &format!("{e:#}"));
            return;
        }
        self.set_state(&id, BookState::Checking, "");
        match self.verify(&book, &flag) {
            Ok(()) => {}
            Err(_) if flag.load(Ordering::SeqCst) != RUN => {
                if flag.load(Ordering::SeqCst) == PAUSE {
                    self.set_state(&id, BookState::Paused, "");
                }
                return;
            }
            Err(e) => {
                let _ = std::fs::remove_file(part_path(&book.path));
                let _ = self
                    .conn
                    .lock()
                    .unwrap()
                    .execute("UPDATE books SET downloaded=0 WHERE id=?1", [&id]);
                self.set_state(&id, BookState::Failed, &format!("{e:#}"));
                return;
            }
        }
        if let Err(e) = std::fs::rename(part_path(&book.path), &book.path) {
            self.set_state(&id, BookState::Failed, &format!("saving the file: {e}"));
            return;
        }
        {
            let conn = self.conn.lock().unwrap();
            let _ = conn.execute(
                "UPDATE books SET downloaded=?2 WHERE id=?1",
                params![id, book.info.size],
            );
        }
        self.set_state(&id, BookState::Ready, "");
        let _ = self.write_library_xml();
        if !book.replaces.is_empty() {
            self.finish_update(&book.replaces, &id);
        }
        self.emit(LibraryEvent {
            kind: "ready".into(),
            book_id: id.clone(),
            message: book.info.title.clone(),
            ..Default::default()
        });
    }

    fn save_downloaded(&self, id: &str) {
        if let Some((d, _)) = self.progress.lock().unwrap().get(id) {
            let _ = self
                .conn
                .lock()
                .unwrap()
                .execute("UPDATE books SET downloaded=?2 WHERE id=?1", params![id, d]);
        }
    }

    fn report(&self, id: &str, done: i64, total: i64, speed: i64, message: &str) {
        self.progress
            .lock()
            .unwrap()
            .insert(id.to_string(), (done, speed));
        self.emit(LibraryEvent {
            kind: "progress".into(),
            book_id: id.to_string(),
            downloaded: done,
            total,
            speed,
            message: message.to_string(),
        });
    }

    /// Download into <file>.part, resuming what's there; retries when the connection drops.
    fn download_file(&self, book: &Book, flag: &AtomicU8) -> Result<()> {
        let part = part_path(&book.path);
        let total = book.info.size;
        let client = tools::client()?;
        let mirrors = mirrors(&book.info.url);
        let mut mirror = 0usize;
        // Switch away from a crawling mirror, but not forever if the connection itself is slow.
        let mut slow_switches = 0usize;
        let mut attempt = 0u32;
        loop {
            let have = std::fs::metadata(&part).map(|m| m.len() as i64).unwrap_or(0);
            if total > 0 && have >= total {
                return Ok(());
            }
            let url = &mirrors[mirror % mirrors.len()];
            // With a speed limit, slowness is wanted: don't switch mirrors because of it.
            let check_slow = mirrors.len() > 1
                && slow_switches < mirrors.len() * 2
                && self.settings().speed_limit == 0;
            match self.download_once(&client, book, url, &part, have, flag, check_slow) {
                Ok(true) => return Ok(()),
                Ok(false) => return Ok(()), // stopped
                Err(e) => {
                    if flag.load(Ordering::SeqCst) != RUN {
                        return Ok(());
                    }
                    mirror += 1;
                    if e.to_string() == SLOW {
                        slow_switches += 1;
                        continue;
                    }
                    if e.to_string() == DISK_FULL {
                        return Err(e);
                    }
                    attempt += 1;
                    let now = std::fs::metadata(&part).map(|m| m.len() as i64).unwrap_or(0);
                    if now > have {
                        attempt = 1; // progress was made; keep trying
                    }
                    if attempt > 6 {
                        return Err(e);
                    }
                    let wait = (5u64 << (attempt - 1)).min(60);
                    self.report(
                        &book.info.id,
                        now,
                        total,
                        0,
                        &format!("Connection lost; trying again in {wait} s"),
                    );
                    let until = Instant::now() + Duration::from_secs(wait);
                    while Instant::now() < until {
                        if flag.load(Ordering::SeqCst) != RUN {
                            return Ok(());
                        }
                        std::thread::sleep(Duration::from_millis(200));
                    }
                }
            }
        }
    }

    /// Returns Ok(true) when finished, Ok(false) when stopped.
    fn download_once(
        &self,
        client: &reqwest::blocking::Client,
        book: &Book,
        url: &str,
        part: &Path,
        have: i64,
        flag: &AtomicU8,
        check_slow: bool,
    ) -> Result<bool> {
        let mut req = client.get(url);
        if have > 0 {
            req = req.header("Range", format!("bytes={have}-"));
        }
        let mut resp = req.send().context("Couldn't connect to the download server")?;
        let status = resp.status();
        if status.as_u16() == 416 && have > 0 {
            return Ok(true);
        }
        if !status.is_success() {
            bail!("The download server answered {status}");
        }
        let resumed = status.as_u16() == 206;
        let total = if book.info.size > 0 {
            book.info.size
        } else {
            resp.content_length().map(|l| l as i64 + if resumed { have } else { 0 }).unwrap_or(0)
        };
        let mut file = if resumed {
            OpenOptions::new().append(true).open(part)?
        } else {
            File::create(part)?
        };
        let mut done = if resumed { have } else { 0 };
        let mut buf = vec![0u8; 512 * 1024];
        let mut last = Instant::now();
        let mut window_start = Instant::now();
        let mut window_bytes = 0i64;
        let mut speed = 0i64;
        let started = Instant::now();
        let start_done = done;
        let mut limit: Option<i64> = None;
        let mut limit_checked = Instant::now() - Duration::from_secs(10);
        let mut limit_done = done;
        let mut limit_since = Instant::now();
        let mut prev_limit: Option<i64> = None;
        loop {
            if flag.load(Ordering::SeqCst) != RUN {
                file.flush()?;
                return Ok(false);
            }
            let n = resp.read(&mut buf).context("The connection dropped")?;
            if n == 0 {
                break;
            }
            if let Err(e) = file.write_all(&buf[..n]) {
                // ERROR_HANDLE_DISK_FULL, ERROR_DISK_FULL (Windows), ENOSPC (elsewhere).
                if matches!(e.raw_os_error(), Some(39) | Some(112)) || (cfg!(unix) && e.raw_os_error() == Some(28)) {
                    let _ = file.flush();
                    bail!(DISK_FULL);
                }
                return Err(e).context("Couldn't write to the library folder");
            }
            done += n as i64;
            window_bytes += n as i64;
            let el = window_start.elapsed().as_secs_f64();
            if el >= 2.0 {
                let now = (window_bytes as f64 / el) as i64;
                speed = if speed == 0 { now } else { (speed * 2 + now) / 3 };
                window_start = Instant::now();
                window_bytes = 0;
            }
            if last.elapsed().as_millis() >= 500 {
                self.report(&book.info.id, done, total, speed, "");
                last = Instant::now();
            }
            // Keep under the speed limit, shared by the downloads running now.
            if let Some(limit) = self.limit_per_download(&mut limit_checked, &mut limit) {
                // Start counting again when the limit changes, and every 10 s so a stall
                // doesn't turn into a burst later.
                if prev_limit != Some(limit) || limit_since.elapsed() > Duration::from_secs(10) {
                    prev_limit = Some(limit);
                    limit_done = done;
                    limit_since = Instant::now();
                }
                let ahead = (done - limit_done) as f64 / limit as f64 - limit_since.elapsed().as_secs_f64();
                if ahead > 0.0 {
                    std::thread::sleep(Duration::from_secs_f64(ahead.min(1.0)));
                }
            } else {
                prev_limit = None;
            }
            // Under 100 KB/s after 20 s: try another mirror.
            let secs = started.elapsed().as_secs_f64();
            if check_slow
                && secs > 20.0
                && ((done - start_done) as f64 / secs) < 100_000.0
                && total - done > 2_000_000
            {
                file.flush()?;
                bail!(SLOW);
            }
        }
        file.flush()?;
        if total > 0 && done < total {
            bail!("The download ended early");
        }
        self.report(&book.info.id, done, total, 0, "");
        Ok(true)
    }

    /// This download's share of the speed limit (re-read every 2 s), or None without a limit.
    fn limit_per_download(&self, checked: &mut Instant, limit: &mut Option<i64>) -> Option<i64> {
        if checked.elapsed() >= Duration::from_secs(2) {
            *checked = Instant::now();
            let total = self.settings().speed_limit;
            let running = self.running.lock().unwrap().len().max(1) as i64;
            *limit = (total > 0).then(|| (total / running).max(16 * 1024));
        }
        *limit
    }

    /// Compare the file with the SHA-256 Kiwix publishes next to it.
    fn verify(&self, book: &Book, flag: &AtomicU8) -> Result<()> {
        let part = part_path(&book.path);
        let len = std::fs::metadata(&part)?.len() as i64;
        if book.info.size > 0 && len != book.info.size {
            bail!("The download was incomplete. Try again.");
        }
        let expected = tools::quick_client()
            .ok()
            .and_then(|c| c.get(format!("{}.sha256", book.info.url)).send().ok())
            .filter(|r| r.status().is_success())
            .and_then(|r| r.text().ok())
            .and_then(|t| t.split_whitespace().next().map(|s| s.to_lowercase()))
            .filter(|h| h.len() == 64 && h.chars().all(|c| c.is_ascii_hexdigit()));
        let Some(expected) = expected else {
            return Ok(()); // no checksum published: the size check has to do
        };
        let mut file = File::open(&part)?;
        let mut hasher = Sha256::new();
        let mut buf = vec![0u8; 1024 * 1024];
        let mut done = 0i64;
        let mut last = Instant::now();
        loop {
            if flag.load(Ordering::SeqCst) != RUN {
                bail!("stopped");
            }
            let n = file.read(&mut buf)?;
            if n == 0 {
                break;
            }
            hasher.update(&buf[..n]);
            done += n as i64;
            if last.elapsed().as_millis() >= 500 {
                self.report(&book.info.id, done, len, 0, "Checking the download");
                last = Instant::now();
            }
        }
        if hex::encode(hasher.finalize()) != expected {
            bail!("The download was damaged on the way. Try again.");
        }
        Ok(())
    }

    // ------------------------------------------------------------ updates

    /// Look for newer versions of downloaded books. Returns how many have one.
    pub fn check_updates(&self) -> Result<usize> {
        let books: Vec<Book> = self
            .books()
            .into_iter()
            .filter(|b| !b.info.name.is_empty() && b.state == BookState::Ready)
            .collect();
        let mut by_name: HashMap<String, Vec<CatalogBook>> = HashMap::new();
        let mut failed = None;
        for b in &books {
            if by_name.contains_key(&b.info.name) {
                continue;
            }
            match catalog::by_name(&b.info.name) {
                Ok(list) => {
                    by_name.insert(b.info.name.clone(), list);
                }
                Err(e) => failed = Some(e),
            }
        }
        if by_name.is_empty() {
            if let Some(e) = failed {
                return Err(e);
            }
        }
        let ids: Vec<String> = books.iter().map(|b| b.info.id.clone()).collect();
        let mut found = 0;
        for b in &books {
            let Some(list) = by_name.get(&b.info.name) else {
                continue;
            };
            let newer = list
                .iter()
                .filter(|c| {
                    c.flavour == b.info.flavour
                        && c.language == b.info.language
                        && c.updated > b.info.updated
                        && !ids.contains(&c.id)
                })
                .max_by(|x, y| x.updated.cmp(&y.updated));
            let conn = self.conn.lock().unwrap();
            match newer {
                Some(n) => {
                    found += 1;
                    conn.execute(
                        "INSERT INTO updates(book_id, info) VALUES(?1,?2)
                         ON CONFLICT(book_id) DO UPDATE SET info=?2",
                        params![b.info.id, serde_json::to_string(n)?],
                    )?;
                }
                None => {
                    conn.execute("DELETE FROM updates WHERE book_id=?1", [&b.info.id])?;
                }
            }
        }
        self.set_setting("last_update_check", &paths::now_millis().to_string())?;
        self.emit(LibraryEvent {
            kind: "updates".into(),
            downloaded: found as i64,
            ..Default::default()
        });
        Ok(found)
    }

    /// Check for updates if it's been a day (and the setting is on).
    pub fn check_updates_if_due(&self) {
        if !self.settings().check_updates {
            return;
        }
        let last: i64 = self
            .setting("last_update_check")
            .and_then(|v| v.parse().ok())
            .unwrap_or(0);
        if paths::now_millis() - last > 20 * 3600 * 1000 {
            let _ = self.check_updates();
        }
    }

    /// Download the newer version; the old one is removed when it's ready.
    pub fn update(&self, id: &str) -> Result<()> {
        let Some(b) = self.book(id) else {
            bail!("This book is no longer in the library.");
        };
        let Some(newer) = b.update else {
            bail!("No newer version was found.");
        };
        self.queue(newer, id)
    }

    fn finish_update(&self, old_id: &str, new_id: &str) {
        {
            let conn = self.conn.lock().unwrap();
            let _ = conn.execute(
                "UPDATE OR IGNORE bookmarks SET book_id=?2 WHERE book_id=?1",
                params![old_id, new_id],
            );
            let _ = conn.execute(
                "UPDATE history SET book_id=?2 WHERE book_id=?1",
                params![old_id, new_id],
            );
            let _ = conn.execute(
                "UPDATE highlights SET book_id=?2 WHERE book_id=?1",
                params![old_id, new_id],
            );
            let _ = conn.execute(
                "UPDATE books SET last_opened=(SELECT last_opened FROM books WHERE id=?1) WHERE id=?2",
                params![old_id, new_id],
            );
        }
        let _ = self.remove(old_id, true);
    }

    // ------------------------------------------------------------ bookmarks, history

    pub fn add_bookmark(&self, book_id: &str, path: &str, title: &str) -> Result<()> {
        self.conn.lock().unwrap().execute(
            "INSERT INTO bookmarks(book_id, path, title, at) VALUES(?1,?2,?3,?4)
             ON CONFLICT(book_id, path) DO UPDATE SET title=?3",
            params![book_id, path, title, paths::now_millis()],
        )?;
        Ok(())
    }

    pub fn remove_bookmark(&self, book_id: &str, path: &str) -> Result<()> {
        self.conn.lock().unwrap().execute(
            "DELETE FROM bookmarks WHERE book_id=?1 AND path=?2",
            params![book_id, path],
        )?;
        Ok(())
    }

    pub fn is_bookmarked(&self, book_id: &str, path: &str) -> bool {
        self.conn
            .lock()
            .unwrap()
            .query_row(
                "SELECT 1 FROM bookmarks WHERE book_id=?1 AND path=?2",
                params![book_id, path],
                |_| Ok(()),
            )
            .optional()
            .ok()
            .flatten()
            .is_some()
    }

    pub fn bookmarks(&self) -> Vec<SavedPage> {
        self.saved("SELECT id, book_id, path, title, at FROM bookmarks ORDER BY at DESC", 5000)
    }

    pub fn record_visit(&self, book_id: &str, path: &str, title: &str) {
        if !self.settings().keep_history || title.is_empty() {
            return;
        }
        let conn = self.conn.lock().unwrap();
        let last: Option<(i64, String, String)> = conn
            .query_row(
                "SELECT id, book_id, path FROM history ORDER BY at DESC, id DESC LIMIT 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()
            .ok()
            .flatten();
        let now = paths::now_millis();
        match last {
            Some((id, b, p)) if b == book_id && p == path => {
                let _ = conn.execute(
                    "UPDATE history SET at=?2, title=?3 WHERE id=?1",
                    params![id, now, title],
                );
            }
            _ => {
                let _ = conn.execute(
                    "INSERT INTO history(book_id, path, title, at) VALUES(?1,?2,?3,?4)",
                    params![book_id, path, title, now],
                );
                let _ = conn.execute(
                    "DELETE FROM history WHERE id NOT IN (SELECT id FROM history ORDER BY at DESC LIMIT 5000)",
                    [],
                );
            }
        }
    }

    pub fn history(&self, limit: u32) -> Vec<SavedPage> {
        self.saved(
            "SELECT id, book_id, path, title, at FROM history ORDER BY at DESC LIMIT ?1",
            limit,
        )
    }

    pub fn clear_history(&self) -> Result<()> {
        self.conn.lock().unwrap().execute("DELETE FROM history", [])?;
        Ok(())
    }

    pub fn remove_history_entry(&self, id: i64) -> Result<()> {
        self.conn
            .lock()
            .unwrap()
            .execute("DELETE FROM history WHERE id=?1", [id])?;
        Ok(())
    }

    // ------------------------------------------------------------ highlights and notes

    pub fn add_highlight(&self, book_id: &str, path: &str, page_title: &str, text: &str, note: &str) -> Result<i64> {
        let text = text.split_whitespace().collect::<Vec<_>>().join(" ");
        if text.is_empty() && note.trim().is_empty() {
            bail!("Select some text on the page first.");
        }
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT INTO highlights(book_id, path, page_title, text, note, at) VALUES(?1,?2,?3,?4,?5,?6)",
            params![book_id, path, page_title, text, note.trim(), paths::now_millis()],
        )?;
        Ok(conn.last_insert_rowid())
    }

    pub fn set_highlight_note(&self, id: i64, note: &str) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        conn.execute("UPDATE highlights SET note=?2 WHERE id=?1", params![id, note.trim()])?;
        // A page note left empty is nothing at all.
        conn.execute("DELETE FROM highlights WHERE id=?1 AND text='' AND note=''", [id])?;
        Ok(())
    }

    pub fn remove_highlight(&self, id: i64) -> Result<()> {
        self.conn.lock().unwrap().execute("DELETE FROM highlights WHERE id=?1", [id])?;
        Ok(())
    }

    /// Every highlight and note (newest first), or those of one page.
    pub fn highlights(&self, page: Option<(&str, &str)>) -> Vec<Highlight> {
        let titles: HashMap<String, String> = self
            .books()
            .into_iter()
            .map(|b| (b.info.id, b.info.title))
            .collect();
        let conn = self.conn.lock().unwrap();
        let map = |r: &rusqlite::Row| {
            Ok(Highlight {
                id: r.get(0)?,
                book_id: r.get(1)?,
                path: r.get(2)?,
                page_title: r.get(3)?,
                text: r.get(4)?,
                note: r.get(5)?,
                at: r.get(6)?,
                book_title: String::new(),
            })
        };
        let cols = "SELECT id, book_id, path, page_title, text, note, at FROM highlights";
        let rows: Vec<Highlight> = match page {
            Some((book, path)) => conn
                .prepare(&format!("{cols} WHERE book_id=?1 AND path=?2 ORDER BY id"))
                .and_then(|mut st| {
                    st.query_map(params![book, path], map)
                        .map(|it| it.filter_map(|r| r.ok()).collect())
                })
                .unwrap_or_default(),
            None => conn
                .prepare(&format!("{cols} ORDER BY at DESC LIMIT 5000"))
                .and_then(|mut st| st.query_map([], map).map(|it| it.filter_map(|r| r.ok()).collect()))
                .unwrap_or_default(),
        };
        rows.into_iter()
            .map(|mut h| {
                h.book_title = titles.get(&h.book_id).cloned().unwrap_or_default();
                h
            })
            .collect()
    }

    // ------------------------------------------------------------ recent searches

    pub fn recent_searches(&self) -> Vec<String> {
        self.setting("recent_searches")
            .and_then(|v| serde_json::from_str(&v).ok())
            .unwrap_or_default()
    }

    pub fn add_recent_search(&self, query: &str) {
        let q = query.split_whitespace().collect::<Vec<_>>().join(" ");
        if q.is_empty() || !self.settings().keep_history {
            return;
        }
        let mut list = self.recent_searches();
        list.retain(|x| !x.eq_ignore_ascii_case(&q));
        list.insert(0, q);
        list.truncate(12);
        if let Ok(json) = serde_json::to_string(&list) {
            let _ = self.set_setting("recent_searches", &json);
        }
    }

    pub fn clear_recent_searches(&self) {
        let _ = self.set_setting("recent_searches", "[]");
    }

    fn saved(&self, sql: &str, limit: u32) -> Vec<SavedPage> {
        let titles: HashMap<String, String> = self
            .books()
            .into_iter()
            .map(|b| (b.info.id, b.info.title))
            .collect();
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(sql).unwrap();
        let map = |r: &rusqlite::Row| {
            Ok(SavedPage {
                id: r.get(0)?,
                book_id: r.get(1)?,
                path: r.get(2)?,
                title: r.get(3)?,
                at: r.get(4)?,
                book_title: String::new(),
            })
        };
        let rows: Vec<SavedPage> = if sql.contains("?1") {
            stmt.query_map([limit], map).unwrap().filter_map(|r| r.ok()).collect()
        } else {
            stmt.query_map([], map).unwrap().filter_map(|r| r.ok()).collect()
        };
        rows.into_iter()
            .map(|mut p| {
                p.book_title = titles.get(&p.book_id).cloned().unwrap_or_default();
                p
            })
            .collect()
    }
}

/// Book info from a ZIM file's own metadata, read with kiwix-manage.
fn read_zim_info(file: &Path) -> Result<CatalogBook> {
    if !tools::installed() {
        bail!("the reader isn't installed yet");
    }
    let tmp_dir = paths::data_dir().join("tmp");
    let _ = std::fs::create_dir_all(&tmp_dir);
    let stamp = paths::now_millis();
    let xml_path = tmp_dir.join(format!("meta-{stamp}.xml"));
    // kiwix-manage can't open paths with letters outside the system code page:
    // give it a temporary hard link with a plain name instead.
    let plain = file.to_string_lossy().is_ascii();
    let link = tmp_dir.join(format!("book-{stamp}.zim"));
    let target: PathBuf = if plain {
        file.to_path_buf()
    } else {
        std::fs::hard_link(file, &link)
            .context("this file's name has letters the reader can't open; rename it with plain letters and try again")?;
        link.clone()
    };
    let out = paths::hidden_command(paths::kiwix_exe("kiwix-manage"))
        .arg(&xml_path)
        .arg("add")
        .arg(&target)
        .current_dir(paths::kiwix_dir())
        .output();
    let xml = std::fs::read_to_string(&xml_path).unwrap_or_default();
    let _ = std::fs::remove_file(&xml_path);
    if !plain {
        let _ = std::fs::remove_file(&link);
    }
    let out = out.context("running kiwix-manage")?;
    if !out.status.success() || xml.is_empty() {
        bail!("this file can't be read (it may be damaged or incomplete)");
    }
    let (_, mut books) = catalog::parse_feed(&xml, "")?;
    let mut info = books.pop().context("this file can't be read")?;
    if info.title.is_empty() {
        info.title = file
            .file_stem()
            .map(|s| s.to_string_lossy().to_string())
            .unwrap_or_default();
    }
    Ok(info)
}

/// Delete a file kiwix-serve may hold open: retry, then stop the server and retry.
fn delete_served_file(path: &Path) -> Result<()> {
    for _ in 0..10 {
        if std::fs::remove_file(path).is_ok() || !path.exists() {
            return Ok(());
        }
        std::thread::sleep(Duration::from_millis(300));
    }
    server::stop();
    std::thread::sleep(Duration::from_millis(300));
    std::fs::remove_file(path).with_context(|| format!("deleting {}", path.display()))
}

const SLOW: &str = "slow mirror";

/// Download addresses for a file: the mirrors Kiwix lists in its .meta4 file
/// (best first), then the original address.
fn mirrors(url: &str) -> Vec<String> {
    let mut out: Vec<(i64, String)> = Vec::new();
    if let Some(xml) = tools::quick_client()
        .ok()
        .and_then(|c| c.get(format!("{url}.meta4")).send().ok())
        .filter(|r| r.status().is_success())
        .and_then(|r| r.text().ok())
    {
        if let Ok(doc) = roxmltree::Document::parse(&xml) {
            for n in doc.descendants().filter(|n| n.tag_name().name() == "url") {
                let in_file = n.parent().map(|p| p.tag_name().name() == "file").unwrap_or(false);
                let text = n.text().unwrap_or("").trim();
                if in_file && text.starts_with("https://") {
                    let prio = n.attribute("priority").and_then(|p| p.parse().ok()).unwrap_or(99);
                    out.push((prio, text.to_string()));
                }
            }
        }
    }
    out.sort_by_key(|(p, _)| *p);
    let mut list: Vec<String> = out.into_iter().map(|(_, u)| u).collect();
    list.push(url.to_string());
    list.dedup();
    list
}

pub fn part_path(path: &str) -> PathBuf {
    PathBuf::from(format!("{path}.part"))
}

pub fn disk_space(dir: &Path) -> DiskSpace {
    let mut probe = dir.to_path_buf();
    while !probe.exists() {
        match probe.parent() {
            Some(p) => probe = p.to_path_buf(),
            None => break,
        }
    }
    DiskSpace {
        free: fs2::available_space(&probe).map(|v| v as i64).unwrap_or(0),
        total: fs2::total_space(&probe).map(|v| v as i64).unwrap_or(0),
    }
}

pub fn human_size(bytes: i64) -> String {
    let b = bytes as f64;
    if b >= 1e9 {
        format!("{:.1} GB", b / 1e9)
    } else if b >= 1e6 {
        format!("{:.0} MB", b / 1e6)
    } else {
        format!("{:.0} KB", (b / 1e3).max(1.0))
    }
}

fn safe_name(s: &str) -> String {
    let cleaned: String = s
        .chars()
        .map(|c| if "<>:\"/\\|?*".contains(c) || c.is_control() { '_' } else { c })
        .collect();
    let t = cleaned.trim().trim_end_matches('.').trim();
    if t.is_empty() { "book".into() } else { t.chars().take(80).collect() }
}

fn esc(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn library_basics() {
        let dir = std::env::temp_dir().join(format!("libstow-test-{}", paths::now_millis()));
        std::fs::create_dir_all(&dir).unwrap();
        let lib = Library::open(&dir.join("t.db")).unwrap();
        let s = lib.settings();
        assert_eq!(s.parallel_downloads, 2);
        assert!(s.check_updates && s.keep_history);
        lib.add_bookmark("b1", "A/Page", "Page").unwrap();
        lib.add_bookmark("b1", "A/Page", "Page renamed").unwrap();
        assert!(lib.is_bookmarked("b1", "A/Page"));
        assert_eq!(lib.bookmarks().len(), 1);
        assert_eq!(lib.bookmarks()[0].title, "Page renamed");
        lib.record_visit("b1", "A/One", "One");
        lib.record_visit("b1", "A/One", "One");
        lib.record_visit("b1", "A/Two", "Two");
        let h = lib.history(10);
        assert_eq!(h.len(), 2);
        assert_eq!(h[0].title, "Two");
        // Highlights and notes.
        let id = lib.add_highlight("b1", "A/One", "One", "  some\n marked   text ", "").unwrap();
        lib.add_highlight("b1", "A/One", "One", "", "a page note").unwrap();
        assert!(lib.add_highlight("b1", "A/One", "One", " ", " ").is_err());
        let page = lib.highlights(Some(("b1", "A/One")));
        assert_eq!(page.len(), 2);
        assert_eq!(page[0].text, "some marked text");
        lib.set_highlight_note(id, " why it matters ").unwrap();
        assert_eq!(lib.highlights(None).iter().find(|h| h.id == id).unwrap().note, "why it matters");
        let note_id = page[1].id;
        lib.set_highlight_note(note_id, "").unwrap(); // an emptied page note goes away
        assert_eq!(lib.highlights(None).len(), 1);
        lib.remove_highlight(id).unwrap();
        assert!(lib.highlights(None).is_empty());
        // Recent searches: newest first, no repeats.
        lib.add_recent_search("ray charles");
        lib.add_recent_search("python");
        lib.add_recent_search("Ray  Charles");
        assert_eq!(lib.recent_searches(), vec!["Ray Charles", "python"]);
        lib.clear_recent_searches();
        assert!(lib.recent_searches().is_empty());
        // Speed limit setting.
        let mut s = lib.settings();
        assert_eq!(s.speed_limit, 0);
        s.speed_limit = 1_000_000;
        lib.save_settings(&s).unwrap();
        assert_eq!(lib.settings().speed_limit, 1_000_000);
        assert_eq!(human_size(14_386_000_000), "14.4 GB");
        assert_eq!(human_size(296_000_000), "296 MB");
        assert_eq!(safe_name("a/b: c?"), "a_b_ c_");
        assert_eq!(esc("a<b & \"c\""), "a&lt;b &amp; &quot;c&quot;");
        drop(lib);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
