// Sofle: commit + push the keymap, follow the GitHub Actions build, download, flash both halves.
import { api, h, toast, guarded, watchJob, refreshRepo, fill } from "./app.js";

const SIDES = [
  ["left", "Left half", "Plug the LEFT half in over USB and double-tap its reset button."],
  ["right", "Right half", "Now plug the RIGHT half in over USB and double-tap its reset button."],
];

export async function mount(root) {
  const timers = [];
  let firmware = [];
  let chosen = null;        // run id to flash
  let armed = null;         // side waiting for the drive
  let flashed = new Set();
  let flashing = false;

  // ---------- changes ----------
  const diffBox = h("pre", { class: "diff" });
  let lastFiles = [];
  const msg = h("input", { value: "Sofle: update keymap and display", style: { flex: 1, minWidth: "240px" } });
  const pushBtn = h("button", { class: "primary", onclick: publish }, "Commit & push");
  const changes = h("div", { class: "card" },
    h("h2", {}, "1 · Keymap changes"),
    h("p", { class: "hint" }, "Only the Sofle files (keymap, display settings, sofle.conf, status screen, and the position channel: west.yml, sofle_left.conf, zephyr/module.yml, zmk-position-reporter/) are committed; other uncommitted files stay as they are. The push starts the GitHub Actions build."),
    diffBox, h("div", { class: "row" }, msg, pushBtn));

  async function loadDiff() {
    const { diff, files } = await api("/sofle/diff");
    lastFiles = files || [];
    if (!diff) {
      fill(diffBox, h("span", { class: "muted" }, "No uncommitted Sofle changes."));
      pushBtn.disabled = true;
      return;
    }
    pushBtn.disabled = false;
    fill(diffBox, ...diff.split("\n").map((l) =>
      h("span", { class: l.startsWith("+") && !l.startsWith("+++") ? "add" : l.startsWith("-") && !l.startsWith("---") ? "del" : l.startsWith("@@") ? "hunk" : "" }, l + "\n")));
  }

  async function publish() {
    if (!confirm(`Commit ${lastFiles.join(", ")} as "${msg.value}" and push to GitHub?`)) return;
    const r = await guarded(() => api("/sofle/publish", { method: "POST", body: { message: msg.value } }));
    if (!r) return;
    pushBtn.disabled = true;
    const ok = await watchJob(r.job);
    toast(ok ? "Pushed — the build starts on GitHub in a few seconds." : "Commit or push failed, see the log.", ok ? "ok" : "err");
    loadDiff(); refreshRepo();
    setTimeout(loadBuilds, 4000);
  }

  // ---------- builds ----------
  const buildsBody = h("tbody");
  const builds = h("div", { class: "card" },
    h("div", { class: "row" }, h("h2", { style: { margin: 0 } }, "2 · GitHub Actions builds"), h("span", { class: "spacer" }),
      h("button", { onclick: loadBuilds }, "Refresh")),
    h("table", {}, h("thead", {}, h("tr", {}, ["Commit", "Status", "Started", ""].map((t) => h("th", {}, t)))), buildsBody));

  async function loadBuilds() {
    let r;
    try { r = await api("/sofle/builds"); } catch (e) {
      fill(buildsBody, h("tr", {}, h("td", { colspan: 4, class: "muted" }, e.message)));
      return;
    }
    const have = new Set(firmware.map((f) => f.run_id));
    fill(buildsBody, ...r.runs.map((run) => {
      const running = run.status !== "completed";
      const badge = running ? h("span", { class: "badge run" }, run.status.replace("_", " "))
        : h("span", { class: `badge ${run.conclusion === "success" ? "ok" : "err"}` }, run.conclusion);
      const action = have.has(run.databaseId)
        ? h("button", { onclick: () => { chosen = run.databaseId; renderFlash(); } }, chosen === run.databaseId ? "Selected" : "Use")
        : run.conclusion === "success" ? h("button", { class: "primary", onclick: () => download(run.databaseId) }, "Download") : null;
      return h("tr", { class: run.headSha === r.head ? "current" : "" },
        h("td", {}, h("a", { href: run.url, target: "_blank", rel: "noopener" }, run.displayTitle),
          h("div", { class: "muted mono" }, `${run.headSha.slice(0, 7)} · ${run.headBranch}${run.headSha === r.head ? " · HEAD" : ""}`)),
        h("td", {}, badge),
        h("td", { class: "muted" }, new Date(run.createdAt).toLocaleString()),
        h("td", {}, action));
    }));
    // Keep polling while something is building.
    if (r.runs.some((x) => x.status !== "completed")) timers.push(setTimeout(loadBuilds, 10000));
  }

  async function download(runId) {
    const r = await guarded(() => api("/sofle/download", { method: "POST", body: { run_id: runId } }));
    if (!r) return;
    if (await watchJob(r.job)) {
      toast("Firmware downloaded", "ok");
      chosen = runId;
      flashed = new Set();
      await loadFirmware();
      loadBuilds();
    }
  }

  // ---------- flash ----------
  const flashCard = h("div", { class: "card" });
  const drive = h("span", { class: "drive" }, "NICENANO drive not mounted");

  async function loadFirmware() {
    firmware = (await api("/sofle/firmware")).downloaded;
    if (!chosen || !firmware.some((f) => f.run_id === chosen)) chosen = firmware[0]?.run_id ?? null;
    renderFlash();
  }

  function fileFor(side) {
    return firmware.find((f) => f.run_id === chosen)?.files.find((x) => x.side === side);
  }

  function renderFlash() {
    if (!chosen) {
      fill(flashCard, h("h2", {}, "3 · Flash"), h("p", { class: "muted" }, "Download a successful build first."));
      return;
    }
    const fw = firmware.find((f) => f.run_id === chosen);
    const reset = fw.files.find((x) => x.side === "reset");
    const nextSide = SIDES.find(([s]) => !flashed.has(s))?.[0];
    fill(flashCard, 
      h("div", { class: "row" }, h("h2", { style: { margin: 0 } }, "3 · Flash"), h("span", { class: "spacer" }), drive),
      h("p", { class: "hint" }, `Build run ${chosen}. When a half is armed, its firmware is copied automatically as soon as the NICENANO drive appears.`),
      h("div", { class: "steps" }, SIDES.map(([side, title, how], i) => {
        const file = fileFor(side);
        const done = flashed.has(side);
        const isArmed = armed === side;
        return h("div", { class: `step ${done ? "done" : ""} ${isArmed ? "active" : ""}` },
          h("span", { class: "dot" }, done ? "✓" : i + 1),
          h("div", { style: { flex: 1 } },
            h("div", {}, h("b", {}, title), " ", h("span", { class: "muted mono" }, file?.name ?? "not in this build")),
            h("div", { class: "hint" }, done ? "Flashed." : isArmed ? `Waiting for the drive… ${how}` : how)),
          file && !done ? h("button", { class: isArmed ? "" : side === nextSide ? "primary" : "", onclick: () => { armed = isArmed ? null : side; wasMounted = false; renderFlash(); poll(); } }, isArmed ? "Cancel" : "Arm") : null,
          file && done ? h("button", { onclick: () => { flashed.delete(side); renderFlash(); } }, "Flash again") : null);
      })),
      h("div", { class: `hint ${flashed.size === 2 ? "" : "muted"}` },
        h("b", {}, flashed.size === 2 ? "Both halves flashed — now: " : "After flashing both halves: "),
        h("ol", {},
          h("li", {}, "Restart BOTH halves (power switch off/on, or reset once each). After a GATT/HID change — like adding the position channel — the right half stays dead until both have restarted."),
          h("li", {}, "Bluetooth: if macOS does not pick up the new HID interface (the Sofle page shows no “· exact”), forget “Sofle” in System Settings → Bluetooth and pair it again. Over USB, unplug and replug."))),
      reset ? h("details", {}, h("summary", { class: "muted" }, "Settings reset firmware"),
        h("p", { class: "hint" }, "Clears bonds and stored settings. Flash it to both halves, then flash the normal firmware again."),
        h("button", { onclick: () => flashNow(reset.name, "settings reset") }, `Copy ${reset.name} now`)) : null,
    );
  }

  async function flashNow(file, label) {
    flashing = true;
    try {
      const r = await api("/sofle/flash", { method: "POST", body: { run_id: chosen, file } });
      toast(`${label}: ${r.message}`, "ok");
      return true;
    } catch (e) {
      toast(`${label}: ${e.message}`, "err");
      return false;
    } finally {
      flashing = false;
    }
  }

  let wasMounted = false;
  async function poll() {
    let bl;
    try { bl = await api("/sofle/bootloader"); } catch { return; }
    drive.className = `drive ${bl.mounted ? "on" : ""}`;
    drive.textContent = bl.mounted ? "NICENANO drive mounted" : "NICENANO drive not mounted";
    // Copy once per mount: wait until the drive disappears before the next side.
    if (bl.mounted && !wasMounted && armed && !flashing) {
      const side = armed;
      const file = fileFor(side);
      if (file && await flashNow(file.name, `${side} half`)) {
        flashed.add(side);
        armed = SIDES.find(([s]) => !flashed.has(s))?.[0] ?? null;
        renderFlash();
      }
    }
    wasMounted = bl.mounted;
  }

  root.append(changes, builds, flashCard);
  await Promise.all([loadDiff(), loadFirmware()]);
  loadBuilds();
  poll();
  const iv = setInterval(poll, 1000);
  return () => { clearInterval(iv); timers.forEach(clearTimeout); };
}
