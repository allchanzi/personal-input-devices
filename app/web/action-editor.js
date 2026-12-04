// Editor for one personalinputd Action (Logitech buttons, Sofle driver keys): type select + its fields.
import { h } from "./app.js";
import { shortcutEditor } from "./shortcut.js";

export const ACTION_TYPES = [["stock", "Stock (unchanged)"], ["key", "Key / shortcut"], ["use", "Library macro"], ["media", "Media key"],
  ["mouse", "Mouse button"], ["text", "Type text"], ["layer", "Layer while held"], ["toggle", "Toggle layer"], ["cycle", "Cycle layers"], ["none", "Nothing"]];
export const MEDIA = ["volume_up", "volume_down", "mute", "play", "next", "previous", "brightness_up", "brightness_down"];

// macOS Mission Control "Move left/right a space" (System Settings → Keyboard → Shortcuts).
const SPACE_PRESETS = [["Space left (⌃←)", "ctrl+left"], ["Space right (⌃→)", "ctrl+right"]];

export const actionType = (a) => {
  if (a === undefined) return "stock";
  if (typeof a === "string") return "key";
  for (const t of ["use", "cycle", "layer", "toggle", "media", "mouse", "text", "key"]) if (a[t] !== undefined) return t;
  return "none";
};

/** One-line description of an action, for lists and titles. */
export function actionSummary(a, macros = {}) {
  const o = typeof a === "string" ? { key: a } : a || {};
  switch (actionType(a)) {
    case "stock": return "";
    case "key": return o.key || "(no key)";
    case "use": return `macro ${macros[o.use]?.name || o.use}`;
    case "media": return `media ${o.media}`;
    case "mouse": return `${o.mouse} click`;
    case "text": return `“${o.text}”`;
    case "layer": return `layer ${o.layer} (held)`;
    case "toggle": return `toggle ${o.toggle}`;
    case "cycle": return `cycle ${o.cycle.join(" → ")}`;
    default: return "nothing";
  }
}

/**
 * `set(action)` gets undefined for "stock". ctx: { macros, layers, baseLayer, stockLabel }
 * (layers are the driver's layers, from the Tartarus config).
 */
export function actionEditor(a, set, { macros = {}, layers = [], baseLayer = "base", stockLabel } = {}) {
  const t = actionType(a);
  const o = typeof a === "string" ? { key: a } : { ...(a || {}) };
  const sel = h("select", { onchange: (e) => {
    const v = e.target.value;
    const def = { stock: undefined, none: {}, key: { key: "" }, use: { use: Object.keys(macros)[0] ?? "" }, media: { media: "play" },
      mouse: { mouse: "left" }, text: { text: "" }, layer: { layer: layers.find((l) => l !== baseLayer) ?? baseLayer },
      toggle: { toggle: layers.find((l) => l !== baseLayer) ?? baseLayer }, cycle: { cycle: layers.slice(0, 2) } }[v];
    set(def);
  } }, ACTION_TYPES.map(([k, n]) => h("option", { value: k, selected: k === t }, k === "stock" && stockLabel ? stockLabel : n)));
  const field = [];
  if (t === "key") {
    field.push(shortcutEditor(o.key, (v) => set({ key: v })));
    field.push(...SPACE_PRESETS.map(([label, key]) => h("button", { class: "chip", title: `Mission Control: ${key}`, onclick: () => set({ key }) }, label)));
  }
  if (t === "use") field.push(h("select", { onchange: (e) => set({ use: e.target.value }) },
    Object.entries(macros).map(([id, m]) => h("option", { value: id, selected: id === o.use }, m.name || id))));
  if (t === "media") field.push(h("select", { onchange: (e) => set({ media: e.target.value }) }, MEDIA.map((m) => h("option", { value: m, selected: m === o.media }, m))));
  if (t === "mouse") field.push(h("select", { onchange: (e) => set({ mouse: e.target.value }) }, ["left", "right", "middle"].map((m) => h("option", { value: m, selected: m === o.mouse }, m))));
  if (t === "text") field.push(h("input", { value: o.text, onchange: (e) => set({ text: e.target.value }) }));
  if (t === "layer" || t === "toggle") field.push(h("select", { onchange: (e) => set({ [t]: e.target.value }) }, layers.map((l) => h("option", { value: l, selected: l === o[t] }, l))));
  if (t === "cycle") field.push(...layers.map((l) => h("label", { class: "check" }, h("input", { type: "checkbox", checked: o.cycle.includes(l),
    onchange: (e) => set({ cycle: layers.filter((x) => (x === l ? e.target.checked : o.cycle.includes(x))) }) }), l)));
  return h("div", { class: "row wrap" }, sel, ...field);
}
