// Logitech devices (HID++, run by personalinputd): DPI, SmartShift, scroll direction and button
// mapping per device, optionally following the driver's layers (e.g. War Thunder on the Tartarus).
import { api, h, toast, guarded, dirty, fill, refreshNav } from "./app.js";
import { actionEditor as sharedActionEditor } from "./action-editor.js";
import { mouseSvg, BUTTON_NAMES as PICTURE_NAMES } from "./mice.js";

const BUTTON_NAMES = { ...PICTURE_NAMES,
  middle: "Middle click", back: "Back", forward: "Forward", gesture: "Gesture (thumb)", wheel_mode: "Wheel mode (SmartShift)",
  virtual_gesture: "Gesture (virtual)", wheel_left: "Thumb wheel ←", wheel_right: "Thumb wheel →",
};

export async function mount(root, sub = "") {
  let cfg = await api("/logitech/config");
  cfg.devices ||= {};
  let saved = JSON.stringify(cfg);
  const tcfg = await api("/tartarus/config").catch(() => ({ layers: { base: {} }, base_layer: "base" }));
  const layers = Object.keys(tcfg.layers || {});
  const baseLayer = tcfg.base_layer || "base";
  let macros = {};
  try { macros = (await api("/macros")).macros; } catch { /* library optional */ }
  let live = [];
  let selDev = sub || null, selLayer = baseLayer, selBtn = null;

  const saveBtn = h("button", { class: "primary", disabled: true, onclick: save }, "Save & apply");
  const discardBtn = h("button", { disabled: true, onclick: discard }, "Discard");
  const unsaved = h("span", { class: "unsaved hidden" }, "● unsaved changes");
  const liveBadge = h("span", { class: "badge" }, "driver: …");
  const list = h("div", { class: "card" });
  const editor = h("div");
  const setDirty = () => {
    dirty.value = JSON.stringify(cfg) !== saved;
    saveBtn.disabled = discardBtn.disabled = !dirty.value;
    unsaved.classList.toggle("hidden", !dirty.value);
  };
  const changed = () => { setDirty(); render(); };

  root.append(
    h("div", { class: "row pagehead" }, h("h1", {}, sub ? `Logitech · ${sub}` : "Logitech"), liveBadge, h("span", { class: "spacer" }), unsaved, discardBtn, saveBtn),
    h("p", { class: "hint" }, "Runs in the same driver as the Tartarus (no Logi Options+ needed — quit it so the two do not fight over the buttons). Settings you leave on “device default” are not touched."),
    // #/logitech/<name> (sidebar) shows just that device; #/logitech keeps the device list for picking or adding one.
    sub ? editor : h("div", { class: "layout" }, h("div", {}, editor), h("div", { class: "sticky" }, list)));

  const names = () => [...new Set([...live.map((d) => d.name), ...Object.keys(cfg.devices)])].sort();
  const liveOf = (n) => live.find((d) => d.name === n);

  function renderList() {
    fill(list, h("h2", {}, "Devices"),
      ...names().map((n) => {
        const d = liveOf(n);
        return h("div", { class: `mrow ${n === selDev ? "sel" : ""}`, onclick: () => { if (n !== selDev) location.hash = `#/logitech/${encodeURIComponent(n)}`; } },
          h("b", {}, n), h("span", { class: "spacer" }),
          d?.error ? h("span", { class: "badge warn" }, "Bolt needed") : d ? h("span", { class: "badge ok" }, d.battery !== undefined ? `${d.battery} %` : "connected") : h("span", { class: "badge" }, "not connected"),
          cfg.devices[n] ? (cfg.devices[n].sync_layers ? h("span", { class: "badge run" }, "sync") : null) : h("span", { class: "badge" }, "default"));
      }),
      names().length ? null : h("p", { class: "muted" }, "No Logitech device found. Turn one on (Bluetooth or a Bolt receiver)."),
      h("p", { class: "hint" }, "Devices appear here while they are connected; their settings stay when they are off."));
  }

  // ---------- action editor ----------
  const actionEditor = (a, set) => sharedActionEditor(a, set, { macros, layers, baseLayer });

  // ---------- device editor ----------
  function renderEditor() {
    if (!selDev) { fill(editor, h("div", { class: "card" }, h("p", { class: "muted" }, "Select a device."))); return; }
    const d = liveOf(selDev);
    const dc = cfg.devices[selDev];
    if (d?.error) { fill(editor, h("div", { class: "card" }, h("h2", {}, selDev), h("p", {}, d.error))); return; }
    if (!dc) {
      fill(editor, h("div", { class: "card" }, h("h2", {}, selDev),
        h("p", {}, "Not managed: the device works with its own settings."),
        h("button", { class: "primary", onclick: () => { cfg.devices[selDev] = { sync_layers: false }; changed(); } }, "Manage this device")));
      return;
    }
    const inLayer = selLayer !== baseLayer;
    const P = inLayer ? ((dc.layers ||= {})[selLayer] ||= {}) : dc;
    const tidy = () => {
      if (inLayer && dc.layers?.[selLayer] && !Object.keys(dc.layers[selLayer]).length) delete dc.layers[selLayer];
      if (dc.layers && !Object.keys(dc.layers).length) delete dc.layers;
      if (P.buttons && !Object.keys(P.buttons).length) delete P.buttons;
    };
    const setP = (k, v) => { if (v === undefined) delete P[k]; else P[k] = v; tidy(); changed(); };
    const has = (f) => !d || d.features.includes(f);
    const inherit = inLayer ? "from base" : "device default";

    const tri = (k, label) => h("label", { class: "field" }, label, h("select", { onchange: (e) => setP(k, e.target.value === "" ? undefined : e.target.value === "on") },
      h("option", { value: "", selected: P[k] === undefined }, inherit), h("option", { value: "on", selected: P[k] === true }, "on"), h("option", { value: "off", selected: P[k] === false }, "off")));

    const [lo, hi] = d?.dpi_range ?? [200, 8000];
    const dpi = h("div", { class: "field" }, h("span", {}, `Pointer speed (DPI)${P.dpi === undefined ? ` — ${inherit}${!inLayer && d?.dpi ? ` (${d.dpi})` : ""}` : `: ${P.dpi}`}`),
      h("div", { class: "row" },
        h("input", { type: "range", min: lo, max: hi, step: 50, value: P.dpi ?? d?.dpi ?? 1000, style: { flex: 1 }, onchange: (e) => setP("dpi", Number(e.target.value)) }),
        P.dpi !== undefined ? h("button", { class: "ghost", onclick: () => setP("dpi", undefined) }, "reset") : null));

    const ssMode = P.smartshift === undefined ? "" : P.smartshift === 0 ? "free" : P.smartshift === 255 ? "ratchet" : "smart";
    const smart = h("div", { class: "field" }, h("span", {}, "Scroll wheel (SmartShift)"),
      h("div", { class: "row" },
        h("select", { onchange: (e) => setP("smartshift", { "": undefined, free: 0, ratchet: 255, smart: 12 }[e.target.value]) },
          [["", inherit], ["smart", "SmartShift (auto free-spin)"], ["free", "Always free-spin"], ["ratchet", "Always ratchet"]].map(([v, n]) => h("option", { value: v, selected: v === ssMode }, n))),
        ssMode === "smart" ? h("input", { type: "range", min: 1, max: 50, value: P.smartshift, style: { flex: 1 }, title: "lower = switches to free-spin sooner",
          onchange: (e) => setP("smartshift", Number(e.target.value)) }) : null,
        ssMode === "smart" ? h("span", { class: "muted" }, `sensitivity ${P.smartshift}`) : null));

    const controls = (d?.controls ?? Object.keys({ ...dc.buttons, ...Object.values(dc.layers || {}).reduce((a, l) => ({ ...a, ...l.buttons }), {}) })).filter((c) => c !== "virtual_gesture");
    const btnEditor = (c) => {
      const own = P.buttons?.[c];
      const fromBase = inLayer ? dc.buttons?.[c] : undefined;
      return h("div", { class: `step ${c === selBtn ? "selrow" : ""}`, onclick: () => { if (selBtn !== c) { selBtn = c; renderEditor(); } } },
        h("span", { style: { width: "150px" } }, BUTTON_NAMES[c] ?? c,
          own === undefined && fromBase !== undefined ? h("span", { class: "muted" }, " (base)") : null),
        actionEditor(own, (a) => { P.buttons ||= {}; if (a === undefined) delete P.buttons[c]; else P.buttons[c] = a; tidy(); changed(); }));
    };
    const fixed = d?.fixed ?? [];
    const btns = controls.map(btnEditor);
    // Picture: click a button to jump to its row.
    const pic = h("div", { class: "mousepic" });
    pic.innerHTML = mouseSvg(selDev, [...controls, ...fixed], (b) =>
      fixed.includes(b) ? "fixed" : b === selBtn ? "selected" : (P.buttons?.[b] ?? (inLayer ? dc.buttons?.[b] : undefined)) !== undefined ? "mapped" : "");
    pic.addEventListener("click", (e) => {
      const b = e.target.closest("[data-btn]")?.dataset.btn;
      if (!b) return;
      if (fixed.includes(b)) { toast(`${BUTTON_NAMES[b] ?? b} is fixed by the device and cannot be remapped`); return; }
      selBtn = b; renderEditor();
    });

    fill(editor, 
      h("div", { class: "card section" },
        h("div", { class: "row" }, h("h2", { style: { margin: 0 } }, selDev), d ? h("span", { class: "badge ok" }, `${d.via}${d.battery !== undefined ? ` · ${d.battery} %` : ""}`) : h("span", { class: "badge" }, "not connected"),
          h("span", { class: "spacer" }), h("button", { class: "danger", onclick: () => { if (confirm(`Stop managing ${selDev}? Its settings here are removed.`)) { delete cfg.devices[selDev]; changed(); } } }, "Stop managing")),
        h("label", { class: "check", style: { marginTop: "10px" } }, h("input", { type: "checkbox", checked: !!dc.sync_layers,
          onchange: (e) => { dc.sync_layers = e.target.checked; if (!e.target.checked) selLayer = baseLayer; changed(); } }),
        "Sync with layers — layer settings below apply while that layer is active (e.g. switched on the Tartarus)"),
        dc.sync_layers ? h("div", { class: "tabs", style: { marginTop: "10px" } }, layers.map((l) => h("div", { class: `tab ${l === selLayer ? "active" : ""}`, onclick: () => { selLayer = l; render(); } },
          l, l === baseLayer ? h("span", { class: "idx" }, "base") : dc.layers?.[l] ? h("span", { class: "idx" }, "●") : null))) : null),
      h("div", { class: "card" }, h("h2", {}, inLayer ? `Pointer & scroll on “${selLayer}”` : "Pointer & scroll"),
        has("2201") ? dpi : null, has("2110") || has("2111") ? smart : null,
        h("div", { class: "grid3" }, has("2121") ? tri("invert_scroll", "Invert scroll wheel") : null, has("2150") ? tri("invert_thumbwheel", "Invert thumb wheel") : null)),
      controls.length ? h("div", { class: "card" }, h("h2", {}, inLayer ? `Buttons on “${selLayer}”` : "Buttons"),
        h("div", { class: "mousegrid" }, pic,
          h("div", {},
            inLayer ? h("p", { class: "hint" }, "“Stock” here means: use the base mapping.") : h("p", { class: "hint" }, "Stock = the button does what it does without the driver. Click a button on the picture or a row."),
            ...btns,
            fixed.length ? h("p", { class: "hint" }, `${fixed.map((b) => BUTTON_NAMES[b] ?? b).join(" and ")}: fixed by the device (it does not allow remapping them).`) : null))) : null);
  }

  function render() { renderList(); renderEditor(); }

  // ---------- live ----------
  let es = null, retry = null;
  function connect() {
    es = new EventSource("/api/tartarus/live");
    es.onopen = () => { liveBadge.textContent = "driver running"; liveBadge.className = "badge ok"; };
    es.onmessage = (m) => {
      const next = JSON.parse(m.data).logitech ?? [];
      if (JSON.stringify(next.map((d) => [d.name, d.battery, d.dpi])) !== JSON.stringify(live.map((d) => [d.name, d.battery, d.dpi]))) {
        live = next;
        if (!selDev && names().length) selDev = names()[0];
        render();
      }
    };
    es.onerror = () => { es.close(); liveBadge.textContent = "driver not running"; liveBadge.className = "badge"; retry = setTimeout(connect, 3000); };
  }

  async function save() {
    const r = await guarded(() => api("/logitech/config", { method: "PUT", body: cfg }));
    if (!r) return;
    toast(r.reloaded ? "Saved and applied" : "Saved (the driver is not running)", "ok");
    cfg = await api("/logitech/config"); cfg.devices ||= {}; refreshNav();
    saved = JSON.stringify(cfg); setDirty(); render();
  }
  async function discard() { cfg = await api("/logitech/config"); cfg.devices ||= {}; saved = JSON.stringify(cfg); setDirty(); render(); }

  if (!selDev && names().length) selDev = names()[0];
  render();
  connect();
  return () => { es?.close(); clearTimeout(retry); };
}
