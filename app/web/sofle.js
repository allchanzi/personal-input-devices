// Sofle keymap editor: layers, 60 key positions, 2 encoders.
//
// Every key has one "what it does" + a "where": Firmware (a ZMK binding, works everywhere, needs a
// publish & flash) or Driver (this Mac only, applies instantly). A driver key is implemented one of two ways:
// - position (preferred, needs the position channel firmware): the key is bound to &none and personalinputd
//   acts on its physical position, reported over the Sofle's raw HID channel (sofle-driver.yaml `positions`,
//   "layer:position"). Unlimited, and the key sends nothing on other computers.
// - slot (fallback): the firmware sends F13…F20 (or Shift+F13…F20) and personalinputd turns that into the
//   action (sofle-driver.yaml `keys`). Slots are allocated and freed automatically; the user never picks one.
import { api, h, toast, guarded, dirty, refreshRepo, fill } from "./app.js";
import {
  KEY_GROUPS, MOD_WRAPPERS, MT_MODS, BEHAVIORS, BT_ACTIONS, OUT_ACTIONS, LAYER_BEHAVIORS,
  ENCODER_PRESETS, parseBinding, unwrapKey, wrapKey, bindingLabel, KEY_LABEL, MACRO_NAMES,
} from "./zmk-keys.js";
import { actionSummary, MEDIA } from "./action-editor.js";
import { shortcutEditor, parseSpec } from "./shortcut.js";

const U = 54;          // px per key unit
const RX = 9.5;        // x of the right half's inner column
const COL_Y = [0.55, 0.55, 0.2, 0, 0.2, 0.35]; // column stagger, outer → inner (left half)
const THUMB_X = [1, 2, 3, 4.15, 5.3];
const THUMB_Y = [0.35, 0.35, 0.15, 0.25, 0.45];

/** Position (in units) of binding index 0…59, mirroring the right half. */
function geometry() {
  const g = [];
  const left = (c, r) => ({ x: c, y: r + COL_Y[c] });
  const right = (c, r) => ({ x: RX + c, y: r + COL_Y[5 - c] });
  for (let r = 0; r < 3; r++) {
    for (let c = 0; c < 6; c++) g.push(left(c, r));
    for (let c = 0; c < 6; c++) g.push(right(c, r));
  }
  for (let c = 0; c < 6; c++) g.push(left(c, 3));
  g.push({ x: 6.3, y: 2.35, round: true, enc: "left" });          // left encoder push
  g.push({ x: 5 + RX - 6.3, y: 2.35, round: true, enc: "right" }); // right encoder push
  for (let c = 0; c < 6; c++) g.push(right(c, 3));
  for (let i = 0; i < 5; i++) g.push({ x: THUMB_X[i], y: 4 + THUMB_Y[i] });
  for (let i = 0; i < 5; i++) g.push({ x: 5 + RX - THUMB_X[4 - i], y: 4 + THUMB_Y[4 - i] });
  return g;
}
const GEO = geometry();

// ---------- driver slots (hidden implementation) ----------
// F21–F24 exist in ZMK but macOS never delivers them, so 8 F-keys × (plain, Shift) = 16 slots.
const DRIVER_FKEYS = [13, 14, 15, 16, 17, 18, 19, 20].map((n) => `f${n}`);
const DRIVER_SLOTS = [...DRIVER_FKEYS, ...DRIVER_FKEYS.map((f) => `shift+${f}`)];
/** ZMK keycode → driver slot: "F13" → "f13", "LS(F13)" → "shift+f13"; null otherwise. */
export function driverSlotOf(code = "") {
  const { key, mods } = unwrapKey(code);
  const m = /^F(1[3-9]|20)$/.exec(key);
  if (!m) return null;
  if (!mods.length) return `f${m[1]}`;
  if (mods.length === 1 && (mods[0] === "LS" || mods[0] === "RS")) return `shift+f${m[1]}`;
  return null;
}
const driverCode = (slot) => (slot.startsWith("shift+") ? `LS(${slot.slice(6).toUpperCase()})` : slot.toUpperCase());
const slotLabel = (slot) => (slot.startsWith("shift+") ? `⇧${slot.slice(6).toUpperCase()}` : slot.toUpperCase());
/** The keycode a binding sends when tapped (&kp X, &mt MOD X, &lt L X). */
function tapKey(b) {
  const { beh, params } = parseBinding(b);
  return beh === "kp" ? params[0] : beh === "mt" || beh === "lt" ? params[1] : undefined;
}
/** The driver slot a binding is (only plain &kp F13… counts as a driver key). */
const slotOfBinding = (b) => { const { beh, params } = parseBinding(b); return beh === "kp" ? driverSlotOf(params[0]) : null; };

// ---------- ZMK keycode <-> personalinputd key spec (mirrors app/src/macros.rs zmk_combo) ----------
const SPEC_TO_ZMK = {
  return: "RETURN", enter: "RETURN", tab: "TAB", space: "SPACE", backspace: "BACKSPACE", delete: "BACKSPACE",
  forward_delete: "DELETE", escape: "ESCAPE", esc: "ESCAPE", capslock: "CAPS", left: "LEFT", right: "RIGHT", up: "UP",
  down: "DOWN", home: "HOME", end: "END", pageup: "PAGE_UP", pagedown: "PAGE_DOWN", "=": "EQUAL", "-": "MINUS",
  "[": "LEFT_BRACKET", "]": "RIGHT_BRACKET", "\\": "BACKSLASH", ";": "SEMICOLON", "'": "SINGLE_QUOTE", ",": "COMMA",
  ".": "DOT", "/": "SLASH", "`": "GRAVE", cmd: "LEFT_GUI", shift: "LEFT_SHIFT", alt: "LEFT_ALT", ctrl: "LEFT_CONTROL",
};
const SPEC_MODS = { cmd: "LG", command: "LG", shift: "LS", alt: "LA", option: "LA", opt: "LA", ctrl: "LC", control: "LC" };
const ZMK_MOD_SPEC = { LS: "shift", RS: "shift", LC: "ctrl", RC: "ctrl", LA: "alt", RA: "alt", LG: "cmd", RG: "cmd" };
// ZMK key names (and common aliases) → key spec; shifted symbols become shift+<base>.
const ZMK_TO_SPEC = {
  RETURN: "return", ENTER: "return", RET: "return", TAB: "tab", SPACE: "space", SPC: "space", BACKSPACE: "backspace", BSPC: "backspace",
  DELETE: "forward_delete", DEL: "forward_delete", ESCAPE: "escape", ESC: "escape", CAPS: "capslock", CAPSLOCK: "capslock", CLCK: "capslock",
  LEFT: "left", RIGHT: "right", UP: "up", DOWN: "down", HOME: "home", END: "end", PAGE_UP: "pageup", PG_UP: "pageup",
  PAGE_DOWN: "pagedown", PG_DN: "pagedown", EQUAL: "=", MINUS: "-", LEFT_BRACKET: "[", LBKT: "[", RIGHT_BRACKET: "]", RBKT: "]",
  BACKSLASH: "\\", BSLH: "\\", SEMICOLON: ";", SEMI: ";", SINGLE_QUOTE: "'", SQT: "'", APOSTROPHE: "'", APOS: "'", COMMA: ",",
  DOT: ".", PERIOD: ".", SLASH: "/", FSLH: "/", GRAVE: "`",
  LEFT_GUI: "cmd", LGUI: "cmd", RIGHT_GUI: "cmd", RGUI: "cmd", LEFT_SHIFT: "shift", LSHFT: "shift", RIGHT_SHIFT: "shift", RSHFT: "shift",
  LEFT_ALT: "alt", LALT: "alt", RIGHT_ALT: "alt", RALT: "alt", LEFT_CONTROL: "ctrl", LCTRL: "ctrl", RIGHT_CONTROL: "ctrl", RCTRL: "ctrl",
  EXCLAMATION: "shift+1", EXCL: "shift+1", AT_SIGN: "shift+2", AT: "shift+2", HASH: "shift+3", POUND: "shift+3", DOLLAR: "shift+4",
  PERCENT: "shift+5", CARET: "shift+6", AMPERSAND: "shift+7", AMPS: "shift+7", ASTERISK: "shift+8", STAR: "shift+8",
  LEFT_PARENTHESIS: "shift+9", LPAR: "shift+9", RIGHT_PARENTHESIS: "shift+0", RPAR: "shift+0", UNDERSCORE: "shift+-",
  PLUS: "shift+=", LEFT_BRACE: "shift+[", LBRC: "shift+[", RIGHT_BRACE: "shift+]", RBRC: "shift+]", PIPE: "shift+\\",
  COLON: "shift+;", DOUBLE_QUOTES: "shift+'", DQT: "shift+'", LESS_THAN: "shift+,", LT: "shift+,", GREATER_THAN: "shift+.",
  GT: "shift+.", QUESTION: "shift+/", QMARK: "shift+/", TILDE: "shift+`",
};
/** "cmd+shift+4" → "LG(LS(N4))", or null when ZMK cannot send it. */
function specToZmk(spec) {
  const parts = String(spec || "").toLowerCase().split("+").map((p) => p.trim()).filter(Boolean);
  const last = parts.pop();
  if (!last) return null;
  let k = SPEC_TO_ZMK[last];
  if (!k && /^[a-z]$/.test(last)) k = last.toUpperCase();
  if (!k && /^[0-9]$/.test(last)) k = `N${last}`;
  if (!k && /^f([1-9]|1\d|2[0-4])$/.test(last)) k = last.toUpperCase();
  if (!k) return null;
  for (const m of parts.reverse()) { const w = SPEC_MODS[m]; if (!w) return null; k = `${w}(${k})`; }
  return k;
}
/** "LG(LS(N4))" → "cmd+shift+4", or null when the driver has no name for the key. */
function zmkToSpec(code) {
  const { key, mods } = unwrapKey(code || "");
  let base = ZMK_TO_SPEC[key];
  if (!base && /^[A-Z]$/.test(key)) base = key.toLowerCase();
  if (!base && /^N[0-9]$/.test(key)) base = key.slice(1);
  if (!base && /^NUMBER_[0-9]$/.test(key)) base = key.slice(7);
  if (!base && /^F([1-9]|1\d|20)$/.test(key)) base = key.toLowerCase();
  if (!base) return null;
  const all = new Set(mods.map((m) => ZMK_MOD_SPEC[m]));
  const p = parseSpec(base);
  if (["cmd", "ctrl", "alt", "shift"].includes(p.key) && mods.length) return null; // the driver holds a lone modifier only
  for (const m of p.mods) all.add(m);
  if (all.has(undefined)) return null;
  return [...["cmd", "ctrl", "alt", "shift"].filter((m) => all.has(m)), p.key].join("+");
}
// Media keys: driver names ↔ ZMK consumer codes (macros.rs zmk_media).
const MEDIA_ZMK = { volume_up: "C_VOL_UP", volume_down: "C_VOL_DN", mute: "C_MUTE", play: "C_PP", next: "C_NEXT",
  previous: "C_PREV", brightness_up: "C_BRI_UP", brightness_down: "C_BRI_DN" };
const ZMK_MEDIA = { ...Object.fromEntries(Object.entries(MEDIA_ZMK).map(([k, v]) => [v, k])),
  C_VOLUME_UP: "volume_up", C_VOLUME_DOWN: "volume_down", C_PLAY_PAUSE: "play", C_NEXT: "next", C_PREVIOUS: "previous",
  C_BRIGHTNESS_INC: "brightness_up", C_BRIGHTNESS_DEC: "brightness_down" };
const MEDIA_LABEL = { volume_up: "Vol+", volume_down: "Vol−", mute: "Mute", play: "Play", next: "Next", previous: "Prev",
  brightness_up: "Bri+", brightness_down: "Bri−" };
// Characters ZMK can type (macros.rs zmk_char).
const ZMK_TYPEABLE = /^[a-zA-Z0-9 \n\t!@#$%^&*()\-_=+[\]{}\\|;:'",<.>/?`~]*$/;

// ---------- live: HID usages the keyboard sends (personalinputd reports them as "07:04", "0c:e9") ----------
// ZMK keycode names (dt-bindings/zmk/keys.h, incl. aliases) → [page, usage]; the first name is the canonical one.
const HID_KEYS = [];
const kb = (usage, ...names) => HID_KEYS.push([0x07, usage, names]);
"ABCDEFGHIJKLMNOPQRSTUVWXYZ".split("").forEach((c, i) => kb(0x04 + i, c));
[..."1234567890"].forEach((d, i) => kb(0x1e + i, `N${d}`, `NUMBER_${d}`));
kb(0x28, "RETURN", "ENTER", "RET"); kb(0x29, "ESCAPE", "ESC"); kb(0x2a, "BACKSPACE", "BSPC"); kb(0x2b, "TAB");
kb(0x2c, "SPACE", "SPC"); kb(0x2d, "MINUS"); kb(0x2e, "EQUAL"); kb(0x2f, "LEFT_BRACKET", "LBKT"); kb(0x30, "RIGHT_BRACKET", "RBKT");
kb(0x31, "BACKSLASH", "BSLH"); kb(0x32, "NON_US_HASH", "NUHS"); kb(0x33, "SEMICOLON", "SEMI");
kb(0x34, "SINGLE_QUOTE", "SQT", "APOSTROPHE", "APOS"); kb(0x35, "GRAVE"); kb(0x36, "COMMA"); kb(0x37, "DOT", "PERIOD");
kb(0x38, "SLASH", "FSLH"); kb(0x39, "CAPS", "CAPSLOCK", "CLCK");
for (let i = 0; i < 12; i++) kb(0x3a + i, `F${i + 1}`);
for (let i = 0; i < 12; i++) kb(0x68 + i, `F${i + 13}`);
kb(0x46, "PRINTSCREEN", "PSCRN"); kb(0x47, "SCROLLLOCK", "SLCK"); kb(0x48, "PAUSE_BREAK"); kb(0x49, "INSERT", "INS");
kb(0x4a, "HOME"); kb(0x4b, "PAGE_UP", "PG_UP"); kb(0x4c, "DELETE", "DEL"); kb(0x4d, "END"); kb(0x4e, "PAGE_DOWN", "PG_DN");
kb(0x4f, "RIGHT", "RARW"); kb(0x50, "LEFT", "LARW"); kb(0x51, "DOWN", "DARW"); kb(0x52, "UP", "UARW");
kb(0x64, "NON_US_BACKSLASH", "NUBS"); kb(0x65, "K_APPLICATION", "K_APP", "K_CONTEXT_MENU", "K_CMENU"); kb(0x58, "KP_ENTER");
kb(0xe0, "LEFT_CONTROL", "LCTRL", "LCTL"); kb(0xe1, "LEFT_SHIFT", "LSHIFT", "LSHFT"); kb(0xe2, "LEFT_ALT", "LALT");
kb(0xe3, "LEFT_GUI", "LGUI", "LCMD", "LWIN", "LEFT_COMMAND", "LEFT_WIN", "LMETA", "LEFT_META");
kb(0xe4, "RIGHT_CONTROL", "RCTRL", "RCTL"); kb(0xe5, "RIGHT_SHIFT", "RSHIFT", "RSHFT"); kb(0xe6, "RIGHT_ALT", "RALT");
kb(0xe7, "RIGHT_GUI", "RGUI", "RCMD", "RWIN", "RIGHT_COMMAND", "RIGHT_WIN", "RMETA", "RIGHT_META");
const cc = (usage, ...names) => HID_KEYS.push([0x0c, usage, names]);
cc(0xe9, "C_VOL_UP", "C_VOLUME_UP"); cc(0xea, "C_VOL_DN", "C_VOLUME_DOWN"); cc(0xe2, "C_MUTE"); cc(0xcd, "C_PP", "C_PLAY_PAUSE");
cc(0xb5, "C_NEXT"); cc(0xb6, "C_PREV", "C_PREVIOUS"); cc(0xb7, "C_STOP"); cc(0xb0, "C_PLAY"); cc(0xb1, "C_PAUSE");
cc(0xb3, "C_FF", "C_FAST_FORWARD"); cc(0xb4, "C_RW", "C_REWIND"); cc(0xb8, "C_EJECT");
cc(0x6f, "C_BRI_UP", "C_BRIGHTNESS_INC", "C_BRI_INC"); cc(0x70, "C_BRI_DN", "C_BRIGHTNESS_DEC", "C_BRI_DEC");
const hidCode = (page, usage) => `${page.toString(16).padStart(2, "0")}:${usage.toString(16).padStart(2, "0")}`;
const HID_OF = {};   // ZMK name → "07:04"
const HID_NAME = {}; // "07:04" → canonical ZMK name
for (const [page, usage, names] of HID_KEYS) {
  const c = hidCode(page, usage);
  HID_NAME[c] ??= names[0];
  for (const n of names) HID_OF[n] = c;
}
// Shifted symbols ZMK sends as LS(<base>).
const IMPLICIT_SHIFT = {
  EXCLAMATION: "N1", EXCL: "N1", AT_SIGN: "N2", AT: "N2", HASH: "N3", POUND: "N3", DOLLAR: "N4", DLLR: "N4",
  PERCENT: "N5", PRCNT: "N5", CARET: "N6", AMPERSAND: "N7", AMPS: "N7", ASTERISK: "N8", ASTRK: "N8", STAR: "N8",
  LEFT_PARENTHESIS: "N9", LPAR: "N9", RIGHT_PARENTHESIS: "N0", RPAR: "N0", UNDERSCORE: "MINUS", UNDER: "MINUS",
  PLUS: "EQUAL", LEFT_BRACE: "LEFT_BRACKET", LBRC: "LEFT_BRACKET", RIGHT_BRACE: "RIGHT_BRACKET", RBRC: "RIGHT_BRACKET",
  PIPE: "BACKSLASH", COLON: "SEMICOLON", DOUBLE_QUOTES: "SINGLE_QUOTE", DQT: "SINGLE_QUOTE", LESS_THAN: "COMMA", LT: "COMMA",
  GREATER_THAN: "DOT", GT: "DOT", QUESTION: "SLASH", QMARK: "SLASH", TILDE: "GRAVE",
};
const WRAP_HID = { LC: "07:e0", LS: "07:e1", LA: "07:e2", LG: "07:e3", RC: "07:e4", RS: "07:e5", RA: "07:e6", RG: "07:e7" };
const isModUsage = (c) => /^07:e[0-7]$/.test(c);
const MOD_CHIP = { "07:e0": "⌃", "07:e1": "⇧", "07:e2": "⌥", "07:e3": "⌘", "07:e4": "R⌃", "07:e5": "R⇧", "07:e6": "R⌥", "07:e7": "R⌘" };
/** "LC(LEFT)" → { usage: "07:50", mods: ["07:e0"] }, or null for a keycode with no known usage. */
function keycodeHid(code = "") {
  const { key, mods } = unwrapKey(code);
  const base = IMPLICIT_SHIFT[key];
  const usage = HID_OF[base ?? key];
  if (!usage) return null;
  const m = mods.map((w) => WRAP_HID[w]).filter(Boolean);
  if (base) m.push("07:e1");
  return { usage, mods: [...new Set(m)].filter((x) => x !== usage) };
}
/** What a binding puts in the HID report: [{ usage, mods }] (tap key, mod-tap hold modifier). */
function bindingHid(b) {
  const { beh, params } = parseBinding(b || "");
  const out = [];
  if (beh === "kp") out.push(keycodeHid(params[0]));
  else if (beh === "mt") out.push(keycodeHid(params[0]), keycodeHid(params[1]));
  else if (beh === "lt") out.push(keycodeHid(params[1]));
  return out.filter(Boolean);
}
const usageLabel = (c) => MOD_CHIP[c] ?? (HID_NAME[c] ? KEY_LABEL[HID_NAME[c]] ?? HID_NAME[c] : c);

const SPEC_SYM = { cmd: "⌘", ctrl: "⌃", alt: "⌥", shift: "⇧" };
const SPEC_KEY = { left: "←", right: "→", up: "↑", down: "↓", return: "↩", tab: "⇥", escape: "Esc", backspace: "⌫",
  forward_delete: "⌦", space: "Space", pageup: "PgUp", pagedown: "PgDn", home: "Home", end: "End", capslock: "Caps" };
/** "ctrl+left" → "⌃←" */
function specCap(spec) {
  const { mods, key, extra } = parseSpec(spec);
  if (!key) return "?";
  const k = SPEC_KEY[key] ?? (key.length === 1 ? key.toUpperCase() : /^f\d+$/.test(key) ? key.toUpperCase() : key);
  return [...extra, ...["ctrl", "alt", "shift", "cmd"].filter((m) => mods.has(m)).map((m) => SPEC_SYM[m])].join("") + k;
}

// ---------- what a key does ----------
// fw / drv: where the type can live. Firmware-only = ZMK behaviors; driver-only = things only the Mac can do.
const BEH_NAME = Object.fromEntries(BEHAVIORS.map((b) => [b.id, b.name]));
const TYPES = {
  key: { label: "Key / shortcut", fw: true, drv: true },
  use: { label: "Library macro", fw: true, drv: true },
  media: { label: "Media key", fw: true, drv: true },
  text: { label: "Type text", fw: true, drv: true },
  ...Object.fromEntries(["mt", "lt", "mo", "tog", "to", "sl", "trans", "none", "bt", "out", "caps_word", "key_repeat", "soft_off", "sys_reset", "bootloader", "studio_unlock"]
    .map((id) => [id, { label: BEH_NAME[id], fw: true, drv: false }])),
  raw: { label: "Other (raw binding)", fw: true, drv: false },
  shell: { label: "Shell command", fw: false, drv: true },
  mouse: { label: "Mouse button", fw: false, drv: true },
  scroll: { label: "Scroll", fw: false, drv: true },
  dlayer: { label: "Driver layer while held", fw: false, drv: true },
  dtoggle: { label: "Toggle driver layer", fw: false, drv: true },
  dcycle: { label: "Cycle driver layers", fw: false, drv: true },
  dmacro: { label: "Inline macro (sofle-driver.yaml)", fw: false, drv: true, hidden: true },
  unset: { label: "No action yet (sends the F-key)", fw: false, drv: true, hidden: true },
};
TYPES.none.drv = true; // driver: {} = swallow the key, do nothing
const TYPE_GROUPS = [
  ["Firmware or driver", ["key", "use", "media", "text", "none"]],
  ["Firmware only (ZMK)", ["mt", "lt", "mo", "tog", "to", "sl", "trans", "bt", "out", "caps_word", "key_repeat", "soft_off", "sys_reset", "bootloader", "studio_unlock", "raw"]],
  ["Driver only (this Mac)", ["shell", "mouse", "scroll", "dlayer", "dtoggle", "dcycle", "dmacro", "unset"]],
];

function fwType(b) {
  const { beh, params } = parseBinding(b);
  if (beh.startsWith("m_")) return "use";
  if (beh === "kp") return ZMK_MEDIA[unwrapKey(params[0] || "").key] ? "media" : "key";
  return TYPES[beh] && TYPES[beh].fw ? beh : "raw";
}
function drvType(a) {
  if (a === undefined) return "unset";
  if (typeof a === "string") return "key";
  for (const [k, t] of [["use", "use"], ["macro", "dmacro"], ["cycle", "dcycle"], ["layer", "dlayer"], ["toggle", "dtoggle"],
    ["text", "text"], ["media", "media"], ["mouse", "mouse"], ["scroll", "scroll"], ["shell", "shell"], ["key", "key"]]) {
    if (a[k] !== undefined) return t;
  }
  return "none";
}
const specOf = (a) => (typeof a === "string" ? a : a?.key ?? "");

export async function mount(root) {
  let data = await api("/sofle/keymap");
  let macros = {};
  try { macros = (await api("/macros")).macros; } catch (e) { toast(e.message, "err"); }
  const setMacroNames = () => { for (const [id, m] of Object.entries(macros)) MACRO_NAMES[id] = m.name || id; };
  setMacroNames();
  let saved = JSON.stringify(data.layers);
  let layer = 0;
  let sel = 0; // key index, or "enc0" / "enc1"
  let driver = await api("/sofle/driver").catch(() => ({ keys: {}, positions: {} }));
  driver.positions ||= {};
  const driverJSON = () => JSON.stringify({ keys: driver.keys, positions: driver.positions });
  let driverSaved = driverJSON();
  // Position driver keys need the position channel firmware: known when personalinputd sees the channel
  // live, or once the user confirms it is flashed.
  const CHANNEL_KEY = "sofle.channelFlashed", FOLLOW_KEY = "sofle.followLayer";
  let channelConfirmed = localStorage.getItem(CHANNEL_KEY) === "1";
  let followLayer = localStorage.getItem(FOLLOW_KEY) !== "0";
  const channelLive = () => liveSofle?.channel === true;
  const channelReady = () => channelLive() || channelConfirmed;
  const defaultMethod = () => (channelReady() ? "position" : "slot");
  function confirmChannel() {
    if (!confirm("Position driver keys need the firmware with the position channel (zmk-position-reporter) on the left half; "
      + "personalinputd has not seen it yet.\n\nIs that firmware flashed? (If not: save, publish & flash both halves first, "
      + "then restart both halves.)")) return false;
    channelConfirmed = true;
    localStorage.setItem(CHANNEL_KEY, "1");
    return true;
  }
  const tcfg = await api("/tartarus/config").catch(() => ({ layers: { base: {} }, base_layer: "base" }));
  const driverLayers = Object.keys(tcfg.layers || {});
  const driverBase = tcfg.base_layer || "base";
  const slots = driver.slots || DRIVER_SLOTS;
  let unpublished = false; // the saved keymap differs from the last commit (not on the keyboard yet)
  // A firmware "Type text" being composed: it becomes a library macro (ZMK types text only via macros).
  let pendingText = null; // { layer, key, text }

  const keymapDirty = () => JSON.stringify(data.layers) !== saved;
  const driverDirty = () => driverJSON() !== driverSaved;
  const setDirty = () => {
    const kd = keymapDirty(), dd = driverDirty();
    dirty.value = kd || dd;
    saveBtn.disabled = discardBtn.disabled = !(kd || dd);
    saveBtn.textContent = dd && !kd ? "Save & apply" : "Save";
    drvBadge.classList.toggle("hidden", !dd);
    fwBadge.classList.toggle("hidden", !kd);
    flashNote.classList.toggle("hidden", kd || !unpublished);
  };

  /** slot → [{ layer, key }] positions whose binding sends it, in `layers`. */
  function slotUses(layers = data.layers) {
    const out = {};
    layers.forEach((l, li) => l.bindings.forEach((b, ki) => {
      const s = driverSlotOf(tapKey(b));
      if (s) (out[s] ||= []).push({ layer: li, key: ki });
    }));
    return out;
  }
  /** A slot no key uses. Prefers one the saved keymap doesn't use either and that has no leftover action. */
  function freeSlot() {
    const now = slotUses(), before = slotUses(JSON.parse(saved));
    const free = slots.filter((s) => !now[s]);
    return free.find((s) => !before[s] && driver.keys[s] === undefined)
      ?? free.find((s) => driver.keys[s] === undefined) ?? free[0] ?? null;
  }

  const names = () => data.layers.map((l) => l.display_name);

  /** What a transparent key resolves to on lower layers: { b, li } or null. */
  function resolvedAt(li, ki) {
    for (let i = li - 1; i >= 0; i--) {
      const b = data.layers[i].bindings[ki];
      if (parseBinding(b).beh !== "trans") return { b, li: i };
    }
    return null;
  }
  const resolved = (li, ki) => resolvedAt(li, ki)?.b ?? null;

  const posKey = (li, ki) => `${li}:${ki}`;
  /** The current state of a key: where it lives and what it does (slot / pos: how a driver key is sent). */
  function stateOf(li, ki) {
    const b = data.layers[li].bindings[ki];
    const slot = slotOfBinding(b);
    if (slot) { const a = driver.keys[slot]; return { b, slot, a, where: "driver", type: drvType(a) }; }
    const pos = posKey(li, ki);
    if (parseBinding(b).beh === "none" && driver.positions[pos] !== undefined) {
      const a = driver.positions[pos];
      return { b, pos, a, where: "driver", type: drvType(a) };
    }
    return { b, where: "firmware", type: fwType(b) };
  }
  /** The driver state of a key, or null when it is a firmware key. */
  const driverAt = (li, ki) => { const st = stateOf(li, ki); return st.where === "driver" ? st : null; };
  const viaLabel = (st) => (st.slot ? slotLabel(st.slot) : "position (&none)");

  /** Sets a binding; a driver slot no key uses any more is freed (its action removed), and the key's
   *  position mapping is dropped unless `keepPos`. */
  function setBindingAt(li, ki, b, keepPos = false) {
    const old = slotOfBinding(data.layers[li].bindings[ki]);
    data.layers[li].bindings[ki] = b;
    if (!keepPos) delete driver.positions[posKey(li, ki)];
    if (old && old !== slotOfBinding(b) && !slotUses()[old]) delete driver.keys[old];
  }
  /** Makes a key a driver key with action `a`: an existing driver key keeps its method, a new one uses
   *  `method` ("position": &none + position mapping, "slot": F13… slot). */
  function toDriverAt(li, ki, a, method = defaultMethod()) {
    const st = stateOf(li, ki);
    if (st.slot) { driver.keys[st.slot] = a; return true; }
    if (st.pos) { driver.positions[st.pos] = a; return true; }
    if (method === "position") {
      setBindingAt(li, ki, "&none", true);
      driver.positions[posKey(li, ki)] = a;
      return true;
    }
    const slot = freeSlot();
    if (!slot) {
      toast(`All ${slots.length} driver slots (F13–F20, ⇧F13–⇧F20) are in use. Use the position method (&none) or move a driver key back to firmware.`, "err");
      return false;
    }
    driver.keys[slot] = a;
    setBindingAt(li, ki, `&kp ${driverCode(slot)}`);
    return true;
  }
  /** Switches the selected driver key between the position (&none) and slot (F13…) methods. */
  function setMethod(m) {
    if (typeof sel !== "number") return;
    const li = layer, ki = sel, st = stateOf(li, ki);
    if (st.where !== "driver" || (m === "position" ? st.pos : st.slot)) return;
    const a = st.a ?? {};
    if (m === "position") {
      if (!channelReady() && !confirmChannel()) return;
      setBindingAt(li, ki, "&none", true); // frees the slot if no other key uses it
      driver.positions[posKey(li, ki)] = a;
    } else {
      const slot = freeSlot();
      if (!slot) { toast(`All ${slots.length} driver slots (F13–F20, ⇧F13–⇧F20) are in use.`, "err"); return; }
      driver.keys[slot] = a;
      setBindingAt(li, ki, `&kp ${driverCode(slot)}`);
    }
    setDirty(); render();
  }

  // ---------- conversions between firmware and driver ----------
  /** { action } or { reason } for moving a firmware key (or the pending text) to the driver. */
  function asDriver(st, li, ki) {
    if (pendingText && pendingText.layer === li && pendingText.key === ki) return { action: { text: pendingText.text } };
    const { beh, params } = parseBinding(st.b);
    switch (st.type) {
      case "key": { const s = zmkToSpec(params[0]); return s ? { action: s } : { reason: `${params[0]} has no macOS key name the driver can send` }; }
      case "media": return { action: { media: ZMK_MEDIA[unwrapKey(params[0]).key] } };
      case "use": return { action: { use: beh.slice(2) } };
      case "none": return { action: {} };
      default: return { reason: `${TYPES[st.type].label} is a keyboard (ZMK) feature — firmware only` };
    }
  }
  /** { binding } | { text } (needs a library macro) | { reason } for moving a driver key to firmware. */
  function asFirmware(st) {
    const a = st.a;
    switch (st.type) {
      case "key": { const z = specToZmk(specOf(a)); return z ? { binding: `&kp ${z}` } : { reason: `“${specOf(a) || "no key"}” has no ZMK keycode` }; }
      case "media": return MEDIA_ZMK[a.media] ? { binding: `&kp ${MEDIA_ZMK[a.media]}` } : { reason: "unknown media key" };
      case "use": {
        const m = macros[a.use];
        if (!m) return { reason: `macro ${a.use} is not in the library` };
        return m.sofle ? { reason: `macro “${m.name || a.use}” cannot run on the Sofle: ${m.sofle}` } : { binding: `&m_${a.use}` };
      }
      case "text":
        if (!a.text) return { reason: "type some text first" };
        return ZMK_TYPEABLE.test(a.text) ? { text: a.text } : { reason: "the text has characters ZMK cannot type (ASCII only)" };
      case "none": return { binding: "&none" };
      case "unset": return { binding: "&none" };
      default: return { reason: `${TYPES[st.type].label} only works through the driver on this Mac` };
    }
  }

  /** A library macro that types `text` (an existing one, or a new one saved to macros.yaml). */
  async function textMacro(text) {
    const found = Object.entries(macros).find(([, m]) => m.steps.length === 1 && m.steps[0].text === text && !m.sofle);
    if (found) return found[0];
    const base = `text_${text.toLowerCase().replace(/[^a-z0-9]+/g, "_").replace(/^_+|_+$/g, "").slice(0, 20) || "x"}`;
    let id = base;
    for (let n = 2; macros[id]; n++) id = `${base}_${n}`;
    const lib = Object.fromEntries(Object.entries(macros).map(([k, m]) => [k, { ...(m.name ? { name: m.name } : {}), steps: m.steps }]));
    const short = text.replace(/["\n\t]/g, " ").trim();
    lib[id] = { name: `Type “${short.length > 24 ? `${short.slice(0, 23)}…` : short}”`, steps: [{ text }] };
    const r = await guarded(() => api("/macros", { method: "PUT", body: { macros: lib } }));
    if (!r) return null;
    macros = (await api("/macros")).macros;
    setMacroNames();
    toast(`Created library macro “${lib[id].name}” (${id})`, "ok");
    return id;
  }

  async function setWhere(where) {
    if (typeof sel !== "number") return;
    const li = layer, ki = sel;
    const st = stateOf(li, ki);
    if (st.where === where && !(pendingText && where === "driver")) return;
    if (where === "driver") {
      const c = asDriver(st, li, ki);
      if (c.reason) { toast(c.reason, "err"); return; }
      if (toDriverAt(li, ki, c.action)) pendingText = null;
    } else {
      const c = asFirmware(st);
      if (c.reason) { toast(c.reason, "err"); return; }
      if (c.text !== undefined) {
        const id = await textMacro(c.text);
        if (!id) return;
        setBindingAt(li, ki, `&m_${id}`);
      } else setBindingAt(li, ki, c.binding);
    }
    setDirty(); render();
  }

  // ---------- layout ----------
  const saveBtn = h("button", { class: "primary", disabled: true, onclick: save, title: "⌘S" }, "Save");
  const discardBtn = h("button", { disabled: true, onclick: discard }, "Discard");
  const drvBadge = h("span", { class: "unsaved hidden", title: "Saving writes sofle-driver.yaml and reloads the driver — applies at once" }, "● driver changes (apply instantly)");
  const fwBadge = h("span", { class: "unsaved hidden", title: "Saving writes config/sofle.keymap; the keyboard gets it after publish & flash" },
    "● firmware changes (need ", h("a", { href: "#/firmware" }, "publish & flash"), ")");
  const flashNote = h("a", { class: "badge warn hidden", href: "#/firmware", title: "The saved keymap is not committed yet — publish it, wait for the build, flash both halves" }, "saved keymap not flashed yet → Build & flash");
  const tabs = h("div", { class: "tabs" });
  const board = h("div", { class: "board sofle-board", style: { width: `${(RX + 6) * U}px`, height: `${5.6 * U}px` } });
  const inspector = h("div");
  const layerPanel = h("div");
  const slotsBox = h("div");
  const liveBadge = h("span", { class: "badge", title: "Keys held on the Sofle, as personalinputd sees them (USB or Bluetooth)" }, "Sofle: …");
  const followBox = h("label", { class: "check hidden", title: "Show the layer that is active on the keyboard (from the position channel)" },
    h("input", { type: "checkbox", checked: followLayer, onchange: (e) => {
      followLayer = e.target.checked;
      localStorage.setItem(FOLLOW_KEY, followLayer ? "1" : "0");
      lastLayers = "";
      paintLive();
    } }), "Follow keyboard layer");
  const liveStrip = h("div", { class: "sofle-live" });

  root.append(
    h("div", { class: "row pagehead" }, h("h1", {}, "Sofle keymap"), liveBadge, followBox, h("span", { class: "muted mono" }, data.path),
      h("span", { class: "spacer" }), flashNote, drvBadge, fwBadge, discardBtn, saveBtn),
    h("div", { class: "layout" },
      h("div", {},
        h("div", { class: "card" },
          h("p", { class: "hint" }, "Pick a layer, click a key, then set what it does on the right. ",
            h("b", {}, "Firmware"), " keys work on every computer but need a publish & flash; ",
            h("b", {}, "Driver"), " keys run on this Mac through personalinputd and change instantly (after one flash that turns the key into a driver key). ",
            "Keys marked ", h("span", { class: "drv-dot" }), " are driver keys."),
          tabs, board, liveStrip,
          h("div", { class: "row", style: { marginTop: "8px" } },
            h("button", { onclick: moveAllToDriver, title: "Shortcuts (keys with modifiers) and library macros on every layer become driver keys" }, "Move all to driver…"),
            h("button", { onclick: allToFirmware, title: "Driver keys whose action ZMK can do become firmware bindings again, freeing their slots" }, "Write driver keys to firmware…"))),
        h("div", { class: "card palette" }, h("h2", {}, "Key palette"),
          h("p", { class: "hint" }, "Click to assign to the selected key as a firmware key (keeps mod-tap / layer-tap hold behaviour)."),
          ...KEY_GROUPS.map(([group, keys]) => [
            h("h3", {}, group),
            h("div", { class: "chips" }, keys.map(([code, label]) =>
              h("span", { class: "chip", title: code, onclick: () => assignKey(code) }, label))),
          ])),
        h("details", { class: "card" }, h("summary", { class: "muted" }, "Driver slots & positions (debug)"), slotsBox)),
      h("div", {}, h("div", { class: "card sticky" }, inspector, layerPanel))));

  // ---------- rendering ----------
  function renderTabs() {
    fill(tabs,
      ...data.layers.map((l, i) => h("div", {
        class: `tab ${i === layer ? "active" : ""}`, onclick: () => { layer = i; render(); },
      }, h("span", { class: "idx" }, i), l.display_name || "(unnamed)")),
      h("button", { class: "ghost", onclick: addLayer, title: "Add a layer" }, "+ Add layer"));
  }

  /** Cap label for a driver key's action. */
  function driverLabel(a, slot) {
    const o = typeof a === "string" ? { key: a } : a || {};
    switch (drvType(a)) {
      case "unset": return { main: slotLabel(slot), sub: "driver ?" };
      case "key": return { main: specCap(o.key) };
      case "use": return { main: macros[o.use]?.name || o.use };
      case "media": return { main: MEDIA_LABEL[o.media] ?? o.media };
      case "text": return { main: `“${o.text.length > 6 ? `${o.text.slice(0, 5)}…` : o.text}”` };
      case "mouse": return { main: `${o.mouse[0].toUpperCase()} click` };
      case "scroll": return { main: `scroll ${o.scroll > 0 ? "+" : ""}${o.scroll}` };
      case "shell": return { main: "shell" };
      case "dlayer": return { main: `▼ ${o.layer}` };
      case "dtoggle": return { main: `⇄ ${o.toggle}` };
      case "dcycle": return { main: "⟳ layers" };
      case "dmacro": return { main: `macro (${o.macro.length})` };
      default: return { main: "", dim: true };
    }
  }

  function renderBoard() {
    const L = data.layers[layer];
    const keys = GEO.map((g, i) => {
      const b = L.bindings[i];
      let lab = bindingLabel(b, names());
      let inherited = false, drv = null;
      if (parseBinding(b).beh === "trans" && layer > 0) {
        const r = resolvedAt(layer, i);
        if (r) {
          const rd = driverAt(r.li, i);
          lab = { ...(rd ? driverLabel(rd.a, rd.slot) : bindingLabel(r.b, names())), sub: "▽" };
          inherited = true;
        }
      }
      if (!inherited) drv = driverAt(layer, i);
      if (drv) lab = { sub: "driver", ...driverLabel(drv.a, drv.slot) };
      const size = g.round ? 0.85 : 0.92;
      return h("div", {
        class: `key ${g.round ? "round" : ""} ${sel === i ? "sel" : ""} ${lab.dim ? "dim" : ""} ${inherited ? "inherited" : ""} ${drv ? "drv" : ""}`,
        style: { left: `${g.x * U}px`, top: `${g.y * U}px`, width: `${size * U}px`, height: `${size * U}px` },
        title: drv ? `${i}: driver (this Mac) — ${actionSummary(drv.a, macros) || "no action yet"} · via ${viaLabel(drv)}` : `${i}: ${b}`,
        onclick: () => { sel = i; render(); },
      }, h("span", { class: "main" }, lab.main), lab.sub ? h("span", { class: "sub" }, lab.sub) : null);
    });
    keyEls = keys.slice();
    // Encoder rotation (sensor-bindings) as small chips under the encoder pushes.
    for (const e of [0, 1]) {
      const g = GEO[42 + e];
      const sb = L.sensor_bindings[e];
      keys.push(h("div", {
        class: `key ${sel === `enc${e}` ? "sel" : ""} ${sb ? "" : "inherited"}`,
        style: { left: `${(g.x - 0.35) * U}px`, top: `${(g.y + 1.0) * U}px`, width: `${1.55 * U}px`, height: `${0.6 * U}px` },
        title: sb || "inherits the encoder binding from the base layer",
        onclick: () => { sel = `enc${e}`; render(); },
      }, h("span", { class: "sub" }, `⟲ encoder ${e ? "R" : "L"} ⟳`), h("span", { class: "main", style: { fontSize: "11px" } }, encoderLabel(sb))));
    }
    fill(board, ...keys);
  }

  function encoderLabel(sb) {
    if (!sb) return "inherited";
    const preset = ENCODER_PRESETS.find(([, b]) => b === sb);
    return preset ? preset[0] : sb.replace("&inc_dec_kp ", "");
  }

  function setBinding(b) {
    pendingText = null;
    setBindingAt(layer, sel, b);
    setDirty();
    render();
  }
  function setAction(a) {
    toDriverAt(layer, sel, a);
    setDirty(); render();
  }

  function assignKey(code) {
    if (typeof sel !== "number") { toast("Select a key first"); return; }
    const { beh, params } = parseBinding(data.layers[layer].bindings[sel]);
    if (beh === "lt" || beh === "mt") setBinding(`&${beh} ${params[0]} ${code}`);
    else setBinding(`&kp ${code}`);
  }

  // ---------- inspector ----------
  function onType(t) {
    const st = stateOf(layer, sel);
    const cap = TYPES[t];
    const where = cap[st.where === "driver" ? "drv" : "fw"] ? st.where : cap.fw ? "firmware" : "driver";
    pendingText = null;
    if (where === "driver") {
      // Keep the current value where it carries over (a firmware shortcut → the same shortcut).
      const carried = st.where === "firmware" ? asDriver(st, layer, sel).action : undefined;
      const def = {
        key: typeof carried === "string" ? carried : st.where === "driver" && st.type === "key" ? specOf(st.a) : "",
        use: { use: Object.keys(macros)[0] ?? "" }, media: { media: "play" }, text: { text: "" }, none: {},
        shell: { shell: "" }, mouse: { mouse: "left" }, scroll: { scroll: 1 },
        dlayer: { layer: driverLayers.find((l) => l !== driverBase) ?? driverBase },
        dtoggle: { toggle: driverLayers.find((l) => l !== driverBase) ?? driverBase },
        dcycle: { cycle: driverLayers.slice(0, 2) },
      }[t];
      if (def === undefined) return;
      setAction(def);
      return;
    }
    if (t === "text") {
      pendingText = { layer, key: sel, text: st.where === "driver" && st.type === "text" ? st.a.text : "" };
      if (st.slot || st.pos) setBindingAt(layer, sel, "&none"); // leaves the driver
      setDirty(); render();
      return;
    }
    const n = Math.min(1, data.layers.length - 1);
    const fromDrv = st.where === "driver" ? asFirmware(st).binding : undefined;
    const b = {
      key: fromDrv?.startsWith("&kp ") && st.type === "key" ? fromDrv : "&kp A",
      media: "&kp C_PP", mt: "&mt LEFT_SHIFT A", lt: `&lt ${n} SPACE`, mo: `&mo ${n}`, tog: `&tog ${n}`, to: `&to ${n}`, sl: `&sl ${n}`,
      bt: "&bt BT_SEL 0", out: "&out OUT_TOG", raw: st.b,
    }[t] ?? (t === "use" ? null : `&${t}`);
    if (t === "use") {
      const id = Object.entries(macros).find(([, m]) => !m.sofle)?.[0];
      if (!id) { toast("No macro in the library can run on the Sofle — add one on the Macros page, or use Driver", "err"); return; }
      return setBinding(`&m_${id}`);
    }
    setBinding(b);
  }

  function renderInspector() {
    if (typeof sel === "string") return renderEncoder(+sel.slice(3));
    const st = stateOf(layer, sel);
    const pending = pendingText && pendingText.layer === layer && pendingText.key === sel ? pendingText : null;
    const type = pending ? "text" : st.type;
    const where = pending ? "firmware" : st.where;
    const { beh, params } = parseBinding(st.b);
    const pos = sel < 50 ? (GEO[sel].x < 8 ? "left half" : "right half") : (sel < 55 ? "left thumb" : "right thumb");

    // Type select: every option shows where it can live.
    const typeSel = h("select", { onchange: (e) => onType(e.target.value) },
      TYPE_GROUPS.map(([g, ids]) => h("optgroup", { label: g }, ids
        .filter((id) => !TYPES[id].hidden || id === type)
        .map((id) => h("option", { value: id, selected: id === type }, TYPES[id].label)))));

    // Where switch.
    const toDrv = where === "firmware" ? asDriver(st, layer, sel) : {};
    const toFw = where === "driver" ? asFirmware(st) : {};
    const seg = (w, title, sub, why) => h("button", {
      class: where === w ? "on" : "", disabled: where !== w && !!why, title: why || "",
      onclick: () => setWhere(w),
    }, h("b", {}, title), h("small", {}, sub));
    const whyNot = where === "firmware" ? toDrv.reason : toFw.reason;
    const whereBox = h("div", { class: "field" }, "Where",
      h("div", { class: "seg" },
        seg("firmware", "Firmware", "everywhere · needs flash", toFw.reason),
        seg("driver", "Driver", "this Mac · instant", toDrv.reason)),
      whyNot ? h("span", { class: "hint" }, `${where === "firmware" ? "Driver" : "Firmware"} not possible: ${whyNot}.`) : null);

    const fields = [];
    if (where === "driver") fields.push(...driverFields(st));
    else fields.push(...firmwareFields(st, type, beh, params, pending));

    // Small details.
    const details = [];
    if (where === "driver" && !pending) {
      const posNote = channelLive() ? "channel live" : channelConfirmed ? "channel flashed" : "needs channel firmware";
      details.push(h("div", { class: "field" }, "Driver method",
        h("div", { class: "seg" },
          h("button", { class: st.pos ? "on" : "", onclick: () => setMethod("position"),
            title: "Bind the key to &none; personalinputd acts on its position (position channel). Unlimited keys." },
          h("b", {}, "&none"), h("small", {}, `by position · ${posNote}`)),
          h("button", { class: st.slot ? "on" : "", onclick: () => setMethod("slot"),
            title: "The key sends a spare F-key that personalinputd swallows on this Mac (16 slots). Works without the channel." },
          h("b", {}, st.slot ? slotLabel(st.slot) : "F13…"), h("small", {}, "slot · fallback"))),
        h("span", { class: "hint" }, "&none: nothing on other computers · F13: sends F13 on other computers")));
      if (st.slot) {
        const others = (slotUses()[st.slot] || []).filter((u) => !(u.layer === layer && u.key === sel)).length;
        if (others) details.push(h("p", { class: "hint" }, `${slotLabel(st.slot)} is shared with ${others} other key${others > 1 ? "s" : ""} (same action).`));
      } else if (!channelLive()) {
        details.push(h("p", { class: "hint" }, liveSofle?.connected
          ? "personalinputd sees the Sofle but not its position channel yet — this key does nothing until the channel firmware is flashed (and both halves restarted)."
          : "Works once personalinputd sees the Sofle's position channel (USB or Bluetooth)."));
      }
    }
    const savedB = JSON.parse(saved)[layer]?.bindings[sel];
    if (savedB !== undefined && savedB !== st.b) {
      details.push(h("p", { class: "hint" }, h("span", { class: "badge warn" }, "firmware change"),
        st.where === "driver"
          ? " This key becomes a driver key: save, then publish & flash once. After that, its action changes instantly."
          : " Save, then publish & flash on ", h("a", { href: "#/firmware" }, "Build & flash"), "."));
    } else if (where === "driver") {
      details.push(h("p", { class: "hint" }, "Changes to this key's action apply instantly on Save — no flashing."));
    }

    const raw = h("input", { class: "mono", value: st.b, onchange: (e) => {
      const v = e.target.value.trim();
      if (!/^&[\w-]+/.test(v) || /[<>;{}"/]/.test(v)) { toast("A binding looks like `&kp A`", "err"); e.target.value = st.b; return; }
      setBinding(v.replace(/\s+/g, " "));
    } });

    fill(inspector,
      h("h2", {}, `Position ${sel}`, h("span", { class: "muted" }, ` · ${pos} · ${data.layers[layer].display_name}`)),
      beh === "trans" && layer > 0 ? h("p", { class: "hint" }, `Uses what the layer below does: ${(() => {
        const r = resolvedAt(layer, sel); if (!r) return "nothing";
        const rd = driverAt(r.li, sel);
        return rd ? `${actionSummary(rd.a, macros) || viaLabel(rd)} (driver)` : r.b;
      })()}.`) : null,
      h("label", { class: "field" }, "What it does", typeSel),
      whereBox,
      ...fields,
      ...details,
      h("details", {}, h("summary", { class: "muted" }, "Raw binding (devicetree)"), h("label", { class: "field" }, raw)),
      layer > 0 && beh !== "trans" ? h("button", { onclick: () => setBinding("&trans") }, "Make transparent") : null,
      h("datalist", { id: "zmk-keys" }, KEY_GROUPS.flatMap(([, ks]) => ks.map(([c]) => h("option", { value: c })))),
    );
  }

  function firmwareFields(st, type, beh, params, pending) {
    const fields = [];
    if (type === "text") {
      const input = h("input", { value: pending?.text ?? "", placeholder: "Hello!", oninput: (e) => { pendingText.text = e.target.value; check(); } });
      const btn = h("button", { class: "primary", onclick: async () => {
        const id = await textMacro(pendingText.text);
        if (id) setBinding(`&m_${id}`);
      } }, "Create macro & assign");
      const msg = h("span", { class: "hint" });
      const check = () => {
        const t = pendingText?.text ?? "";
        const ok = t && ZMK_TYPEABLE.test(t);
        btn.disabled = !ok;
        msg.textContent = !t ? "" : ok ? "" : "ZMK can only type ASCII characters — use Driver for anything else.";
      };
      check();
      fields.push(h("label", { class: "field" }, "Text", input), h("div", { class: "row" }, btn, msg),
        h("p", { class: "hint" }, "On the keyboard, text is typed by a macro: this adds one to the macro library (macros.yaml) and assigns it. Or switch Where to Driver."));
      return fields;
    }
    if (type === "use") {
      const usable = Object.entries(macros).filter(([, m]) => !m.sofle);
      const cur = beh.slice(2);
      fields.push(h("label", { class: "field" }, "Macro",
        h("select", { onchange: (e) => setBinding(`&m_${e.target.value}`) },
          macros[cur] ? null : h("option", { selected: true }, `${cur} (not in the library)`),
          usable.map(([id, m]) => h("option", { value: id, selected: id === cur }, m.name || id)))),
        Object.keys(macros).length > usable.length
          ? h("p", { class: "hint" }, `${Object.keys(macros).length - usable.length} macro(s) can't run on the keyboard (shell, …) — they're available with Where → Driver.`) : null,
        h("p", { class: "hint" }, "Saving adds the macro's definition to the keymap. ", h("a", { href: "#/macros" }, "Edit the macro library →")));
      return fields;
    }
    if (type === "media") {
      const curM = ZMK_MEDIA[unwrapKey(params[0] || "").key];
      fields.push(h("label", { class: "field" }, "Media key",
        h("select", { onchange: (e) => setBinding(`&kp ${MEDIA_ZMK[e.target.value]}`) },
          MEDIA.map((m) => h("option", { value: m, selected: m === curM }, m)))));
      return fields;
    }
    if (type === "raw") {
      fields.push(h("p", { class: "hint" }, `Behavior &${beh} is not in the editor — edit the raw binding below.`));
      return fields;
    }
    const known = BEHAVIORS.find((x) => x.id === beh);
    for (const [pi, kind] of (known?.params || []).entries()) {
      const val = params[pi] ?? "";
      const set = (v) => { const p = [...params]; p[pi] = v; setBinding(`&${beh} ${p.join(" ")}`.trim()); };
      if (kind === "layer") {
        fields.push(h("label", { class: "field" }, "Layer",
          h("select", { onchange: (e) => set(e.target.value) },
            data.layers.map((l, i) => h("option", { value: i, selected: +val === i }, `${i} · ${l.display_name}`)))));
      } else if (kind === "mod") {
        fields.push(h("label", { class: "field" }, "Modifier when held",
          h("select", { onchange: (e) => set(e.target.value) }, MT_MODS.map((m) => h("option", { value: m, selected: m === val }, KEY_LABEL[m] ?? m)))));
      } else if (kind === "key") {
        const { key, mods } = unwrapKey(val);
        fields.push(h("label", { class: "field" }, beh === "kp" ? "Key (ZMK keycode — or click the palette)" : "Key when tapped",
          h("input", { class: "mono", value: key, list: "zmk-keys", onchange: (e) => set(wrapKey(e.target.value.trim().toUpperCase(), mods)) })));
        if (beh === "kp") {
          fields.push(h("div", { class: "row" }, MOD_WRAPPERS.map(([m, name]) => h("label", { class: "check" },
            h("input", { type: "checkbox", checked: mods.includes(m), onchange: (e) => {
              const next = e.target.checked ? [...mods, m] : mods.filter((x) => x !== m);
              set(wrapKey(key, next));
            } }), name))));
        }
      } else if (kind === "bt") {
        fields.push(h("label", { class: "field" }, "Action",
          h("select", { onchange: (e) => setBinding(`&bt ${e.target.value}`) },
            BT_ACTIONS.map((a) => h("option", { value: a, selected: params.join(" ") === a }, a)))));
        break;
      } else if (kind === "out") {
        fields.push(h("label", { class: "field" }, "Output",
          h("select", { onchange: (e) => set(e.target.value) }, OUT_ACTIONS.map((a) => h("option", { value: a, selected: a === val }, a)))));
      }
    }
    return fields;
  }

  function driverFields(st) {
    const a = st.a;
    const o = typeof a === "string" ? { key: a } : { ...(a || {}) };
    switch (st.type) {
      case "unset": return [h("p", { class: "hint" }, `This key sends ${slotLabel(st.slot)}, but the driver has no action for it yet, so it passes through. Pick what it does above.`)];
      case "key": return [h("div", { class: "field" }, "Key / shortcut", shortcutEditor(o.key, (v) => setAction(v))),
        h("div", { class: "row" }, [["Space left (⌃←)", "ctrl+left"], ["Space right (⌃→)", "ctrl+right"]].map(([l, k]) =>
          h("button", { class: "chip", title: `Mission Control: ${k}`, onclick: () => setAction(k) }, l)))];
      case "use": return [h("label", { class: "field" }, "Macro",
        h("select", { onchange: (e) => setAction({ use: e.target.value }) },
          macros[o.use] ? null : h("option", { selected: true }, `${o.use} (not in the library)`),
          Object.entries(macros).map(([id, m]) => h("option", { value: id, selected: id === o.use }, m.name || id)))),
        h("p", { class: "hint" }, h("a", { href: "#/macros" }, "Edit the macro library →"))];
      case "media": return [h("label", { class: "field" }, "Media key",
        h("select", { onchange: (e) => setAction({ media: e.target.value }) }, MEDIA.map((m) => h("option", { value: m, selected: m === o.media }, m))))];
      case "text": return [h("label", { class: "field" }, "Text", h("input", { value: o.text, onchange: (e) => setAction({ text: e.target.value }) }))];
      case "mouse": return [h("label", { class: "field" }, "Button",
        h("select", { onchange: (e) => setAction({ mouse: e.target.value }) }, ["left", "right", "middle"].map((m) => h("option", { value: m, selected: m === o.mouse }, m))))];
      case "scroll": return [h("label", { class: "field" }, "Lines (+ = up)", h("input", { type: "number", value: o.scroll, onchange: (e) => setAction({ scroll: Number(e.target.value) }) }))];
      case "shell": return [h("label", { class: "field" }, "Command (/bin/sh -c)", h("input", { class: "mono", value: o.shell, onchange: (e) => setAction({ shell: e.target.value }) }))];
      case "dlayer": case "dtoggle": {
        const k = st.type === "dlayer" ? "layer" : "toggle";
        return [h("label", { class: "field" }, "Driver layer (Tartarus layers)",
          h("select", { onchange: (e) => setAction({ [k]: e.target.value }) }, driverLayers.map((l) => h("option", { value: l, selected: l === o[k] }, l))))];
      }
      case "dcycle": return [h("div", { class: "field" }, "Driver layers in the cycle", h("div", { class: "row wrap" },
        driverLayers.map((l) => h("label", { class: "check" }, h("input", { type: "checkbox", checked: o.cycle.includes(l),
          onchange: (e) => setAction({ cycle: driverLayers.filter((x) => (x === l ? e.target.checked : o.cycle.includes(x))) }) }), l))))];
      case "dmacro": return [h("p", { class: "hint" }, `${actionSummary(a, macros) || "inline macro"} — edit it in sofle-driver.yaml, or turn it into a library macro.`)];
      default: return [h("p", { class: "hint" }, "The driver swallows this key and does nothing.")];
    }
  }

  function renderEncoder(e) {
    const L = data.layers[layer];
    const cur = L.sensor_bindings[e];
    const setEnc = (v) => {
      if (!L.sensor_bindings.length) L.sensor_bindings = [...(data.layers[0].sensor_bindings)];
      L.sensor_bindings[e] = v;
      setDirty(); render();
    };
    fill(inspector,
      h("h2", {}, `Encoder ${e ? "right" : "left"}`, h("span", { class: "muted" }, " · rotation")),
      cur ? null : h("p", { class: "hint" }, "This layer has no encoder bindings, so the base layer's apply. Choosing one below defines both encoders for this layer."),
      h("div", { class: "row" }, ENCODER_PRESETS.map(([name, b]) =>
        h("button", { class: cur === b ? "primary" : "", onclick: () => setEnc(b) }, name))),
      h("label", { class: "field" }, "Binding (counter-clockwise, clockwise)",
        h("input", { class: "mono", value: cur || "", placeholder: data.layers[0].sensor_bindings[e] || "", onchange: (ev) => {
          const v = ev.target.value.trim();
          if (!/^&[\w-]+/.test(v) || /[<>;{}"/]/.test(v)) { toast("Looks like `&inc_dec_kp C_VOL_DN C_VOL_UP`", "err"); return; }
          setEnc(v.replace(/\s+/g, " "));
        } })),
      h("p", { class: "hint" }, "Encoders are firmware only."),
      layer > 0 && L.sensor_bindings.length
        ? h("button", { onclick: () => { L.sensor_bindings = []; setDirty(); render(); } }, "Inherit both encoders from base")
        : null,
    );
  }

  function renderLayerPanel() {
    const L = data.layers[layer];
    fill(layerPanel,
      h("h3", {}, "Layer"),
      h("label", { class: "field" }, `Name (layer ${layer})`,
        h("input", { value: L.display_name, maxlength: 16, onchange: (e) => {
          const v = e.target.value.trim().replace(/["\\]/g, "");
          if (!v) return;
          L.display_name = v; setDirty(); render();
        } })),
      layer > 0 ? h("button", { class: "danger", onclick: () => removeLayer(layer) }, "Delete layer") : h("p", { class: "hint" }, "Layer 0 is the base layer and cannot be deleted."),
    );
  }

  // ---------- driver slots summary (debug) ----------
  function renderSlots() {
    const uses = slotUses();
    const keyName = (u) => `${data.layers[u.layer].display_name || `L${u.layer}`} #${u.key}`;
    const used = slots.filter((s) => uses[s] || driver.keys[s] !== undefined);
    fill(slotsBox,
      h("p", { class: "hint" }, `${slots.filter((s) => !uses[s]).length} of ${slots.length} slots free. A driver key's firmware sends its slot (F13…F20, ⇧F13…⇧F20); personalinputd swallows it on this Mac and runs the action from sofle-driver.yaml. `,
        "Slots are assigned automatically. macOS may give F14/F15 a meaning (display brightness) — assigned slots are swallowed before it acts."),
      used.length ? h("table", {}, h("tbody", {}, used.map((s) => h("tr", {},
        h("td", { class: "mono" }, slotLabel(s)),
        h("td", {}, uses[s]
          ? uses[s].map((u) => h("span", { class: "chip", title: "Select this key", onclick: () => { layer = u.layer; sel = u.key; render(); } }, keyName(u)))
          : h("span", { class: "muted" }, "no key sends it")),
        h("td", {}, actionSummary(driver.keys[s], macros) || h("span", { class: "muted" }, "no action")),
        h("td", {}, !uses[s] && driver.keys[s] !== undefined
          ? h("button", { class: "ghost", title: "Remove this leftover action", onclick: () => { delete driver.keys[s]; setDirty(); render(); } }, "✕") : null)))))
        : h("p", { class: "muted" }, "No slot driver keys."),
      h("p", { class: "hint" }, "Position driver keys: the key is bound to &none; personalinputd acts on “layer:position” from the position channel."),
      Object.keys(driver.positions).length ? h("table", {}, h("tbody", {}, Object.entries(driver.positions).map(([k, a]) => {
        const [li, ki] = k.split(":").map(Number);
        const active = Number.isInteger(ki) && data.layers[li] && stateOf(li, ki).pos === k;
        return h("tr", {},
          h("td", { class: "mono" }, k),
          h("td", {}, active
            ? h("span", { class: "chip", title: "Select this key", onclick: () => { layer = li; sel = ki; render(); } }, keyName({ layer: li, key: ki }))
            : h("span", { class: "muted" }, "key is not &none here (inactive)")),
          h("td", {}, actionSummary(a, macros) || h("span", { class: "muted" }, "no action")),
          h("td", {}, !active ? h("button", { class: "ghost", title: "Remove this leftover mapping", onclick: () => { delete driver.positions[k]; setDirty(); render(); } }, "✕") : null));
      }))) : h("p", { class: "muted" }, "No position driver keys."));
  }

  function render() { renderTabs(); renderBoard(); renderInspector(); renderLayerPanel(); renderSlots(); paintLive(); }

  // ---------- live: keys held on the keyboard ----------
  // personalinputd reports HID usages (not positions); they are mapped back to the keys of the shown layer.
  let keyEls = [];
  // { connected, transport, held: ["07:04", …], channel, positions: [13], layers: [0, 1] };
  // null = driver not running, undefined = connecting
  let liveSofle;
  let liveKey = "";
  let lastLayers = ""; // keyboard layer state last followed
  /** The binding at a position on layer li, transparent keys resolved. */
  const effectiveBinding = (li, ki) => {
    const b = data.layers[li].bindings[ki];
    return parseBinding(b).beh === "trans" ? resolved(li, ki) : b;
  };
  /** Positions on layer li lit by the held usages, and the usages nothing there explains. */
  function matchHeld(li, held) {
    const H = new Set(held);
    const prods = GEO.map((_, ki) => bindingHid(effectiveBinding(li, ki)));
    const lit = new Set(), consumed = new Set(), explained = new Set();
    // Keys first (most specific match wins: &kp LC(LEFT) over &kp LEFT while Ctrl is held), then modifiers.
    for (const u of held.filter((c) => !isModUsage(c))) {
      let best = -1, hits = [];
      prods.forEach((ps, ki) => ps.forEach((p) => {
        if (p.usage !== u || !p.mods.every((m) => H.has(m))) return;
        if (p.mods.length > best) { best = p.mods.length; hits = []; }
        if (p.mods.length === best) hits.push([ki, p]);
      }));
      for (const [ki, p] of hits) { lit.add(ki); explained.add(u); p.mods.forEach((m) => consumed.add(m)); }
    }
    for (const u of held.filter(isModUsage)) {
      if (consumed.has(u)) { explained.add(u); continue; }
      prods.forEach((ps, ki) => { if (ps.some((p) => p.usage === u && !p.mods.length)) { lit.add(ki); explained.add(u); } });
    }
    return { lit, missing: held.filter((u) => !explained.has(u)) };
  }

  function paintLive() {
    const s = liveSofle;
    const exact = s?.channel === true;
    liveBadge.textContent = s === undefined ? "Sofle: …" : !s ? "Sofle: driver not running"
      : !s.connected && !exact ? "Sofle: not seen"
      : `Sofle: ${s.transport === "usb" ? "USB" : s.transport === "bluetooth" ? "Bluetooth" : s.transport || "connected"}${exact ? " · exact" : ""}`;
    liveBadge.title = exact ? "Exact key positions and layers from the Sofle's position channel"
      : "Keys held on the Sofle, matched from the HID usages it sends (no position channel)";
    liveBadge.className = `badge ${s?.connected || exact ? "ok" : ""}`;
    followBox.classList.toggle("hidden", !exact);
    if (exact) return paintExact(s);
    const held = s?.held ?? [];
    const { lit, missing } = matchHeld(layer, held);
    keyEls.forEach((el, ki) => el.classList.toggle("held", lit.has(ki)));
    // Usages not on the shown layer: which other layers have them (hinted on their tabs).
    const elsewhere = {};
    if (missing.length) {
      data.layers.forEach((_, li) => {
        if (li === layer) return;
        const m = matchHeld(li, held);
        for (const u of missing) if (!m.missing.includes(u) && m.lit.size) (elsewhere[u] ||= []).push(li);
      });
    }
    const hinted = new Set(Object.values(elsewhere).flat());
    [...tabs.children].forEach((t, li) => t.classList.toggle("live-hint", hinted.has(li)));
    fill(liveStrip, held.length ? [h("span", { class: "muted" }, "Pressing:"), ...held.map((u) => {
      const where = elsewhere[u];
      const off = missing.includes(u);
      return h("span", {
        class: `chip ${off ? "off" : ""}`,
        title: `HID ${u}${HID_NAME[u] ? ` (${HID_NAME[u]})` : ""}${off ? where ? ` — on layer ${where.map((li) => names()[li]).join(", ")}` : " — no key on this layer sends it" : ""}`,
      }, usageLabel(u), where ? h("small", { class: "muted" }, ` ${where.map((li) => names()[li]).join(", ")}`) : null);
    })] : []);
  }

  /** Position channel: exact positions, and the keyboard's layer (followed unless turned off). */
  function paintExact(s) {
    const active = (s.layers || []).filter((l) => l < data.layers.length);
    const top = active.length ? Math.max(...active) : 0;
    const lk = active.join(",");
    if (followLayer && lk !== lastLayers) {
      lastLayers = lk;
      if (top !== layer) { layer = top; render(); return; }
    }
    const pos = (s.positions || []).filter((p) => p < GEO.length);
    const lit = new Set(pos);
    keyEls.forEach((el, ki) => el.classList.toggle("held", lit.has(ki)));
    [...tabs.children].forEach((t, li) => t.classList.toggle("live-hint", active.includes(li) && li !== layer));
    fill(liveStrip, pos.length ? [h("span", { class: "muted" }, "Pressing:"), ...pos.map((p) => {
      const lab = bindingLabel(effectiveBinding(layer, p) || "&none", names()).main;
      return h("span", { class: "chip", title: `Position ${p}` }, `#${p}`, lab ? h("small", { class: "muted" }, ` ${lab}`) : null);
    })] : []);
  }

  let es = null, retry = null;
  function connectLive() {
    es = new EventSource("/api/tartarus/live");
    es.onmessage = (m) => {
      const next = JSON.parse(m.data).sofle ?? { connected: false, held: [] };
      const k = JSON.stringify(next);
      if (k === liveKey) return;
      const wasLive = channelLive();
      liveKey = k; liveSofle = next;
      if (channelLive() !== wasLive) render(); // the inspector's driver method notes depend on it
      else paintLive();
    };
    es.onerror = () => {
      es.close();
      liveKey = ""; liveSofle = null;
      paintLive();
      retry = setTimeout(connectLive, 3000);
    };
  }

  // ---------- bulk ----------
  function moveAllToDriver() {
    const cands = [];
    data.layers.forEach((l, li) => l.bindings.forEach((b, ki) => {
      const { beh, params } = parseBinding(b);
      const shortcut = beh === "kp" && !slotOfBinding(b) && unwrapKey(params[0] || "").mods.length && !ZMK_MEDIA[unwrapKey(params[0]).key];
      if (!(shortcut || beh.startsWith("m_"))) return;
      const c = asDriver(stateOf(li, ki), li, ki);
      if (c.action !== undefined) cands.push({ li, ki, action: c.action });
    }));
    if (!cands.length) { toast("No shortcuts or library macros left to move — everything else stays firmware."); return; }
    const method = defaultMethod();
    const free = method === "slot" ? slots.filter((s) => !slotUses()[s]).length : cands.length;
    if (!free) { toast(`All ${slots.length} driver slots are in use.`, "err"); return; }
    const n = Math.min(free, cands.length);
    if (!confirm(`Move ${n} key${n > 1 ? "s" : ""} (shortcuts and library macros, all layers) to the driver?\n\n`
      + (method === "position"
        ? `• They will only work on this Mac (personalinputd). They become &none: on other computers they do nothing.\n`
        : `• They will only work on this Mac (personalinputd). On other computers they send F13…F20.\n`)
      + `• Needs one publish & flash; after that you can change them instantly.`
      + (cands.length > free ? `\n• Only ${free} driver slots are free: ${cands.length - free} key(s) stay firmware.` : ""))) return;
    let moved = 0;
    for (const c of cands.slice(0, n)) if (toDriverAt(c.li, c.ki, c.action, method)) moved++;
    pendingText = null;
    setDirty(); render();
    toast(`${moved} key${moved === 1 ? "" : "s"} moved to the driver. Save, then publish & flash once.`, "ok");
  }

  async function allToFirmware() {
    const todo = [], skipped = [];
    data.layers.forEach((l, li) => l.bindings.forEach((b, ki) => {
      const st = stateOf(li, ki);
      if (st.where !== "driver") return;
      const c = asFirmware(st);
      if (c.binding && st.type !== "unset") todo.push({ li, ki, binding: c.binding });
      else if (c.text !== undefined) todo.push({ li, ki, text: c.text });
      else skipped.push(`${l.display_name} #${ki}: ${c.reason || "no action"}`);
    }));
    if (!todo.length) { toast(skipped.length ? `No driver key can move to firmware:\n${skipped.join("\n")}` : "There are no driver keys."); return; }
    const texts = todo.filter((t) => t.text !== undefined).length;
    if (!confirm(`Write ${todo.length} driver key${todo.length > 1 ? "s" : ""} into the firmware (frees their slots / positions)?\n\n`
      + `• They then work on every computer, but changing them needs a publish & flash again.`
      + (texts ? `\n• ${texts} “type text” key(s) become library macros (macros.yaml).` : "")
      + (skipped.length ? `\n• ${skipped.length} stay driver keys (ZMK can't do them):\n  ${skipped.join("\n  ")}` : ""))) return;
    for (const t of todo) {
      let b = t.binding;
      if (t.text !== undefined) { const id = await textMacro(t.text); if (!id) continue; b = `&m_${id}`; }
      setBindingAt(t.li, t.ki, b);
    }
    pendingText = null;
    setDirty(); render();
    toast("Driver keys written as firmware bindings. Save, then publish & flash.", "ok");
  }

  // ---------- layer ops ----------
  function addLayer() {
    const name = prompt("Name of the new layer", `L${data.layers.length}`);
    if (!name) return;
    data.layers.push({ node: null, display_name: name.trim().replace(/["\\]/g, "").slice(0, 16), bindings: Array(data.key_count).fill("&trans"), sensor_bindings: [] });
    layer = data.layers.length - 1;
    setDirty(); render();
  }

  function removeLayer(i) {
    const refs = data.layers.flatMap((l) => l.bindings).filter((b) => {
      const { beh, params } = parseBinding(b);
      return LAYER_BEHAVIORS.includes(beh) && +params[0] === i;
    }).length;
    if (!confirm(`Delete layer ${i} "${data.layers[i].display_name}"?${refs ? `\n${refs} key(s) that switch to it become transparent.` : ""}\nLayers above it move down one number.`)) return;
    const gone = data.layers[i].bindings.map(slotOfBinding).filter(Boolean);
    data.layers.splice(i, 1);
    // Keep &mo/&lt/&tog/&to/&sl pointing at the same layers after the shift.
    for (const l of data.layers) {
      l.bindings = l.bindings.map((b) => {
        const { beh, params } = parseBinding(b);
        if (!LAYER_BEHAVIORS.includes(beh)) return b;
        const n = +params[0];
        if (n === i) return "&trans";
        if (n > i) return `&${beh} ${[n - 1, ...params.slice(1)].join(" ")}`;
        return b;
      });
    }
    // Free the driver slots only the deleted layer used.
    const uses = slotUses();
    for (const s of gone) if (!uses[s]) delete driver.keys[s];
    // Position mappings are per layer index: drop the deleted layer's, renumber the ones above it.
    const moved = {};
    for (const [k, a] of Object.entries(driver.positions)) {
      const m = /^(\d+):(\d+)$/.exec(k);
      if (!m) { moved[k] = a; continue; }
      const l = +m[1];
      if (l !== i) moved[l > i ? `${l - 1}:${m[2]}` : k] = a;
    }
    driver.positions = moved;
    layer = Math.max(0, i - 1);
    setDirty(); render();
  }

  // ---------- save ----------
  async function checkPublished() {
    try { unpublished = ((await api("/sofle/diff")).files || []).includes(data.path); } catch { /* cosmetic */ }
    setDirty();
  }

  async function save() {
    const kd = keymapDirty(), dd = driverDirty();
    if (!kd && !dd) return;
    const bad = Object.entries(driver.keys).filter(([s, a]) => slotUses()[s] && drvType(a) === "key" && !specOf(a))
      .map(([s]) => slotUses()[s][0]);
    for (const [k, a] of Object.entries(driver.positions)) {
      const [li, ki] = k.split(":").map(Number);
      if (drvType(a) === "key" && !specOf(a) && data.layers[li] && stateOf(li, ki).pos === k) bad.push({ layer: li, key: ki });
    }
    if (bad.length) {
      layer = bad[0].layer; sel = bad[0].key; render();
      toast("A driver key has no key / shortcut yet — pick one (or change what it does) before saving.", "err");
      return;
    }
    // Keymap first: when it fails validation, the driver config (which may reference its new slots) waits.
    if (kd) {
      const ok = await guarded(() => api("/sofle/keymap", { method: "PUT", body: { layers: data.layers } }));
      if (!ok) return;
      data = await api("/sofle/keymap");
      saved = JSON.stringify(data.layers);
      layer = Math.min(layer, data.layers.length - 1);
    }
    let r;
    if (dd) {
      r = await guarded(() => api("/sofle/driver", { method: "PUT", body: { keys: driver.keys, positions: driver.positions } }));
      if (r) {
        driver = await api("/sofle/driver");
        driver.positions ||= {};
        driverSaved = driverJSON();
      }
    }
    const parts = [];
    if (r) parts.push(r.reloaded ? "Driver keys applied — they work now." : "Driver keys saved (the driver is not running; it loads them when it starts).");
    if (kd) parts.push("Keymap saved — firmware changes reach the keyboard after Publish & flash (Build & flash page).");
    if (parts.length) toast(parts.join("\n"), "ok");
    setDirty(); render(); refreshRepo();
    if (kd) checkPublished();
  }

  async function discard() {
    data = await api("/sofle/keymap");
    saved = JSON.stringify(data.layers);
    driver = await api("/sofle/driver").catch(() => ({ keys: {}, positions: {} }));
    driver.positions ||= {};
    driverSaved = driverJSON();
    pendingText = null;
    layer = Math.min(layer, data.layers.length - 1);
    setDirty(); render();
  }

  const onKey = (e) => {
    if ((e.metaKey || e.ctrlKey) && e.key === "s") {
      e.preventDefault();
      if (!saveBtn.disabled) save();
    }
  };
  window.addEventListener("keydown", onKey);
  render();
  setDirty();
  checkPublished();
  connectLive();
  return () => { window.removeEventListener("keydown", onKey); es?.close(); clearTimeout(retry); };
}
