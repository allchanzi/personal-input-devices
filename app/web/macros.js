// Shared macro library (macros.yaml): one place for shortcuts and sequences, assigned on the
// Tartarus (Action → Library macro), Logitech mice (button → Library macro) and the Sofle (Behavior → Library macro).
import { api, h, toast, guarded, dirty, fill } from "./app.js";
import { shortcutEditor } from "./shortcut.js";

const KINDS = [
  ["key", "Key / shortcut", "alt+1"],
  ["text", "Type text", "hello"],
  ["delay", "Wait (ms)", "50"],
  ["media", "Media key", "play"],
  ["shell", "Shell command (Tartarus & mice only)", "open -a Safari"],
];
const MEDIA = ["volume_up", "volume_down", "mute", "play", "next", "previous", "brightness_up", "brightness_down"];

export { comboFromEvent } from "./shortcut.js";

export function stepLabel(s) {
  const [k, v] = Object.entries(s)[0] ?? [];
  if (k === "key") return v;
  if (k === "text") return `“${v}”`;
  if (k === "delay") return `${v} ms`;
  return `${k} ${v}`;
}

export async function mount(root) {
  let data = await api("/macros");
  let lib = Object.fromEntries(Object.entries(data.macros).map(([id, m]) => [id, { name: m.name, steps: m.steps }]));
  let saved = JSON.stringify(lib);
  let sel = Object.keys(lib)[0] ?? null;

  const saveBtn = h("button", { class: "primary", disabled: true, onclick: save }, "Save");
  const discardBtn = h("button", { disabled: true, onclick: discard }, "Discard");
  const unsaved = h("span", { class: "unsaved hidden" }, "● unsaved changes");
  const list = h("div", { class: "mlist" });
  const editor = h("div");

  const setDirty = () => {
    dirty.value = JSON.stringify(lib) !== saved;
    saveBtn.disabled = discardBtn.disabled = !dirty.value;
    unsaved.classList.toggle("hidden", !dirty.value);
  };

  root.append(h("div", { class: "layout wide-side" },
    h("div", {}, h("div", { class: "card" },
      h("div", { class: "row" }, h("h2", { style: { margin: 0 } }, "Macro library"), h("span", { class: "spacer" }), unsaved, discardBtn, saveBtn),
      h("p", { class: "hint" }, "Macros are shared by every device. Assign one on the ",
        h("a", { href: "#/tartarus" }, "Tartarus"), " (Action → Library macro), a ",
        h("a", { href: "#/logitech" }, "Logitech mouse"), " (button → Library macro) or the ",
        h("a", { href: "#/sofle" }, "Sofle"), " (Behavior → Library macro, or instantly on this Mac via a Sofle driver key: Sofle → Driver keys). A macro with a single shortcut is held while the key is held."),
      list, h("button", { onclick: addMacro }, "+ New macro"))),
    h("div", {}, h("div", { class: "card sticky" }, editor))));

  function renderList() {
    const ids = Object.keys(lib);
    fill(list, ...(ids.length ? ids : []).map((id) => {
      const m = lib[id];
      const info = data.macros[id];
      return h("div", { class: `mrow ${id === sel ? "sel" : ""}`, onclick: () => { sel = id; render(); } },
        h("b", {}, m.name || id), h("span", { class: "muted mono" }, id),
        h("span", { class: "steps" }, m.steps.map(stepLabel).join(" · ")),
        h("span", { class: "spacer" }),
        info?.used?.length ? h("span", { class: "badge ok", title: info.used.join("\n") }, `used ×${info.used.length}`) : null,
        info && info.sofle ? h("span", { class: "badge warn", title: info.sofle }, "not on Sofle") : null);
    }), ids.length ? null : h("p", { class: "muted" }, "No macros yet."));
  }

  function renderEditor() {
    if (!sel || !lib[sel]) { fill(editor, h("h2", {}, "Macro"), h("p", { class: "muted" }, "Select or create a macro.")); return; }
    const m = lib[sel];
    const info = data.macros[sel];
    const change = () => { setDirty(); renderList(); };

    const stepRow = (s, i) => {
      const [kind, val] = Object.entries(s)[0] ?? ["key", ""];
      const setStep = (k, v) => { m.steps[i] = { [k]: v }; change(); renderEditor(); };
      let input;
      if (kind === "media") {
        input = h("select", { onchange: (e) => setStep("media", e.target.value) }, MEDIA.map((x) => h("option", { value: x, selected: x === val }, x)));
      } else if (kind === "delay") {
        input = h("input", { type: "number", min: 0, max: 10000, value: val, onchange: (e) => setStep("delay", Number(e.target.value)) });
      } else if (kind === "key") {
        input = shortcutEditor(val, (v) => setStep("key", v));
      } else {
        input = h("input", { class: kind === "text" ? "" : "mono", value: val, placeholder: KINDS.find((k) => k[0] === kind)?.[2],
          onchange: (e) => setStep(kind, e.target.value) });
      }
      const move = (d) => { const j = i + d; [m.steps[i], m.steps[j]] = [m.steps[j], m.steps[i]]; change(); renderEditor(); };
      // Two rows: number, kind and ↑ ↓ ✕ on top; the value (shortcut editor, text…) gets the full width below.
      return h("div", { class: "mstep" },
        h("div", { class: "mstep-head" },
          h("span", { class: "idx" }, i + 1),
          h("select", { onchange: (e) => setStep(e.target.value, e.target.value === "delay" ? 50 : e.target.value === "media" ? "play" : "") },
            KINDS.map(([k, n]) => h("option", { value: k, selected: k === kind }, n))),
          h("span", { class: "spacer" }),
          h("button", { class: "ghost", title: "Move up", disabled: i === 0, onclick: () => move(-1) }, "↑"),
          h("button", { class: "ghost", title: "Move down", disabled: i === m.steps.length - 1, onclick: () => move(1) }, "↓"),
          h("button", { class: "ghost", title: "Remove step", disabled: m.steps.length === 1, onclick: () => { m.steps.splice(i, 1); change(); renderEditor(); } }, "✕")),
        h("div", { class: "mstep-body" }, input));
    };

    fill(editor, 
      h("h2", {}, m.name || sel),
      h("label", { class: "field" }, "Name", h("input", { value: m.name ?? "", placeholder: sel,
        onchange: (e) => { const v = e.target.value.trim(); if (v) m.name = v; else delete m.name; change(); renderEditor(); } })),
      h("label", { class: "field" }, "Id (used in config files)", h("div", { class: "row" },
        h("input", { class: "mono", value: sel, disabled: true, style: { flex: 1 } }),
        h("button", { onclick: renameMacro, disabled: !!info?.used?.length, title: info?.used?.length ? "Unassign it first" : "" }, "Rename"))),
      h("h3", {}, "Steps"),
      ...m.steps.map(stepRow),
      h("button", { onclick: () => { m.steps.push({ key: "" }); change(); renderEditor(); } }, "+ Add step"),
      h("h3", {}, "Devices"),
      h("p", {}, h("span", { class: "badge ok" }, "Tartarus ✓"), " ", h("span", { class: "badge ok" }, "Mice ✓"), " ",
        h("span", { class: "badge ok", title: "Driver keys on the Sofle page: runs on this Mac via personalinputd, no flashing" }, "Sofle (driver) ✓"), " ",
        info ? (info.sofle ? h("span", { class: "badge warn", title: info.sofle }, "Sofle ✗") : h("span", { class: "badge ok" }, "Sofle ✓"))
          : h("span", { class: "badge" }, "Sofle: checked on save")),
      info?.sofle ? h("p", { class: "hint" }, info.sofle) : null,
      info?.used?.length ? h("div", {}, h("h3", {}, "Used by"), h("ul", { class: "used" }, info.used.map((u) => h("li", {}, u)))) : null,
      h("div", { class: "row", style: { marginTop: "16px" } },
        h("button", { class: "danger", disabled: !!info?.used?.length, title: info?.used?.length ? "Unassign it first" : "",
          onclick: () => { if (!confirm(`Delete macro “${m.name || sel}”?`)) return; delete lib[sel]; sel = Object.keys(lib)[0] ?? null; setDirty(); render(); } }, "Delete")));
  }

  const validId = (id) => /^[a-z][a-z0-9_]{0,30}$/.test(id);
  const idFrom = (name) => name.toLowerCase().replace(/[^a-z0-9]+/g, "_").replace(/^_+|_+$/g, "").replace(/^(\d)/, "m$1").slice(0, 31);

  function addMacro() {
    const name = (prompt("Macro name (e.g. Alt+1, Copy & paste)") || "").trim();
    if (!name) return;
    let id = idFrom(name) || "macro";
    for (let n = 2; lib[id]; n++) id = `${idFrom(name) || "macro"}_${n}`;
    lib[id] = { name, steps: [{ key: /^[a-z+0-9]+$/i.test(name) ? name.toLowerCase() : "" }] };
    sel = id; setDirty(); render();
  }
  function renameMacro() {
    const id = (prompt("New id (lowercase letters, digits, _)", sel) || "").trim();
    if (!id || id === sel) return;
    if (!validId(id) || lib[id]) { toast("Use a new id: lowercase letters, digits and _, starting with a letter", "err"); return; }
    lib = Object.fromEntries(Object.entries(lib).map(([k, v]) => [k === sel ? id : k, v]));
    sel = id; setDirty(); render();
  }

  async function save() {
    const r = await guarded(() => api("/macros", { method: "PUT", body: { macros: lib } }));
    if (!r) return;
    toast(r.keymap_changed ? "Saved — the Sofle keymap was updated too; publish it on Build & flash" : "Saved", "ok");
    await reload();
  }
  async function discard() { await reload(); }
  async function reload() {
    data = await api("/macros");
    lib = Object.fromEntries(Object.entries(data.macros).map(([id, m]) => [id, { name: m.name, steps: m.steps }]));
    saved = JSON.stringify(lib);
    if (!lib[sel]) sel = Object.keys(lib)[0] ?? null;
    setDirty(); render();
  }

  function render() { renderList(); renderEditor(); }
  render();
}
