// Shell: routing, API helper, DOM helper, toasts, job log drawer.

/** h("div", {class: "x", onclick: fn}, child, "text") — never uses innerHTML for data. */
export function h(tag, attrs = {}, ...children) {
  const el = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs || {})) {
    if (v === undefined || v === null || v === false) continue;
    if (k.startsWith("on")) el.addEventListener(k.slice(2), v);
    else if (k === "style" && typeof v === "object") Object.assign(el.style, v);
    else if (k === "value") el.value = v;
    else if (k === "checked") el.checked = !!v;
    else el.setAttribute(k, v === true ? "" : v);
  }
  for (const c of children.flat(Infinity)) {
    if (c === undefined || c === null || c === false) continue;
    el.append(c instanceof Node ? c : document.createTextNode(String(c)));
  }
  return el;
}

/** el.replaceChildren(...) that skips null/undefined/false like h() — the native call prints "null". */
export function fill(el, ...children) {
  el.replaceChildren(...children.flat(Infinity).filter((c) => c !== undefined && c !== null && c !== false));
  return el;
}

export async function api(path, opts = {}) {
  const init = { method: opts.method || "GET", headers: {} };
  if (init.method !== "GET") init.headers["X-Devices"] = "1";
  if (opts.body !== undefined) {
    init.headers["Content-Type"] = "application/json";
    init.body = JSON.stringify(opts.body);
  }
  const res = await fetch(`/api${path}`, init);
  const text = await res.text();
  let data;
  try { data = text ? JSON.parse(text) : {}; } catch { data = { error: text }; }
  if (!res.ok) throw new Error(data.error || (data.errors || []).join("\n") || `${res.status} ${res.statusText}`);
  return data;
}

export function toast(msg, kind = "") {
  const t = h("div", { class: `toast ${kind}` }, msg);
  document.getElementById("toasts").append(t);
  setTimeout(() => t.remove(), kind === "err" ? 9000 : 4000);
}

export async function guarded(fn, okMsg) {
  try {
    const r = await fn();
    if (okMsg) toast(okMsg, "ok");
    return r;
  } catch (e) {
    toast(e.message, "err");
    return undefined;
  }
}

/** Shows a job's output in the drawer; resolves with true/false when it finishes. */
export function watchJob(id) {
  const box = document.getElementById("job");
  const log = document.getElementById("job-log");
  const state = document.getElementById("job-state");
  const title = document.getElementById("job-title");
  box.classList.remove("hidden");
  log.textContent = "";
  title.textContent = "";
  state.textContent = "running";
  state.className = "badge run";
  return new Promise((resolve) => {
    const es = new EventSource(`/api/jobs/${id}`);
    es.onmessage = (m) => {
      const ev = JSON.parse(m.data);
      if (ev.type === "line") {
        if (!title.textContent && ev.text.startsWith("▶ ")) { title.textContent = ev.text.slice(2); return; }
        const stick = log.scrollTop + log.clientHeight >= log.scrollHeight - 8;
        log.append(ev.text + "\n");
        if (stick) log.scrollTop = log.scrollHeight;
      } else if (ev.type === "done") {
        state.textContent = ev.ok ? "done" : "failed";
        state.className = `badge ${ev.ok ? "ok" : "err"}`;
        es.close();
        resolve(ev.ok);
      }
    };
    es.onerror = () => { es.close(); resolve(false); };
  });
}

document.getElementById("job-close").onclick = () => document.getElementById("job").classList.add("hidden");

// Pages register here; each exports mount(el) → optional cleanup fn.
const pages = {
  sofle: () => import("./sofle.js"),
  firmware: () => import("./firmware.js"),
  tartarus: () => import("./tartarus.js"),
  esphome: () => import("./esphome.js"),
  service: () => import("./service.js"),
  macros: () => import("./macros.js"),
  display: () => import("./display.js"),
  logitech: () => import("./logitech.js"),
};

let cleanup = null;
// Pages set this to warn before navigating away from unsaved edits.
export const dirty = { value: false };

/** Sidebar: one link per Logitech device (#/logitech/<name>), plus a link to the device list. */
export async function refreshNav() {
  const box = document.getElementById("nav-logitech");
  if (!box) return;
  let names = [];
  try { names = Object.keys((await api("/logitech/config")).devices || {}).sort(); } catch { /* keep the plain link */ }
  fill(box, names.map((n) => h("a", { href: `#/logitech/${encodeURIComponent(n)}`, "data-page": "logitech", "data-sub": n }, n)),
    h("a", { href: "#/logitech", "data-page": "logitech", "data-sub": "", class: names.length ? "nav-sub" : null }, names.length ? "+ Logitech device" : "Logitech"));
  markActive();
}

function markActive() {
  const [name, ...rest] = location.hash.replace(/^#\//, "").split("/");
  const sub = decodeURIComponent(rest.join("/"));
  for (const a of document.querySelectorAll("#nav a")) {
    a.classList.toggle("active", a.dataset.page === (name || "sofle") && (a.dataset.sub === undefined || a.dataset.sub === sub));
  }
}

async function route() {
  const [name0, ...rest] = location.hash.replace(/^#\//, "").split("/");
  const name = name0 || "sofle";
  const sub = decodeURIComponent(rest.join("/"));
  if (!pages[name]) { location.hash = "#/sofle"; return; }
  markActive();
  if (cleanup) { cleanup(); cleanup = null; }
  dirty.value = false;
  const el = document.getElementById("page");
  el.replaceChildren(h("div", { class: "empty" }, "Loading…"));
  try {
    const mod = await (pages[name])();
    el.replaceChildren();
    cleanup = (await mod.mount(el, sub)) || null;
  } catch (e) {
    el.replaceChildren(h("div", { class: "card" }, h("h2", {}, "Could not load this page"), h("pre", { class: "log" }, e.message)));
  }
  refreshRepo();
}

let lastHash = location.hash;
window.addEventListener("hashchange", () => {
  if (dirty.value && !confirm("You have unsaved changes. Leave this page?")) {
    history.replaceState(null, "", lastHash);
    return;
  }
  lastHash = location.hash;
  route();
});
window.addEventListener("beforeunload", (e) => { if (dirty.value) { e.preventDefault(); e.returnValue = ""; } });

export async function refreshRepo() {
  try {
    const o = await api("/service");
    const svc = document.getElementById("svc");
    const p = o.state?.permissions;
    const ok = o.state && p?.input_monitoring && p?.accessibility;
    svc.textContent = !o.state ? "service not running" : ok ? "service running" : "permissions missing";
    svc.className = `badge ${!o.state ? "warn" : ok ? "ok" : "err"}`;
  } catch { /* cosmetic */ }
  try {
    const s = await api("/status");
    const n = s.dirty.length;
    document.getElementById("repo").textContent =
      `${s.branch} @ ${s.head}${n ? ` · ${n} uncommitted file${n > 1 ? "s" : ""}` : " · clean"}`;
  } catch { /* status is cosmetic */ }
}

route();
refreshNav();
setInterval(refreshRepo, 10000);
