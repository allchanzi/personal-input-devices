// ZMK keycodes (dt-bindings/zmk/keys.h names) grouped for the picker, and behaviors.
// Labels are what the key cap shows; anything not listed can still be typed as a raw binding.

export const KEY_GROUPS = [
  ["Letters", "ABCDEFGHIJKLMNOPQRSTUVWXYZ".split("").map((c) => [c, c])],
  ["Numbers", [..."1234567890"].map((d) => [`N${d}`, d])],
  ["Symbols", [
    ["EXCLAMATION", "!"], ["AT_SIGN", "@"], ["HASH", "#"], ["DOLLAR", "$"], ["PERCENT", "%"],
    ["CARET", "^"], ["AMPERSAND", "&"], ["ASTERISK", "*"], ["LEFT_PARENTHESIS", "("], ["RIGHT_PARENTHESIS", ")"],
    ["MINUS", "-"], ["UNDERSCORE", "_"], ["EQUAL", "="], ["PLUS", "+"],
    ["LEFT_BRACKET", "["], ["RIGHT_BRACKET", "]"], ["LEFT_BRACE", "{"], ["RIGHT_BRACE", "}"],
    ["BACKSLASH", "\\"], ["PIPE", "|"], ["SEMICOLON", ";"], ["COLON", ":"],
    ["SINGLE_QUOTE", "'"], ["DOUBLE_QUOTES", "\""], ["COMMA", ","], ["LESS_THAN", "<"],
    ["DOT", "."], ["GREATER_THAN", ">"], ["SLASH", "/"], ["QUESTION", "?"], ["GRAVE", "`"], ["TILDE", "~"],
  ]],
  ["Editing", [
    ["ESCAPE", "Esc"], ["TAB", "Tab"], ["ENTER", "Enter"], ["SPACE", "Space"], ["BACKSPACE", "Bksp"],
    ["DELETE", "Del"], ["INSERT", "Ins"], ["CAPS", "Caps"], ["PRINTSCREEN", "PrtSc"],
  ]],
  ["Navigation", [
    ["LEFT", "←"], ["DOWN", "↓"], ["UP", "↑"], ["RIGHT", "→"],
    ["HOME", "Home"], ["END", "End"], ["PAGE_UP", "PgUp"], ["PAGE_DOWN", "PgDn"],
  ]],
  ["Modifiers", [
    ["LEFT_SHIFT", "LShift"], ["LEFT_CONTROL", "LCtrl"], ["LEFT_ALT", "LAlt"], ["LEFT_GUI", "LCmd"],
    ["RIGHT_SHIFT", "RShift"], ["RIGHT_CONTROL", "RCtrl"], ["RIGHT_ALT", "RAlt"], ["RIGHT_GUI", "RCmd"],
  ]],
  ["Function", Array.from({ length: 24 }, (_, i) => [`F${i + 1}`, `F${i + 1}`])],
  ["Media", [
    ["C_VOL_UP", "Vol+"], ["C_VOL_DN", "Vol−"], ["C_MUTE", "Mute"], ["C_PP", "Play"],
    ["C_NEXT", "Next"], ["C_PREV", "Prev"], ["C_BRI_UP", "Bri+"], ["C_BRI_DN", "Bri−"],
  ]],
];

export const KEY_LABEL = Object.fromEntries(KEY_GROUPS.flatMap(([, keys]) => keys));

// Modifier wrappers usable around a keycode: &kp LG(C)
export const MOD_WRAPPERS = [
  ["LS", "Shift"], ["LC", "Ctrl"], ["LA", "Alt"], ["LG", "Cmd"], ["RA", "RAlt"],
];

export const MT_MODS = ["LEFT_SHIFT", "LEFT_CONTROL", "LEFT_ALT", "LEFT_GUI", "RIGHT_SHIFT", "RIGHT_CONTROL", "RIGHT_ALT", "RIGHT_GUI"];

// Behaviors offered in the editor. `params`: key | layer | mod | bt | out
export const BEHAVIORS = [
  { id: "kp", name: "Key press", params: ["key"] },
  { id: "mt", name: "Mod-tap (hold = modifier)", params: ["mod", "key"] },
  { id: "lt", name: "Layer-tap (hold = layer)", params: ["layer", "key"] },
  { id: "mo", name: "Layer while held", params: ["layer"] },
  { id: "tog", name: "Toggle layer", params: ["layer"] },
  { id: "to", name: "Switch to layer", params: ["layer"] },
  { id: "sl", name: "Sticky layer (one shot)", params: ["layer"] },
  { id: "trans", name: "Transparent (use layer below)", params: [] },
  { id: "none", name: "Nothing", params: [] },
  { id: "bt", name: "Bluetooth", params: ["bt"] },
  { id: "out", name: "Output (USB/BLE)", params: ["out"] },
  { id: "caps_word", name: "Caps word", params: [] },
  { id: "key_repeat", name: "Repeat last key", params: [] },
  { id: "soft_off", name: "Soft off", params: [] },
  { id: "sys_reset", name: "Reset", params: [] },
  { id: "bootloader", name: "Bootloader", params: [] },
  { id: "studio_unlock", name: "ZMK Studio unlock", params: [] },
];

export const BT_ACTIONS = [
  "BT_SEL 0", "BT_SEL 1", "BT_SEL 2", "BT_SEL 3", "BT_SEL 4", "BT_CLR", "BT_CLR_ALL", "BT_NXT", "BT_PRV",
];
export const OUT_ACTIONS = ["OUT_USB", "OUT_BLE", "OUT_TOG"];

// Behaviors whose first parameter is a layer index (renumbered when a layer is removed).
export const LAYER_BEHAVIORS = ["mo", "lt", "tog", "to", "sl"];

export const ENCODER_PRESETS = [
  ["Volume", "&inc_dec_kp C_VOL_DN C_VOL_UP"],
  ["Zoom", "&inc_dec_kp LG(MINUS) LG(EQUAL)"],
  ["Scroll", "&inc_dec_kp PG_DN PG_UP"],
  ["Arrows ←→", "&inc_dec_kp LEFT RIGHT"],
  ["Arrows ↑↓", "&inc_dec_kp DOWN UP"],
  ["Brightness", "&inc_dec_kp C_BRI_DN C_BRI_UP"],
];

/** "&kp LG(EQUAL)" → { beh: "kp", params: ["LG(EQUAL)"] } */
export function parseBinding(b) {
  const parts = b.trim().replace(/^&/, "").split(/\s+/);
  return { beh: parts[0] || "", params: parts.slice(1) };
}

/** Unwraps "LS(LG(A))" → { key: "A", mods: ["LS","LG"] } */
export function unwrapKey(k) {
  const mods = [];
  let m;
  while ((m = /^([LR][SCAG])\((.*)\)$/.exec(k))) { mods.push(m[1]); k = m[2]; }
  return { key: k, mods };
}

export function wrapKey(key, mods) {
  return mods.reduceRight((acc, m) => `${m}(${acc})`, key);
}

const MOD_SYMBOL = { LS: "⇧", RS: "⇧", LC: "⌃", RC: "⌃", LA: "⌥", RA: "⌥", LG: "⌘", RG: "⌘" };

function keyCap(k) {
  const { key, mods } = unwrapKey(k);
  return mods.map((m) => MOD_SYMBOL[m] || m).join("") + (KEY_LABEL[key] ?? key.replace(/^C_/, ""));
}

// Names of library macros (&m_<id>), filled by the Sofle page from /api/macros.
export const MACRO_NAMES = {};

/** Short cap label + a secondary line for hold behaviors. */
export function bindingLabel(b, layerNames = []) {
  const { beh, params } = parseBinding(b);
  if (beh.startsWith("m_")) return { main: MACRO_NAMES[beh.slice(2)] ?? beh.slice(2), sub: "macro" };
  const layer = (i) => layerNames[+i] ?? `L${i}`;
  switch (beh) {
    case "kp": return { main: keyCap(params[0] ?? "") };
    case "trans": return { main: "▽", dim: true };
    case "none": return { main: "", dim: true };
    case "mo": return { main: layer(params[0]), sub: "hold" };
    case "tog": return { main: layer(params[0]), sub: "toggle" };
    case "to": return { main: layer(params[0]), sub: "to" };
    case "sl": return { main: layer(params[0]), sub: "sticky" };
    case "lt": return { main: keyCap(params[1] ?? ""), sub: layer(params[0]) };
    case "mt": return { main: keyCap(params[1] ?? ""), sub: KEY_LABEL[params[0]] ?? params[0] };
    case "bt": return { main: params[0] === "BT_SEL" ? `BT${+params[1] + 1}` : params[0].replace("BT_", "BT "), sub: "bt" };
    case "out": return { main: params[0].replace("OUT_", "") };
    case "soft_off": return { main: "Off", sub: "hold" };
    case "caps_word": return { main: "CapsW" };
    case "key_repeat": return { main: "Rep" };
    case "bootloader": return { main: "Boot" };
    case "sys_reset": return { main: "Reset" };
    case "studio_unlock": return { main: "Studio" };
    default: return { main: beh, sub: params.join(" ") };
  }
}
