//! PersonalInputService (service/): the app that holds the macOS permissions and supervises
//! the services. It writes service/run/state.json; we control it with signals.

use std::path::{Path, PathBuf};

use anyhow::{anyhow, bail, Context, Result};
use serde_json::{json, Value};

extern "C" {
    fn kill(pid: i32, sig: i32) -> i32;
}
pub const SIGHUP: i32 = 1;
pub const SIGTERM: i32 = 15;

fn alive(pid: i64) -> bool {
    // SAFETY: signal 0 only checks that the process exists.
    pid > 0 && unsafe { kill(pid as i32, 0) } == 0
}

fn send(pid: i64, sig: i32) -> Result<()> {
    // SAFETY: plain kill(2) on a pid taken from the supervisor's state file.
    if pid <= 0 || unsafe { kill(pid as i32, sig) } != 0 { bail!("could not signal pid {pid}") }
    Ok(())
}

fn state_path(root: &Path) -> PathBuf { root.join("service/run/state.json") }
fn services_path(root: &Path) -> PathBuf { root.join("service/services.json") }
pub fn log_path(root: &Path, name: &str) -> PathBuf { root.join(format!("service/logs/{name}.log")) }

/// The supervisor's state, or None when it is not running.
pub fn state(root: &Path) -> Option<Value> {
    let v: Value = serde_json::from_str(&std::fs::read_to_string(state_path(root)).ok()?).ok()?;
    alive(v["pid"].as_i64()?).then_some(v)
}

pub fn service_pid(root: &Path, name: &str) -> Option<i64> {
    state(root)?["services"].as_array()?.iter()
        .find(|s| s["name"] == name)?["pid"].as_i64()
        .filter(|p| alive(*p))
}

pub fn installed() -> bool {
    let home = std::env::var("HOME").unwrap_or_default();
    Path::new(&home).join("Applications/PersonalInputService.app").exists()
        && Path::new(&home).join("Library/LaunchAgents/dev.smallboss.personal-input-service.plist").exists()
}

pub fn tail(path: &Path, n: usize) -> Vec<String> {
    let text = std::fs::read_to_string(path).unwrap_or_default();
    let lines: Vec<&str> = text.lines().collect();
    lines[lines.len().saturating_sub(n)..].iter().map(|s| s.to_string()).collect()
}

pub fn overview(root: &Path) -> Value {
    let defs: Value = std::fs::read_to_string(services_path(root)).ok()
        .and_then(|t| serde_json::from_str(&t).ok()).unwrap_or(json!([]));
    let names: Vec<String> = defs.as_array().map(|a| a.iter().filter_map(|d| d["name"].as_str().map(String::from)).collect()).unwrap_or_default();
    let mut logs = serde_json::Map::new();
    for n in names.iter().map(String::as_str).chain(["service"]) {
        logs.insert(n.into(), json!(tail(&log_path(root, n), 30)));
    }
    json!({ "installed": installed(), "state": state(root), "services": defs, "logs": logs })
}

pub fn signal(root: &Path, name: &str, sig: i32) -> Result<()> {
    let pid = service_pid(root, name).ok_or_else(|| anyhow!("{name} is not running"))?;
    send(pid, sig)
}

/// Turns a service on or off in services.json and tells the supervisor to re-read it.
pub fn set_enabled(root: &Path, name: &str, enabled: bool) -> Result<bool> {
    let path = services_path(root);
    let mut defs: Value = serde_json::from_str(&std::fs::read_to_string(&path)?)?;
    let svc = defs.as_array_mut().and_then(|a| a.iter_mut().find(|s| s["name"] == name))
        .ok_or_else(|| anyhow!("unknown service {name}"))?;
    svc["enabled"] = json!(enabled);
    std::fs::write(&path, serde_json::to_string_pretty(&defs)? + "\n").context("writing services.json")?;
    Ok(match state(root).and_then(|s| s["pid"].as_i64()) {
        Some(pid) => send(pid, SIGHUP).is_ok(),
        None => false,
    })
}
