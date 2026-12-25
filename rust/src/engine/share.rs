//! Sharing the library on the home network: a second kiwix-serve that listens on every
//! IPv4 address, with Kiwix's own library page and search bar, for phones and other PCs.
//! It runs only while the user has it on, and closes with Libstow (--attachToProcess).

use std::net::{TcpListener, UdpSocket};
use std::process::{Child, Stdio};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use anyhow::{bail, Context, Result};
use qrcode::{Color, QrCode};

use crate::api::types::ShareStatus;
use crate::engine::{paths, server, tools};

struct Sharing {
    child: Child,
    port: u16,
}

static SHARING: Mutex<Option<Sharing>> = Mutex::new(None);

/// Start sharing (or keep sharing) and say where.
pub fn start() -> Result<ShareStatus> {
    let mut guard = SHARING.lock().unwrap();
    if let Some(s) = guard.as_mut() {
        if s.child.try_wait().ok().flatten().is_none() {
            let port = s.port;
            drop(guard);
            return Ok(status_for(port));
        }
    }
    *guard = None;
    if !tools::installed() {
        bail!("The reader isn't installed yet.");
    }
    // Make sure library.xml exists and is current.
    server::base_url()?;
    let port = [48180u16, 48181, 48182, 48183]
        .into_iter()
        .find(|p| TcpListener::bind(("0.0.0.0", *p)).is_ok())
        .context("no free network port for sharing")?;
    let mut child = paths::hidden_command(paths::kiwix_exe("kiwix-serve"))
        .arg("--address=ipv4")
        .arg(format!("--port={port}"))
        .arg("--monitorLibrary")
        .arg("--skipInvalid")
        .arg("--threads=2")
        .arg(format!("--attachToProcess={}", std::process::id()))
        .arg("--library")
        .arg(paths::library_xml())
        .current_dir(paths::kiwix_dir())
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .context("starting sharing")?;
    let client = tools::quick_client()?;
    let started = Instant::now();
    loop {
        if client
            .get(format!("http://127.0.0.1:{port}/catalog/v2/entries?count=1"))
            .send()
            .map(|r| r.status().is_success())
            .unwrap_or(false)
        {
            break;
        }
        if let Ok(Some(status)) = child.try_wait() {
            bail!("Sharing stopped when starting ({status}).");
        }
        if started.elapsed() > Duration::from_secs(15) {
            let _ = child.kill();
            bail!("Sharing didn't start.");
        }
        std::thread::sleep(Duration::from_millis(150));
    }
    *guard = Some(Sharing { child, port });
    drop(guard);
    Ok(status_for(port))
}

pub fn stop() {
    if let Some(mut s) = SHARING.lock().unwrap().take() {
        let _ = s.child.kill();
        let _ = s.child.wait();
    }
}

pub fn status() -> ShareStatus {
    let mut guard = SHARING.lock().unwrap();
    let alive = guard
        .as_mut()
        .map(|s| s.child.try_wait().ok().flatten().is_none())
        .unwrap_or(false);
    let Some(port) = guard.as_ref().filter(|_| alive).map(|s| s.port) else {
        *guard = None;
        return ShareStatus::default();
    };
    drop(guard);
    status_for(port)
}

fn status_for(port: u16) -> ShareStatus {
    let Some(ip) = lan_ip() else {
        return ShareStatus {
            sharing: true,
            error: "This PC isn't connected to a network. Connect to your Wi-Fi first.".into(),
            ..Default::default()
        };
    };
    let url = format!("http://{ip}:{port}");
    let (qr, qr_width) = qr(&url);
    ShareStatus {
        sharing: true,
        url,
        qr,
        qr_width,
        error: String::new(),
    }
}

/// This PC's address on the home network. Connecting a UDP socket sends nothing; it only
/// picks the network interface that would be used.
fn lan_ip() -> Option<String> {
    for target in ["192.168.1.1:80", "10.255.255.255:80", "8.8.8.8:80"] {
        let Ok(sock) = UdpSocket::bind("0.0.0.0:0") else {
            continue;
        };
        if sock.connect(target).is_err() {
            continue;
        }
        if let Ok(addr) = sock.local_addr() {
            let ip = addr.ip();
            if !ip.is_unspecified() && !ip.is_loopback() {
                return Some(ip.to_string());
            }
        }
    }
    None
}

pub fn qr(text: &str) -> (Vec<bool>, u32) {
    match QrCode::new(text.as_bytes()) {
        Ok(code) => {
            let width = code.width() as u32;
            let modules = code.to_colors().into_iter().map(|c| c == Color::Dark).collect();
            (modules, width)
        }
        Err(_) => (vec![], 0),
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn makes_qr_codes() {
        let (m, w) = super::qr("http://192.168.1.20:48180");
        assert!(w >= 21);
        assert_eq!(m.len(), (w * w) as usize);
        assert!(m.iter().any(|d| *d));
    }
}
