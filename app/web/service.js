// PersonalInputService: permissions, supervised services, logs.
import { api, h, toast, guarded, watchJob, refreshRepo, fill } from "./app.js";

export async function mount(root) {
  const card = h("div");
  root.append(card);

  async function render() {
    let o;
    try { o = await api("/service"); } catch (e) { fill(card, h("div", { class: "card" }, e.message)); return; }
    const st = o.state;
    const perms = st?.permissions ?? {};
    const live = Object.fromEntries((st?.services ?? []).map((s) => [s.name, s]));
    const act = (name, action) => async () => {
      const r = await guarded(() => api(`/service/${name}/${action}`, { method: "POST" }));
      if (r) {
        toast(action === "restart" ? `${name} is restarting` : `${name} ${action}d${r.applied ? "" : " (applies when the service runs)"}`, "ok");
        setTimeout(render, 1500);
      }
    };
    const install = async () => {
      const r = await guarded(() => api("/service/install", { method: "POST" }));
      if (r) { await watchJob(r.job); render(); refreshRepo(); }
    };
    const perm = (ok, name) => h("div", { class: "row" },
      h("span", { class: `badge ${ok ? "ok" : "err"}` }, ok ? "granted" : "missing"), name);

    fill(card, 
      h("div", { class: "card" },
        h("div", { class: "row" },
          h("img", { src: "/static/logo.svg", width: 56, height: 56, alt: "" }),
          h("div", {},
            h("h2", { style: { margin: 0 } }, "PersonalInputService"),
            h("div", { class: "muted" }, st ? `running · pid ${st.pid}` : o.installed ? "installed, not running" : "not installed")),
          h("span", { class: "spacer" }),
          h("button", { class: o.installed ? "" : "primary", onclick: install }, o.installed ? "Rebuild & reinstall" : "Install")),
        h("p", { class: "hint" }, "One app in ~/Applications that starts at login, holds the macOS permissions, and runs the services below as its children, so they inherit the permissions. Rebuilding a service never asks for permissions again; reinstalling the app itself does."),
        st ? h("div", { style: { marginTop: "12px" } },
          h("h3", {}, "Permissions"),
          perm(perms.input_monitoring, "Input Monitoring — read the Tartarus keys"),
          perm(perms.accessibility, "Accessibility — type keys and shortcuts"),
          perms.input_monitoring && perms.accessibility ? null : h("p", { class: "hint" },
            "System Settings → Privacy & Security → Input Monitoring / Accessibility → enable PersonalInputService (add it with + from ~/Applications if missing), then restart personalinputd below.")) : null),
      h("div", { class: "card" },
        h("h2", {}, "Services"),
        h("table", {},
          h("thead", {}, h("tr", {}, ["Service", "State", "", ""].map((t) => h("th", {}, t)))),
          h("tbody", {}, o.services.map((d) => {
            const s = live[d.name];
            const state = !st ? h("span", { class: "badge" }, "service not running")
              : !d.enabled ? h("span", { class: "badge" }, "disabled")
              : s?.pid ? h("span", { class: "badge ok" }, `running · pid ${s.pid}${s.restarts ? ` · ${s.restarts} restarts` : ""}`)
              : h("span", { class: "badge err" }, `not running${s?.last_exit !== undefined ? ` · exit ${s.last_exit}` : ""}`);
            return h("tr", {},
              h("td", {}, h("b", {}, d.name), h("div", { class: "muted" }, d.description ?? ""), h("div", { class: "muted mono" }, d.program)),
              h("td", {}, state),
              h("td", {}, h("label", { class: "check" }, h("input", { type: "checkbox", checked: d.enabled,
                onchange: (e) => {
                  if (d.name === "web" && !e.target.checked && !confirm("Disabling the web service stops this page. Continue?")) { e.target.checked = true; return; }
                  act(d.name, e.target.checked ? "enable" : "disable")();
                } }), "enabled")),
              h("td", {}, s?.pid ? h("button", { onclick: act(d.name, "restart") }, "Restart") : null));
          })))),
      ...Object.entries(o.logs).map(([name, lines]) => h("div", { class: "card" },
        h("h2", {}, `Log · ${name}`, h("span", { class: "muted mono" }, ` service/logs/${name}.log`)),
        h("pre", { class: "log" }, lines.join("\n") || "empty"))),
    );
  }

  await render();
  const iv = setInterval(render, 5000);
  return () => clearInterval(iv);
}
