//! The local AI that writes answers: llama.cpp's llama-server running a small open model
//! (Qwen3.5) on 127.0.0.1. Both are downloaded once and checked against pinned SHA-256s.
//! The server starts on first use and stops after a while unused, to give memory back.

use std::fs::File;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::process::{Child, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use anyhow::{bail, Context, Result};
use sha2::{Digest, Sha256};

use crate::api::types::{AiModel, ToolProgress};
use crate::engine::{paths, tools};

const LLAMA_URL: &str = "https://github.com/ggml-org/llama.cpp/releases/download/b13683/llama-b13683-bin-win-cpu-x64.zip";
const LLAMA_SHA256: &str = "ccda6033fdd95d62093ff3239e4ffc5edaf4eb08691e7457c2bc840f85c8e545";
const LLAMA_SIZE: i64 = 27_768_909;
pub const LLAMA_VERSION: &str = "b13683";

pub struct ModelSpec {
    pub key: &'static str,
    pub name: &'static str,
    pub description: &'static str,
    pub file: &'static str,
    pub url: &'static str,
    pub sha256: &'static str,
    pub size: i64,
    /// Words of sources to give it: fewer for a faster answer.
    pub budget_words: usize,
}

pub const MODELS: &[ModelSpec] = &[
    ModelSpec {
        key: "careful",
        name: "Careful (Qwen3.5 2B)",
        description: "Sticks closely to your books and cites them well. Slower.",
        file: "Qwen3.5-2B-Q4_K_M.gguf",
        url: "https://huggingface.co/unsloth/Qwen3.5-2B-GGUF/resolve/main/Qwen3.5-2B-Q4_K_M.gguf",
        sha256: "aaf42c8b7c3cab2bf3d69c355048d4a0ee9973d48f16c731c0520ee914699223",
        size: 1_280_835_840,
        budget_words: 450,
    },
    ModelSpec {
        key: "quick",
        name: "Quick (Qwen3.5 0.8B)",
        description: "About twice as fast, but more likely to add things the sources don't say.",
        file: "Qwen3.5-0.8B-Q8_0.gguf",
        url: "https://huggingface.co/ggml-org/Qwen3.5-0.8B-GGUF/resolve/main/Qwen3.5-0.8B-Q8_0.gguf",
        sha256: "49738991d8d1441056f9048043a518bf61ff8c83bb51eed9b621358f7797da30",
        size: 833_590_240,
        budget_words: 520,
    },
];

pub fn spec(key: &str) -> &'static ModelSpec {
    MODELS.iter().find(|m| m.key == key).unwrap_or(&MODELS[0])
}

fn llama_dir() -> PathBuf {
    paths::bin_dir().join("llama")
}

fn models_dir() -> PathBuf {
    let d = paths::data_dir().join("models");
    let _ = std::fs::create_dir_all(&d);
    d
}

pub fn model_path(key: &str) -> PathBuf {
    models_dir().join(spec(key).file)
}

pub fn engine_installed() -> bool {
    llama_dir().join("llama-server.exe").exists()
}

pub fn model_installed(key: &str) -> bool {
    std::fs::metadata(model_path(key))
        .map(|m| m.len() as i64 == spec(key).size)
        .unwrap_or(false)
}

pub fn models() -> Vec<AiModel> {
    MODELS
        .iter()
        .map(|m| AiModel {
            key: m.key.into(),
            name: m.name.into(),
            description: m.description.into(),
            size: m.size,
            installed: model_installed(m.key),
        })
        .collect()
}

// ------------------------------------------------------------ installing

static INSTALLING: AtomicBool = AtomicBool::new(false);

/// Download the engine (if missing) and a model, reporting progress.
pub fn install(key: &str, report: &dyn Fn(ToolProgress)) -> Result<()> {
    if INSTALLING.swap(true, Ordering::SeqCst) {
        bail!("The AI is already being downloaded.");
    }
    let result = install_inner(key, report);
    INSTALLING.store(false, Ordering::SeqCst);
    match &result {
        Ok(()) => report(ToolProgress {
            stage: "done".into(),
            ..Default::default()
        }),
        Err(e) => report(ToolProgress {
            stage: "error".into(),
            message: format!("{e:#}"),
            ..Default::default()
        }),
    }
    result
}

fn install_inner(key: &str, report: &dyn Fn(ToolProgress)) -> Result<()> {
    if !cfg!(windows) {
        bail!("The AI can be installed on Windows only.");
    }
    let m = spec(key);
    let engine_needed = !engine_installed();
    let total = m.size + if engine_needed { LLAMA_SIZE } else { 0 };
    let client = tools::client()?;
    let mut base = 0i64;
    if engine_needed {
        let zip = paths::bin_dir().join("llama.zip.part");
        download_verified(&client, LLAMA_URL, &zip, LLAMA_SHA256, &|d| {
            report(ToolProgress {
                stage: "downloading".into(),
                downloaded: d,
                total,
                message: "the AI engine".into(),
            })
        })?;
        let staging = paths::bin_dir().join("llama.new");
        let _ = std::fs::remove_dir_all(&staging);
        extract_engine(&zip, &staging)?;
        let _ = std::fs::remove_file(&zip);
        stop();
        let _ = std::fs::remove_dir_all(llama_dir());
        std::fs::rename(&staging, llama_dir())?;
        base = LLAMA_SIZE;
    }
    if !model_installed(key) {
        let target = model_path(key);
        let part = target.with_extension("gguf.part");
        download_verified(&client, m.url, &part, m.sha256, &|d| {
            report(ToolProgress {
                stage: "downloading".into(),
                downloaded: base + d,
                total,
                message: m.name.into(),
            })
        })?;
        std::fs::rename(&part, &target)?;
    }
    Ok(())
}

/// Download to `dest` (resuming a partial file) and check its SHA-256.
fn download_verified(
    client: &reqwest::blocking::Client,
    url: &str,
    dest: &Path,
    sha256: &str,
    progress: &dyn Fn(i64),
) -> Result<()> {
    let mut attempt = 0;
    loop {
        let have = std::fs::metadata(dest).map(|m| m.len()).unwrap_or(0);
        let mut req = client.get(url);
        if have > 0 {
            req = req.header("Range", format!("bytes={have}-"));
        }
        let result = (|| -> Result<()> {
            let mut resp = req.send()?;
            if resp.status().as_u16() == 416 {
                return Ok(());
            }
            let resp_status = resp.status();
            if !resp_status.is_success() {
                bail!("the download server answered {resp_status}");
            }
            let resumed = resp_status.as_u16() == 206;
            let mut file = if resumed {
                std::fs::OpenOptions::new().append(true).open(dest)?
            } else {
                File::create(dest)?
            };
            let mut done = if resumed { have as i64 } else { 0 };
            let mut buf = vec![0u8; 512 * 1024];
            let mut last = Instant::now();
            loop {
                let n = resp.read(&mut buf)?;
                if n == 0 {
                    break;
                }
                file.write_all(&buf[..n])?;
                done += n as i64;
                if last.elapsed().as_millis() > 300 {
                    progress(done);
                    last = Instant::now();
                }
            }
            file.flush()?;
            Ok(())
        })();
        match result {
            Ok(()) => break,
            Err(e) => {
                attempt += 1;
                let now = std::fs::metadata(dest).map(|m| m.len()).unwrap_or(0);
                if now > have {
                    attempt = 1;
                }
                if attempt > 5 {
                    return Err(e).context("downloading the AI");
                }
                std::thread::sleep(Duration::from_secs(5 * attempt));
            }
        }
    }
    let mut file = File::open(dest)?;
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; 1024 * 1024];
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    if hex::encode(hasher.finalize()) != sha256 {
        drop(file);
        let _ = std::fs::remove_file(dest);
        bail!("The download was damaged on the way. Try again.");
    }
    Ok(())
}

/// The server and the libraries it needs; the other tools in the archive are left out.
fn extract_engine(zip_path: &Path, dest: &Path) -> Result<()> {
    let mut archive = zip::ZipArchive::new(File::open(zip_path)?)?;
    std::fs::create_dir_all(dest)?;
    for i in 0..archive.len() {
        let mut entry = archive.by_index(i)?;
        let Some(name) = entry
            .enclosed_name()
            .and_then(|p| p.file_name().map(|n| n.to_string_lossy().to_string()))
        else {
            continue;
        };
        let keep = name.ends_with(".dll") || name == "llama-server.exe" || name.starts_with("LICENSE");
        if entry.is_dir() || !keep {
            continue;
        }
        let mut out = File::create(dest.join(&name))?;
        std::io::copy(&mut entry, &mut out)?;
    }
    if !dest.join("llama-server.exe").exists() {
        bail!("The AI engine download didn't contain llama-server.");
    }
    Ok(())
}

pub fn remove_model(key: &str) -> Result<()> {
    stop();
    let p = model_path(key);
    if p.exists() {
        std::fs::remove_file(&p).with_context(|| format!("deleting {}", p.display()))?;
    }
    Ok(())
}

// ------------------------------------------------------------ the server

struct Running {
    child: Child,
    port: u16,
    model: String,
}

static SERVER: Mutex<Option<Running>> = Mutex::new(None);
static LAST_USED: Mutex<Option<Instant>> = Mutex::new(None);
static BUSY: AtomicBool = AtomicBool::new(false);
static WATCHER: std::sync::Once = std::sync::Once::new();

pub fn running() -> bool {
    SERVER
        .lock()
        .unwrap()
        .as_mut()
        .map(|r| r.child.try_wait().ok().flatten().is_none())
        .unwrap_or(false)
}

pub fn stop() {
    if let Some(mut r) = SERVER.lock().unwrap().take() {
        let _ = r.child.kill();
        let _ = r.child.wait();
    }
}

fn touch() {
    *LAST_USED.lock().unwrap() = Some(Instant::now());
}

/// The server's address, starting it with `key`'s model if needed.
/// `starting` is called when it has to be started (that takes a few seconds).
fn base_url(key: &str, starting: &dyn Fn()) -> Result<String> {
    let mut guard = SERVER.lock().unwrap();
    if let Some(r) = guard.as_mut() {
        if r.model == key && r.child.try_wait().ok().flatten().is_none() {
            return Ok(format!("http://127.0.0.1:{}", r.port));
        }
        let _ = r.child.kill();
        let _ = r.child.wait();
    }
    *guard = None;
    if !engine_installed() || !model_installed(key) {
        bail!("The AI isn't set up yet.");
    }
    starting();
    let port = TcpListener::bind(("127.0.0.1", 0))?.local_addr()?.port();
    let threads = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(4)
        .clamp(1, 8);
    let child = paths::hidden_command(llama_dir().join("llama-server.exe"))
        .arg("--model")
        .arg(model_path(key))
        .args(["--host", "127.0.0.1", "--port", &port.to_string()])
        .args(["--ctx-size", "4096", "--parallel", "1", "--threads", &threads.to_string()])
        .arg("--no-webui")
        .current_dir(llama_dir())
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .context("starting the AI")?;
    tie_to_this_process(&child);
    *guard = Some(Running {
        child,
        port,
        model: key.to_string(),
    });
    let base = format!("http://127.0.0.1:{port}");
    let client = tools::quick_client()?;
    let started = Instant::now();
    loop {
        if client
            .get(format!("{base}/health"))
            .send()
            .map(|r| r.status().is_success())
            .unwrap_or(false)
        {
            break;
        }
        if let Some(r) = guard.as_mut() {
            if let Ok(Some(status)) = r.child.try_wait() {
                *guard = None;
                bail!("The AI stopped while starting ({status}). The computer may be short of memory.");
            }
        }
        if started.elapsed() > Duration::from_secs(120) {
            bail!("The AI didn't start.");
        }
        std::thread::sleep(Duration::from_millis(250));
    }
    drop(guard);
    touch();
    WATCHER.call_once(|| {
        std::thread::spawn(|| loop {
            std::thread::sleep(Duration::from_secs(30));
            let idle = LAST_USED
                .lock()
                .unwrap()
                .map(|t| t.elapsed() > Duration::from_secs(10 * 60))
                .unwrap_or(false);
            if idle && !BUSY.load(Ordering::SeqCst) && running() {
                stop(); // give the memory back
            }
        });
    });
    Ok(base)
}

/// Close the server when Libstow closes, even if Libstow crashes: put it in a job
/// that is killed when the last handle to it (ours) goes away.
#[cfg(windows)]
fn tie_to_this_process(child: &Child) {
    use std::os::windows::io::AsRawHandle;
    use std::sync::OnceLock;
    use windows_sys::Win32::System::JobObjects::*;
    static JOB: OnceLock<usize> = OnceLock::new();
    let job = *JOB.get_or_init(|| unsafe {
        let job = CreateJobObjectW(std::ptr::null(), std::ptr::null());
        if job.is_null() {
            return 0;
        }
        let mut info: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = std::mem::zeroed();
        info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        SetInformationJobObject(
            job,
            JobObjectExtendedLimitInformation,
            &info as *const _ as *const core::ffi::c_void,
            std::mem::size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
        );
        job as usize
    });
    if job != 0 {
        unsafe {
            AssignProcessToJobObject(job as _, child.as_raw_handle() as _);
        }
    }
}

#[cfg(not(windows))]
fn tie_to_this_process(_child: &Child) {}

/// Load the model in the background so the first answer starts sooner.
pub fn warm_up(key: &str) {
    if running() || !engine_installed() || !model_installed(key) {
        return;
    }
    let key = key.to_string();
    std::thread::spawn(move || {
        if base_url(&key, &|| {}).is_ok() {
            touch();
        }
    });
}

/// How fast the last answer went, for time estimates.
#[derive(Debug, Clone, Copy, Default)]
pub struct Speed {
    /// Tokens of sources read per second.
    pub read: f64,
    /// Tokens written per second.
    pub write: f64,
}

/// Stream an answer. `on_text` gets each piece of text; return false from `keep_going`
/// to stop early. Returns the speed measured.
pub fn chat(
    key: &str,
    system: &str,
    user: &str,
    max_tokens: u32,
    starting: &dyn Fn(),
    on_text: &mut dyn FnMut(&str),
    keep_going: &dyn Fn() -> bool,
) -> Result<Speed> {
    BUSY.store(true, Ordering::SeqCst);
    let result = chat_inner(key, system, user, max_tokens, starting, on_text, keep_going);
    BUSY.store(false, Ordering::SeqCst);
    touch();
    result
}

fn chat_inner(
    key: &str,
    system: &str,
    user: &str,
    max_tokens: u32,
    starting: &dyn Fn(),
    on_text: &mut dyn FnMut(&str),
    keep_going: &dyn Fn() -> bool,
) -> Result<Speed> {
    let base = base_url(key, starting)?;
    let body = serde_json::json!({
        "messages": [
            {"role": "system", "content": system},
            {"role": "user", "content": user},
        ],
        "stream": true,
        "temperature": 0.2,
        "max_tokens": max_tokens,
        "cache_prompt": true,
        "chat_template_kwargs": {"enable_thinking": false},
    });
    // Reading the sources can take a minute on a slow PC before the first word.
    let client = reqwest::blocking::Client::builder()
        .user_agent(tools::UA)
        .timeout(Duration::from_secs(600))
        .build()?;
    let resp = client
        .post(format!("{base}/v1/chat/completions"))
        .header("Content-Type", "application/json")
        .body(body.to_string())
        .send()
        .context("Couldn't reach the AI")?;
    if !resp.status().is_success() {
        let status = resp.status();
        let text = resp.text().unwrap_or_default();
        bail!("The AI answered {status}: {}", text.chars().take(300).collect::<String>());
    }
    let mut speed = Speed::default();
    let reader = BufReader::new(resp);
    for line in reader.lines() {
        if !keep_going() {
            // Dropping the connection makes the server stop writing.
            break;
        }
        let line = line.context("The AI stopped answering")?;
        let Some(data) = line.strip_prefix("data: ") else {
            continue;
        };
        if data.trim() == "[DONE]" {
            break;
        }
        let Ok(v) = serde_json::from_str::<serde_json::Value>(data) else {
            continue;
        };
        if let Some(t) = v["choices"][0]["delta"]["content"].as_str() {
            if !t.is_empty() {
                on_text(t);
            }
        }
        if let Some(t) = v.get("timings") {
            speed.read = t["prompt_per_second"].as_f64().unwrap_or(0.0);
            speed.write = t["predicted_per_second"].as_f64().unwrap_or(0.0);
        }
    }
    Ok(speed)
}
