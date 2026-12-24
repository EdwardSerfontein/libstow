//! Runs kiwix-serve on 127.0.0.1 to serve book pages, search and suggestions to the reader.
//! It reads library.xml, which Libstow writes, and reloads it when it changes.

use std::collections::HashMap;
use std::net::TcpListener;
use std::process::{Child, Stdio};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use anyhow::{bail, Context, Result};

use crate::engine::{catalog, paths, tools};

struct Running {
    child: Child,
    port: u16,
}

static SERVER: Mutex<Option<Running>> = Mutex::new(None);
/// Book id → content name, as the running server names them.
static CONTENT: Mutex<Option<HashMap<String, String>>> = Mutex::new(None);

/// The server's address (http://127.0.0.1:port), starting it if needed.
pub fn base_url() -> Result<String> {
    let mut guard = SERVER.lock().unwrap();
    if let Some(r) = guard.as_mut() {
        if r.child.try_wait().ok().flatten().is_none() {
            return Ok(format!("http://127.0.0.1:{}", r.port));
        }
    }
    let previous_port = guard.as_ref().map(|r| r.port);
    *guard = None;
    if !tools::installed() {
        bail!("The reader isn't installed yet.");
    }
    if !paths::library_xml().exists() {
        std::fs::write(paths::library_xml(), empty_library())?;
    }
    // Keep the same port across restarts so open pages keep working.
    let port = previous_port
        .filter(|p| TcpListener::bind(("127.0.0.1", *p)).is_ok())
        .or_else(free_port)
        .context("no free network port for the reader")?;
    let child = paths::hidden_command(paths::kiwix_exe("kiwix-serve"))
        .arg("--address=127.0.0.1")
        .arg(format!("--port={port}"))
        .arg("--monitorLibrary")
        .arg("--nosearchbar")
        .arg("--skipInvalid")
        .arg(format!("--attachToProcess={}", std::process::id()))
        .arg("--library")
        .arg(paths::library_xml())
        .current_dir(paths::kiwix_dir())
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .context("starting the reader")?;
    *guard = Some(Running { child, port });
    let base = format!("http://127.0.0.1:{port}");
    let started = Instant::now();
    let client = tools::quick_client()?;
    loop {
        if client
            .get(format!("{base}/catalog/v2/entries?count=1"))
            .send()
            .map(|r| r.status().is_success())
            .unwrap_or(false)
        {
            break;
        }
        if let Some(r) = guard.as_mut() {
            if let Ok(Some(status)) = r.child.try_wait() {
                *guard = None;
                bail!("The reader stopped when starting ({status}).");
            }
        }
        if started.elapsed() > Duration::from_secs(15) {
            bail!("The reader didn't start.");
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    *CONTENT.lock().unwrap() = None;
    Ok(base)
}

/// Stop the server (to free a file it holds open). The next request starts it again.
pub fn stop() {
    if let Some(mut r) = SERVER.lock().unwrap().take() {
        let _ = r.child.kill();
        let _ = r.child.wait();
    }
    *CONTENT.lock().unwrap() = None;
}

pub fn port() -> Option<u16> {
    SERVER.lock().unwrap().as_ref().map(|r| r.port)
}

/// The library file changed: forget the content names.
pub fn library_changed() {
    *CONTENT.lock().unwrap() = None;
}

/// The content name the server gives a book, waiting briefly for a just-added book
/// to appear (the server re-reads the library within a second or two).
pub fn content_name(book_id: &str) -> Result<String> {
    let started = Instant::now();
    loop {
        if let Some(map) = CONTENT.lock().unwrap().as_ref() {
            if let Some(c) = map.get(book_id) {
                return Ok(c.clone());
            }
        }
        let map = load_content_names()?;
        let found = map.get(book_id).cloned();
        *CONTENT.lock().unwrap() = Some(map);
        if let Some(c) = found {
            return Ok(c);
        }
        if started.elapsed() > Duration::from_secs(6) {
            bail!("This book can't be opened. The file may be damaged or missing.");
        }
        std::thread::sleep(Duration::from_millis(300));
    }
}

/// The reverse: which book a content name belongs to.
pub fn book_for_content(content: &str) -> Option<String> {
    let lookup = |map: &HashMap<String, String>| {
        map.iter()
            .find(|(_, c)| c.as_str() == content)
            .map(|(id, _)| id.clone())
    };
    if let Some(map) = CONTENT.lock().unwrap().as_ref() {
        if let Some(id) = lookup(map) {
            return Some(id);
        }
    }
    let map = load_content_names().ok()?;
    let found = lookup(&map);
    *CONTENT.lock().unwrap() = Some(map);
    found
}

fn load_content_names() -> Result<HashMap<String, String>> {
    let base = base_url()?;
    let xml = tools::quick_client()?
        .get(format!("{base}/catalog/v2/entries?count=-1"))
        .send()?
        .error_for_status()?
        .text()?;
    Ok(catalog::content_names(&xml))
}

fn free_port() -> Option<u16> {
    // Prefer a fixed, rarely used port so addresses stay the same between runs.
    for p in [48151u16, 48152, 48153] {
        if TcpListener::bind(("127.0.0.1", p)).is_ok() {
            return Some(p);
        }
    }
    TcpListener::bind(("127.0.0.1", 0))
        .ok()?
        .local_addr()
        .ok()
        .map(|a| a.port())
}

pub fn empty_library() -> String {
    format!("{}</feed>\n", library_header())
}

pub fn library_header() -> &'static str {
    "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<feed xmlns=\"http://www.w3.org/2005/Atom\" \
     xmlns:dc=\"http://purl.org/dc/terms/\" xmlns:kiwix=\"https://kiwix.org/namespace/opds\" \
     xmlns:opds=\"https://specs.opds.io/opds-1.2\">\n"
}
