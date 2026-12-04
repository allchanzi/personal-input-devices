// Shortcut editor: four modifier chips (⌃ ⌥ ⇧ ⌘) + a key, picked from a list or recorded.
// Produces personalinputd key specs ("ctrl+left", "cmd+shift+4"). Recording goes through personalinputd
// (/api/shortcut/capture), which catches the next press on any keyboard before macOS acts on it,
// so system hotkeys (Ctrl+←/→ for Spaces, Cmd+Space, …) can be recorded too and keep working the
// rest of the time. Without the driver it falls back to browser keydown, which never sees those.
import { api, h, toast } from "./app.js";

/** Spec order and chip labels (same order as comboFromEvent). */
export const MODS = [["cmd", "⌘", "Cmd"], ["ctrl", "⌃", "Ctrl"], ["alt", "⌥", "Alt"], ["shift", "⇧", "Shift"]];
const MOD_ALIAS = { command: "cmd", control: "ctrl", option: "alt", opt: "alt" };
// Canonical key names, all accepted by personalinputd (Output.swift KeyCombo.keys) and app/src/macros.rs zmk_key.
const LETTERS = "abcdefghijklmnopqrstuvwxyz".split("");
const DIGITS = "1234567890".split("");
export const KEY_GROUPS = [
  ["Letters", LETTERS],
  ["Digits", DIGITS],
  ["Arrows & navigation", ["left", "right", "up", "down", "home", "end", "pageup", "pagedown"]],
  ["Editing", ["space", "return", "tab", "escape", "backspace", "forward_delete", "capslock"]],
  ["Punctuation", ["-", "=", "[", "]", "\\", ";", "'", ",", ".", "/", "`"]],
  ["Function keys", Array.from({ length: 20 }, (_, i) => `f${i + 1}`)],
  ["Modifier alone (held)", ["cmd", "ctrl", "alt", "shift"]],
];
const KEY_LABEL = { left: "← left", right: "→ right", up: "↑ up", down: "↓ down", return: "↩ return", tab: "⇥ tab",
  escape: "⎋ escape", backspace: "⌫ backspace", forward_delete: "⌦ forward_delete", space: "␣ space",
  pageup: "⇞ pageup", pagedown: "⇟ pagedown", home: "↖ home", end: "↘ end", capslock: "⇪ capslock" };
const KEY_ALIAS = { enter: "return", delete: "backspace", esc: "escape", equal: "=", minus: "-", quote: "'",
  semicolon: ";", backslash: "\\", comma: ",", period: ".", slash: "/", grave: "`", ...MOD_ALIAS };
const MOD_NAMES = new Set(MODS.map(([m]) => m));

/** Physical key (KeyboardEvent.code) → key name. By position, as personalinputd posts key codes. */
export function keyFromCode(c) {
  if (/^Key[A-Z]$/.test(c)) return c.slice(3).toLowerCase();
  if (/^Digit\d$/.test(c)) return c.slice(5);
  if (/^F\d{1,2}$/.test(c) && Number(c.slice(1)) <= 20) return c.toLowerCase();
  return {
    Space: "space", Enter: "return", NumpadEnter: "return", Tab: "tab", Escape: "escape", Backspace: "backspace",
    Delete: "forward_delete", CapsLock: "capslock", ArrowLeft: "left", ArrowRight: "right", ArrowUp: "up", ArrowDown: "down",
    Home: "home", End: "end", PageUp: "pageup", PageDown: "pagedown", Minus: "-", Equal: "=", BracketLeft: "[",
    BracketRight: "]", Backslash: "\\", Semicolon: ";", Quote: "'", Comma: ",", Period: ".",
    Slash: "/", Backquote: "`",
  }[c] ?? null;
}

const eventMods = (e) => new Set(MODS.map(([m]) => m).filter((m) => e[{ cmd: "metaKey", ctrl: "ctrlKey", alt: "altKey", shift: "shiftKey" }[m]]));

/** "ctrl+shift+left" → { mods: Set, key, extra: [unknown modifiers such as fn] } */
export function parseSpec(spec) {
  const parts = String(spec ?? "").toLowerCase().split("+").map((p) => p.trim()).filter(Boolean);
  let key = parts.pop() ?? "";
  key = KEY_ALIAS[key] ?? key;
  const mods = new Set(), extra = [];
  for (let p of parts) { p = MOD_ALIAS[p] ?? p; if (MOD_NAMES.has(p)) mods.add(p); else extra.push(p); }
  return { mods, key, extra };
}

/** Inverse of parseSpec; a modifier used as the key is held on its own (personalinputd rejects "cmd+shift"). */
export function formatSpec({ mods, key, extra = [] }) {
  if (!key) return "";
  if (MOD_NAMES.has(key)) return key;
  return [...MODS.map(([m]) => m).filter((m) => mods.has(m)), ...extra, key].join("+");
}

/** A pressed key combination → key spec, e.g. "alt+1" (null for unsupported keys). */
export function comboFromEvent(e) {
  const key = keyFromCode(e.code);
  return key ? formatSpec({ mods: eventMods(e), key }) : null;
}

/**
 * The editor. `value` is a spec string; `onChange(spec)` is called on every change.
 * Recording takes one shortcut. Via personalinputd it replaces the chips with the modifiers held; in the
 * browser fallback those modifiers are added to the toggled chips.
 */
export function shortcutEditor(value, onChange) {
  const st = parseSpec(value);
  const known = KEY_GROUPS.some(([, ks]) => ks.includes(st.key));
  const emit = () => onChange(formatSpec(st));
  const modAlone = () => MOD_NAMES.has(st.key);

  const chips = MODS.map(([m, sym, name]) => h("button", {
    type: "button", class: `sc-mod ${st.mods.has(m) ? "on" : ""}`, title: `${name} (toggle)`, "aria-pressed": String(st.mods.has(m)),
    onclick: () => { if (st.mods.has(m)) st.mods.delete(m); else st.mods.add(m); sync(); if (st.key) emit(); },
  }, h("span", { class: "sym" }, sym), name));

  const select = h("select", { class: "sc-key mono", title: "Key", onchange: (e) => { st.key = e.target.value; sync(); emit(); } },
    h("option", { value: "", selected: !st.key }, "— key —"),
    !known && st.key ? h("option", { value: st.key, selected: true }, `${st.key} (unknown)`) : null,
    KEY_GROUPS.map(([g, ks]) => h("optgroup", { label: g }, ks.map((k) => h("option", { value: k, selected: k === st.key }, KEY_LABEL[k] ?? k)))));

  const REC_TITLE = "Record: press a shortcut (system shortcuts such as Ctrl+← included)";
  const preview = h("span", { class: "sc-preview mono" });
  // false | "system" (personalinputd captures; no browser listener) | "browser" (keydown fallback)
  let recording = false;
  let session = 0, watch = null;
  const rec = h("button", { type: "button", class: "sc-rec", title: REC_TITLE,
    "aria-label": "Record shortcut", onclick: () => (recording ? cancel() : start()) }, "●");
  const el = h("div", { class: "sc" }, h("div", { class: "sc-mods" }, chips), h("div", { class: "sc-line" }, select, rec, preview));

  function sync(held = new Set()) {
    chips.forEach((c, i) => {
      const m = MODS[i][0];
      c.classList.toggle("on", st.mods.has(m));
      c.classList.toggle("held", held.has(m));
      c.setAttribute("aria-pressed", String(st.mods.has(m)));
      c.disabled = modAlone();
    });
    select.value = st.key;
    preview.textContent = recording ? "press shortcut…" : formatSpec(st) || "no key";
    preview.classList.toggle("empty", !st.key);
  }

  const onKey = (ev) => {
    if (!el.isConnected) return stop();
    ev.preventDefault(); ev.stopPropagation();
    if (["Meta", "Control", "Alt", "Shift"].includes(ev.key)) { sync(eventMods(ev)); return; }
    const key = keyFromCode(ev.code);
    if (!key) { toast(`${ev.code || ev.key} is not supported — pick the key from the list`, "err"); return; }
    for (const m of eventMods(ev)) st.mods.add(m);
    st.key = key;
    stop(); emit();
  };
  const onUp = (ev) => { if (recording === "browser" && ["Meta", "Control", "Alt", "Shift"].includes(ev.key)) sync(eventMods(ev)); };
  const onBlur = () => {
    if (recording !== "browser") return;
    stop();
    toast("macOS took that shortcut (e.g. Ctrl+← switches Spaces). Toggle the modifier chips, then record or pick just the key.");
  };
  async function start() {
    const my = ++session;
    recording = "system"; rec.classList.add("on"); rec.textContent = "■"; rec.title = "Cancel recording"; sync();
    // Leaving the page mid-capture must not leave personalinputd waiting to swallow a key.
    watch = setInterval(() => { if (!el.isConnected) cancel(); }, 500);
    let r;
    try { r = await api("/shortcut/capture", { method: "POST" }); } catch { r = { error: "unavailable" }; }
    if (my !== session) return; // cancelled meanwhile
    if (r.key) {
      const p = parseSpec(r.key);
      st.mods = p.mods; st.key = p.key;
      stop(); emit();
    } else if (r.error && !r.pressed) {
      startBrowser(); // driver not running or no event tap: record in the browser instead
    } else {
      stop();
      if (r.error) toast(r.error, "err");
      else if (r.timeout) toast("No shortcut pressed");
    }
  }
  function cancel() {
    const wasSystem = recording === "system";
    stop();
    if (wasSystem) api("/shortcut/capture/cancel", { method: "POST" }).catch(() => {});
  }
  function startBrowser() {
    clearInterval(watch); watch = null;
    recording = "browser"; rec.classList.add("on"); rec.textContent = "■"; rec.title = "Stop recording";
    window.addEventListener("keydown", onKey, true); window.addEventListener("keyup", onUp, true); window.addEventListener("blur", onBlur);
    rec.focus(); sync();
  }
  function stop() {
    session++; clearInterval(watch); watch = null;
    recording = false; rec.classList.remove("on"); rec.textContent = "●"; rec.title = REC_TITLE;
    window.removeEventListener("keydown", onKey, true); window.removeEventListener("keyup", onUp, true); window.removeEventListener("blur", onBlur);
    sync();
  }

  sync();
  return el;
}
