//! Razer Tartarus Pro: edits driver/config.yaml (validated by `personalinputd --check`),
//! reloads the launchd agent, and proxies the daemon's read-only live stream.

use std::path::{Path, PathBuf};

use anyhow::{anyhow, bail, Context, Result};
use serde::Serialize;
use tokio::process::Command;

pub const LIVE_URL: &str = "http://127.0.0.1:7745/api/live";
pub const PREVIEW_URL: &str = "http://127.0.0.1:7745/api/preview";
pub const CAPTURE_URL: &str = "http://127.0.0.1:7745/api/capture";
pub const CAPTURE_CANCEL_URL: &str = "http://127.0.0.1:7745/api/capture/cancel";

pub fn dir(root: &Path) -> PathBuf { root.join("driver") }
fn config_path(root: &Path) -> PathBuf { dir(root).join("config.yaml") }
fn daemon(root: &Path) -> PathBuf { dir(root).join("build/personalinputd") }

pub fn read_config(root: &Path) -> Result<serde_json::Value> {
    let text = std::fs::read_to_string(config_path(root)).context("reading driver/config.yaml")?;
    let v: serde_yaml::Value = serde_yaml::from_str(&text)?;
    Ok(serde_json::to_value(v)?)
}

const HEADER: &str = "# personalinputd config — written by the devices app (app/). Hand edits are fine too,\n\
# but saving from the app rewrites this file without comments.\n\
# Previous version: build/config.backup.yaml. Action reference: README.md\n\n";

/// Validates with the daemon's own parser, then replaces the config and reloads the daemon.
pub async fn write_config(root: &Path, cfg: &serde_json::Value) -> Result<bool> {
    let yaml = format!("{HEADER}{}", serde_yaml::to_string(cfg)?);
    let d = dir(root);
    let tmp = d.join(".config.check.yaml");
    std::fs::write(&tmp, &yaml)?;
    let bin = daemon(root);
    if !bin.exists() { let _ = std::fs::remove_file(&tmp); bail!("driver/build/personalinputd is missing — run `make -C driver daemon`") }
    let out = Command::new(&bin).arg("--config").arg(&tmp).arg("--check").output().await?;
    if !out.status.success() {
        let _ = std::fs::remove_file(&tmp);
        let msg = String::from_utf8_lossy(&out.stdout).to_string() + &String::from_utf8_lossy(&out.stderr);
        // Drop the timestamp + "config <path>:" prefix the daemon logs.
        let msg = msg.split_once("invalid config:").map(|(_, m)| format!("invalid config:{m}")).unwrap_or(msg);
        bail!("{}", msg.trim())
    }
    let path = config_path(root);
    let _ = std::fs::create_dir_all(d.join("build"));
    let _ = std::fs::copy(&path, d.join("build/config.backup.yaml"));
    std::fs::rename(&tmp, &path)?;
    Ok(reload(root).await)
}

/// Validates the current config (with the macro library) using the daemon's parser.
pub async fn check(root: &Path) -> Result<()> {
    let out = Command::new(daemon(root)).arg("--config").arg(config_path(root)).arg("--check").output().await?;
    if out.status.success() { return Ok(()) }
    let msg = String::from_utf8_lossy(&out.stdout).to_string() + &String::from_utf8_lossy(&out.stderr);
    bail!("{}", msg.split_once("invalid config:").map(|(_, m)| format!("Driver config:{m}")).unwrap_or(msg).trim())
}

/// SIGHUP to the running driver; false when it is not running.
pub async fn reload(root: &Path) -> bool {
    crate::service::signal(root, "personalinputd", crate::service::SIGHUP).is_ok()
}

#[derive(Serialize)]
pub struct Status {
    pub built: bool,
    pub service_running: bool,
    pub enabled: bool,
    pub running: bool,
    pub pid: Option<i64>,
    pub last_log: Vec<String>,
}

pub async fn status(root: &Path) -> Status {
    let state = crate::service::state(root);
    let entry = state.as_ref().and_then(|s| s["services"].as_array().and_then(|a| a.iter().find(|x| x["name"] == "personalinputd").cloned()));
    let pid = crate::service::service_pid(root, "personalinputd");
    Status {
        built: daemon(root).exists(),
        service_running: state.is_some(),
        enabled: entry.as_ref().and_then(|e| e["enabled"].as_bool()).unwrap_or(false),
        running: pid.is_some(),
        pid,
        last_log: crate::service::tail(&crate::service::log_path(root, "personalinputd"), 12),
    }
}

/// Input names, key names, media keys, effects — straight from the daemon.
pub async fn meta(root: &Path) -> Result<serde_json::Value> {
    let out = Command::new(daemon(root)).arg("--meta").output().await
        .map_err(|e| anyhow!("driver/build/personalinputd: {e} — run `make -C driver daemon`"))?;
    if !out.status.success() { bail!("personalinputd --meta failed") }
    Ok(serde_json::from_slice(&out.stdout)?)
}

// MARK: Logitech (logitech/config.yaml, loaded by personalinputd)

fn logitech_path(root: &Path) -> PathBuf { root.join("logitech/config.yaml") }

pub fn read_logitech(root: &Path) -> Result<serde_json::Value> {
    match std::fs::read_to_string(logitech_path(root)) {
        Ok(t) => Ok(serde_json::to_value(serde_yaml::from_str::<serde_yaml::Value>(&t)?)?),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(serde_json::json!({ "devices": {} })),
        Err(e) => Err(e.into()),
    }
}

const LOGI_HEADER: &str = "# Logitech devices — written by the devices app (Logitech page); loaded by personalinputd.\n\
# Reference: driver/README.md. Previous version: driver/build/logitech.backup.yaml\n\n";

/// Writes the Logitech config, validates it with the driver and reloads it; rolls back on errors.
pub async fn write_logitech(root: &Path, cfg: &serde_json::Value) -> Result<bool> {
    let path = logitech_path(root);
    let old = std::fs::read_to_string(&path).ok();
    std::fs::create_dir_all(path.parent().unwrap())?;
    std::fs::write(&path, format!("{LOGI_HEADER}{}", serde_yaml::to_string(cfg)?))?;
    if let Err(e) = check(root).await {
        match &old { Some(t) => std::fs::write(&path, t)?, None => std::fs::remove_file(&path)? }
        return Err(e);
    }
    if let Some(t) = old {
        let _ = std::fs::create_dir_all(dir(root).join("build"));
        let _ = std::fs::write(dir(root).join("build/logitech.backup.yaml"), t);
    }
    Ok(reload(root).await)
}

// MARK: Sofle driver keys (sofle-driver.yaml, loaded by personalinputd)

/// Slots the Sofle firmware can send and personalinputd intercepts (F21–F24 never reach macOS).
pub fn driver_slots() -> Vec<String> {
    let f: Vec<String> = (13..=20).map(|n| format!("f{n}")).collect();
    f.iter().cloned().chain(f.iter().map(|k| format!("shift+{k}"))).collect()
}

fn sofle_driver_path(root: &Path) -> PathBuf { root.join("sofle-driver.yaml") }

pub fn read_sofle_driver(root: &Path) -> Result<serde_json::Value> {
    let mut v = match std::fs::read_to_string(sofle_driver_path(root)) {
        Ok(t) => serde_json::to_value(serde_yaml::from_str::<serde_yaml::Value>(&t)?)?,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => serde_json::Value::Null,
        Err(e) => return Err(e.into()),
    };
    if !v.is_object() { v = serde_json::json!({}) }
    if !v["keys"].is_object() { v["keys"] = serde_json::json!({}) }
    if !v["positions"].is_object() { v["positions"] = serde_json::json!({}) }
    Ok(v)
}

const DRIVER_HEADER: &str = "# Sofle driver keys — written by the devices app (Sofle page); loaded by personalinputd.\n\
# keys: the Sofle's firmware sends F13…F20 (or Shift+F13…F20) on chosen keys; personalinputd swallows them\n\
# on this Mac and runs the action below instead (same actions as Tartarus inputs / Logitech buttons).\n\
# positions: keys bound to &none in firmware, acted on by physical position over the Sofle's position\n\
# channel (\"layer:position\", or \"position\" for any layer). They send nothing on other computers.\n\
# Previous version: driver/build/sofle-driver.backup.yaml\n\n";

/// Number of layers ZMK tracks (a 32-bit layer state).
const MAX_LAYERS: u32 = 32;

/// A `positions` key: "13" or "1:13" (layer:position), position < `key_count`.
pub fn valid_driver_position(k: &str, key_count: usize) -> bool {
    let num = |s: &str| (!s.is_empty() && s.len() <= 3 && s.bytes().all(|b| b.is_ascii_digit())).then(|| s.parse::<u32>().ok()).flatten();
    let pos_ok = |s: &str| num(s).is_some_and(|p| (p as usize) < key_count);
    match k.split_once(':') {
        Some((l, p)) => num(l).is_some_and(|l| l < MAX_LAYERS) && pos_ok(p),
        None => pos_ok(k),
    }
}

/// Shape checks before the driver's own validation.
pub fn validate_sofle_driver(cfg: &serde_json::Value, key_count: usize) -> Result<()> {
    let keys = cfg["keys"].as_object().context("`keys` must be a map")?;
    let slots = driver_slots();
    let mut errs = vec![];
    for (k, a) in keys {
        if !slots.contains(k) { errs.push(format!("unknown driver key '{k}' (f13…f20, shift+f13…shift+f20)")) }
        if !(a.is_object() || a.is_string()) { errs.push(format!("{k}: an action is a key spec or a map")) }
    }
    match &cfg["positions"] {
        serde_json::Value::Null => {}
        serde_json::Value::Object(ps) => for (k, a) in ps {
            if !valid_driver_position(k, key_count) {
                errs.push(format!("bad driver position '{k}' (\"13\" or \"layer:position\" like \"1:13\"; positions 0–{}, layers 0–{})", key_count - 1, MAX_LAYERS - 1))
            }
            if !(a.is_object() || a.is_string()) { errs.push(format!("position {k}: an action is a key spec or a map")) }
        },
        _ => errs.push("`positions` must be a map".to_string()),
    }
    if let Some(extra) = cfg.as_object().and_then(|o| o.keys().find(|k| *k != "keys" && *k != "positions")) { errs.push(format!("unknown setting '{extra}'")) }
    if errs.is_empty() { Ok(()) } else { bail!("{}", errs.join("\n")) }
}

/// Writes sofle-driver.yaml, validates it with the driver and reloads it; rolls back on errors.
pub async fn write_sofle_driver(root: &Path, cfg: &serde_json::Value, key_count: usize) -> Result<bool> {
    validate_sofle_driver(cfg, key_count)?;
    let path = sofle_driver_path(root);
    let old = std::fs::read_to_string(&path).ok();
    std::fs::write(&path, format!("{DRIVER_HEADER}{}", serde_yaml::to_string(cfg)?))?;
    if let Err(e) = check(root).await {
        match &old { Some(t) => std::fs::write(&path, t)?, None => std::fs::remove_file(&path)? }
        return Err(e);
    }
    if let Some(t) = old {
        let _ = std::fs::create_dir_all(dir(root).join("build"));
        let _ = std::fs::write(dir(root).join("build/sofle-driver.backup.yaml"), t);
    }
    Ok(reload(root).await)
}

#[cfg(test)]
mod driver_tests {
    use super::*;

    #[test]
    fn driver_positions_are_validated() {
        assert!(valid_driver_position("13", 60));
        assert!(valid_driver_position("0:59", 60));
        assert!(valid_driver_position("31:0", 60));
        for bad in ["60", "32:1", "1:", ":1", "a", "1:2:3", "-1", "1:x", "", "0013"] {
            assert!(!valid_driver_position(bad, 60), "{bad}");
        }
        let ok = serde_json::json!({ "keys": { "f13": "escape" }, "positions": { "1:13": { "media": "play" }, "7": "escape" } });
        assert!(validate_sofle_driver(&ok, 60).is_ok());
        assert!(validate_sofle_driver(&serde_json::json!({ "keys": {} }), 60).is_ok());
        let bad = serde_json::json!({ "keys": {}, "positions": { "1:99": "escape", "3": 5 } });
        let e = validate_sofle_driver(&bad, 60).unwrap_err().to_string();
        assert!(e.contains("'1:99'") && e.contains("position 3"), "{e}");
        assert!(validate_sofle_driver(&serde_json::json!({ "keys": {}, "positions": [] }), 60).is_err());
    }
}
