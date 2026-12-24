use std::path::PathBuf;
use std::process::Command;

pub const APP_DIR_NAME: &str = "Libstow";

/// %LOCALAPPDATA%\Libstow, or the folder in LIBSTOW_HOME (portable use, tests).
pub fn data_dir() -> PathBuf {
    let dir = match std::env::var_os("LIBSTOW_HOME").filter(|h| !h.is_empty()) {
        Some(home) => PathBuf::from(home),
        None => dirs::data_local_dir()
            .unwrap_or_else(std::env::temp_dir)
            .join(APP_DIR_NAME),
    };
    let _ = std::fs::create_dir_all(&dir);
    dir
}

pub fn bin_dir() -> PathBuf {
    let dir = data_dir().join("bin");
    let _ = std::fs::create_dir_all(&dir);
    dir
}

pub fn kiwix_dir() -> PathBuf {
    bin_dir().join("kiwix")
}

pub fn kiwix_exe(name: &str) -> PathBuf {
    if cfg!(windows) {
        kiwix_dir().join(format!("{name}.exe"))
    } else {
        kiwix_dir().join(name)
    }
}

pub fn icons_dir() -> PathBuf {
    let dir = data_dir().join("icons");
    let _ = std::fs::create_dir_all(&dir);
    dir
}

/// The book list kiwix-serve reads (OPDS format).
pub fn library_xml() -> PathBuf {
    data_dir().join("library.xml")
}

/// Downloads\Libstow.
pub fn default_library_dir() -> PathBuf {
    dirs::download_dir()
        .or_else(dirs::home_dir)
        .unwrap_or_else(std::env::temp_dir)
        .join(APP_DIR_NAME)
}

/// A Command that never flashes a console window on Windows.
pub fn hidden_command(program: impl AsRef<std::ffi::OsStr>) -> Command {
    #[allow(unused_mut)]
    let mut cmd = Command::new(program);
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }
    cmd
}

pub fn now_millis() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}
