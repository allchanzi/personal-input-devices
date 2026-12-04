// Sofle OLED (left half, 32×128 portrait): sections and their order, rotation, inversion,
// sleep, custom text and image, with an approximate pixel preview.
import { api, h, toast, guarded, dirty, fill } from "./app.js";

const W = 32, H = 128, S = 4; // preview scale
const SECTIONS = {
  profiles: { name: "Bluetooth profiles", hint: "dots: connected / paired / empty, bar = active; “USB” on USB" },
  separator: { name: "Separator line" },
  layer: { name: "Layer name", hint: "display-name from the keymap" },
  mods: { name: "Held modifiers", hint: "S C A G" },
  batteries: { name: "Batteries (left + right)", hint: "3 bars, bolt while USB powered" },
  locks: { name: "Caps / Num / Scroll lock", hint: "a lit box per active lock" },
  text: { name: "Custom text", hint: "up to 4 lines of 8 characters" },
  image: { name: "Custom image", hint: "32 px wide pixel art" },
};
const IDLE = [[15000, "15 s"], [30000, "30 s"], [60000, "1 min"], [120000, "2 min"], [300000, "5 min"], [600000, "10 min"], [1800000, "30 min"], [null, "never"]];

function heightOf(d, w) {
  return { profiles: 12, layer: 12, mods: 12, separator: 5, batteries: 26 }[w]
    ?? (w === "locks" ? 14 * d.lock_rows : w === "text" ? 12 * Math.max(1, d.text.length) : w === "image" ? Math.max(1, d.image.length) : 0);
}

export async function mount(root) {
  let res = await api("/sofle/display");
  let d = res.display;
  let saved = JSON.stringify(d);
  const sample = { layer: res.layers[0] ?? "BASE", usb: false, caps: true, num: false, shift: true };

  const saveBtn = h("button", { class: "primary", disabled: true, onclick: save }, "Save");
  const discardBtn = h("button", { disabled: true, onclick: discard }, "Discard");
  const unsaved = h("span", { class: "unsaved hidden" }, "● unsaved changes");
  const listCard = h("div", { class: "card" });
  const optsCard = h("div", { class: "card" });
  const extraCard = h("div");
  const canvas = h("canvas", { width: W * S, height: H * S, class: "oled" });
  const meter = h("div", { class: "meter" });
  const sampleBox = h("div");

  const setDirty = () => {
    dirty.value = JSON.stringify(d) !== saved;
    saveBtn.disabled = discardBtn.disabled = !dirty.value;
    unsaved.classList.toggle("hidden", !dirty.value);
  };
  const changed = () => { setDirty(); render(); };

  root.append(
    h("div", { class: "row pagehead" }, h("h1", {}, "Sofle display"), h("span", { class: "spacer" }), unsaved, discardBtn, saveBtn),
    h("p", { class: "hint" }, "The OLED on the left half. Saving writes the settings into the firmware config; it reaches the keyboard after ",
      h("a", { href: "#/firmware" }, "Build & flash"), " (commit & push, then flash the left half)."),
    h("div", { class: "layout" },
      h("div", {}, listCard, optsCard, extraCard),
      h("div", { class: "sticky" }, h("div", { class: "card" }, h("h2", {}, "Preview"), h("div", { class: "oled-wrap" }, canvas), meter,
        h("p", { class: "hint" }, "Approximate: fonts on the keyboard differ slightly."), sampleBox))));

  // ---------- sections ----------
  function renderList() {
    const used = new Set(d.layout);
    fill(listCard, 
      h("h2", {}, "Sections (top to bottom)"),
      ...d.layout.map((w, i) => h("div", { class: "mrow" },
        h("b", {}, SECTIONS[w]?.name ?? w), h("span", { class: "steps" }, SECTIONS[w]?.hint ?? ""),
        h("span", { class: "spacer" }), h("span", { class: "muted" }, `${heightOf(d, w)} px`),
        h("button", { class: "ghost", disabled: i === 0, onclick: () => { [d.layout[i - 1], d.layout[i]] = [d.layout[i], d.layout[i - 1]]; changed(); } }, "↑"),
        h("button", { class: "ghost", disabled: i === d.layout.length - 1, onclick: () => { [d.layout[i + 1], d.layout[i]] = [d.layout[i], d.layout[i + 1]]; changed(); } }, "↓"),
        h("button", { class: "ghost", onclick: () => { d.layout.splice(i, 1); changed(); } }, "✕"))),
      h("div", { class: "row", style: { marginTop: "10px" } },
        h("select", { onchange: (e) => {
          const w = e.target.value;
          if (!w) return;
          d.layout.push(w);
          if (w === "text" && !d.text.length) d.text = ["SOFLE"];
          if (w === "image" && !d.image.length) d.image = Array(16).fill("0".repeat(32));
          changed();
        } }, h("option", { value: "" }, "+ Add section…"),
        Object.entries(SECTIONS).filter(([k]) => !((k === "text" || k === "image") && used.has(k)))
          .map(([k, v]) => h("option", { value: k }, v.name)))));
  }

  // ---------- options ----------
  function renderOpts() {
    fill(optsCard, 
      h("h2", {}, "Options"),
      h("div", { class: "grid3" },
        h("div", {},
          h("label", { class: "check" }, h("input", { type: "checkbox", checked: d.rotate180, onchange: (e) => { d.rotate180 = e.target.checked; changed(); } }), "Rotate 180°"),
          h("label", { class: "check" }, h("input", { type: "checkbox", checked: d.invert, onchange: (e) => { d.invert = e.target.checked; changed(); } }), "Invert (light background)")),
        h("label", { class: "field" }, "Turn off after", h("select", { onchange: (e) => { d.idle_ms = e.target.value === "" ? null : Number(e.target.value); changed(); } },
          IDLE.map(([v, n]) => h("option", { value: v ?? "", selected: v === d.idle_ms }, n)))),
        d.layout.includes("locks") ? h("label", { class: "field" }, "Lock rows (how many locks fit)", h("select", { onchange: (e) => { d.lock_rows = Number(e.target.value); changed(); } },
          [1, 2, 3].map((n) => h("option", { value: n, selected: n === d.lock_rows }, n)))) : h("div")),
      h("p", { class: "hint" }, "“Turn off after” is ZMK’s idle time: the keyboard also goes idle then (lower power, it wakes on a key press)."));
  }

  // ---------- text / image ----------
  function renderExtra() {
    const parts = [];
    if (d.layout.includes("text")) {
      parts.push(h("div", { class: "card" }, h("h2", {}, "Custom text"),
        ...d.text.map((l, i) => h("div", { class: "row", style: { marginBottom: "6px" } },
          h("input", { class: "mono", value: l, maxlength: 8, style: { flex: 1 }, oninput: (e) => {
            const v = e.target.value.replace(/[^\x20-\x7e]|["\\]/g, "").slice(0, 8);
            d.text[i] = v; setDirty(); draw(); renderMeter();
          } }),
          h("button", { class: "ghost", disabled: d.text.length === 1, onclick: () => { d.text.splice(i, 1); changed(); } }, "✕"))),
        d.text.length < 4 ? h("button", { onclick: () => { d.text.push(""); changed(); } }, "+ Line") : null));
    }
    if (d.layout.includes("image")) {
      const grid = h("canvas", { width: W * 10, height: d.image.length * 10, class: "pixgrid" });
      const paintGrid = () => {
        const g = grid.getContext("2d");
        g.fillStyle = "#11111b"; g.fillRect(0, 0, grid.width, grid.height);
        d.image.forEach((row, y) => [...row].forEach((b, x) => {
          g.fillStyle = b === "1" ? "#b4befe" : "#313244";
          g.fillRect(x * 10 + 1, y * 10 + 1, 9, 9);
        }));
      };
      let painting = null;
      const at = (e) => { const r = grid.getBoundingClientRect(); return [Math.floor((e.clientX - r.left) / (r.width / W)), Math.floor((e.clientY - r.top) / (r.height / d.image.length))]; };
      const setPx = (x, y, v) => {
        if (x < 0 || x >= W || y < 0 || y >= d.image.length) return;
        const r = [...d.image[y]]; r[x] = v; d.image[y] = r.join("");
        paintGrid(); draw(); setDirty();
      };
      grid.addEventListener("pointerdown", (e) => { const [x, y] = at(e); painting = d.image[y]?.[x] === "1" ? "0" : "1"; setPx(x, y, painting); grid.setPointerCapture(e.pointerId); });
      grid.addEventListener("pointermove", (e) => { if (painting) { const [x, y] = at(e); setPx(x, y, painting); } });
      grid.addEventListener("pointerup", () => { painting = null; });
      const resize = (n) => { d.image = Array.from({ length: n }, (_, i) => d.image[i] ?? "0".repeat(32)); changed(); };
      parts.push(h("div", { class: "card" },
        h("div", { class: "row" }, h("h2", { style: { margin: 0 } }, "Custom image"), h("span", { class: "spacer" }),
          h("label", { class: "row" }, "Height", h("select", { onchange: (e) => resize(Number(e.target.value)) },
            [8, 12, 16, 20, 24, 32, 40, 48, 64].map((n) => h("option", { value: n, selected: n === d.image.length }, `${n} px`)))),
          h("button", { class: "ghost", onclick: () => { d.image = d.image.map((r) => [...r].map((b) => (b === "1" ? "0" : "1")).join("")); changed(); } }, "Invert"),
          h("button", { class: "ghost", onclick: () => { d.image = d.image.map(() => "0".repeat(32)); changed(); } }, "Clear"),
          h("label", { class: "button ghost" }, "Import PNG…", h("input", { type: "file", accept: "image/*", class: "hidden", onchange: (e) => importImage(e.target.files[0]) }))),
        h("p", { class: "hint" }, "Click or drag to draw; lit pixels are light blue."), grid));
      queueMicrotask(paintGrid);
    }
    fill(extraCard, ...parts);
  }

  /** Scales an image to 32 px wide and thresholds it. */
  function importImage(file) {
    if (!file) return;
    const img = new Image();
    img.onload = () => {
      const hgt = Math.min(64, Math.max(1, Math.round((img.height / img.width) * W)));
      const c = document.createElement("canvas"); c.width = W; c.height = hgt;
      const g = c.getContext("2d"); g.fillStyle = "#fff"; g.fillRect(0, 0, W, hgt); g.drawImage(img, 0, 0, W, hgt);
      const px = g.getImageData(0, 0, W, hgt).data;
      d.image = Array.from({ length: hgt }, (_, y) => Array.from({ length: W }, (_, x) => {
        const i = (y * W + x) * 4; return (px[i] + px[i + 1] + px[i + 2]) / 3 < 128 ? "1" : "0";
      }).join(""));
      URL.revokeObjectURL(img.src);
      changed();
    };
    img.src = URL.createObjectURL(file);
  }

  // ---------- preview ----------
  function draw() {
    const g = canvas.getContext("2d");
    const fg = d.invert ? "#11111b" : "#b4befe", bg = d.invert ? "#b4befe" : "#11111b";
    g.save();
    g.fillStyle = bg; g.fillRect(0, 0, canvas.width, canvas.height);
    g.scale(S, S);
    if (d.rotate180) { g.translate(W, H); g.rotate(Math.PI); }
    const box = (x, y, w, hh, fill = true) => { g.fillStyle = fg; if (fill) g.fillRect(x, y, w, hh); else { g.strokeStyle = fg; g.lineWidth = 1; g.strokeRect(x + 0.5, y + 0.5, w - 1, hh - 1); } };
    const text = (t, y, x = 0, w = W, color = fg) => { g.fillStyle = color; g.font = "bold 9px -apple-system, sans-serif"; g.textAlign = "center"; g.textBaseline = "top"; g.fillText(t, x + w / 2, y + 1, w); };
    let y = 0;
    for (const w of d.layout) {
      if (y >= H) break;
      if (w === "profiles") {
        if (sample.usb) text("USB", y);
        else for (let i = 0; i < 5; i++) {
          const x = 1 + i * 6;
          if (i === 0) { g.fillStyle = fg; g.beginPath(); g.arc(x + 2.5, y + 3.5, 2.5, 0, 7); g.fill(); }
          else if (i === 1) { g.strokeStyle = fg; g.lineWidth = 1; g.beginPath(); g.arc(x + 2.5, y + 3.5, 2, 0, 7); g.stroke(); }
          else box(x + 2, y + 3, 1, 1);
          if (i === 0) box(x, y + 8, 5, 1);
        }
      } else if (w === "separator") box(2, y + 2, W - 4, 1);
      else if (w === "layer") text(sample.layer, y);
      else if (w === "mods") { if (sample.shift) text("S", y, 0, 8); }
      else if (w === "batteries") {
        [[2, 3], [18, 2]].forEach(([x, bars]) => {
          box(x + 4, y + 1, 4, 2); box(x, y + 3, 12, 22, false);
          for (let i = 0; i < bars; i++) box(x + 2, y + 18 - i * 6, 8, 4);
        });
      } else if (w === "locks") {
        const lit = [sample.caps && "CAPS", sample.num && "NUM"].filter(Boolean).slice(0, d.lock_rows);
        lit.forEach((l, i) => { box(2, y + i * 14, W - 4, 12); text(l, y + i * 14, 2, W - 4, bg); });
      } else if (w === "text") d.text.forEach((l, i) => text(l, y + i * 12));
      else if (w === "image") d.image.forEach((row, r) => [...row].forEach((b, x) => { if (b === "1") box(x, y + r, 1, 1); }));
      y += heightOf(d, w);
    }
    g.restore();
  }

  function renderMeter() {
    const used = d.layout.reduce((a, w) => a + heightOf(d, w), 0);
    fill(meter, h("div", { class: "bar" }, h("div", { style: { width: `${Math.min(100, (used / H) * 100)}%`, background: used > H ? "var(--err)" : "var(--accent)" } })),
      h("span", { class: used > H ? "err" : "muted" }, `${used} / ${H} px used${used > H ? " — too tall, remove something" : ""}`));
    saveBtn.disabled = !dirty.value || used > H;
  }

  function renderSample() {
    const chk = (k, label) => h("label", { class: "check" }, h("input", { type: "checkbox", checked: sample[k], onchange: (e) => { sample[k] = e.target.checked; draw(); } }), label);
    fill(sampleBox, h("h3", {}, "Preview state"),
      h("label", { class: "field" }, "Layer", h("select", { onchange: (e) => { sample.layer = e.target.value; draw(); } },
        res.layers.map((n) => h("option", { value: n, selected: n === sample.layer }, n)))),
      h("div", { class: "row wrap" }, chk("usb", "USB output"), chk("shift", "Shift held"), chk("caps", "Caps Lock"), chk("num", "Num Lock")));
  }

  // ---------- save ----------
  async function save() {
    const r = await guarded(() => api("/sofle/display", { method: "PUT", body: d }));
    if (!r) return;
    toast("Saved — commit & push it on Build & flash, then flash the left half", "ok");
    await reload();
  }
  async function discard() { await reload(); }
  async function reload() {
    res = await api("/sofle/display");
    d = res.display; saved = JSON.stringify(d);
    setDirty(); render();
  }

  function render() { renderList(); renderOpts(); renderExtra(); draw(); renderMeter(); }
  render(); renderSample();
}
