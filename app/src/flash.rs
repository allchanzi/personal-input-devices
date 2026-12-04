//! Sofle firmware: GitHub Actions builds (via `gh`), downloaded artifacts, and copying a
//! `.uf2` onto a nice!nano in bootloader mode.

use std::path::{Path, PathBuf};

use anyhow::{bail, Context, Result};
use serde::Serialize;
use tokio::process::Command;

pub const BOOTLOADER_VOLUME: &str = "/Volumes/NICENANO";
pub const WORKFLOW: &str = "build.yml";

pub fn cache_dir(root: &Path) -> PathBuf { root.join("app/cache/runs") }

pub async fn gh_json(root: &Path, args: &[&str]) -> Result<serde_json::Value> {
    let out = Command::new("gh").args(args).current_dir(root).env("PATH", crate::tool_path()).output().await
        .context("running gh (is the GitHub CLI installed?)")?;
    if !out.status.success() {
        bail!("gh {}: {}", args.join(" "), String::from_utf8_lossy(&out.stderr).trim())
    }
    Ok(serde_json::from_slice(&out.stdout)?)
}

pub async fn builds(root: &Path) -> Result<serde_json::Value> {
    gh_json(root, &[
        "run", "list", "--workflow", WORKFLOW, "-L", "15", "--json",
        "databaseId,headSha,headBranch,status,conclusion,createdAt,displayTitle,url,event",
    ]).await
}

#[derive(Serialize)]
pub struct Firmware {
    pub run_id: u64,
    pub files: Vec<FirmwareFile>,
}

#[derive(Serialize)]
pub struct FirmwareFile {
    pub name: String,
    /// "left", "right", "reset" or "other"
    pub side: String,
    pub size: u64,
}

fn side_of(name: &str) -> &'static str {
    let n = name.to_lowercase();
    if n.contains("reset") { "reset" } else if n.contains("left") { "left" } else if n.contains("right") { "right" } else { "other" }
}

fn uf2_files(dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(rd) = std::fs::read_dir(dir) else { return };
    for e in rd.flatten() {
        let p = e.path();
        if p.is_dir() { uf2_files(&p, out) } else if p.extension().is_some_and(|x| x == "uf2") { out.push(p) }
    }
}

pub fn downloaded(root: &Path) -> Vec<Firmware> {
    let mut list = vec![];
    let Ok(rd) = std::fs::read_dir(cache_dir(root)) else { return list };
    for e in rd.flatten() {
        let Some(run_id) = e.file_name().to_str().and_then(|s| s.parse().ok()) else { continue };
        let mut files = vec![];
        uf2_files(&e.path(), &mut files);
        let mut files: Vec<FirmwareFile> = files.iter().map(|p| FirmwareFile {
            name: p.file_name().unwrap().to_string_lossy().into(),
            side: side_of(&p.to_string_lossy()).into(),
            size: p.metadata().map(|m| m.len()).unwrap_or(0),
        }).collect();
        files.sort_by(|a, b| a.name.cmp(&b.name));
        if !files.is_empty() { list.push(Firmware { run_id, files }) }
    }
    list.sort_by(|a, b| b.run_id.cmp(&a.run_id));
    list
}

pub fn find_file(root: &Path, run_id: u64, name: &str) -> Option<PathBuf> {
    let mut files = vec![];
    uf2_files(&cache_dir(root).join(run_id.to_string()), &mut files);
    files.into_iter().find(|p| p.file_name().is_some_and(|n| n == name))
}

#[derive(Serialize)]
pub struct Bootloader {
    pub mounted: bool,
    pub info: Option<String>,
}

pub fn bootloader() -> Bootloader {
    let p = Path::new(BOOTLOADER_VOLUME);
    Bootloader {
        mounted: p.is_dir(),
        info: std::fs::read_to_string(p.join("INFO_UF2.TXT")).ok().map(|s| s.lines().take(3).collect::<Vec<_>>().join("\n")),
    }
}

/// Copies the image onto the bootloader drive. The board reboots as soon as the write
/// completes, so an I/O error at the very end with the drive already gone counts as success.
pub async fn flash(file: &Path) -> Result<String> {
    let vol = Path::new(BOOTLOADER_VOLUME);
    if !vol.is_dir() { bail!("{BOOTLOADER_VOLUME} is not mounted — double-tap reset on the half first") }
    let dest = vol.join(file.file_name().unwrap());
    // Write only the bytes: fs::copy on macOS also copies extended attributes (quarantine,
    // provenance), which the UF2 FAT drive rejects or which race its auto-eject.
    let bytes = tokio::fs::read(file).await.context("reading firmware")?;
    let n = bytes.len();
    match tokio::fs::write(&dest, bytes).await {
        Ok(()) => Ok(format!("copied {n} bytes; the board is rebooting")),
        Err(e) => {
            // The bootloader ejects the drive as soon as the image is complete; give it a moment.
            tokio::time::sleep(std::time::Duration::from_millis(1500)).await;
            if !vol.is_dir() { Ok(format!("copied; drive ejected during write ({e}), which is normal")) }
            else { Err(e).context("copying firmware") }
        }
    }
}
