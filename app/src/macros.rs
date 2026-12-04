//! Shared macro library (macros.yaml at the repo root), used by the Tartarus (`use: id`)
//! and the Sofle (`&m_<id>`, generated into a managed block of sofle.keymap).

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};

use anyhow::{bail, Context, Result};
use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::Value;

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct Library {
    #[serde(default)]
    pub macros: BTreeMap<String, Macro>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Macro {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    pub steps: Vec<BTreeMap<String, Value>>,
}

pub fn path(root: &Path) -> PathBuf { root.join("macros.yaml") }

pub fn load(root: &Path) -> Result<Library> {
    match std::fs::read_to_string(path(root)) {
        Ok(t) => Ok(serde_yaml::from_str::<Option<Library>>(&t)?.unwrap_or_default()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Library::default()),
        Err(e) => Err(e.into()),
    }
}

const HEADER: &str = "# Shared macro library for every device in this repo (edited on the web app's Macros page).\n\
#   Tartarus:  an input with `use: <id>`         Sofle:  the binding `&m_<id>`\n\
# Steps: key: \"alt+1\" | text: \"hello\" | delay: 50 (ms) | media: play | shell: \"…\" (Tartarus & mice only)\n\
# A macro with a single key step is held while the key is held (e.g. alt+1).\n";

pub fn save(root: &Path, lib: &Library) -> Result<()> {
    std::fs::write(path(root), format!("{HEADER}{}", serde_yaml::to_string(lib)?)).context("writing macros.yaml")
}

pub const STEP_KINDS: &[&str] = &["key", "text", "delay", "media", "shell"];
const MODS: &[(&str, &str)] = &[
    ("cmd", "LG"), ("command", "LG"), ("shift", "LS"), ("alt", "LA"), ("option", "LA"), ("opt", "LA"),
    ("ctrl", "LC"), ("control", "LC"),
];
const MOD_KEYS: &[(&str, &str)] = &[
    ("cmd", "LEFT_GUI"), ("command", "LEFT_GUI"), ("shift", "LEFT_SHIFT"), ("alt", "LEFT_ALT"),
    ("option", "LEFT_ALT"), ("opt", "LEFT_ALT"), ("ctrl", "LEFT_CONTROL"), ("control", "LEFT_CONTROL"),
];

/// Tartarus key name (as in personalinputd's Output.swift) → ZMK keycode.
fn zmk_key(k: &str) -> Option<String> {
    let fixed = match k {
        "return" | "enter" => "RETURN", "tab" => "TAB", "space" => "SPACE",
        "backspace" | "delete" => "BACKSPACE", "forward_delete" => "DELETE", "escape" | "esc" => "ESCAPE",
        "capslock" => "CAPS", "left" => "LEFT", "right" => "RIGHT", "up" => "UP", "down" => "DOWN",
        "home" => "HOME", "end" => "END", "pageup" => "PAGE_UP", "pagedown" => "PAGE_DOWN",
        "=" | "equal" => "EQUAL", "-" | "minus" => "MINUS", "[" => "LEFT_BRACKET", "]" => "RIGHT_BRACKET",
        "\\" | "backslash" => "BACKSLASH", ";" | "semicolon" => "SEMICOLON", "'" | "quote" => "SINGLE_QUOTE",
        "," | "comma" => "COMMA", "." | "period" => "DOT", "/" | "slash" => "SLASH", "`" | "grave" => "GRAVE",
        _ => "",
    };
    if !fixed.is_empty() { return Some(fixed.into()) }
    if k.len() == 1 {
        let c = k.chars().next()?;
        if c.is_ascii_lowercase() { return Some(c.to_ascii_uppercase().to_string()) }
        if c.is_ascii_digit() { return Some(format!("N{c}")) }
    }
    if let Some(n) = k.strip_prefix('f').and_then(|n| n.parse::<u8>().ok()).filter(|n| (1..=24).contains(n)) {
        return Some(format!("F{n}"));
    }
    MOD_KEYS.iter().find(|(m, _)| *m == k).map(|(_, z)| z.to_string())
}

/// "cmd+shift+4" → "LG(LS(N4))"
pub fn zmk_combo(spec: &str) -> Result<String> {
    let parts: Vec<String> = spec.to_lowercase().split('+').map(|p| p.trim().to_string()).collect();
    let (last, mods) = parts.split_last().context("empty key")?;
    let mut out = zmk_key(last).with_context(|| format!("key '{last}' has no ZMK equivalent"))?;
    for m in mods.iter().rev() {
        let w = MODS.iter().find(|(n, _)| n == m).with_context(|| format!("modifier '{m}' has no ZMK equivalent"))?.1;
        out = format!("{w}({out})");
    }
    Ok(out)
}

fn zmk_char(c: char) -> Option<String> {
    let s = match c {
        'a'..='z' => return Some(c.to_ascii_uppercase().to_string()),
        'A'..='Z' => return Some(format!("LS({c})")),
        '0'..='9' => return Some(format!("N{c}")),
        ' ' => "SPACE", '\n' => "RETURN", '\t' => "TAB",
        '!' => "EXCLAMATION", '@' => "AT_SIGN", '#' => "HASH", '$' => "DOLLAR", '%' => "PERCENT",
        '^' => "CARET", '&' => "AMPERSAND", '*' => "ASTERISK", '(' => "LEFT_PARENTHESIS", ')' => "RIGHT_PARENTHESIS",
        '-' => "MINUS", '_' => "UNDERSCORE", '=' => "EQUAL", '+' => "PLUS", '[' => "LEFT_BRACKET",
        ']' => "RIGHT_BRACKET", '{' => "LEFT_BRACE", '}' => "RIGHT_BRACE", '\\' => "BACKSLASH", '|' => "PIPE",
        ';' => "SEMICOLON", ':' => "COLON", '\'' => "SINGLE_QUOTE", '"' => "DOUBLE_QUOTES", ',' => "COMMA",
        '<' => "LESS_THAN", '.' => "DOT", '>' => "GREATER_THAN", '/' => "SLASH", '?' => "QUESTION",
        '`' => "GRAVE", '~' => "TILDE",
        _ => return None,
    };
    Some(s.into())
}

fn zmk_media(m: &str) -> Option<&'static str> {
    Some(match m {
        "volume_up" => "C_VOL_UP", "volume_down" => "C_VOL_DN", "mute" => "C_MUTE", "play" => "C_PP",
        "next" => "C_NEXT", "previous" => "C_PREV", "brightness_up" => "C_BRI_UP", "brightness_down" => "C_BRI_DN",
        _ => return None,
    })
}

fn step_kind(step: &BTreeMap<String, Value>) -> Result<(&str, &Value)> {
    if step.len() != 1 { bail!("each step needs exactly one of {}", STEP_KINDS.join(", ")) }
    let (k, v) = step.iter().next().unwrap();
    if !STEP_KINDS.contains(&k.as_str()) { bail!("unknown step '{k}'") }
    Ok((k.as_str(), v))
}

/// The `bindings` of a ZMK macro behaviour for this macro, or why it cannot run on ZMK.
pub fn zmk_bindings(m: &Macro) -> Result<String> {
    // A single key: press on key down, release on key up (holdable, like the Tartarus).
    if let [step] = m.steps.as_slice() {
        if let ("key", v) = step_kind(step)? {
            let k = zmk_combo(v.as_str().unwrap_or_default())?;
            return Ok(format!("<&macro_press &kp {k}>, <&macro_pause_for_release>, <&macro_release &kp {k}>"));
        }
    }
    let mut parts = vec![];
    for step in &m.steps {
        match step_kind(step)? {
            ("key", v) => parts.push(format!("<&macro_tap &kp {}>", zmk_combo(v.as_str().unwrap_or_default())?)),
            ("text", v) => {
                let t = v.as_str().unwrap_or_default();
                let keys: Vec<String> = t.chars()
                    .map(|c| zmk_char(c).map(|k| format!("&kp {k}")).with_context(|| format!("character '{c}' cannot be typed by ZMK")))
                    .collect::<Result<_>>()?;
                if !keys.is_empty() { parts.push(format!("<&macro_tap {}>", keys.join(" "))) }
            }
            ("delay", v) => parts.push(format!("<&macro_wait_time {}>", v.as_u64().context("delay must be a number of ms")?)),
            ("media", v) => parts.push(format!("<&macro_tap &kp {}>",
                zmk_media(v.as_str().unwrap_or_default()).context("unknown media key")?)),
            ("shell", _) => bail!("shell commands only run on the Tartarus"),
            _ => unreachable!(),
        }
    }
    Ok(parts.join(", "))
}

/// Structural checks (ids, step shapes); `key_names` are the Tartarus key names.
pub fn validate(lib: &Library, key_names: &BTreeSet<String>) -> Vec<String> {
    let id_re = Regex::new(r"^[a-z][a-z0-9_]{0,30}$").unwrap();
    let mut errs = vec![];
    for (id, m) in &lib.macros {
        if !id_re.is_match(id) { errs.push(format!("'{id}': ids are lowercase letters, digits and _ (start with a letter)")) }
        if m.steps.is_empty() { errs.push(format!("{id}: no steps")) }
        if m.name.as_deref().is_some_and(|n| n.contains(['\n', '"'])) { errs.push(format!("{id}: invalid name")) }
        for (i, step) in m.steps.iter().enumerate() {
            match step_kind(step) {
                Err(e) => errs.push(format!("{id} step {}: {e}", i + 1)),
                Ok(("key", v)) => {
                    let spec = v.as_str().unwrap_or_default().to_lowercase();
                    let parts: Vec<&str> = spec.split('+').map(str::trim).collect();
                    let (last, mods) = parts.split_last().unwrap();
                    let mod_ok = mods.iter().all(|m| MODS.iter().any(|(n, _)| n == m) || *m == "fn");
                    if !mod_ok || !(key_names.contains(*last) || MOD_KEYS.iter().any(|(n, _)| n == last) || *last == "fn") {
                        errs.push(format!("{id} step {}: unknown key '{spec}'", i + 1))
                    }
                }
                Ok(("text", v)) if !v.is_string() => errs.push(format!("{id} step {}: text must be a string", i + 1)),
                Ok(("delay", v)) if v.as_u64().is_none_or(|d| d > 10_000) => errs.push(format!("{id} step {}: delay is 0–10000 ms", i + 1)),
                Ok(("media", v)) if zmk_media(v.as_str().unwrap_or_default()).is_none() => errs.push(format!("{id} step {}: unknown media key", i + 1)),
                Ok(("shell", v)) if v.as_str().is_none_or(str::is_empty) => errs.push(format!("{id} step {}: empty shell command", i + 1)),
                Ok(_) => {}
            }
        }
    }
    errs
}

/// `&m_<id>` references in Sofle bindings.
pub fn sofle_refs(k: &crate::zmk::Keymap) -> BTreeSet<String> {
    k.layers.iter().flat_map(|l| l.bindings.iter().chain(&l.sensor_bindings))
        .filter_map(|b| b.split_whitespace().next()?.strip_prefix("&m_").map(String::from))
        .collect()
}

/// The devicetree nodes for the macros used on the Sofle.
pub fn sofle_block(lib: &Library, used: &BTreeSet<String>) -> Result<String> {
    let mut nodes = String::new();
    for id in used {
        let m = lib.macros.get(id).with_context(|| format!("the Sofle uses &m_{id}, which is not in macros.yaml"))?;
        let b = zmk_bindings(m).with_context(|| format!("macro {id} cannot run on the Sofle"))?;
        nodes += &format!(
            "      m_{id}: m_{id} {{\n        compatible = \"zmk,behavior-macro\";\n        #binding-cells = <0>;\n        wait-ms = <15>;\n        tap-ms = <15>;\n        bindings = {b};\n      }};\n"
        );
    }
    Ok(nodes)
}

/// `use:` references in logitech/config.yaml, as (where, id).
pub fn logitech_refs(cfg: &Value) -> Vec<(String, String)> {
    let mut out = vec![];
    let buttons = |p: &Value, at: String, out: &mut Vec<(String, String)>| {
        if let Some(b) = p["buttons"].as_object() {
            for (k, a) in b { if let Some(id) = a["use"].as_str() { out.push((format!("{at} · {k}"), id.to_string())) } }
        }
    };
    if let Some(devs) = cfg["devices"].as_object() {
        for (dn, d) in devs {
            buttons(d, dn.clone(), &mut out);
            if let Some(ls) = d["layers"].as_object() { for (ln, p) in ls { buttons(p, format!("{dn} {ln}"), &mut out) } }
        }
    }
    out
}

/// `use:` references in sofle-driver.yaml, as (slot, id); position mappings as ("pos:1:13", id).
pub fn sofle_driver_refs(cfg: &Value) -> Vec<(String, String)> {
    let slots = cfg["keys"].as_object().into_iter().flatten()
        .filter_map(|(k, a)| Some((k.clone(), a["use"].as_str()?.to_string())));
    let positions = cfg["positions"].as_object().into_iter().flatten()
        .filter_map(|(k, a)| Some((format!("pos:{k}"), a["use"].as_str()?.to_string())));
    slots.chain(positions).collect()
}

/// "f13" → "F13", "shift+f13" → "Shift+F13", "pos:1:13" → "layer 1 key 13", "pos:13" → "key 13".
pub fn slot_label(slot: &str) -> String {
    if let Some(p) = slot.strip_prefix("pos:") {
        return match p.split_once(':') { Some((l, k)) => format!("layer {l} key {k}"), None => format!("key {p}") };
    }
    slot.split('+').map(|p| match p { "shift" => "Shift".to_string(), k => k.to_uppercase() }).collect::<Vec<_>>().join("+")
}

/// `use:` references in the Tartarus config, as (layer, input, id).
pub fn tartarus_refs(cfg: &Value) -> Vec<(String, String, String)> {
    let mut out = vec![];
    if let Some(layers) = cfg["layers"].as_object() {
        for (ln, l) in layers {
            if let Some(keys) = l["keys"].as_object() {
                for (input, a) in keys {
                    if let Some(id) = a["use"].as_str() { out.push((ln.clone(), input.clone(), id.to_string())) }
                }
            }
        }
    }
    out
}

const BEGIN: &str = "  /* BEGIN macros.yaml — generated by the devices app, edit on its Macros page */";
const END: &str = "  /* END macros.yaml */";

/// Replaces (or removes, when `nodes` is empty) the generated macro block of a keymap.
/// The block sits before the first root node so the keymap can reference the macros.
pub fn apply_sofle_block(src: &str, nodes: &str) -> Result<String> {
    let mut out = src.to_string();
    if let Some(b) = out.find(BEGIN) {
        let e = out[b..].find(END).context("the generated macro block has no END marker")? + b + END.len();
        let e = if out[e..].starts_with("\n\n") { e + 2 } else if out[e..].starts_with('\n') { e + 1 } else { e };
        out.replace_range(b..e, "");
    }
    if nodes.is_empty() { return Ok(out) }
    let at = Regex::new(r"(?m)^[ \t]*/ \{").unwrap().find(&out).context("no root node in the keymap")?.start();
    out.insert_str(at, &format!("{BEGIN}\n  / {{\n    macros {{\n{nodes}    }};\n  }};\n{END}\n\n"));
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn lib() -> Library {
        serde_yaml::from_str("macros:\n  alt_1: { steps: [ { key: alt+1 } ] }\n  hi: { steps: [ { text: \"Hi!\" }, { delay: 20 }, { key: cmd+v } ] }\n").unwrap()
    }

    #[test]
    fn sofle_driver_refs_and_labels() {
        let cfg = serde_json::json!({ "keys": { "f13": { "use": "alt_1" }, "shift+f14": "cmd+c", "f15": { "media": "play" } } });
        assert_eq!(sofle_driver_refs(&cfg), vec![("f13".to_string(), "alt_1".to_string())]);
        assert_eq!(slot_label("f13"), "F13");
        assert_eq!(slot_label("shift+f20"), "Shift+F20");
        let cfg = serde_json::json!({ "keys": {}, "positions": { "1:13": { "use": "alt_1" }, "7": "escape" } });
        assert_eq!(sofle_driver_refs(&cfg), vec![("pos:1:13".to_string(), "alt_1".to_string())]);
        assert_eq!(slot_label("pos:1:13"), "layer 1 key 13");
        assert_eq!(slot_label("pos:7"), "key 7");
    }

    #[test]
    fn zmk_bindings_for_hold_and_sequence() {
        let l = lib();
        assert_eq!(zmk_bindings(&l.macros["alt_1"]).unwrap(),
            "<&macro_press &kp LA(N1)>, <&macro_pause_for_release>, <&macro_release &kp LA(N1)>");
        assert_eq!(zmk_bindings(&l.macros["hi"]).unwrap(),
            "<&macro_tap &kp LS(H) &kp I &kp EXCLAMATION>, <&macro_wait_time 20>, <&macro_tap &kp LG(V)>");
    }

    #[test]
    fn block_round_trip_keeps_the_keymap() {
        // Start from the real keymap without its current library block and macro references
        // (it may use macros this test's lib() lacks).
        let mut k = crate::zmk::parse(include_str!("../../config/sofle.keymap")).unwrap();
        for b in k.layers.iter_mut().flat_map(|l| l.bindings.iter_mut()) {
            if b.starts_with("&m_") { *b = "&trans".into(); }
        }
        let src = &apply_sofle_block(&crate::zmk::write(include_str!("../../config/sofle.keymap"), &k, crate::zmk::SOFLE_ROWS).unwrap(), "").unwrap();
        k.layers[0].bindings[1] = "&m_alt_1".into();
        let edited = crate::zmk::write(src, &k, crate::zmk::SOFLE_ROWS).unwrap();
        let block = sofle_block(&lib(), &sofle_refs(&k)).unwrap();
        let with = apply_sofle_block(&edited, &block).unwrap();
        assert!(with.contains("m_alt_1: m_alt_1 {"));
        let again = crate::zmk::parse(&with).unwrap();
        assert_eq!(again.layers, k.layers);
        // rewriting is stable, removing restores the original text
        assert_eq!(apply_sofle_block(&with, &block).unwrap(), with);
        assert_eq!(apply_sofle_block(&with, "").unwrap(), edited);
        // keymap edits still work with the block present
        assert_eq!(crate::zmk::write(&with, &again, crate::zmk::SOFLE_ROWS).unwrap(), with);
    }
}
