//! devices — local web app for personal-input-devices.
//!
//!   cargo run --release              serve http://localhost:7700 and open the browser
//!   cargo run -- --dev --no-open     serve app/web from disk (edit + reload, no rebuild)
//!
//! Only listens on 127.0.0.1. Requests must carry a localhost Host header (blocks DNS
//! rebinding) and every non-GET request needs `X-Devices: 1`, which a cross-origin page
//! cannot send without a CORS preflight this server never approves. That matters: the
//! Tartarus config can run shell commands and the app can push to GitHub.

mod display;
mod esphome;
mod flash;
mod jobs;
mod macros;
mod service;
mod tartarus;
mod zmk;

use std::path::{Path, PathBuf};
use std::sync::Arc;

use axum::body::Body;
use axum::extract::{Path as UrlPath, Request, State};
use axum::http::{header, HeaderValue, Method, StatusCode};
use axum::middleware::{self, Next};
use axum::response::sse::{Event, KeepAlive, Sse};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use futures::{Stream, StreamExt};
use serde::Deserialize;
use serde_json::{json, Value};

const PORT: u16 = 7700;
const KEYMAP: &str = "config/sofle.keymap";
/// Files the Sofle pages manage; "Commit & push" commits exactly these. The last group is the
/// position channel (raw HID module, reporter, left-half config) the driver's position keys need.
const SOFLE_FILES: &[&str] = &[KEYMAP, display::JSON, display::HEADER, display::CONF,
    "config/boards/shields/sofle/sofle_status_screen.c",
    "config/west.yml", "config/boards/shields/sofle/sofle_left.conf", "zephyr/module.yml", "zmk-position-reporter"];

/// Changed (or new) Sofle files, with new files marked intent-to-add so `git diff` shows them.
async fn sofle_changes(root: &Path) -> Vec<&'static str> {
    let mut out = vec![];
    for f in SOFLE_FILES {
        let st = git(root, &["status", "--porcelain", "--", f]).await;
        if st.starts_with("??") { git(root, &["add", "--intent-to-add", "--", f]).await; }
        if !st.is_empty() { out.push(*f) }
    }
    out
}
const SOFLE_KEYS: usize = 60;
const SOFLE_ENCODERS: usize = 2;

#[derive(Clone)]
struct AppState {
    root: PathBuf,
    jobs: jobs::Jobs,
    web_dir: Option<PathBuf>,
}

type S = State<Arc<AppState>>;

/// PATH for child processes: launchd/Finder starts us with a minimal PATH.
pub fn tool_path() -> String {
    let home = std::env::var("HOME").unwrap_or_default();
    let extra = [
        "/opt/homebrew/bin".to_string(), "/usr/local/bin".into(),
        format!("{home}/.local/bin"), format!("{home}/.cargo/bin"),
    ];
    let mut p = std::env::var("PATH").unwrap_or_else(|_| "/usr/bin:/bin:/usr/sbin:/sbin".into());
    for e in extra { if !p.split(':').any(|x| x == e) { p = format!("{p}:{e}") } }
    p
}

// MARK: errors

struct AppError(anyhow::Error);
impl<E: Into<anyhow::Error>> From<E> for AppError {
    fn from(e: E) -> Self { AppError(e.into()) }
}
impl IntoResponse for AppError {
    fn into_response(self) -> Response {
        (StatusCode::BAD_REQUEST, Json(json!({ "error": format!("{:#}", self.0) }))).into_response()
    }
}
type R<T> = Result<T, AppError>;

// MARK: main

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let args: Vec<String> = std::env::args().collect();
    let dev = args.iter().any(|a| a == "--dev");
    let no_open = args.iter().any(|a| a == "--no-open");
    let root = args.iter().position(|a| a == "--root").and_then(|i| args.get(i + 1)).map(PathBuf::from)
        .unwrap_or_else(|| Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap().to_path_buf());
    let root = root.canonicalize()?;
    let state = Arc::new(AppState {
        web_dir: dev.then(|| root.join("app/web")),
        root,
        jobs: jobs::Jobs::default(),
    });

    let api = Router::new()
        .route("/status", get(status))
        .route("/jobs/{id}", get(job_stream))
        // Sofle
        .route("/sofle/keymap", get(keymap_get).put(keymap_put))
        .route("/sofle/diff", get(keymap_diff))
        .route("/sofle/publish", post(sofle_publish))
        .route("/sofle/builds", get(sofle_builds))
        .route("/sofle/firmware", get(sofle_firmware))
        .route("/sofle/download", post(sofle_download))
        .route("/sofle/bootloader", get(sofle_bootloader))
        .route("/sofle/flash", post(sofle_flash))
        // Tartarus
        .route("/tartarus/config", get(tartarus_config).put(tartarus_put))
        .route("/tartarus/status", get(tartarus_status))
        .route("/tartarus/meta", get(tartarus_meta))
        .route("/tartarus/live", get(tartarus_live))
        .route("/tartarus/preview", post(tartarus_preview))
        .route("/tartarus/build", post(tartarus_build))
        .route("/shortcut/capture", post(shortcut_capture))
        .route("/shortcut/capture/cancel", post(shortcut_capture_cancel))
        // PersonalInputService
        .route("/service", get(service_overview))
        .route("/service/install", post(service_install))
        .route("/service/{name}/{action}", post(service_action))
        // ESPHome
        .route("/sofle/display", get(display_get).put(display_put))
        .route("/logitech/config", get(logitech_get).put(logitech_put))
        .route("/sofle/driver", get(sofle_driver_get).put(sofle_driver_put))
        .route("/macros", get(macros_get).put(macros_put))
        .route("/esphome/devices", get(esphome_devices).post(esphome_create))
        .route("/esphome/run/{file}/{action}", post(esphome_run));

    let app = Router::new()
        .nest("/api", api)
        .route("/", get(|s: S| static_file(s, UrlPath("index.html".into()))))
        .route("/static/{file}", get(static_file))
        .layer(middleware::from_fn(guard))
        .with_state(state);

    let listener = tokio::net::TcpListener::bind(("127.0.0.1", PORT)).await?;
    let url = format!("http://localhost:{PORT}");
    println!("devices app on {url}{}", if dev { " (dev: serving app/web from disk)" } else { "" });
    if !no_open { let _ = open::that(&url); }
    axum::serve(listener, app).await?;
    Ok(())
}

async fn guard(req: Request, next: Next) -> Response {
    let host_ok = req.headers().get(header::HOST).and_then(|h| h.to_str().ok())
        .is_some_and(|h| h == format!("localhost:{PORT}") || h == format!("127.0.0.1:{PORT}"));
    if !host_ok { return (StatusCode::FORBIDDEN, "forbidden host").into_response() }
    if req.method() != Method::GET && req.headers().get("x-devices").and_then(|v| v.to_str().ok()) != Some("1") {
        return (StatusCode::FORBIDDEN, "missing X-Devices header").into_response();
    }
    let mut res = next.run(req).await;
    let h = res.headers_mut();
    h.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    h.insert("x-content-type-options", HeaderValue::from_static("nosniff"));
    h.insert("x-frame-options", HeaderValue::from_static("DENY"));
    res
}

// MARK: static

const EMBEDDED: &[(&str, &str, &str)] = &[
    ("index.html", "text/html; charset=utf-8", include_str!("../web/index.html")),
    ("app.css", "text/css; charset=utf-8", include_str!("../web/app.css")),
    ("app.js", "text/javascript; charset=utf-8", include_str!("../web/app.js")),
    ("sofle.js", "text/javascript; charset=utf-8", include_str!("../web/sofle.js")),
    ("firmware.js", "text/javascript; charset=utf-8", include_str!("../web/firmware.js")),
    ("tartarus.js", "text/javascript; charset=utf-8", include_str!("../web/tartarus.js")),
    ("esphome.js", "text/javascript; charset=utf-8", include_str!("../web/esphome.js")),
    ("zmk-keys.js", "text/javascript; charset=utf-8", include_str!("../web/zmk-keys.js")),
    ("service.js", "text/javascript; charset=utf-8", include_str!("../web/service.js")),
    ("macros.js", "text/javascript; charset=utf-8", include_str!("../web/macros.js")),
    ("shortcut.js", "text/javascript; charset=utf-8", include_str!("../web/shortcut.js")),
    ("display.js", "text/javascript; charset=utf-8", include_str!("../web/display.js")),
    ("logitech.js", "text/javascript; charset=utf-8", include_str!("../web/logitech.js")),
    ("action-editor.js", "text/javascript; charset=utf-8", include_str!("../web/action-editor.js")),
    ("mice.js", "text/javascript; charset=utf-8", include_str!("../web/mice.js")),
    ("logo.svg", "image/svg+xml", include_str!("../web/logo.svg")),
];

async fn static_file(State(st): S, UrlPath(file): UrlPath<String>) -> Response {
    let Some((name, mime, body)) = EMBEDDED.iter().find(|(n, _, _)| *n == file) else {
        return StatusCode::NOT_FOUND.into_response();
    };
    let body = match &st.web_dir {
        Some(d) => std::fs::read_to_string(d.join(name)).unwrap_or_else(|_| body.to_string()),
        None => body.to_string(),
    };
    ([(header::CONTENT_TYPE, *mime)], body).into_response()
}

// MARK: general

async fn git(root: &Path, args: &[&str]) -> String {
    tokio::process::Command::new("git").args(args).current_dir(root).output().await
        .map(|o| String::from_utf8_lossy(&o.stdout).trim_end().to_string()).unwrap_or_default()
}

async fn status(State(st): S) -> Json<Value> {
    let r = &st.root;
    Json(json!({
        "root": r,
        "branch": git(r, &["rev-parse", "--abbrev-ref", "HEAD"]).await,
        "head": git(r, &["rev-parse", "--short", "HEAD"]).await,
        "dirty": git(r, &["status", "--porcelain"]).await.lines().map(String::from).collect::<Vec<_>>(),
        "gh": tool_path().split(':').any(|d| Path::new(d).join("gh").is_file()),
        "esphome": esphome::installed(),
    }))
}

async fn job_stream(State(st): S, UrlPath(id): UrlPath<u64>) -> R<Sse<impl Stream<Item = Result<Event, std::convert::Infallible>>>> {
    let job = st.jobs.get(id).ok_or_else(|| anyhow::anyhow!("no job {id}"))?;
    let (backlog, rx, title) = {
        let j = job.lock().unwrap();
        let mut b: Vec<jobs::JobEvent> = j.lines.iter().map(|t| jobs::JobEvent::Line { text: t.clone() }).collect();
        if let Some(ok) = j.done { b.push(jobs::JobEvent::Done { ok, code: None }) }
        (b, (j.done.is_none()).then(|| j.tx.subscribe()), j.title.clone())
    };
    let head = futures::stream::once(async move { jobs::JobEvent::Line { text: format!("▶ {title}") } });
    let live = match rx {
        Some(rx) => tokio_stream::wrappers::BroadcastStream::new(rx).filter_map(|e| async { e.ok() }).boxed(),
        None => futures::stream::empty().boxed(),
    };
    let s = head.chain(futures::stream::iter(backlog)).chain(live)
        .map(|e| Ok(Event::default().json_data(e).unwrap()));
    Ok(Sse::new(s).keep_alive(KeepAlive::default()))
}

// MARK: Sofle

async fn keymap_get(State(st): S) -> R<Json<Value>> {
    let src = std::fs::read_to_string(st.root.join(KEYMAP))?;
    let k = zmk::parse(&src)?;
    Ok(Json(json!({ "layers": k.layers, "rows": zmk::SOFLE_ROWS, "key_count": SOFLE_KEYS, "path": KEYMAP })))
}

async fn keymap_put(State(st): S, Json(k): Json<zmk::Keymap>) -> R<Json<Value>> {
    zmk::validate(&k, SOFLE_KEYS, SOFLE_ENCODERS)?;
    let path = st.root.join(KEYMAP);
    let src = std::fs::read_to_string(&path)?;
    let out = zmk::write(&src, &k, zmk::SOFLE_ROWS)?;
    let lib = macros::load(&st.root)?;
    let out = macros::apply_sofle_block(&out, &macros::sofle_block(&lib, &macros::sofle_refs(&k))?)?;
    zmk::parse(&out)?; // never write something we cannot read back
    if out != src { std::fs::write(&path, out)? }
    Ok(Json(json!({ "ok": true })))
}

async fn keymap_diff(State(st): S) -> Json<Value> {
    let files = sofle_changes(&st.root).await;
    let mut args = vec!["diff", "--"];
    args.extend(&files);
    let diff = if files.is_empty() { String::new() } else { git(&st.root, &args).await };
    Json(json!({ "diff": diff, "files": files }))
}

#[derive(Deserialize)]
struct Publish { message: String }

/// Commits only the keymap and pushes; the push triggers the GitHub Actions build.
async fn sofle_publish(State(st): S, Json(p): Json<Publish>) -> R<Json<Value>> {
    let msg = p.message.trim();
    if msg.is_empty() { return Err(anyhow::anyhow!("commit message is empty").into()) }
    let files = sofle_changes(&st.root).await;
    if files.is_empty() { return Err(anyhow::anyhow!("the Sofle has no uncommitted changes").into()) }
    let r = &st.root;
    let mut add = vec!["add", "--"];
    add.extend(&files);
    let mut commit = vec!["commit", "-m", msg, "--"];
    commit.extend(&files);
    let id = st.jobs.spawn("Commit and push the Sofle firmware config", vec![
        jobs::Step::new(r, "git", &add),
        jobs::Step::new(r, "git", &commit),
        jobs::Step::new(r, "git", &["push"]),
        jobs::Step::new(r, "git", &["log", "-1", "--format=pushed %h %s"]),
    ]);
    Ok(Json(json!({ "job": id })))
}

async fn sofle_builds(State(st): S) -> R<Json<Value>> {
    let head = git(&st.root, &["rev-parse", "HEAD"]).await;
    Ok(Json(json!({ "runs": flash::builds(&st.root).await?, "head": head })))
}

async fn sofle_firmware(State(st): S) -> Json<Value> {
    Json(json!({ "downloaded": flash::downloaded(&st.root) }))
}

#[derive(Deserialize)]
struct RunId { run_id: u64 }

async fn sofle_download(State(st): S, Json(r): Json<RunId>) -> R<Json<Value>> {
    let dest = flash::cache_dir(&st.root).join(r.run_id.to_string());
    let _ = std::fs::remove_dir_all(&dest);
    std::fs::create_dir_all(&dest)?;
    let dest = dest.to_string_lossy().to_string();
    let id = st.jobs.spawn(&format!("Download firmware from run {}", r.run_id), vec![
        jobs::Step::new(&st.root, "gh", &["run", "download", &r.run_id.to_string(), "-D", &dest]),
    ]);
    Ok(Json(json!({ "job": id })))
}

async fn sofle_bootloader() -> Json<flash::Bootloader> { Json(flash::bootloader()) }

#[derive(Deserialize)]
struct FlashReq { run_id: u64, file: String }

async fn sofle_flash(State(st): S, Json(f): Json<FlashReq>) -> R<Json<Value>> {
    let path = flash::find_file(&st.root, f.run_id, &f.file).ok_or_else(|| anyhow::anyhow!("firmware file not found"))?;
    let msg = flash::flash(&path).await?;
    Ok(Json(json!({ "ok": true, "message": msg })))
}

// MARK: Tartarus

async fn tartarus_config(State(st): S) -> R<Json<Value>> { Ok(Json(tartarus::read_config(&st.root)?)) }

async fn tartarus_put(State(st): S, Json(cfg): Json<Value>) -> R<Json<Value>> {
    let reloaded = tartarus::write_config(&st.root, &cfg).await?;
    Ok(Json(json!({ "ok": true, "reloaded": reloaded })))
}

async fn tartarus_status(State(st): S) -> Json<tartarus::Status> { Json(tartarus::status(&st.root).await) }

async fn tartarus_meta(State(st): S) -> R<Json<Value>> { Ok(Json(tartarus::meta(&st.root).await?)) }

/// Rebuilds the driver, then restarts it under the service (which picks up the new binary).
async fn tartarus_build(State(st): S) -> R<Json<Value>> {
    let r = &st.root;
    let mut steps = vec![jobs::Step::new(tartarus::dir(r), "make", &["daemon"])];
    if service::service_pid(r, "personalinputd").is_some() {
        steps.push(jobs::Step::new(r, "pkill", &["-TERM", "-f", "driver/build/personalinputd"]));
    }
    Ok(Json(json!({ "job": st.jobs.spawn("Build personalinputd", steps) })))
}

// MARK: Sofle display

async fn display_get(State(st): S) -> R<Json<Value>> {
    let d = display::load(&st.root)?;
    let layers: Vec<String> = zmk::parse(&std::fs::read_to_string(st.root.join(KEYMAP))?)?
        .layers.into_iter().map(|l| l.display_name).collect();
    Ok(Json(json!({ "display": d, "height": display::PORT_H, "layers": layers })))
}

async fn display_put(State(st): S, Json(d): Json<display::Display>) -> R<Json<Value>> {
    display::save(&st.root, &d)?;
    Ok(Json(json!({ "ok": true })))
}

// MARK: Logitech

async fn logitech_get(State(st): S) -> R<Json<Value>> { Ok(Json(tartarus::read_logitech(&st.root)?)) }

async fn logitech_put(State(st): S, Json(cfg): Json<Value>) -> R<Json<Value>> {
    let reloaded = tartarus::write_logitech(&st.root, &cfg).await?;
    Ok(Json(json!({ "ok": true, "reloaded": reloaded })))
}

// MARK: Sofle driver keys

async fn sofle_driver_get(State(st): S) -> R<Json<Value>> {
    let mut cfg = tartarus::read_sofle_driver(&st.root)?;
    cfg["slots"] = json!(tartarus::driver_slots());
    Ok(Json(cfg))
}

async fn sofle_driver_put(State(st): S, Json(cfg): Json<Value>) -> R<Json<Value>> {
    // Only non-empty sections are written, so a slot-only setup keeps its old file shape.
    let mut out = json!({ "keys": cfg["keys"] });
    if !cfg["positions"].is_null() && cfg["positions"] != json!({}) { out["positions"] = cfg["positions"].clone() }
    let reloaded = tartarus::write_sofle_driver(&st.root, &out, SOFLE_KEYS).await?;
    Ok(Json(json!({ "ok": true, "reloaded": reloaded })))
}

// MARK: Macros

async fn macros_get(State(st): S) -> R<Json<Value>> {
    let lib = macros::load(&st.root)?;
    let keymap = zmk::parse(&std::fs::read_to_string(st.root.join(KEYMAP))?)?;
    let tcfg = tartarus::read_config(&st.root).unwrap_or(Value::Null);
    let lcfg = tartarus::read_logitech(&st.root).unwrap_or(Value::Null);
    let dcfg = tartarus::read_sofle_driver(&st.root).unwrap_or(Value::Null);
    let mut out = serde_json::Map::new();
    for (id, m) in &lib.macros {
        let mut used = vec![];
        if macros::sofle_refs(&keymap).contains(id) { used.push("Sofle".to_string()) }
        for (l, input, u) in macros::tartarus_refs(&tcfg) {
            if &u == id { used.push(format!("Tartarus {l} · {input}")) }
        }
        for (at, u) in macros::logitech_refs(&lcfg) {
            if &u == id { used.push(format!("Logitech {at}")) }
        }
        for (slot, u) in macros::sofle_driver_refs(&dcfg) {
            if &u == id { used.push(format!("Sofle (driver) · {}", macros::slot_label(&slot))) }
        }
        let zmk = macros::zmk_bindings(m);
        out.insert(id.clone(), json!({
            "name": m.name, "steps": m.steps, "used": used,
            "sofle": zmk.as_ref().err().map(|e| format!("{e:#}")),
        }));
    }
    Ok(Json(json!({ "macros": out, "step_kinds": macros::STEP_KINDS })))
}

/// Saves the library, regenerates the Sofle's macro block and reloads the Tartarus driver.
async fn macros_put(State(st): S, Json(lib): Json<macros::Library>) -> R<Json<Value>> {
    let r = &st.root;
    let keys: std::collections::BTreeSet<String> = tartarus::meta(r).await.ok()
        .and_then(|m| m["keys"].as_array().cloned()).unwrap_or_default()
        .iter().filter_map(|k| k.as_str().map(String::from)).collect();
    let errs = macros::validate(&lib, &keys);
    if !errs.is_empty() { return Err(anyhow::anyhow!("{}", errs.join("\n")).into()) }

    let path = r.join(KEYMAP);
    let src = std::fs::read_to_string(&path)?;
    let keymap = zmk::parse(&src)?;
    let used_sofle = macros::sofle_refs(&keymap);
    let mut missing: Vec<String> = used_sofle.iter().filter(|id| !lib.macros.contains_key(*id)).map(|id| format!("{id} (Sofle)")).collect();
    let tcfg = tartarus::read_config(r).unwrap_or(Value::Null);
    missing.extend(macros::tartarus_refs(&tcfg).into_iter().filter(|(_, _, id)| !lib.macros.contains_key(id))
        .map(|(l, i, id)| format!("{id} (Tartarus {l} · {i})")));
    let lcfg = tartarus::read_logitech(r).unwrap_or(Value::Null);
    missing.extend(macros::logitech_refs(&lcfg).into_iter().filter(|(_, id)| !lib.macros.contains_key(id))
        .map(|(at, id)| format!("{id} (Logitech {at})")));
    let dcfg = tartarus::read_sofle_driver(r).unwrap_or(Value::Null);
    missing.extend(macros::sofle_driver_refs(&dcfg).into_iter().filter(|(_, id)| !lib.macros.contains_key(id))
        .map(|(slot, id)| format!("{id} (Sofle (driver) · {})", macros::slot_label(&slot))));
    if !missing.is_empty() { return Err(anyhow::anyhow!("still in use: {} — unassign it first", missing.join(", ")).into()) }

    let out = macros::apply_sofle_block(&src, &macros::sofle_block(&lib, &used_sofle)?)?;
    let old_lib = std::fs::read_to_string(macros::path(r)).ok();
    macros::save(r, &lib)?;
    // The driver resolves `use:` when it loads; check before reloading, roll back on failure.
    if let Err(e) = tartarus::check(r).await {
        match old_lib { Some(t) => std::fs::write(macros::path(r), t)?, None => std::fs::remove_file(macros::path(r))? }
        return Err(e.into());
    }
    if out != src { std::fs::write(&path, out)? }
    let reloaded = tartarus::reload(r).await;
    Ok(Json(json!({ "ok": true, "reloaded": reloaded, "keymap_changed": !used_sofle.is_empty() })))
}

// MARK: PersonalInputService

async fn service_overview(State(st): S) -> Json<Value> { Json(service::overview(&st.root)) }

async fn service_install(State(st): S) -> R<Json<Value>> {
    let id = st.jobs.spawn("Build and install PersonalInputService", vec![jobs::Step::new(st.root.join("service"), "make", &["install"])]);
    Ok(Json(json!({ "job": id })))
}

async fn service_action(State(st): S, UrlPath((name, action)): UrlPath<(String, String)>) -> R<Json<Value>> {
    let r = &st.root;
    match action.as_str() {
        "enable" | "disable" => {
            let applied = service::set_enabled(r, &name, action == "enable")?;
            Ok(Json(json!({ "ok": true, "applied": applied })))
        }
        // The supervisor starts it again within a second or two.
        "restart" => { service::signal(r, &name, service::SIGTERM)?; Ok(Json(json!({ "ok": true }))) }
        _ => Err(anyhow::anyhow!("unknown action {action}").into()),
    }
}

/// Shows unsaved lighting on the keypad: forwards {config, layer} (or {} to stop) to the driver.
async fn tartarus_preview(Json(body): Json<Value>) -> R<Json<Value>> {
    let res = reqwest::Client::new().post(tartarus::PREVIEW_URL).json(&body).send().await
        .map_err(|_| anyhow::anyhow!("the driver is not running"))?;
    let v: Value = res.json().await.unwrap_or(json!({ "error": "bad reply from the driver" }));
    if let Some(e) = v["error"].as_str() { return Err(anyhow::anyhow!("{e}").into()) }
    Ok(Json(v))
}

/// Proxies the daemon's read-only server-sent events stream.
async fn tartarus_live() -> Response {
    let res = match reqwest::get(tartarus::LIVE_URL).await {
        Ok(r) if r.status().is_success() => r,
        _ => return (StatusCode::SERVICE_UNAVAILABLE, "personalinputd is not running").into_response(),
    };
    Response::builder()
        .header(header::CONTENT_TYPE, "text/event-stream")
        .body(Body::from_stream(res.bytes_stream()))
        .unwrap()
}

/// Records the next shortcut system-wide through personalinputd, which can keep macOS from acting on it
/// (⌃← Spaces, ⌘Space, …). Waits until a key, cancel or the driver's ~10 s timeout; passes its JSON
/// through ({"key"}, {"cancelled"}, {"timeout"}, {"error", "pressed"}). 503 when the driver is not
/// running, so the page falls back to recording in the browser. POST, so it needs X-Devices.
async fn shortcut_capture() -> Response {
    let reply = async {
        let res = reqwest::Client::new().get(tartarus::CAPTURE_URL).header("X-Devices", "1").send().await.ok()?;
        res.json::<Value>().await.ok()
    };
    match reply.await {
        Some(v) => Json(v).into_response(),
        None => (StatusCode::SERVICE_UNAVAILABLE, Json(json!({ "error": "personalinputd is not running" }))).into_response(),
    }
}

async fn shortcut_capture_cancel() -> Json<Value> {
    let ok = reqwest::Client::new().post(tartarus::CAPTURE_CANCEL_URL).header("X-Devices", "1").send().await
        .is_ok_and(|r| r.status().is_success());
    Json(json!({ "ok": ok }))
}

// MARK: ESPHome

async fn esphome_devices(State(st): S) -> Json<Value> {
    Json(json!({
        "devices": esphome::devices(&st.root),
        "boards": esphome::boards(&st.root),
        "installed": esphome::installed(),
        "secrets": esphome::has_secrets(&st.root),
    }))
}

#[derive(Deserialize)]
struct NewDevice { name: String, friendly_name: String, board: String }

async fn esphome_create(State(st): S, Json(d): Json<NewDevice>) -> R<Json<Value>> {
    Ok(Json(json!({ "file": esphome::create(&st.root, &d.name, &d.friendly_name, &d.board)? })))
}

async fn esphome_run(State(st): S, UrlPath((file, action)): UrlPath<(String, String)>) -> R<Json<Value>> {
    esphome::device_path(&st.root, &file)?;
    let args: Vec<&str> = match action.as_str() {
        "validate" => vec!["config", &file],
        "compile" => vec!["compile", &file],
        "upload" => vec!["run", &file, "--no-logs", "--device", "OTA"],
        _ => return Err(anyhow::anyhow!("unknown action {action}").into()),
    };
    if !esphome::installed() { return Err(anyhow::anyhow!("esphome is not installed (pipx install esphome)").into()) }
    let id = st.jobs.spawn(&format!("esphome {action} {file}"), vec![jobs::Step::new(esphome::dir(&st.root), "esphome", &args)]);
    Ok(Json(json!({ "job": id })))
}
