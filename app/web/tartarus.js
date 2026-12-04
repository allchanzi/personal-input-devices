// Razer Tartarus Pro, in three sections: Global (driver, keys, lighting), Layer (name, colour,
// key colours) and Key (what the selected input does, its colour). Live analog view on the board.
import { api, h, toast, guarded, watchJob, dirty, fill } from "./app.js";
import { shortcutEditor } from "./shortcut.js";

const U = 64;
// Physical layout (units). Keys 01–19 in four rows, key 20 + thumb + D-pad in the thumb cluster.
const POS = {};
for (let i = 0; i < 19; i++) {
  const r = Math.floor(i / 5), c = i % 5;
  POS[String(i + 1).padStart(2, "0")] = { x: c, y: r + (c === 4 ? 0.15 : 0) };
}
Object.assign(POS, {
  "20": { x: 4.3, y: 3.7, w: 1.5 },
  wheel_up: { x: 5.35, y: 0.05, w: 0.8, h: 0.6, small: true },
  wheel_click: { x: 5.35, y: 0.7, w: 0.8, h: 0.6, small: true },
  wheel_down: { x: 5.35, y: 1.35, w: 0.8, h: 0.6, small: true },
  thumb: { x: 6.0, y: 2.6, w: 1.1 },
  up: { x: 6.55, y: 3.75, w: 0.7, h: 0.7, small: true },
  left: { x: 5.85, y: 4.45, w: 0.7, h: 0.7, small: true },
  right: { x: 7.25, y: 4.45, w: 0.7, h: 0.7, small: true },
  down: { x: 6.55, y: 5.15, w: 0.7, h: 0.7, small: true },
});
const NAMES = { thumb: "Thumb", up: "D-pad ↑", down: "D-pad ↓", left: "D-pad ←", right: "D-pad →", wheel_up: "Wheel ↑", wheel_down: "Wheel ↓", wheel_click: "Wheel click" };
const inputName = (i) => NAMES[i] ?? `Key ${i}`;
const isAnalog = (i) => /^\d\d$/.test(i);

const TYPES = [
  ["inherit", "Inherit from lower layer"], ["none", "Nothing"], ["key", "Key / shortcut"], ["text", "Type text"],
  ["use", "Library macro"], ["macro", "Macro (only here)"], ["media", "Media key"], ["mouse", "Mouse button"], ["scroll", "Scroll"],
  ["layer", "Layer while held"], ["toggle", "Toggle layer"], ["cycle", "Cycle layers"], ["shell", "Shell command"], ["ha", "Home Assistant only"],
];
const PRIMARY = ["use", "cycle", "layer", "toggle", "macro", "text", "media", "mouse", "scroll", "shell", "key"];
const EXTRA = ["ha", "analog_ha", "repeat", "actuation", "release"];

function primaryOf(a) {
  if (a === undefined) return "inherit";
  if (typeof a === "string") return "key";
  for (const p of PRIMARY) if (a[p] !== undefined) return p;
  return a.ha !== undefined || a.analog_ha !== undefined ? "ha" : "none";
}
const obj = (a) => (typeof a === "string" ? { key: a } : { ...(a || {}) });
/** Shortest form: a bare key string when nothing else is set. */
function compact(a) {
  const keys = Object.keys(a).filter((k) => a[k] !== undefined && a[k] !== "");
  const out = Object.fromEntries(keys.map((k) => [k, a[k]]));
  return keys.length === 1 && keys[0] === "key" ? out.key : out;
}

function actionLabel(a) {
  const p = primaryOf(a);
  const o = obj(a);
  switch (p) {
    case "key": return o.key;
    case "text": return `“${o.text}”`;
    case "use": return `★ ${macroNames[o.use] ?? o.use}`;
    case "macro": return `macro (${o.macro.length})`;
    case "media": return o.media.replace("_", " ");
    case "mouse": return `${o.mouse} click`;
    case "scroll": return `scroll ${o.scroll > 0 ? "+" : ""}${o.scroll}`;
    case "layer": return `▼ ${o.layer}`;
    case "toggle": return `⇄ ${o.toggle}`;
    case "cycle": return `⟳ ${o.cycle.join(" → ")}`;
    case "shell": return "shell";
    case "ha": return o.ha ? `HA ${o.ha}` : `HA ${o.analog_ha} %`;
    default: return "";
  }
}

// Macro steps <-> text: one step per line, e.g. "key cmd+c", "delay 50", "text hi".
const macroToText = (m) => (m || []).map((s) => {
  const o = obj(s);
  const k = Object.keys(o)[0];
  return k ? `${k} ${o[k]}` : "";
}).join("\n");
function textToMacro(t) {
  return t.split("\n").map((l) => l.trim()).filter(Boolean).map((l) => {
    const [k, ...rest] = l.split(" ");
    const v = rest.join(" ");
    if (k === "delay" || k === "scroll") return { [k]: Number(v) };
    return { [k]: v };
  });
}

let macroNames = {};

export async function mount(root) {
  let meta = null;
  try { meta = await api("/tartarus/meta"); } catch (e) { toast(e.message, "err"); }
  let macros = {};
  try { macros = (await api("/macros")).macros; } catch (e) { toast(e.message, "err"); }
  macroNames = Object.fromEntries(Object.entries(macros).map(([id, m]) => [id, m.name || id]));
  let cfg = await api("/tartarus/config");
  let saved = JSON.stringify(cfg);
  let layer = cfg.base_layer || "base";
  let sel = "01";
  let live = { depth: Array(20).fill(0), held: [], layer: null };

  // Lighting edits show on the keypad right away (preview); saving makes them permanent.
  const lightSig = (c) => JSON.stringify([c.lighting, Object.entries(c.layers || {}).map(([n, l]) => [n, l.color, l.key_colors])]);
  let previewing = false, previewTimer = null;
  const schedulePreview = () => {
    clearTimeout(previewTimer);
    previewTimer = setTimeout(() => {
      const body = previewing ? { config: cfg, layer } : {};
      api("/tartarus/preview", { method: "POST", body }).catch(() => {});
    }, 80);
  };
  const setDirty = () => {
    const lightChanged = lightSig(cfg) !== lightSig(JSON.parse(saved));
    if (lightChanged || previewing) { previewing = lightChanged; schedulePreview(); }
    dirty.value = JSON.stringify(cfg) !== saved;
    saveBtn.disabled = discardBtn.disabled = !dirty.value;
    unsaved.classList.toggle("hidden", !dirty.value);
  };
  const base = () => cfg.base_layer || "base";
  const layerNames = () => Object.keys(cfg.layers || {});
  const stack = (l) => (l === base() ? [l] : [l, base()]);
  const effective = (l, input) => {
    for (const n of stack(l)) { const a = cfg.layers[n]?.keys?.[input]; if (a !== undefined) return { a, from: n }; }
    return { a: undefined, from: null };
  };

  /** Backlight colour of a key while `l` is active: key colours stack base → layer, then layer colour. */
  const keyColor = (l, input) => {
    if (!isAnalog(input)) return null;
    const own = cfg.layers[l]?.key_colors?.[input];
    if (own) return { color: own, own: true };
    const fromBase = cfg.layers[base()]?.key_colors?.[input];
    if (fromBase) return { color: fromBase };
    return { color: cfg.layers[l]?.color || (cfg.lighting?.effect === "spectrum" ? "conic-gradient(red, yellow, lime, cyan, blue, magenta, red)" : cfg.lighting?.color || "#00ff66") };
  };
  const setKeyColor = (input, c) => {
    const L = cfg.layers[layer];
    if (c) (L.key_colors ||= {})[input] = c;
    else if (L.key_colors) { delete L.key_colors[input]; if (!Object.keys(L.key_colors).length) delete L.key_colors; }
    setDirty(); renderAll();
  };

  // ---------- layout ----------
  const saveBtn = h("button", { class: "primary", disabled: true, onclick: save }, "Save & reload");
  const discardBtn = h("button", { disabled: true, onclick: discard }, "Discard");
  const unsaved = h("span", { class: "unsaved hidden" }, "● unsaved changes");
  const liveBadge = h("span", { class: "badge" }, "live: off");
  const tabs = h("div", { class: "tabs" });
  const board = h("div", { class: "board", style: { width: `${8.1 * U}px`, height: `${6 * U}px` } });
  const inspector = h("div", { class: "card section" });
  const layerPanel = h("div", { class: "card section" });
  const statusCard = h("div");
  const settingsCard = h("div", { class: "card section" });

  root.append(
    h("div", { class: "row pagehead" }, h("h1", {}, "Razer Tartarus Pro"), liveBadge,
      h("span", { class: "spacer" }), unsaved, discardBtn, saveBtn),
    settingsCard,
    h("div", { class: "layout" },
      h("div", {},
        h("div", { class: "card" },
          h("p", { class: "hint" }, "Pick a layer, then click an input. Fills show how deep each analog key is pressed, live; the strip under a key is its colour."),
          tabs, board)),
      h("div", { class: "sticky" }, layerPanel, inspector)));

  // ---------- board ----------
  const keyEls = {};
  function renderBoard() {
    fill(board);
    for (const input of Object.keys(POS)) {
      const p = POS[input];
      const { a, from } = effective(layer, input);
      const inherited = from && from !== layer;
      const fill = h("div", { class: "fill" });
      const kc = keyColor(layer, input);
      const el = h("div", {
        class: `key ${sel === input ? "sel" : ""} ${a === undefined ? "dim" : ""} ${inherited ? "inherited" : ""}`,
        style: { left: `${p.x * U}px`, top: `${p.y * U}px`, width: `${(p.w ?? 0.92) * U}px`, height: `${(p.h ?? 0.92) * U}px` },
        title: inputName(input), onclick: () => { sel = input; renderAll(); },
      }, fill, p.small ? null : h("span", { class: "num" }, isAnalog(input) ? input : ""),
        h("span", { class: "main", style: p.small ? { fontSize: "11px" } : {} }, a === undefined ? (p.small ? NAMES[input].split(" ").pop() : "") : actionLabel(a)),
        kc ? h("span", { class: `led ${kc.own ? "own" : ""}`, style: { background: kc.color } }) : null);
      keyEls[input] = { el, fill };
      board.append(el);
    }
    paintLive();
  }

  function paintLive() {
    for (const [input, { el, fill }] of Object.entries(keyEls)) {
      const d = isAnalog(input) ? live.depth[+input - 1] || 0 : live.held.includes(input) ? 255 : 0;
      fill.style.height = `${(d / 255) * 100}%`;
      el.classList.toggle("held", live.held.includes(input));
    }
  }

  function renderTabs() {
    fill(tabs, 
      ...layerNames().map((n) => h("div", { class: `tab ${n === layer ? "active" : ""}`, onclick: () => { layer = n; renderAll(); if (previewing) schedulePreview(); } },
        h("span", { class: "swatch", style: { background: cfg.layers[n].color || "transparent", border: cfg.layers[n].color ? "" : "1px solid var(--line)" } }),
        n, n === base() ? h("span", { class: "idx" }, "base") : null, live.layer === n ? h("span", { class: "badge ok" }, "active") : null)),
      h("button", { class: "ghost", onclick: addLayer }, "+ Add layer"));
  }

  // ---------- inspector ----------
  function setAction(a) {
    const keys = (cfg.layers[layer].keys ||= {});
    if (a === undefined) delete keys[sel]; else keys[sel] = a;
    setDirty(); renderAll();
  }

  function renderInspector() {
    const current = cfg.layers[layer]?.keys?.[sel];
    const p = primaryOf(current);
    const o = obj(current);
    const update = (patch) => setAction(compact({ ...o, ...patch }));
    const others = layerNames().filter((n) => n !== layer);

    const typeSel = h("select", { onchange: (e) => {
      const t = e.target.value;
      const extras = Object.fromEntries(EXTRA.filter((k) => o[k] !== undefined).map((k) => [k, o[k]]));
      const defaults = { key: { key: "space" }, text: { text: "" }, macro: { macro: [{ key: "cmd+c" }] }, media: { media: "play" },
        mouse: { mouse: "left" }, scroll: { scroll: 1 }, layer: { layer: others[0] ?? base() }, toggle: { toggle: others[0] ?? base() },
        shell: { shell: "" }, use: { use: Object.keys(macros)[0] ?? "" }, cycle: { cycle: [base(), ...others.filter((n) => n !== base())] }, ha: { ha: `${layer}_${sel}` }, none: {} };
      if (t === "inherit") return setAction(layer === base() ? undefined : undefined);
      setAction(compact({ ...defaults[t], ...extras }));
    } }, TYPES.filter(([t]) => t !== "inherit" || layer !== base()).map(([t, n]) => h("option", { value: t, selected: t === p }, n)));

    const fields = [];
    if (p === "key") {
      fields.push(h("div", { class: "field" }, "Key / shortcut", shortcutEditor(o.key, (v) => update({ key: v }))));
    }
    if (p === "text") fields.push(h("label", { class: "field" }, "Text", h("input", { value: o.text, onchange: (e) => update({ text: e.target.value }) })));
    if (p === "macro") fields.push(h("label", { class: "field" }, "Steps (one per line: key cmd+c · text hello · delay 50 · media play · shell …)",
      h("textarea", { rows: 5, class: "mono", onchange: (e) => update({ macro: textToMacro(e.target.value) }) }, macroToText(o.macro))));
    if (p === "media") fields.push(h("label", { class: "field" }, "Media key", h("select", { onchange: (e) => update({ media: e.target.value }) },
      (meta?.media ?? []).map((m) => h("option", { value: m, selected: m === o.media }, m)))));
    if (p === "mouse") fields.push(h("label", { class: "field" }, "Button", h("select", { onchange: (e) => update({ mouse: e.target.value }) },
      ["left", "right", "middle"].map((m) => h("option", { value: m, selected: m === o.mouse }, m)))));
    if (p === "scroll") fields.push(h("label", { class: "field" }, "Lines (+ = up)", h("input", { type: "number", value: o.scroll, onchange: (e) => update({ scroll: Number(e.target.value) }) })));
    if (p === "layer" || p === "toggle") fields.push(h("label", { class: "field" }, "Layer", h("select", { onchange: (e) => update({ [p]: e.target.value }) },
      layerNames().map((n) => h("option", { value: n, selected: n === o[p] }, n)))));
    if (p === "cycle") fields.push(h("div", { class: "field" }, h("span", { class: "muted" }, "Layers in the cycle (in this order; each press moves to the next)"),
      layerNames().map((n) => h("label", { class: "check" }, h("input", { type: "checkbox", checked: (o.cycle || []).includes(n),
        onchange: (e) => update({ cycle: layerNames().filter((x) => (x === n ? e.target.checked : (o.cycle || []).includes(x))) }) }), n))));
    if (p === "use") fields.push(h("label", { class: "field" }, "Macro",
      Object.keys(macros).length
        ? h("select", { onchange: (e) => update({ use: e.target.value }) },
          Object.entries(macros).map(([id, m]) => h("option", { value: id, selected: id === o.use }, `${m.name || id}  —  ${m.steps.map((x) => Object.values(x)[0]).join(", ")}`)))
        : h("p", { class: "hint" }, "The library is empty.")),
      h("a", { href: "#/macros", class: "hint" }, "Edit the macro library →"));
    if (p === "shell") fields.push(h("label", { class: "field" }, "Command (/bin/sh -c)", h("input", { class: "mono", value: o.shell, onchange: (e) => update({ shell: e.target.value }) })));

    const extras = [];
    if (p !== "inherit") {
      extras.push(h("h3", {}, "Behaviour"));
      if (isAnalog(sel)) {
        const dev = cfg.device || {};
        const slider = (key, label, def) => h("label", { class: "field" }, `${label}: ${Math.round((o[key] ?? def) * 100)}%${o[key] === undefined ? " (default)" : ""}`,
          h("div", { class: "row" },
            h("input", { type: "range", min: 5, max: 100, value: Math.round((o[key] ?? def) * 100), style: { flex: 1 },
              onchange: (e) => update({ [key]: Number(e.target.value) / 100 }) }),
            o[key] !== undefined ? h("button", { class: "ghost", onclick: () => update({ [key]: undefined }) }, "reset") : null));
        extras.push(slider("actuation", "Actuation point", dev.actuation ?? 0.4));
        extras.push(slider("release", "Release point", dev.release ?? 0.3));
      }
      const rep = o.repeat;
      extras.push(h("label", { class: "check" }, h("input", { type: "checkbox", checked: rep !== undefined,
        onchange: (e) => update({ repeat: e.target.checked ? { min_hz: 2, max_hz: 20 } : undefined }) }),
      isAnalog(sel) ? "Repeat while held (deeper = faster)" : "Repeat while held"));
      if (rep && typeof rep === "object") {
        extras.push(h("div", { class: "row" },
          "min", h("input", { type: "number", value: rep.min_hz ?? 2, style: { width: "70px" }, onchange: (e) => update({ repeat: { ...rep, min_hz: Number(e.target.value) } }) }),
          "max", h("input", { type: "number", value: rep.max_hz ?? 20, style: { width: "70px" }, onchange: (e) => update({ repeat: { ...rep, max_hz: Number(e.target.value) } }) }), "Hz"));
      }
    }

    const colour = [];
    if (isAnalog(sel)) {
      const own = cfg.layers[layer]?.key_colors?.[sel];
      const kc = keyColor(layer, sel);
      colour.push(h("h3", {}, "Colour"),
        h("div", { class: "row" },
          h("label", { class: "check" }, h("input", { type: "checkbox", checked: !!own,
            onchange: (e) => setKeyColor(sel, e.target.checked ? (kc.color.startsWith("#") ? kc.color : "#ffffff") : undefined) }),
          "Own colour on this layer"),
          own ? h("input", { type: "color", value: own, oninput: (e) => { cfg.layers[layer].key_colors[sel] = e.target.value; setDirty(); renderBoard(); }, onchange: (e) => setKeyColor(sel, e.target.value) }) : null,
          own ? null : h("span", { class: "hint" }, "uses ", h("span", { class: "swatch", style: { background: kc.color } }), kc.color.startsWith("#") ? ` ${kc.color}` : " the effect")));
    }

    const { from } = effective(layer, sel);
    fill(inspector, 
      h("div", { class: "sechead" }, h("span", { class: "secno" }, "3"), h("h2", {}, inputName(sel), h("span", { class: "muted" }, ` on “${layer}”`))),
      p === "inherit" && from ? h("p", { class: "hint" }, `Uses ${actionLabel(effective(layer, sel).a)} from “${from}”.`) : null,
      h("label", { class: "field" }, "Action", typeSel), ...fields, ...colour, ...extras,
      ["thumb", "up", "down", "left", "right"].includes(sel)
        ? h("p", { class: "hint" }, "macOS also receives this input's stock key (Alt / arrows) because it cannot be captured exclusively, so it works best for switching layers.") : null);
  }

  function renderLayerPanel() {
    const L = cfg.layers[layer];
    const kcs = Object.entries(L.key_colors || {}).sort();
    const switchers = [];
    for (const [n, M] of Object.entries(cfg.layers)) for (const [i, a] of Object.entries(M.keys || {})) {
      const o = obj(a);
      if (o.layer === layer || o.toggle === layer || o.cycle?.includes(layer)) switchers.push(`${inputName(i)} (${n}: ${actionLabel(a)})`);
    }
    fill(layerPanel, 
      h("div", { class: "sechead" }, h("span", { class: "secno" }, "2"), h("h2", {}, "Layer"), h("span", { class: "spacer" }),
        layer === base() ? h("span", { class: "badge" }, "base") : null),
      h("label", { class: "field" }, "Name",
        h("input", { class: "mono", value: layer, onchange: (e) => renameLayer(layer, e.target.value.trim()) })),
      layer === base()
        // The base colour is the lighting colour, so breathing keeps working with it.
        ? h("label", { class: "field" }, "Colour", h("div", { class: "row" },
          h("input", { type: "color", value: L.color ?? cfg.lighting?.color ?? "#00ff66", oninput: (e) => {
            (cfg.lighting ||= {}).color = e.target.value; delete L.color; setDirty(); renderBoard();
          }, onchange: () => renderAll() }),
          h("span", { class: "hint" }, cfg.lighting?.effect === "spectrum" ? "not shown with the spectrum effect" : "")))
        : h("div", { class: "row" },
          h("label", { class: "check" }, h("input", { type: "checkbox", checked: !!L.color,
            onchange: (e) => { if (e.target.checked) L.color = "#ff6600"; else delete L.color; setDirty(); renderAll(); } }),
          "Own colour while active"),
          L.color ? h("input", { type: "color", value: L.color, oninput: (e) => { L.color = e.target.value; setDirty(); renderBoard(); }, onchange: () => renderAll() })
            : h("span", { class: "hint" }, "otherwise the base colour")),
      kcs.length ? h("div", { class: "field" }, h("span", { class: "muted" }, "Key colours on this layer"),
        h("div", { class: "row wrap" }, kcs.map(([k, c]) => h("span", { class: "chip", onclick: () => { sel = k; renderAll(); } },
          h("span", { class: "swatch", style: { background: c } }), k)),
          h("button", { class: "ghost", onclick: () => { delete L.key_colors; setDirty(); renderAll(); } }, "clear all"))) : null,
      h("p", { class: "hint" }, switchers.length ? `Switched by: ${switchers.join("; ")}` : layer === base() ? "Always active underneath the other layers." : "Nothing switches to this layer yet — give an input “Layer while held”, “Toggle” or “Cycle”."),
      h("div", { class: "row" },
        layer !== base() ? h("button", { onclick: () => { cfg.base_layer = layer; setDirty(); renderAll(); } }, "Make base") : null,
        layer !== base() ? h("button", { class: "danger", onclick: () => deleteLayer(layer) }, "Delete layer") : null));
  }

  // ---------- layers ----------
  const validName = (n) => /^[a-z][a-z0-9_]{0,23}$/.test(n);
  function addLayer() {
    const n = (prompt("New layer name (lowercase, e.g. media)") || "").trim();
    if (!n) return;
    if (!validName(n) || cfg.layers[n]) { toast("Use a new lowercase name: letters, digits, _", "err"); return; }
    cfg.layers[n] = { keys: {} };
    layer = n; setDirty(); renderAll();
  }
  function forEachAction(fn) {
    for (const L of Object.values(cfg.layers)) for (const [k, a] of Object.entries(L.keys || {})) {
      if (typeof a === "object") L.keys[k] = fn(a) ?? a;
    }
  }
  function renameLayer(old, n) {
    if (!n || n === old) return;
    if (!validName(n) || cfg.layers[n]) { toast("Use a new lowercase name: letters, digits, _", "err"); renderLayerPanel(); return; }
    cfg.layers = Object.fromEntries(Object.entries(cfg.layers).map(([k, v]) => [k === old ? n : k, v]));
    if (base() === old) cfg.base_layer = n;
    forEachAction((a) => ({ ...a, ...(a.layer === old ? { layer: n } : {}), ...(a.toggle === old ? { toggle: n } : {}),
      ...(a.cycle ? { cycle: a.cycle.map((x) => (x === old ? n : x)) } : {}) }));
    layer = n; setDirty(); renderAll();
  }
  function deleteLayer(n) {
    if (!confirm(`Delete layer “${n}”? Inputs that switch to it will do nothing.`)) return;
    delete cfg.layers[n];
    forEachAction((a) => {
      const b = { ...a };
      if (b.layer === n) delete b.layer;
      if (b.toggle === n) delete b.toggle;
      if (b.cycle) { b.cycle = b.cycle.filter((x) => x !== n); if (b.cycle.length < 2) delete b.cycle; }
      return b;
    });
    layer = base(); setDirty(); renderAll();
  }

  // ---------- global ----------
  function renderSettings() {
    const d = (cfg.device ||= {});
    const l = (cfg.lighting ||= {});
    const set = (o, k, v) => { o[k] = v; setDirty(); renderBoard(); renderLayerPanel(); };
    fill(settingsCard, 
      h("div", { class: "sechead" }, h("span", { class: "secno" }, "1"), h("h2", {}, "Global")),
      h("div", { class: "grid3" },
        h("div", {}, h("h3", {}, "Keys"),
          h("label", { class: "check" }, h("input", { type: "checkbox", checked: d.analog !== false, onchange: (e) => set(d, "analog", e.target.checked) }), "Analog mode"),
          h("label", { class: "field" }, "Default actuation / release (0–1)", h("div", { class: "row" },
            h("input", { type: "number", step: 0.05, min: 0.05, max: 1, value: d.actuation ?? 0.4, style: { width: "80px" }, onchange: (e) => set(d, "actuation", Number(e.target.value)) }),
            h("input", { type: "number", step: 0.05, min: 0.05, max: 1, value: d.release ?? 0.3, style: { width: "80px" }, onchange: (e) => set(d, "release", Number(e.target.value)) }))),
          h("label", { class: "field" }, "Key repeat delay (s) / rate (Hz)", h("div", { class: "row" },
            h("input", { type: "number", step: 0.05, value: d.autorepeat_delay ?? 0.4, style: { width: "80px" }, onchange: (e) => set(d, "autorepeat_delay", Number(e.target.value)) }),
            h("input", { type: "number", value: d.autorepeat_rate ?? 30, style: { width: "80px" }, onchange: (e) => set(d, "autorepeat_rate", Number(e.target.value)) })))),
        h("div", {}, h("h3", {}, "Lighting"),
          h("label", { class: "field" }, "Effect", h("select", { onchange: (e) => { set(l, "effect", e.target.value); renderSettings(); } },
            (meta?.effects ?? ["off", "static", "breathing", "spectrum"]).map((x) => h("option", { value: x, selected: x === (l.effect ?? "static") }, x)))),
          h("label", { class: "field" }, "Brightness", h("input", { type: "range", min: 0, max: 255, value: l.brightness ?? 200, oninput: (e) => set(l, "brightness", Number(e.target.value)) })),
          ["wave", "reactive", "ripple", "glow"].includes(l.effect) ? h("label", { class: "field" }, `Speed: ${l.speed ?? 5}`,
            h("input", { type: "range", min: 1, max: 10, value: l.speed ?? 5, onchange: (e) => { set(l, "speed", Number(e.target.value)); renderSettings(); } })) : null,
          ["reactive", "ripple"].includes(l.effect) ? h("label", { class: "field" }, "Flash colour",
            h("input", { type: "color", value: l.reactive_color ?? "#ffffff", oninput: (e) => set(l, "reactive_color", e.target.value) })) : null,
          h("p", { class: "hint" }, { static: "One colour (per layer / key).", breathing: "Fades in and out (in the keypad).", spectrum: "Cycles colours (in the keypad).",
            wave: "A rainbow moving across the keys.", reactive: "Keys flash when pressed, then fade.", ripple: "A ring spreads from each pressed key.",
            glow: "Each key glows brighter the deeper it is pressed.", off: "" }[l.effect ?? "static"] ?? ""),
          h("p", { class: "hint" }, "Colours are set per layer (section 2) and per key (section 3). While a key has its own colour the pad shows static colours, not the effect.")),
        statusCard));
  }

  // ---------- driver ----------
  async function renderStatus() {
    let s;
    try { s = await api("/tartarus/status"); } catch (e) { fill(statusCard, h("h3", {}, "Driver"), h("p", { class: "muted" }, e.message)); return; }
    const post = (path, then) => async () => {
      const r = await guarded(() => api(path, { method: "POST" }));
      if (r?.job) await watchJob(r.job);
      if (r) setTimeout(renderStatus, 1500);
      then?.();
    };
    const badge = !s.service_running ? ["warn", "PersonalInputService not running"]
      : !s.enabled ? ["", "disabled"]
      : s.running ? ["ok", `running · pid ${s.pid}`] : ["err", "not running"];
    fill(statusCard, 
      h("div", { class: "row" }, h("h3", { style: { margin: 0 } }, "Driver"),
        h("span", { class: `badge ${badge[0]}` }, badge[1])),
      h("div", { class: "row", style: { margin: "8px 0" } },
        h("button", { onclick: post("/tartarus/build") }, "Rebuild"),
        s.service_running && s.enabled && s.running ? h("button", { onclick: post("/service/personalinputd/restart") }, "Restart") : null,
        s.service_running ? h("button", { onclick: post(`/service/personalinputd/${s.enabled ? "disable" : "enable"}`) }, s.enabled ? "Disable" : "Enable") : null,
        h("button", { class: "ghost", onclick: renderStatus }, "↻")),
      s.service_running ? null : h("p", { class: "hint" }, "The driver runs under PersonalInputService — install it on the ", h("a", { href: "#/service" }, "Service"), " page."),
      s.enabled || !s.service_running ? null : h("p", { class: "hint" }, "Disabled: the keypad works in its stock mode."),
      h("details", {}, h("summary", { class: "muted" }, "Log"), h("pre", { class: "log" }, s.last_log.join("\n") || "no log yet")));
  }

  // ---------- live ----------
  let es = null, retry = null;
  function connectLive() {
    es = new EventSource("/api/tartarus/live");
    es.onopen = () => { liveBadge.textContent = "live"; liveBadge.className = "badge ok"; };
    es.onmessage = (m) => {
      const prevLayer = live.layer;
      live = JSON.parse(m.data);
      paintLive();
      if (live.layer !== prevLayer) renderTabs();
    };
    es.onerror = () => {
      es.close();
      liveBadge.textContent = "live: driver not running";
      liveBadge.className = "badge";
      retry = setTimeout(connectLive, 3000);
    };
  }

  // ---------- save ----------
  async function save() {
    const r = await guarded(() => api("/tartarus/config", { method: "PUT", body: cfg }));
    if (!r) return;
    toast(r.reloaded ? "Saved and reloaded the driver" : "Saved (the driver is not running; it picks the config up when it starts)", "ok");
    cfg = await api("/tartarus/config");
    saved = JSON.stringify(cfg);
    previewing = false;
    setDirty(); renderAll(); renderSettings(); renderStatus();
  }
  async function discard() {
    if (previewing) { previewing = false; api("/tartarus/preview", { method: "POST", body: {} }).catch(() => {}); }
    cfg = await api("/tartarus/config");
    saved = JSON.stringify(cfg);
    if (!cfg.layers[layer]) layer = base();
    setDirty(); renderAll(); renderSettings();
  }

  function renderAll() { renderTabs(); renderBoard(); renderInspector(); renderLayerPanel(); }

  if (!cfg.layers) cfg.layers = { base: { keys: {} } };
  renderAll(); renderSettings(); renderStatus();
  settingsCard.addEventListener("change", () => setDirty());
  connectLive();
  const iv = setInterval(renderStatus, 15000);
  return () => {
    es?.close(); clearTimeout(retry); clearInterval(iv); clearTimeout(previewTimer);
    if (previewing) api("/tartarus/preview", { method: "POST", body: {} }).catch(() => {});
  };
}
