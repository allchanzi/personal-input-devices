// ESPHome devices: list, create from the template, validate / compile / OTA upload.
import { api, h, toast, guarded, watchJob, refreshRepo, fill } from "./app.js";

export async function mount(root) {
  const card = h("div", { class: "card" });
  const createCard = h("div", { class: "card" });
  root.append(card, createCard);

  async function load() {
    const d = await api("/esphome/devices");
    const run = (file, action) => async () => {
      if (action === "upload" && !confirm(`Flash ${file} over the air?`)) return;
      const r = await guarded(() => api(`/esphome/run/${encodeURIComponent(file)}/${action}`, { method: "POST" }));
      if (r) {
        const ok = await watchJob(r.job);
        toast(`${action} ${file}: ${ok ? "done" : "failed"}`, ok ? "ok" : "err");
      }
    };
    fill(card, 
      h("div", { class: "row" }, h("h2", { style: { margin: 0 } }, "ESPHome devices"), h("span", { class: "spacer" }),
        h("span", { class: `badge ${d.installed ? "ok" : "warn"}` }, d.installed ? "esphome CLI found" : "esphome CLI missing"),
        h("span", { class: `badge ${d.secrets ? "ok" : "warn"}` }, d.secrets ? "secrets.yaml present" : "no secrets.yaml")),
      d.installed ? null : h("p", { class: "hint" }, "Install the CLI with ", h("code", {}, "pipx install esphome"), " (or ", h("code", {}, "uv tool install esphome"), "), then reload this page."),
      d.secrets ? null : h("p", { class: "hint" }, "Copy ", h("code", {}, "esphome/secrets.example.yaml"), " to ", h("code", {}, "esphome/secrets.yaml"), " and fill in Wi-Fi and keys."),
      d.devices.length
        ? h("table", {}, h("thead", {}, h("tr", {}, ["Device", "Board", "File", ""].map((t) => h("th", {}, t)))),
          h("tbody", {}, d.devices.map((dev) => h("tr", {},
            h("td", {}, h("b", {}, dev.friendly_name ?? dev.name ?? dev.file), dev.name ? h("div", { class: "muted mono" }, `${dev.name}.local`) : null),
            h("td", { class: "muted" }, dev.board ?? "—"),
            h("td", { class: "mono" }, `esphome/${dev.file}`),
            h("td", {}, h("div", { class: "row" },
              h("button", { disabled: !d.installed, onclick: run(dev.file, "validate") }, "Validate"),
              h("button", { disabled: !d.installed, onclick: run(dev.file, "compile") }, "Compile"),
              h("button", { class: "primary", disabled: !d.installed || !d.secrets, onclick: run(dev.file, "upload") }, "Flash OTA")))))))
        : h("div", { class: "empty" }, "No devices yet — create one below."),
      h("p", { class: "hint" }, "The first flash of a new board must be over USB: ", h("code", {}, "cd esphome && esphome run <file>.yaml"), ". After that, Flash OTA works from here."));

    const name = h("input", { placeholder: "desk-buttons" });
    const friendly = h("input", { placeholder: "Desk Buttons" });
    const board = h("select", {}, d.boards.map((b) => h("option", { value: b }, b)));
    fill(createCard, 
      h("h2", {}, "New device"),
      h("div", { class: "row", style: { alignItems: "end" } },
        h("label", { class: "field" }, "Name (hostname)", name),
        h("label", { class: "field" }, "Friendly name", friendly),
        h("label", { class: "field" }, "Board", board),
        h("button", { class: "primary", style: { marginBottom: "10px" }, onclick: async () => {
          const r = await guarded(() => api("/esphome/devices", { method: "POST", body: { name: name.value.trim(), friendly_name: friendly.value.trim() || name.value.trim(), board: board.value } }));
          if (r) { toast(`Created esphome/${r.file}`, "ok"); load(); refreshRepo(); }
        } }, "Create")),
      h("p", { class: "hint" }, "Creates esphome/<name>.yaml from common/base.yaml and the board package; add sensors and buttons to it by hand."));
  }

  await load();
}
