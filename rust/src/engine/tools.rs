//! kiwix-tools: the program that reads ZIM files and serves their pages to the reader.
//! Downloaded once from download.kiwix.org and checked against a pinned SHA-256.

use std::fs::File;
use std::io::{Read, Write};
use std::path::Path;

use anyhow::{bail, Context, Result};
use sha2::{Digest, Sha256};

use crate::api::types::ToolProgress;
use crate::engine::paths;

pub const UA: &str = concat!("Libstow/", env!("CARGO_PKG_VERSION"));

const KIWIX_URL: &str =
    "https://download.kiwix.org/release/kiwix-tools/kiwix-tools_win-x86_64-4.0.0.zip";
const KIWIX_SHA256: &str = "cb825b9207b59932787901fed21f9dae3af0aaef98e61d3dfba27d8f98bad168";
const KIWIX_SIZE: i64 = 18_350_233;
pub const KIWIX_VERSION: &str = "4.0.0";

/// An HTTP client for downloads: no overall time limit, but gives up when the
/// connection stalls for two minutes (in blocking mode the timeout applies per read).
pub fn client() -> Result<reqwest::blocking::Client> {
    Ok(reqwest::blocking::Client::builder()
        .user_agent(UA)
        .timeout(std::time::Duration::from_secs(120))
        .connect_timeout(std::time::Duration::from_secs(20))
        .build()?)
}

/// A client for small requests (catalog pages, checksums).
pub fn quick_client() -> Result<reqwest::blocking::Client> {
    Ok(reqwest::blocking::Client::builder()
        .user_agent(UA)
        .timeout(std::time::Duration::from_secs(30))
        .connect_timeout(std::time::Duration::from_secs(15))
        .build()?)
}

pub fn installed() -> bool {
    paths::kiwix_exe("kiwix-serve").exists() && paths::kiwix_exe("kiwix-manage").exists()
}

pub fn install(report: &dyn Fn(ToolProgress)) -> Result<()> {
    let result = install_inner(report);
    match &result {
        Ok(()) => report(ToolProgress {
            stage: "done".into(),
            downloaded: KIWIX_SIZE,
            total: KIWIX_SIZE,
            message: String::new(),
        }),
        Err(e) => report(ToolProgress {
            stage: "error".into(),
            message: format!("{e:#}"),
            ..Default::default()
        }),
    }
    result
}

fn install_inner(report: &dyn Fn(ToolProgress)) -> Result<()> {
    if !cfg!(windows) {
        bail!("Libstow installs its reader on Windows only.");
    }
    let client = client()?;
    let zip_path = paths::bin_dir().join("kiwix-tools.zip.part");
    let mut resp = client
        .get(KIWIX_URL)
        .send()
        .and_then(|r| r.error_for_status())
        .context("downloading the Kiwix reader")?;
    let total = resp.content_length().map(|v| v as i64).unwrap_or(KIWIX_SIZE);
    let mut file = File::create(&zip_path)?;
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; 256 * 1024];
    let mut done = 0i64;
    let mut last = std::time::Instant::now();
    loop {
        let n = resp.read(&mut buf).context("downloading the Kiwix reader")?;
        if n == 0 {
            break;
        }
        file.write_all(&buf[..n])?;
        hasher.update(&buf[..n]);
        done += n as i64;
        if last.elapsed().as_millis() > 150 {
            report(ToolProgress {
                stage: "downloading".into(),
                downloaded: done,
                total,
                message: String::new(),
            });
            last = std::time::Instant::now();
        }
    }
    file.flush()?;
    drop(file);
    let hash = hex::encode(hasher.finalize());
    if hash != KIWIX_SHA256 {
        let _ = std::fs::remove_file(&zip_path);
        bail!("The downloaded Kiwix reader did not match its checksum. Try again.");
    }
    report(ToolProgress {
        stage: "installing".into(),
        downloaded: done,
        total,
        message: String::new(),
    });
    let dest = paths::kiwix_dir();
    let staging = paths::bin_dir().join("kiwix.new");
    let _ = std::fs::remove_dir_all(&staging);
    extract_all(&zip_path, &staging)?;
    let _ = std::fs::remove_file(&zip_path);
    if dest.exists() {
        std::fs::remove_dir_all(&dest)
            .context("replacing the Kiwix reader (is it still running?)")?;
    }
    std::fs::rename(&staging, &dest)?;
    Ok(())
}

fn extract_all(zip_path: &Path, dest: &Path) -> Result<()> {
    let mut archive = zip::ZipArchive::new(File::open(zip_path)?)?;
    std::fs::create_dir_all(dest)?;
    for i in 0..archive.len() {
        let mut entry = archive.by_index(i)?;
        if entry.is_dir() {
            continue;
        }
        // Only plain file names: the archive is flat.
        let Some(name) = entry
            .enclosed_name()
            .and_then(|p| p.file_name().map(|n| n.to_owned()))
        else {
            continue;
        };
        let mut out = File::create(dest.join(name))?;
        std::io::copy(&mut entry, &mut out)?;
    }
    Ok(())
}
