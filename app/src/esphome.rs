//! ESPHome devices: one `esphome/<name>.yaml` per device, built and flashed with the
//! `esphome` CLI (OTA after the first USB flash).

use std::path::{Path, PathBuf};

use anyhow::{bail, Result};
use regex::Regex;
use serde::Serialize;

pub fn dir(root: &Path) -> PathBuf { root.join("esphome") }

#[derive(Serialize)]
pub struct Device {
    pub file: String,
    pub name: Option<String>,
    pub friendly_name: Option<String>,
    pub board: Option<String>,
}

pub fn devices(root: &Path) -> Vec<Device> {
    let Ok(rd) = std::fs::read_dir(dir(root)) else { return vec![] };
    let sub = |text: &str, key: &str| {
        Regex::new(&format!(r#"(?m)^\s+{key}:\s*"?([^"\n#]+?)"?\s*$"#)).unwrap()
            .captures(text).map(|c| c[1].to_string())
    };
    let board_re = Regex::new(r"common/boards/([\w.-]+)\.yaml").unwrap();
    let mut list: Vec<Device> = rd.flatten().filter_map(|e| {
        let file = e.file_name().to_string_lossy().to_string();
        if !file.ends_with(".yaml") || file.starts_with("secrets") { return None }
        let text = std::fs::read_to_string(e.path()).unwrap_or_default();
        Some(Device {
            name: sub(&text, "name"),
            friendly_name: sub(&text, "friendly_name"),
            board: board_re.captures(&text).map(|c| c[1].to_string()),
            file,
        })
    }).collect();
    list.sort_by(|a, b| a.file.cmp(&b.file));
    list
}

pub fn boards(root: &Path) -> Vec<String> {
    let Ok(rd) = std::fs::read_dir(dir(root).join("common/boards")) else { return vec![] };
    let mut b: Vec<String> = rd.flatten()
        .filter_map(|e| e.file_name().to_string_lossy().strip_suffix(".yaml").map(String::from))
        .collect();
    b.sort();
    b
}

pub fn installed() -> bool {
    crate::tool_path().split(':').any(|d| Path::new(d).join("esphome").is_file())
}

pub fn has_secrets(root: &Path) -> bool { dir(root).join("secrets.yaml").exists() }

/// A device file must be a plain `<name>.yaml` directly in esphome/.
pub fn device_path(root: &Path, file: &str) -> Result<PathBuf> {
    if !Regex::new(r"^[a-z0-9][a-z0-9_-]*\.yaml$").unwrap().is_match(file) || file.starts_with("secrets") {
        bail!("invalid device file name")
    }
    let p = dir(root).join(file);
    if !p.exists() { bail!("{file} does not exist") }
    Ok(p)
}

/// Creates esphome/<name>.yaml from the README template.
pub fn create(root: &Path, name: &str, friendly: &str, board: &str) -> Result<String> {
    if !Regex::new(r"^[a-z0-9][a-z0-9-]{0,30}$").unwrap().is_match(name) {
        bail!("name must be lowercase letters, digits and dashes")
    }
    if friendly.contains(['"', '\n', '\\']) { bail!("friendly name has invalid characters") }
    if !boards(root).iter().any(|b| b == board) { bail!("unknown board {board}") }
    let file = format!("{name}.yaml");
    let p = dir(root).join(&file);
    if p.exists() { bail!("{file} already exists") }
    std::fs::write(&p, format!(
        "substitutions:\n  name: {name}\n  friendly_name: \"{friendly}\"\n\npackages:\n  base: !include common/base.yaml\n  board: !include common/boards/{board}.yaml\n"
    ))?;
    Ok(file)
}
