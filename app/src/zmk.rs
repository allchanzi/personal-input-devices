//! Reads and rewrites the layers of a ZMK `.keymap` file in place.
//!
//! Only the `bindings`, `sensor-bindings` and `display-name` of each layer (and, for layers
//! whose bindings changed, the layer's leading block comment) are rewritten; everything else
//! in the file is kept byte for byte.

use anyhow::{anyhow, bail, Result};
use regex::Regex;
use serde::{Deserialize, Serialize};

/// Keys per row of the Sofle `bindings` (row 4 includes the two encoder pushes).
pub const SOFLE_ROWS: &[usize] = &[12, 12, 12, 14, 10];

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct KeymapLayer {
    /// Devicetree node name (`layer0`); `None` for a layer added in the UI.
    pub node: Option<String>,
    pub display_name: String,
    pub bindings: Vec<String>,
    pub sensor_bindings: Vec<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Keymap {
    pub layers: Vec<KeymapLayer>,
}

/// Byte ranges of one layer node in the file.
#[derive(Debug)]
struct LayerSpan {
    node: String,
    /// From the start of the node name up to and including the closing `};`.
    whole: std::ops::Range<usize>,
    display: Option<std::ops::Range<usize>>,  // inside the quotes
    bindings: std::ops::Range<usize>,         // inside < >
    sensors: Option<std::ops::Range<usize>>,  // inside < >
    comment: Option<std::ops::Range<usize>>,  // first /* */ before bindings
}

/// The file with comments (and only comments) blanked out, same byte offsets.
fn mask_comments(src: &str) -> String {
    let b = src.as_bytes();
    let mut out = b.to_vec();
    let mut i = 0;
    let mut in_str = false;
    while i < b.len() {
        if in_str {
            if b[i] == b'\\' { i += 2; continue }
            if b[i] == b'"' { in_str = false }
            i += 1;
            continue;
        }
        if b[i] == b'"' { in_str = true; i += 1; continue }
        if b[i] == b'/' && i + 1 < b.len() && b[i + 1] == b'*' {
            let end = src[i + 2..].find("*/").map(|e| i + 2 + e + 2).unwrap_or(b.len());
            for c in &mut out[i..end] { if *c != b'\n' { *c = b' ' } }
            i = end;
            continue;
        }
        if b[i] == b'/' && i + 1 < b.len() && b[i + 1] == b'/' {
            let end = src[i..].find('\n').map(|e| i + e).unwrap_or(b.len());
            for c in &mut out[i..end] { *c = b' ' }
            i = end;
            continue;
        }
        i += 1;
    }
    // Blanking whole multi-byte characters keeps this valid UTF-8.
    String::from_utf8(out).expect("masking keeps utf-8")
}

/// Index just past the `}` matching the `{` at `open` (in masked text).
fn matching_brace(masked: &str, open: usize) -> Result<usize> {
    let mut depth = 0i32;
    for (i, c) in masked[open..].char_indices() {
        match c {
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if depth == 0 { return Ok(open + i + 1) }
            }
            _ => {}
        }
    }
    bail!("unbalanced braces")
}

fn spans(src: &str) -> Result<(std::ops::Range<usize>, Vec<LayerSpan>)> {
    let masked = mask_comments(src);
    let km = Regex::new(r"\bkeymap\s*\{").unwrap().find(&masked).ok_or_else(|| anyhow!("no keymap node"))?;
    let km_open = km.end() - 1;
    let km_close = matching_brace(&masked, km_open)?; // just past '}'
    let body = km_open + 1..km_close - 1;

    let node_re = Regex::new(r"([A-Za-z_][\w-]*)\s*\{").unwrap();
    let mut layers = vec![];
    let mut pos = body.start;
    while let Some(m) = node_re.captures_at(&masked[..body.end], pos) {
        let name = m.get(1).unwrap();
        let open = m.get(0).unwrap().end() - 1;
        let close = matching_brace(&masked, open)?;
        // include the trailing ';'
        let semi = masked[close..].find(';').map(|i| close + i + 1).unwrap_or(close);
        let inner = open + 1..close - 1;
        let text = &masked[inner.clone()];

        let angle = |prop: &str| -> Option<std::ops::Range<usize>> {
            let re = Regex::new(&format!(r"(^|[\s;]){}\s*=\s*<", regex::escape(prop))).unwrap();
            let m = re.find(text)?;
            let start = inner.start + m.end();
            let end = start + masked[start..].find('>')?;
            Some(start..end)
        };
        if let Some(bindings) = angle("bindings") {
            let display = Regex::new(r#"display-name\s*=\s*"([^"]*)""#).unwrap()
                .captures(text)
                .map(|c| { let g = c.get(1).unwrap(); inner.start + g.start()..inner.start + g.end() });
            let comment = src[inner.start..bindings.start].find("/*").and_then(|s| {
                let s = inner.start + s;
                src[s..].find("*/").map(|e| s..s + e + 2)
            });
            layers.push(LayerSpan {
                node: name.as_str().to_string(),
                whole: name.start()..semi,
                display,
                bindings,
                sensors: angle("sensor-bindings"),
                comment,
            });
        }
        pos = semi;
    }
    Ok((body, layers))
}

/// `&kp LG(EQUAL) &mo 1` → ["&kp LG(EQUAL)", "&mo 1"]
pub fn split_bindings(s: &str) -> Vec<String> {
    let mut out: Vec<String> = vec![];
    for tok in s.split_whitespace() {
        if tok.starts_with('&') || out.is_empty() {
            out.push(tok.to_string());
        } else {
            let last = out.last_mut().unwrap();
            last.push(' ');
            last.push_str(tok);
        }
    }
    out
}

pub fn parse(src: &str) -> Result<Keymap> {
    let masked = mask_comments(src);
    let (_, spans) = spans(src)?;
    let layers = spans.iter().map(|s| KeymapLayer {
        node: Some(s.node.clone()),
        display_name: s.display.clone().map(|r| src[r].to_string()).unwrap_or_else(|| s.node.clone()),
        bindings: split_bindings(&masked[s.bindings.clone()]),
        sensor_bindings: s.sensors.clone().map(|r| split_bindings(&masked[r])).unwrap_or_default(),
    }).collect();
    Ok(Keymap { layers })
}

/// Column-aligned rows for the `bindings` property.
fn format_bindings(b: &[String], rows: &[usize], indent: &str) -> String {
    let mut chunks: Vec<&[String]> = vec![];
    let mut i = 0;
    for &n in rows {
        if i >= b.len() { break }
        chunks.push(&b[i..(i + n).min(b.len())]);
        i += n;
    }
    while i < b.len() { chunks.push(&b[i..(i + 12).min(b.len())]); i += 12; }
    let cols = chunks.iter().map(|c| c.len()).max().unwrap_or(0);
    let widths: Vec<usize> = (0..cols)
        .map(|c| chunks.iter().filter_map(|r| r.get(c)).map(|s| s.len()).max().unwrap_or(0))
        .collect();
    let mut out = String::from("\n");
    for row in chunks {
        let cells: Vec<String> = row.iter().enumerate().map(|(c, s)| format!("{:w$}", s, w = widths[c])).collect();
        out += &format!("{indent}  {}\n", cells.join(" ").trim_end());
    }
    out + indent
}

fn short_key(k: &str) -> String {
    let fixed = match k {
        "ESCAPE" | "ESC" => "ESC", "BACKSPACE" | "BSPC" => "BSPC", "DELETE" | "DEL" => "DEL",
        "BACKSLASH" => "\\", "SEMICOLON" => ";", "SINGLE_QUOTE" | "APOSTROPHE" => "'", "GRAVE" => "`",
        "MINUS" => "-", "EQUAL" => "=", "COMMA" => ",", "DOT" | "PERIOD" => ".", "SLASH" => "/",
        "LEFT_BRACKET" => "[", "RIGHT_BRACKET" => "]", "LEFT_BRACE" => "{", "RIGHT_BRACE" => "}",
        "PIPE" => "|", "TILDE" => "~", "SPACE" => "SPC", "ENTER" | "RETURN" => "ENT",
        "LEFT_CONTROL" => "LCTRL", "RIGHT_CONTROL" => "RCTRL", "LEFT_SHIFT" => "LSHFT", "RIGHT_SHIFT" => "RSHFT",
        "LEFT_ALT" => "LALT", "RIGHT_ALT" => "RALT", "LEFT_GUI" => "LGUI", "RIGHT_GUI" => "RGUI",
        "PAGE_UP" | "PG_UP" => "PGUP", "PAGE_DOWN" | "PG_DN" => "PGDN",
        _ => "",
    };
    if !fixed.is_empty() { return fixed.into() }
    if let Some(d) = k.strip_prefix('N').filter(|d| d.len() == 1 && d.chars().all(|c| c.is_ascii_digit())) {
        return d.into();
    }
    // LS(N1) → LS(1)
    if let Some((m, inner)) = k.split_once('(') {
        return format!("{m}({}", short_key(inner.trim_end_matches(')')) + ")");
    }
    k.strip_prefix("C_").unwrap_or(k).into()
}

/// Short human label: `&kp N1` → `1`, `&mo 1` → `MO(1)`, `&trans` → `▽`.
pub fn label(b: &str) -> String {
    let parts: Vec<&str> = b.trim_start_matches('&').split_whitespace().collect();
    match parts.as_slice() {
        ["trans"] => "▽".into(),
        ["none"] => "·".into(),
        ["kp", k] => short_key(k),
        ["bt", "BT_SEL", n] => format!("BT{}", n.parse::<u8>().map(|n| n + 1).unwrap_or(0)),
        ["bt", a] => a.replace("BT_", "BT"),
        ["out", o] => o.replace("OUT_", ""),
        ["mt", m, k] => format!("{}/{}", short_key(k), short_key(m)),
        ["lt", l, k] => format!("{}/L{l}", short_key(k)),
        [beh @ ("mo" | "tog" | "to" | "sl"), l] => format!("{}({l})", beh.to_uppercase()),
        [beh, rest @ ..] => format!("{} {}", beh.to_uppercase(), rest.join(" ")).trim().to_string(),
        [] => String::new(),
    }
}

/// Column-aligned picture of the layer for its comment.
fn layer_comment(l: &KeymapLayer, rows: &[usize], indent: &str) -> String {
    let mut grid: Vec<Vec<String>> = vec![];
    let mut i = 0;
    for &n in rows {
        if i >= l.bindings.len() { break }
        grid.push(l.bindings[i..(i + n).min(l.bindings.len())].iter().map(|b| label(b)).collect());
        i += n;
    }
    let cols = grid.iter().map(|r| r.len()).max().unwrap_or(0);
    let widths: Vec<usize> = (0..cols)
        .map(|c| grid.iter().filter_map(|r| r.get(c)).map(|s| s.chars().count()).max().unwrap_or(0))
        .collect();
    let mut out = format!("/* {} (written by the devices app)\n", l.display_name);
    for row in grid {
        let cells: Vec<String> = row.iter().enumerate()
            .map(|(c, s)| format!("{s}{}", " ".repeat(widths[c] - s.chars().count())))
            .collect();
        out += &format!("{indent} * {}\n", cells.join(" ").trim_end());
    }
    out + &format!("{indent} */")
}

fn line_indent(src: &str, at: usize) -> String {
    let start = src[..at].rfind('\n').map(|i| i + 1).unwrap_or(0);
    src[start..at].chars().take_while(|c| c.is_whitespace()).collect()
}

pub fn validate(k: &Keymap, key_count: usize, sensor_count: usize) -> Result<()> {
    if k.layers.is_empty() { bail!("the keymap needs at least one layer") }
    for (i, l) in k.layers.iter().enumerate() {
        if l.bindings.len() != key_count {
            bail!("layer {i} ({}) has {} bindings, expected {key_count}", l.display_name, l.bindings.len())
        }
        if !l.sensor_bindings.is_empty() && l.sensor_bindings.len() != sensor_count {
            bail!("layer {i} ({}) has {} encoder bindings, expected {sensor_count}", l.display_name, l.sensor_bindings.len())
        }
        for b in l.bindings.iter().chain(&l.sensor_bindings) {
            if !b.starts_with('&') || b.contains(['<', '>', ';', '{', '}', '/', '"']) {
                bail!("layer {i} ({}): invalid binding '{b}'", l.display_name)
            }
        }
        if l.display_name.contains(['"', '\\', '\n']) { bail!("layer name '{}' has invalid characters", l.display_name) }
    }
    Ok(())
}

/// Applies `new` to the file text. Layers are matched by node name; layers missing from
/// `new` are removed, layers with `node: None` are appended (in `new`'s order — the UI only
/// appends, so file order and list order stay the same).
pub fn write(src: &str, new: &Keymap, rows: &[usize]) -> Result<String> {
    let old = parse(src)?;
    let (body, spans) = spans(src)?;
    let order: Vec<Option<&str>> = new.layers.iter().map(|l| l.node.as_deref()).collect();
    let kept: Vec<&str> = order.iter().flatten().copied().collect();
    let file_order: Vec<&str> = spans.iter().map(|s| s.node.as_str()).filter(|n| kept.contains(n)).collect();
    if kept != file_order { bail!("reordering layers is not supported") }

    // Edits from the end of the file backwards so earlier offsets stay valid.
    let mut edits: Vec<(std::ops::Range<usize>, String)> = vec![];
    for (span, old_layer) in spans.iter().zip(&old.layers) {
        match new.layers.iter().find(|l| l.node.as_deref() == Some(span.node.as_str())) {
            None => {
                // Remove the node and the whitespace before it.
                let start = src[..span.whole.start].trim_end().len();
                edits.push((start..span.whole.end, String::new()));
            }
            Some(l) if l != old_layer => {
                let indent = line_indent(src, span.bindings.start);
                edits.push((span.bindings.clone(), format_bindings(&l.bindings, rows, &indent)));
                if let Some(r) = &span.sensors {
                    edits.push((r.clone(), l.sensor_bindings.join(" ")));
                }
                if let Some(r) = &span.display { edits.push((r.clone(), l.display_name.clone())) }
                if l.bindings != old_layer.bindings {
                    if let Some(c) = &span.comment {
                        edits.push((c.clone(), layer_comment(l, rows, &line_indent(src, c.start))));
                    }
                }
            }
            Some(_) => {}
        }
    }
    // New layers go after the last existing layer node (or at the end of the keymap body).
    let insert_at = spans.last().map(|s| s.whole.end).unwrap_or(body.end);
    let node_indent = spans.first().map(|s| line_indent(src, s.whole.start)).unwrap_or_else(|| "    ".into());
    let mut taken: Vec<String> = spans.iter().map(|s| s.node.clone()).collect();
    let mut added = String::new();
    for l in new.layers.iter().filter(|l| l.node.is_none()) {
        let mut n = taken.len();
        while taken.contains(&format!("layer{n}")) { n += 1 }
        let node = format!("layer{n}");
        taken.push(node.clone());
        let pi = format!("{node_indent}  ");
        added += &format!("\n\n{node_indent}{node} {{\n{pi}display-name = \"{}\";\n{pi}{}\n{pi}bindings = <{}>;\n",
            l.display_name, layer_comment(l, rows, &pi), format_bindings(&l.bindings, rows, &pi));
        if !l.sensor_bindings.is_empty() {
            added += &format!("{pi}sensor-bindings = <{}>;\n", l.sensor_bindings.join(" "));
        }
        added += &format!("{node_indent}}};");
    }
    if !added.is_empty() { edits.push((insert_at..insert_at, added)) }

    edits.sort_by(|a, b| b.0.start.cmp(&a.0.start));
    let mut out = src.to_string();
    for (r, text) in edits { out.replace_range(r, &text) }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    const SOFLE: &str = include_str!("../../config/sofle.keymap");

    #[test]
    fn parses_the_sofle_keymap() {
        let k = parse(SOFLE).unwrap();
        assert_eq!(k.layers.len(), 2);
        assert_eq!(k.layers[0].display_name, "BASE");
        assert_eq!(k.layers[0].bindings.len(), 60);
        // The keymap is the user's live config: check its shape, not particular keys.
        assert!(k.layers.iter().flat_map(|l| &l.bindings).all(|b| b.starts_with('&')));
        assert_eq!(k.layers[0].sensor_bindings, vec!["&inc_dec_kp C_VOL_DN C_VOL_UP", "&inc_dec_kp LG(EQUAL) LG(MINUS)"]);
        validate(&k, 60, 2).unwrap();
    }

    #[test]
    fn unchanged_round_trip_is_identical() {
        let k = parse(SOFLE).unwrap();
        assert_eq!(write(SOFLE, &k, SOFLE_ROWS).unwrap(), SOFLE);
    }

    #[test]
    fn edit_add_and_remove_layers() {
        let mut k = parse(SOFLE).unwrap();
        k.layers[0].bindings[1] = "&kp EXCLAMATION".into();
        let mut extra = k.layers[1].clone();
        extra.node = None;
        extra.display_name = "GAME".into();
        k.layers.push(extra);
        let out = write(SOFLE, &k, SOFLE_ROWS).unwrap();
        let again = parse(&out).unwrap();
        assert_eq!(again.layers.len(), 3);
        assert_eq!(again.layers[0].bindings[1], "&kp EXCLAMATION");
        assert_eq!(again.layers[2].display_name, "GAME");
        assert_eq!(again.layers[2].node.as_deref(), Some("layer3"));
        assert_eq!(again.layers[1], k.layers[1]); // untouched layer
        assert!(out.contains("&soft_off {")); // rest of the file kept

        let mut fewer = again.clone();
        fewer.layers.remove(2);
        let out2 = write(&out, &fewer, SOFLE_ROWS).unwrap();
        assert_eq!(parse(&out2).unwrap().layers.len(), 2);
    }
}
