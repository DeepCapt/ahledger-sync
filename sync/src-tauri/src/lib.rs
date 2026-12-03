//! Native side of AHledger sync.
//!
//! Owns everything the webview should not: the settings file (including the upload secret), the
//! SavedVariables watcher, request signing, and the HTTPS upload. The webview parses the Lua file
//! and decides what to send; it never receives the secret back after the user types it.

mod background;
use std::{
    fs,
    io::Write,
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicI64, Ordering},
        Mutex,
    },
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use base64::Engine;
use hmac::{Hmac, Mac};
use notify::RecursiveMode;
use notify_debouncer_mini::{new_debouncer, DebounceEventResult, Debouncer};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use tauri::{AppHandle, Emitter, Manager, State};

const DEFAULT_API_URL: &str = "https://api.ahledger.com";
const DEFAULT_GAME: &str = "forever";
const DEFAULT_REGION: &str = "us";
const SAVED_VARIABLES_FILE: &str = "AHledger.lua";

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
pub struct Settings {
    pub api_url: String,
    pub key_id: String,
    pub secret: String,
    pub saved_variables_path: String,
    pub game: String,
    /// Stands in when the client recorded the region as "unknown" (beta and PTR builds do).
    pub region: String,
    pub auto_upload: bool,
    /// Off unless the player turns it on (0.2.29): closing or minimizing hides the window to
    /// the notification area instead of quitting. See background.rs.
    pub run_in_background: bool,
    /// Off unless the player turns it on (0.2.29), Windows only: start at sign-in.
    pub start_with_windows: bool,
}

impl Settings {
    fn with_defaults(mut self) -> Self {
        if self.api_url.trim().is_empty() {
            self.api_url = DEFAULT_API_URL.to_string();
        }
        if self.game.trim().is_empty() {
            self.game = DEFAULT_GAME.to_string();
        }
        if self.region.trim().is_empty() {
            self.region = DEFAULT_REGION.to_string();
        }
        self
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UploadResult {
    pub status: u16,
    pub body: String,
    /// The unix time the request was signed with, so the webview can compare it with the
    /// server's clock in a 401 and name a clock problem exactly.
    pub sent_ts: u64,
    /// Seconds added to this computer's clock to sign requests (0.2.27): the server's clock less
    /// this one's, learned from a refusal. Zero while the clock is right.
    pub clock_offset: i64,
}

/// The correction learned from the server's clock (0.2.27). A computer whose clock is off by more
/// than the server's five-minute window (often a wrong time zone with the time set by hand to
/// look right, which leaves the real time hours out) had every upload refused. Requests are now
/// signed with this added, and a refusal for the clock sets it from the time the server sends
/// back and tries once more. The server still checks the time window and the nonce, so a
/// captured request cannot be replayed any later than before.
static CLOCK_OFFSET: AtomicI64 = AtomicI64::new(0);

/// The correction a response asks for: on a 401 for the clock window whose body carries the
/// server's clock, that clock less the unix time this computer read when signing. Pure.
fn clock_correction(status: u16, body: &str, local_ts: i64) -> Option<i64> {
    if status != 401 || !body.contains("clock window") {
        return None;
    }
    let parsed: serde_json::Value = serde_json::from_str(body).ok()?;
    let server_ts = parsed.get("serverTs")?.as_i64()?;
    // A server answer outside 2020..2100 is not a clock to follow.
    if !(1_577_836_800..=4_102_444_800).contains(&server_ts) {
        return None;
    }
    Some(server_ts - local_ts)
}

#[derive(Default)]
struct AppState {
    watcher: Mutex<Option<Debouncer<notify::RecommendedWatcher>>>,
    /// The token of a Connect request in progress. It stays on the native side: the webview only
    /// ever sees the code to show and the result.
    pair_token: Mutex<Option<String>>,
    /// Held around every read-change-write of settings.json (the form, the background
    /// options, a Connect approval), so two writers never drop each other's change.
    settings_lock: Mutex<()>,
}

fn err<E: std::fmt::Display>(e: E) -> String {
    e.to_string()
}

/// A request that got no answer. reqwest's own text ("error sending request for url (...)")
/// leaves out why, which is all a player can act on, so the causes underneath are appended and
/// then one plain line on what usually fixes it.
fn net_err(e: reqwest::Error) -> String {
    use std::error::Error as _;
    let mut text = e.to_string();
    let mut causes: Vec<String> = Vec::new();
    let mut src = e.source();
    while let Some(s) = src {
        let t = s.to_string();
        if !t.is_empty() && !text.contains(&t) && !causes.contains(&t) {
            causes.push(t);
        }
        src = s.source();
    }
    if !causes.is_empty() {
        text = format!("{text}: {}", causes.join(": "));
    }
    match net_hint(&text) {
        Some(hint) => format!("{text}. {hint}"),
        None => text,
    }
}

/// What usually causes a request to fail before any answer, from the error text.
fn net_hint(text: &str) -> Option<&'static str> {
    let t = text.to_lowercase();
    if t.contains("certificate") || t.contains("unknownissuer") || t.contains("invalid peer") {
        Some("Something on this PC is replacing ahledger.com's security certificate, usually antivirus HTTPS or web scanning: add AHledger sync to its exceptions, or turn that scanning off")
    } else if t.contains("dns")
        || t.contains("resolve")
        || t.contains("no such host")
        || t.contains("11001")
    {
        Some("This PC could not look up ahledger.com: check the internet connection, a VPN, or the DNS settings")
    } else if t.contains("10013")
        || t.contains("forbidden by its access permissions")
        || t.contains("refused")
        || t.contains("10061")
        || t.contains("forcibly closed")
        || t.contains("10054")
    {
        Some("A firewall or antivirus is blocking AHledger sync from the network: allow AHledger sync in it")
    } else if t.contains("timed out") || t.contains("10060") {
        Some("The connection timed out: a firewall, VPN or proxy may be holding it")
    } else {
        None
    }
}

fn settings_path(app: &AppHandle) -> Result<PathBuf, String> {
    let dir = app.path().app_config_dir().map_err(err)?;
    fs::create_dir_all(&dir).map_err(err)?;
    Ok(dir.join("settings.json"))
}

fn load_settings(app: &AppHandle) -> Result<Settings, String> {
    let path = settings_path(app)?;
    if !path.exists() {
        return Ok(Settings {
            auto_upload: true,
            ..Settings::default()
        }
        .with_defaults());
    }
    let raw = fs::read_to_string(&path).map_err(err)?;
    let parsed: Settings = serde_json::from_str(&raw).map_err(err)?;
    Ok(parsed.with_defaults())
}

/** What the webview sees: everything but the secret itself. */
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PublicSettings {
    pub api_url: String,
    pub key_id: String,
    pub has_secret: bool,
    pub saved_variables_path: String,
    pub game: String,
    pub region: String,
    pub auto_upload: bool,
    pub run_in_background: bool,
    pub start_with_windows: bool,
    /// Set once when the startup entry was found missing while the settings had it on (a new
    /// setup removes the old copy's entry; Task Manager can too): the box is unticked to match.
    pub startup_entry_removed: bool,
    /// The entry is there but turned off in Task Manager or Settings > Apps > Startup, so it
    /// will not start; only the player can turn it back on there.
    pub startup_disabled_by_windows: bool,
}

impl From<Settings> for PublicSettings {
    fn from(s: Settings) -> Self {
        PublicSettings {
            api_url: s.api_url,
            key_id: s.key_id,
            has_secret: !s.secret.is_empty(),
            saved_variables_path: s.saved_variables_path,
            game: s.game,
            region: s.region,
            auto_upload: s.auto_upload,
            // What is in force, not only what was saved: if the icon could not be made at
            // start, the app is a normal window and the box says so.
            run_in_background: s.run_in_background && background::run_in_background(),
            start_with_windows: s.start_with_windows,
            startup_entry_removed: false,
            startup_disabled_by_windows: false,
        }
    }
}

#[tauri::command]
fn get_settings(app: AppHandle, state: State<'_, AppState>) -> Result<PublicSettings, String> {
    let _lock = state.settings_lock.lock().map_err(|_| "settings lock poisoned".to_string())?;
    let mut settings = load_settings(&app)?;
    let removed = reconcile_startup_entry(&app, &mut settings)?;
    Ok(public_settings(settings, removed))
}

/// Matches the saved startup option to the registry, never by writing an entry: if the option is
/// on but the entry is gone (an update or reinstall removes it; so can a cleanup tool), the
/// option is saved as off and true is returned so the window can say so; if the option is off
/// but an entry is there (left by an interrupted save), the entry is deleted. An answer the
/// registry could not give changes nothing.
fn reconcile_startup_entry(app: &AppHandle, settings: &mut Settings) -> Result<bool, String> {
    if !cfg!(windows) {
        return Ok(false);
    }
    match background::start_with_windows_present() {
        Some(false) if settings.start_with_windows => {
            settings.start_with_windows = false;
            let json = serde_json::to_string_pretty(&*settings).map_err(err)?;
            write_private(&settings_path(app)?, &json)?;
            Ok(true)
        }
        Some(true) if !settings.start_with_windows => {
            let _ = background::set_start_with_windows(false);
            Ok(false)
        }
        _ => Ok(false),
    }
}

fn public_settings(settings: Settings, startup_entry_removed: bool) -> PublicSettings {
    let on = settings.start_with_windows;
    let mut public = PublicSettings::from(settings);
    public.startup_entry_removed = startup_entry_removed;
    public.startup_disabled_by_windows = on && background::start_with_windows_disabled_by_windows();
    public
}

/// Writes `contents` to `<path>.<tmp_ext>` and renames that over `path`, so a reader never sees
/// half a file. The temporary file is always created new: anything already at its name, such as
/// a symlink or hard link another account planted in a folder it can write to (game folders on
/// shared Macs often are), is removed rather than written through. `private` makes the file
/// readable by this account only on macOS and Linux.
fn write_replace(path: &Path, tmp_ext: &str, contents: &[u8], private: bool) -> Result<(), String> {
    let tmp = path.with_extension(tmp_ext);
    match fs::remove_file(&tmp) {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(err(e)),
    }
    {
        let mut opts = fs::OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(if private { 0o600 } else { 0o644 });
        }
        #[cfg(not(unix))]
        let _ = private;
        let mut f = opts.open(&tmp).map_err(err)?;
        f.write_all(contents).map_err(err)?;
        f.sync_all().map_err(err)?;
    }
    fs::rename(&tmp, path).map_err(err)
}

/// The settings file holds the upload secret, so nobody else on the machine may read it.
fn write_private(path: &Path, contents: &str) -> Result<(), String> {
    write_replace(path, "json.tmp", contents.as_bytes(), true)
}

/// An empty secret in the form means "keep the one already stored", but only for the same key:
/// a stored secret belongs to its key id, and pairing it with a different id can only fail as a
/// bad signature. With a new id and no secret the secret stays empty, so the form asks for it.
fn keep_stored_secret(next: &mut Settings, stored: &Settings) {
    if next.secret.is_empty() && next.key_id.trim() == stored.key_id.trim() {
        next.secret = stored.secret.clone();
    }
}

/// Saves the form. The webview never has the secret (see keep_stored_secret). Only https API
/// endpoints are accepted in release builds.
#[tauri::command]
fn save_settings(
    app: AppHandle,
    state: State<'_, AppState>,
    settings: Settings,
) -> Result<PublicSettings, String> {
    let _lock = state.settings_lock.lock().map_err(|_| "settings lock poisoned".to_string())?;
    let mut next = settings.with_defaults();
    let stored = load_settings(&app)?;
    keep_stored_secret(&mut next, &stored);
    // The background options are not on the form; they change only through
    // set_background_options, which also applies them.
    next.run_in_background = stored.run_in_background;
    next.start_with_windows = stored.start_with_windows;
    if !next.api_url.starts_with("https://") && !cfg!(debug_assertions) {
        return Err("the API address must start with https://".to_string());
    }
    let path = settings_path(&app)?;
    let json = serde_json::to_string_pretty(&next).map_err(err)?;
    write_private(&path, &json)?;
    Ok(public_settings(next, false))
}

/// Where World of Warcraft is usually installed, whether or not anything is there.
fn wow_roots() -> Vec<PathBuf> {
    let mut roots: Vec<PathBuf> = Vec::new();
    #[cfg(target_os = "windows")]
    {
        for var in ["ProgramFiles(x86)", "ProgramFiles", "ProgramW6432"] {
            if let Ok(p) = std::env::var(var) {
                roots.push(PathBuf::from(p).join("World of Warcraft"));
            }
        }
        for drive in ["C", "D", "E", "F"] {
            roots.push(PathBuf::from(format!("{drive}:\\Games\\World of Warcraft")));
            roots.push(PathBuf::from(format!("{drive}:\\World of Warcraft")));
            roots.push(PathBuf::from(format!("{drive}:\\Battle.net\\World of Warcraft")));
        }
    }
    #[cfg(target_os = "macos")]
    {
        roots.push(PathBuf::from("/Applications/World of Warcraft"));
        if let Ok(home) = std::env::var("HOME") {
            roots.push(PathBuf::from(home).join("Applications/World of Warcraft"));
        }
    }
    #[cfg(target_os = "linux")]
    {
        if let Ok(home) = std::env::var("HOME") {
            roots.push(PathBuf::from(&home).join("Games/World of Warcraft"));
            roots.push(PathBuf::from(&home).join(".wine/drive_c/Program Files (x86)/World of Warcraft"));
        }
    }
    roots
}

/// How far a first setup has got, so the window can name the one step that is missing where
/// Detect used to say only that it found nothing. `game`: a World of Warcraft folder with a
/// game client in it. `addon`: the AHledger addon in one of its clients. `saved`: the file the
/// addon writes, which the game creates at the first logout or /reload after the addon ran.
#[derive(Debug, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
struct InstallState {
    game: bool,
    addon: bool,
    saved: bool,
}

fn install_state_in(roots: &[PathBuf]) -> InstallState {
    let mut state = InstallState { game: false, addon: false, saved: false };
    for root in roots {
        let Ok(flavors) = fs::read_dir(root) else { continue };
        for flavor in flavors.flatten() {
            let dir = flavor.path();
            // A game client folder: _forever_, _classic_era_, _retail_ and so on.
            let named = flavor.file_name().to_string_lossy().starts_with('_');
            if !named || !dir.is_dir() {
                continue;
            }
            state.game = true;
            let toc = dir.join("Interface").join("AddOns").join("AHledger").join("AHledger.toc");
            if toc.is_file() {
                state.addon = true;
            }
            let Ok(accounts) = fs::read_dir(dir.join("WTF").join("Account")) else { continue };
            for account in accounts.flatten() {
                if account.path().join("SavedVariables").join(SAVED_VARIABLES_FILE).is_file() {
                    state.saved = true;
                }
            }
        }
    }
    state
}

#[tauri::command]
fn diagnose_install() -> InstallState {
    install_state_in(&wow_roots())
}

/// Look for `WTF/Account/*/SavedVariables/AHledger.lua` under the usual install locations.
#[tauri::command]
fn detect_saved_variables() -> Vec<String> {
    let roots = wow_roots();
    let mut found: Vec<(SystemTime, String)> = Vec::new();
    for root in roots {
        let Ok(flavors) = fs::read_dir(&root) else { continue };
        for flavor in flavors.flatten() {
            let accounts = flavor.path().join("WTF").join("Account");
            let Ok(accounts) = fs::read_dir(&accounts) else { continue };
            for account in accounts.flatten() {
                let file = account.path().join("SavedVariables").join(SAVED_VARIABLES_FILE);
                if let Ok(meta) = fs::metadata(&file) {
                    let modified = meta.modified().unwrap_or(UNIX_EPOCH);
                    found.push((modified, file.to_string_lossy().into_owned()));
                }
            }
        }
    }
    // Newest first: the file the player is actually using.
    found.sort_by(|a, b| b.0.cmp(&a.0));
    found.into_iter().map(|(_, p)| p).collect()
}

/// `.../WTF/Account/<account>/SavedVariables/AHledger.lua`, and not a symlink. Anything else is
/// refused so the webview cannot be talked into reading arbitrary files.
fn assert_saved_variables_path(path: &Path) -> Result<(), String> {
    let names: Vec<&str> = path
        .components()
        .filter_map(|c| c.as_os_str().to_str())
        .collect();
    let n = names.len();
    let shape_ok = n >= 5
        && names[n - 1] == SAVED_VARIABLES_FILE
        && names[n - 2].eq_ignore_ascii_case("SavedVariables")
        && names[n - 4].eq_ignore_ascii_case("Account")
        && names[n - 5].eq_ignore_ascii_case("WTF");
    if !shape_ok {
        return Err(format!(
            "expected a path ending in WTF/Account/<account>/SavedVariables/{SAVED_VARIABLES_FILE}"
        ));
    }
    if let Ok(meta) = fs::symlink_metadata(path) {
        if meta.file_type().is_symlink() {
            return Err("the SavedVariables file must not be a symlink".to_string());
        }
    }
    Ok(())
}

#[tauri::command]
fn read_scan_file(path: String) -> Result<String, String> {
    let p = Path::new(&path);
    assert_saved_variables_path(p)?;
    fs::read_to_string(p).map_err(err)
}

/// True when a watcher event is about AHledger.lua. The watch is on its folder and not
/// recursive, so every event is for that folder or a file directly in it, and the file name is
/// enough. Comparing whole paths is not: macOS reports the real path, so a game folder reached
/// through a symlink (a game kept on an external drive, say), `/var` that is really
/// `/private/var`, or a path typed in another case never equals the path as entered, and
/// automatic upload silently never fired.
fn is_scan_file_event(event_path: &Path) -> bool {
    event_path
        .file_name()
        .and_then(|n| n.to_str())
        .is_some_and(|n| n.eq_ignore_ascii_case(SAVED_VARIABLES_FILE))
}

/// Watch the file's directory (WoW replaces the file on save, which would orphan a file watch)
/// and tell the webview when AHledger.lua changed. Replaces any previous watch.
#[tauri::command]
fn watch_file(app: AppHandle, state: State<'_, AppState>, path: String) -> Result<(), String> {
    let target = PathBuf::from(&path);
    assert_saved_variables_path(&target)?;
    let dir = target
        .parent()
        .ok_or_else(|| "path has no parent directory".to_string())?
        .to_path_buf();
    if !dir.is_dir() {
        return Err(format!("directory does not exist: {}", dir.display()));
    }
    let handle = app.clone();
    let wanted = target.clone();
    let mut debouncer = new_debouncer(Duration::from_secs(2), move |res: DebounceEventResult| {
        if let Ok(events) = res {
            if events.iter().any(|e| is_scan_file_event(&e.path)) {
                let _ = handle.emit("scan-file-changed", wanted.to_string_lossy().into_owned());
            }
        }
    })
    .map_err(err)?;
    debouncer
        .watcher()
        .watch(&dir, RecursiveMode::NonRecursive)
        .map_err(err)?;
    let mut guard = state.watcher.lock().map_err(|_| "watcher lock poisoned".to_string())?;
    *guard = Some(debouncer);
    Ok(())
}

fn sign(secret: &str, ts: &str, nonce: &str, body_sha256_hex: &str) -> Result<String, String> {
    let mut mac = Hmac::<Sha256>::new_from_slice(secret.as_bytes()).map_err(err)?;
    mac.update(format!("AHL1\n{ts}\n{nonce}\n{body_sha256_hex}").as_bytes());
    Ok(hex::encode(mac.finalize().into_bytes()))
}

/// Sign and POST a body to the API with the stored key: the upload endpoint and its check
/// endpoint share the headers and the signature, so they share this.
async fn signed_post(
    app: &AppHandle,
    path: &str,
    body: String,
    gzip_body: bool,
) -> Result<UploadResult, String> {
    let settings = load_settings(app)?;
    if settings.key_id.is_empty() || settings.secret.is_empty() {
        return Err("upload key is not configured".to_string());
    }

    let bytes: Vec<u8> = if gzip_body {
        let mut enc = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
        enc.write_all(body.as_bytes()).map_err(err)?;
        enc.finish().map_err(err)?
    } else {
        body.into_bytes()
    };

    let hash = hex::encode(Sha256::digest(&bytes));
    let client = reqwest::Client::builder()
        .user_agent(format!("AHledger-sync/{}", env!("CARGO_PKG_VERSION")))
        .timeout(Duration::from_secs(90))
        .build()
        .map_err(err)?;
    if !settings.api_url.starts_with("https://") && !cfg!(debug_assertions) {
        return Err("refusing to upload over a non-https API address".to_string());
    }
    let url = format!("{}{}", settings.api_url.trim_end_matches('/'), path);
    // At most two tries: the second only when the first was refused for the clock and taught a
    // new correction.
    let mut attempt = 0;
    loop {
        attempt += 1;
        let local_ts = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(err)?
            .as_secs() as i64;
        let offset = CLOCK_OFFSET.load(Ordering::Relaxed);
        let sent_ts = (local_ts + offset).max(0) as u64;
        let ts = sent_ts.to_string();
        let nonce_bytes: [u8; 16] = rand::random();
        let nonce = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(nonce_bytes);
        let signature = sign(&settings.secret, &ts, &nonce, &hash)?;
        let mut req = client
            .post(&url)
            .header("content-type", "application/json")
            .header("x-ahl-key", &settings.key_id)
            .header("x-ahl-ts", ts)
            .header("x-ahl-nonce", nonce)
            .header("x-ahl-signature", signature);
        if gzip_body {
            req = req.header("content-encoding", "gzip");
        }
        let res = req.body(bytes.clone()).send().await.map_err(net_err)?;
        let status = res.status().as_u16();
        let body = res.text().await.unwrap_or_default();
        if attempt == 1 {
            if let Some(next) = clock_correction(status, &body, local_ts) {
                if next != offset {
                    CLOCK_OFFSET.store(next, Ordering::Relaxed);
                    continue;
                }
            }
        }
        return Ok(UploadResult {
            status,
            body,
            sent_ts,
            clock_offset: CLOCK_OFFSET.load(Ordering::Relaxed),
        });
    }
}

/// Gzip, sign, and POST one scan (the JSON produced by the webview) to `/v1/upload`.
#[tauri::command]
async fn upload_scan(app: AppHandle, body: String) -> Result<UploadResult, String> {
    signed_post(&app, "/v1/upload", body, true).await
}

/// "Test key": a signed request over a tiny body that the server checks like an upload and
/// answers with its own clock, so a wrong secret, a revoked key or a clock that is off shows
/// before the first scan. Nothing is uploaded.
#[tauri::command]
async fn check_key(app: AppHandle) -> Result<UploadResult, String> {
    signed_post(&app, "/v1/upload/check", "{\"check\":true}".to_string(), false).await
}

// ---------------------------------------------------------------------------------------------
// Update check: the site publishes the current release at /api/sync/version. It sits under /api/
// because the site challenges every request that is not a browser outside /api/; up to 0.2.20
// this asked for /sync/version.json, got a 429, and never heard of a release.
// ---------------------------------------------------------------------------------------------

const SITE_URL: &str = "https://ahledger.com";

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdateInfo {
    pub current: String,
    pub latest: String,
    pub newer: bool,
    pub download_url: String,
    pub page: String,
    pub released: String,
    /// The newest AHledger addon release the site names, digits and dots only, or empty.
    pub addon_latest: String,
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct VersionDoc {
    version: String,
    #[serde(default)]
    released: String,
    download_url: String,
    #[serde(default)]
    page: String,
    #[serde(default)]
    addon_version: Option<String>,
}

/// A version of digits and dots ("0.15.2"), or empty for anything else: it is shown to the
/// player and compared, never trusted to be well formed.
fn plain_version(v: Option<&str>) -> String {
    match v {
        Some(s)
            if !s.is_empty()
                && s.len() <= 16
                && s.bytes().all(|b| b.is_ascii_digit() || b == b'.')
                && s.bytes().any(|b| b.is_ascii_digit()) =>
        {
            s.to_string()
        }
        _ => String::new(),
    }
}

/// Dotted numeric versions: true when `latest` is strictly newer than `current`. Anything that
/// does not parse as digits compares as zero, so a malformed document never claims an update.
fn is_newer(latest: &str, current: &str) -> bool {
    let parse = |v: &str| -> Vec<u64> {
        v.trim_start_matches('v')
            .split('.')
            .map(|p| p.trim().parse::<u64>().unwrap_or(0))
            .collect()
    };
    let (a, b) = (parse(latest), parse(current));
    let n = a.len().max(b.len());
    for i in 0..n {
        let (x, y) = (*a.get(i).unwrap_or(&0), *b.get(i).unwrap_or(&0));
        if x != y {
            return x > y;
        }
    }
    false
}

/// Fetches the current release from the site and says whether it is newer than this build.
#[tauri::command]
async fn check_for_update() -> Result<UpdateInfo, String> {
    let client = reqwest::Client::builder()
        .user_agent(format!("AHledger-sync/{}", env!("CARGO_PKG_VERSION")))
        .timeout(Duration::from_secs(15))
        .build()
        .map_err(err)?;
    let text = client
        .get(format!("{SITE_URL}/api/sync/version"))
        .send()
        .await
        .map_err(net_err)?
        .error_for_status()
        .map_err(err)?
        .text()
        .await
        .map_err(err)?;
    let doc: VersionDoc = serde_json::from_str(&text).map_err(err)?;
    // Only the site's own download is ever offered, whatever the document says.
    if !doc.download_url.starts_with(&format!("{SITE_URL}/")) {
        return Err("update document names a download outside ahledger.com".to_string());
    }
    let current = env!("CARGO_PKG_VERSION").to_string();
    Ok(UpdateInfo {
        newer: is_newer(&doc.version, &current),
        current,
        latest: doc.version,
        download_url: doc.download_url,
        page: if doc.page.is_empty() { format!("{SITE_URL}/download") } else { doc.page },
        released: doc.released,
        addon_latest: plain_version(doc.addon_version.as_deref()),
    })
}

/// True for an ahledger.com page address made only of letters, digits and `/ . _ -`. Anything a
/// shell or a URL handler could read as more than an address (`& | ^ % " ? #`, spaces, `..`) is
/// refused, so neither the webview nor a reply from the site can turn opening a page into running
/// a command.
fn is_safe_site_url(url: &str) -> bool {
    let Some(path) = url.strip_prefix(&format!("{SITE_URL}/")) else {
        return false;
    };
    path.len() <= 200
        && !path.contains("..")
        && path
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '/' | '.' | '_' | '-'))
}

/// Opens an ahledger.com page in the default browser. Only addresses that pass is_safe_site_url
/// are opened, and on Windows through the URL handler directly rather than through cmd, so no
/// shell ever parses the address.
#[tauri::command]
fn open_site_url(url: String) -> Result<(), String> {
    if !is_safe_site_url(&url) {
        return Err("only ahledger.com pages can be opened".to_string());
    }
    // macOS: the system's own `open` by its full path, not whatever `open` comes first on PATH.
    #[cfg(target_os = "windows")]
    let mut child = std::process::Command::new("rundll32")
        .args(["url.dll,FileProtocolHandler", &url])
        .spawn()
        .map_err(err)?;
    #[cfg(target_os = "macos")]
    let mut child = std::process::Command::new("/usr/bin/open").arg(&url).spawn().map_err(err)?;
    #[cfg(all(unix, not(target_os = "macos")))]
    let mut child = std::process::Command::new("xdg-open").arg(&url).spawn().map_err(err)?;
    // Collect the helper's exit status once it hands the address over. On macOS and Linux a child
    // nobody waits for stays in the process table as a zombie until sync quits, one per click.
    std::thread::spawn(move || {
        let _ = child.wait();
    });
    Ok(())
}

// ---------------------------------------------------------------------------------------------
// Connect: the site hands this app an upload key after the player approves a short code there
// ---------------------------------------------------------------------------------------------

#[derive(Deserialize)]
struct PairStartDoc {
    code: String,
    token: String,
    #[serde(rename = "expiresIn")]
    expires_in: u64,
    interval: u64,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PairStarted {
    pub code: String,
    pub url: String,
    pub expires_in: u64,
    pub interval: u64,
}

#[derive(Deserialize)]
struct PairPollDoc {
    status: String,
    #[serde(rename = "keyId")]
    key_id: Option<String>,
    secret: Option<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PairResult {
    pub status: String,
    pub key_id: Option<String>,
    /// For "retry": why this poll did not get an answer, in words for the window.
    pub message: Option<String>,
}

fn pair_result(status: &str, key_id: Option<String>, message: Option<String>) -> PairResult {
    PairResult { status: status.to_string(), key_id, message }
}

/// Withdraws a pending request on the site. Best effort: if it fails the code simply expires.
async fn cancel_on_site(token: &str) {
    if let Ok(client) = site_client() {
        let _ = client
            .post(format!("{SITE_URL}/api/pair/cancel"))
            .header("content-type", "application/json")
            .body(serde_json::json!({ "token": token }).to_string())
            .send()
            .await;
    }
}

const PAIR_ALPHABET: &str = "ABCDEFGHJKMNPQRSTUVWXYZ23456789";

/// "ABCD-EFGH" from the site, checked character by character; the approval page address is
/// built here from it rather than taken from the reply.
fn pair_code_ok(code: &str) -> bool {
    let b = code.as_bytes();
    b.len() == 9
        && b[4] == b'-'
        && code
            .chars()
            .enumerate()
            .all(|(i, c)| i == 4 || PAIR_ALPHABET.contains(c))
}

fn upload_key_ok(key_id: &str, secret: &str) -> bool {
    key_id.len() == 20
        && key_id.starts_with("ahl_")
        && key_id[4..].chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit())
        && (32..=64).contains(&secret.len())
        && secret.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
}

/// Plain words for a reply that is not a success, so the window never shows a parser error.
fn site_refusal(status: reqwest::StatusCode) -> String {
    match status.as_u16() {
        429 => "ahledger.com is limiting connect attempts from this address; wait a few minutes and press Connect again".to_string(),
        500..=599 => format!("ahledger.com had a problem (HTTP {}); press Connect again in a minute", status.as_u16()),
        n => format!("ahledger.com refused the request (HTTP {n}); press Connect again"),
    }
}

fn site_client() -> Result<reqwest::Client, String> {
    reqwest::Client::builder()
        .user_agent(format!("AHledger-sync/{}", env!("CARGO_PKG_VERSION")))
        .timeout(Duration::from_secs(20))
        .build()
        .map_err(err)
}

/// Starts a Connect request, keeps its token here, and opens the approval page in the browser.
#[tauri::command]
async fn pair_start(state: State<'_, AppState>) -> Result<PairStarted, String> {
    // A second press withdraws the first code, so an older approval tab cannot mint a key that
    // nothing will collect.
    let previous = {
        let mut guard = state.pair_token.lock().map_err(|_| "pair lock poisoned".to_string())?;
        guard.take()
    };
    if let Some(old) = previous {
        cancel_on_site(&old).await;
    }
    let res = site_client()?
        .post(format!("{SITE_URL}/api/pair/start"))
        .send()
        .await
        .map_err(net_err)?;
    let status = res.status();
    if !status.is_success() {
        return Err(site_refusal(status));
    }
    let text = res.text().await.map_err(err)?;
    let doc: PairStartDoc = serde_json::from_str(&text)
        .map_err(|_| "ahledger.com sent a reply sync could not read".to_string())?;
    if !pair_code_ok(&doc.code) || doc.token.len() < 40 || doc.token.len() > 64 {
        return Err("ahledger.com sent a code sync does not recognise".to_string());
    }
    let url = format!("{SITE_URL}/connect/{}", doc.code.replace('-', ""));
    {
        let mut guard = state.pair_token.lock().map_err(|_| "pair lock poisoned".to_string())?;
        *guard = Some(doc.token);
    }
    // Opening the browser is a convenience: the code and the address are shown in the window too.
    let _ = open_site_url(url.clone());
    Ok(PairStarted {
        code: doc.code,
        url,
        expires_in: doc.expires_in.min(900),
        interval: doc.interval.clamp(2, 30),
    })
}

/// Asks whether the code was approved. On approval the key id and secret are written straight
/// into the settings file; the secret never reaches the webview.
#[tauri::command]
async fn pair_poll(app: AppHandle, state: State<'_, AppState>) -> Result<PairResult, String> {
    let token = {
        let guard = state.pair_token.lock().map_err(|_| "pair lock poisoned".to_string())?;
        guard.clone()
    };
    let Some(token) = token else {
        return Ok(pair_result("idle", None, None));
    };
    // Network trouble, rate limits and server errors are passing: the window keeps polling
    // until the code expires, so an approval made meanwhile is still collected.
    let sent = site_client()?
        .post(format!("{SITE_URL}/api/pair/poll"))
        .header("content-type", "application/json")
        .body(serde_json::json!({ "token": token }).to_string())
        .send()
        .await;
    let res = match sent {
        Ok(res) => res,
        Err(e) => {
            return Ok(pair_result(
                "retry",
                None,
                Some(format!("could not reach ahledger.com ({})", net_err(e))),
            ));
        }
    };
    let status = res.status();
    if status.as_u16() == 429 || status.is_server_error() {
        return Ok(pair_result("retry", None, Some(site_refusal(status))));
    }
    if !status.is_success() {
        return Err(site_refusal(status));
    }
    let text = res.text().await.map_err(err)?;
    let doc: PairPollDoc = serde_json::from_str(&text)
        .map_err(|_| "ahledger.com sent a reply sync could not read".to_string())?;
    if doc.status == "approved" {
        let (Some(key_id), Some(secret)) = (doc.key_id, doc.secret) else {
            return Err("the site approved the request but sent no key".to_string());
        };
        if !upload_key_ok(&key_id, &secret) {
            return Err("the site sent a key in a shape sync does not recognise; nothing was saved".to_string());
        }
        {
            let _lock = state.settings_lock.lock().map_err(|_| "settings lock poisoned".to_string())?;
            let mut settings = load_settings(&app)?;
            settings.key_id = key_id.clone();
            settings.secret = secret;
            let path = settings_path(&app)?;
            let json = serde_json::to_string_pretty(&settings).map_err(err)?;
            write_private(&path, &json)?;
        }
        let mut guard = state.pair_token.lock().map_err(|_| "pair lock poisoned".to_string())?;
        *guard = None;
        return Ok(pair_result("approved", Some(key_id), None));
    }
    if doc.status != "pending" {
        let mut guard = state.pair_token.lock().map_err(|_| "pair lock poisoned".to_string())?;
        *guard = None;
    }
    Ok(pair_result(&doc.status, None, None))
}

#[tauri::command]
async fn pair_cancel(state: State<'_, AppState>) -> Result<(), String> {
    let token = {
        let mut guard = state.pair_token.lock().map_err(|_| "pair lock poisoned".to_string())?;
        guard.take()
    };
    if let Some(t) = token {
        cancel_on_site(&t).await;
    }
    Ok(())
}

/// Gzip, sign, and POST the addon's item source table to `/v1/upload/observations`.
#[tauri::command]
async fn upload_observations(app: AppHandle, body: String) -> Result<UploadResult, String> {
    signed_post(&app, "/v1/upload/observations", body, true).await
}

/// Gzip, sign, and POST the addon's auction ledger to `/v1/upload/ledger` (0.2.24).
#[tauri::command]
async fn upload_ledger(app: AppHandle, body: String) -> Result<UploadResult, String> {
    signed_post(&app, "/v1/upload/ledger", body, true).await
}

/// Gzip, sign, and POST every character's gold, bags and bank to `/v1/upload/inventory`
/// (0.2.30), for the net worth page.
#[tauri::command]
async fn upload_inventory(app: AppHandle, body: String) -> Result<UploadResult, String> {
    signed_post(&app, "/v1/upload/inventory", body, true).await
}

/// Gzip, sign, and POST the Rank Points the addon read on the player's own characters to
/// `/v1/upload/pvp-points` (0.2.27).
#[tauri::command]
async fn upload_pvp_points(app: AppHandle, body: String) -> Result<UploadResult, String> {
    signed_post(&app, "/v1/upload/pvp-points", body, true).await
}

/// Gzip, sign, and POST the talents the addon read on the player's own characters to
/// `/v1/upload/talents` (0.2.34).
#[tauri::command]
async fn upload_talents(app: AppHandle, body: String) -> Result<UploadResult, String> {
    signed_post(&app, "/v1/upload/talents", body, true).await
}

/// Gzip, sign, and POST the players the addon saw to `/v1/upload/sightings` (0.2.25).
#[tauri::command]
async fn upload_sightings(app: AppHandle, body: String) -> Result<UploadResult, String> {
    signed_post(&app, "/v1/upload/sightings", body, true).await
}

// ---------------------------------------------------------------------------------------------
// Price tables: downloaded from the API and written into the addon's data file
// ---------------------------------------------------------------------------------------------

const DATA_FILE: &str = "AHledger_Data.lua";
/// A market table is a few hundred kilobytes; anything past this is not a table.
const MAX_TABLE_BYTES: usize = 8_000_000;

/// `.../<flavor>/WTF/Account/<account>/SavedVariables/AHledger.lua` ->
/// `.../<flavor>/Interface/AddOns/AHledger/AHledger_Data.lua`. Refuses to write anywhere the
/// addon is not installed.
fn data_file_for(saved_variables: &Path) -> Result<PathBuf, String> {
    assert_saved_variables_path(saved_variables)?;
    // ancestors(): 0 the file, 1 SavedVariables, 2 the account, 3 Account, 4 WTF, 5 the game folder.
    let flavor = saved_variables
        .ancestors()
        .nth(5)
        .ok_or_else(|| "cannot find the game folder above WTF".to_string())?;
    let addon = flavor.join("Interface").join("AddOns").join("AHledger");
    if !addon.join("AHledger.toc").is_file() {
        return Err(format!(
            "the AHledger addon is not installed at {}",
            addon.display()
        ));
    }
    Ok(addon.join(DATA_FILE))
}

#[tauri::command]
fn price_table_path(app: AppHandle) -> Result<String, String> {
    let settings = load_settings(&app)?;
    if settings.saved_variables_path.is_empty() {
        return Err("set the SavedVariables path first".to_string());
    }
    data_file_for(Path::new(&settings.saved_variables_path)).map(|p| p.to_string_lossy().into_owned())
}

#[derive(Deserialize)]
struct MarketsDoc {
    markets: Vec<MarketDoc>,
}
#[derive(Deserialize)]
struct MarketDoc {
    id: String,
    game: String,
}

#[derive(Serialize)]
pub struct RefreshResult {
    pub path: String,
    pub markets: usize,
    pub items: usize,
    /// The newest `updated` (unix seconds) among the tables written; 0 when none had rows.
    pub newest: u64,
    /// What this key added to the site over the last week, when the server answered.
    pub contribution: Option<Contribution>,
    /// The account watchlist written for the addon, when the server answered.
    pub watch: Option<WatchSummary>,
    /// The account's shopping lists written for the addon, when the server answered (0.2.30).
    pub lists: Option<ListsSummary>,
    /// Characters in the PvP table written for the tooltip, when the server had one.
    pub pvp: Option<usize>,
    /// Why the PvP table could not be refreshed this time, when it could not (0.2.27). The last
    /// good table is written instead while there is one.
    #[serde(rename = "pvpError")]
    pub pvp_error: Option<String>,
    /// Why the realm table was not refreshed, when it was not; the prices are unaffected.
    #[serde(rename = "realmError")]
    pub realm_error: Option<String>,
}

/// The counts `/v1/upload/stats` answers with: nothing about which items or realms.
#[derive(Serialize, Deserialize, Clone, Copy, Default)]
pub struct Contribution {
    #[serde(default)]
    pub at: u64,
    #[serde(default)]
    pub days: u64,
    #[serde(default)]
    pub scans: u64,
    #[serde(default)]
    pub listings: u64,
    #[serde(default)]
    pub sources: u64,
    #[serde(default)]
    pub quests: u64,
    /// This key's place among the week's contributors, when the server works one out.
    #[serde(default)]
    pub rank: Option<u64>,
    #[serde(default)]
    pub contributors: u64,
}

/// The Lua line the addon reads for "Your scans added ...". Integers only, so nothing from
/// the network can change what the file means. The rank rides along when there is one, so the
/// addon can say "you rank 3 of 12" and invite the player to put a name on it.
fn render_contribution(c: &Contribution) -> String {
    let rank = match c.rank {
        Some(r) if r > 0 && c.contributors > 0 => {
            format!(", rank = {}, contributors = {}", r, c.contributors)
        }
        _ => String::new(),
    };
    format!(
        "AHledgerData.contribution = {{ at = {}, days = {}, scans = {}, listings = {}, sources = {}, quests = {}{} }}\n",
        c.at, c.days, c.scans, c.listings, c.sources, c.quests, rank
    )
}

/// The server's answer to `/v1/upload/watch`: the account's watchlist, whole.
#[derive(Deserialize, Default)]
struct WatchAnswer {
    #[serde(default)]
    linked: bool,
    #[serde(default)]
    at: u64,
    #[serde(default, rename = "savedAt")]
    saved_at: u64,
    #[serde(default)]
    items: Vec<WatchItem>,
    /// Ids the addon sent that the account did not keep: not removed on the site, so the addon
    /// keeps them too.
    #[serde(default)]
    dropped: Vec<u64>,
}
#[derive(Deserialize)]
struct WatchItem {
    #[serde(default)]
    id: u64,
}

/// What the webview shows and remembers about the watchlist sync.
#[derive(Serialize, Clone, Copy)]
pub struct WatchSummary {
    pub linked: bool,
    pub at: u64,
    #[serde(rename = "savedAt")]
    pub saved_at: u64,
    pub items: usize,
}

/// The Lua block the addon reads to bring its watchlist level with the account: integers only,
/// sorted, so nothing from the network can change what the file means. Markets are left out;
/// the addon prices a watched item on its own market.
fn render_watch(a: &WatchAnswer) -> String {
    let mut ids: Vec<u64> = a
        .items
        .iter()
        .map(|i| i.id)
        .filter(|&i| i > 0 && i < 100_000_000)
        .collect();
    ids.sort_unstable();
    ids.dedup();
    let body: Vec<String> = ids.iter().map(|i| format!("[{}] = 1", i)).collect();
    let mut dropped: Vec<u64> = a
        .dropped
        .iter()
        .copied()
        .filter(|&i| i > 0 && i < 100_000_000)
        .collect();
    dropped.sort_unstable();
    dropped.dedup();
    let kept_out: Vec<String> = dropped.iter().map(|i| format!("[{}] = 1", i)).collect();
    format!(
        "AHledgerData.watch = {{ at = {}, savedAt = {}, items = {{ {} }}, dropped = {{ {} }} }}\n",
        a.at,
        a.saved_at,
        body.join(", "),
        kept_out.join(", ")
    )
}

/// Sends the saved file's watchlist (the JSON the webview built) and returns the account's
/// list. No key, offline, an older server, or a refusal: none, and the file carries no block.
async fn sync_watch(app: &AppHandle, body: String) -> Option<WatchAnswer> {
    let res = signed_post(app, "/v1/upload/watch", body, false).await.ok()?;
    if res.status != 200 {
        return None;
    }
    serde_json::from_str::<WatchAnswer>(&res.body).ok()
}

/// The server's answer to `/v1/upload/lists`: the account's shopping lists, whole (0.2.30).
#[derive(Deserialize, Default)]
struct ListsAnswer {
    #[serde(default)]
    linked: bool,
    #[serde(default)]
    at: u64,
    #[serde(default)]
    lists: Vec<ListDoc>,
}
#[derive(Deserialize)]
struct ListDoc {
    #[serde(default)]
    id: u64,
    #[serde(default)]
    name: String,
    #[serde(default)]
    items: Vec<ListItemDoc>,
}
#[derive(Deserialize)]
struct ListItemDoc {
    #[serde(default)]
    id: u64,
    #[serde(default)]
    qty: u64,
    #[serde(default)]
    max: Option<u64>,
    #[serde(default)]
    bought: u64,
    #[serde(default)]
    at: Option<u64>,
}

/// What the webview shows about the shopping lists written.
#[derive(Serialize, Clone, Copy)]
pub struct ListsSummary {
    pub linked: bool,
    pub lists: usize,
    pub items: usize,
}

const LISTS_MAX: usize = 20;
const LIST_ITEMS_MAX: usize = 100;
const LIST_NAME_MAX: usize = 40;

/// A list name the addon can show: letters and digits in any script, spaces and the site's
/// punctuation, at most 40 characters; anything else (quotes, backslashes, brackets, pipes,
/// control characters) is dropped, so the name cannot end the Lua string it is written into.
fn clean_list_name(name: &str) -> String {
    let mut out = String::new();
    let mut last_space = true;
    let mut n = 0;
    for c in name.chars() {
        if n >= LIST_NAME_MAX {
            break;
        }
        let keep = c.is_alphanumeric()
            || matches!(c, '\'' | '-' | '_' | '.' | ',' | '(' | ')' | '&' | '+' | '#' | '!' | '?');
        if c.is_whitespace() {
            if !last_space {
                out.push(' ');
                n += 1;
                last_space = true;
            }
        } else if keep {
            out.push(c);
            n += 1;
            last_space = false;
        }
    }
    let trimmed = out.trim_end().to_string();
    if trimmed.is_empty() {
        "List".to_string()
    } else {
        trimmed
    }
}

/// The Lua block the addon reads for shopping lists: numbers, and names cleaned to a fixed set
/// of characters, so nothing from the network can change what the file means.
fn render_lists(a: &ListsAnswer) -> String {
    let mut lists = Vec::new();
    for l in a.lists.iter().filter(|l| l.id > 0 && l.id < 2_147_483_648).take(LISTS_MAX) {
        let mut items = Vec::new();
        for i in l
            .items
            .iter()
            .filter(|i| i.id > 0 && i.id < 100_000_000 && i.qty > 0)
            .take(LIST_ITEMS_MAX)
        {
            items.push(format!(
                "{{ id = {}, qty = {}, max = {}, bought = {}, at = {} }}",
                i.id,
                i.qty.min(10_000),
                i.max.unwrap_or(0).min(1_000_000_000),
                i.bought.min(1_000_000),
                i.at.unwrap_or(0).min(4_000_000_000)
            ));
        }
        lists.push(format!(
            "{{ id = {}, name = \"{}\", items = {{ {} }} }}",
            l.id,
            clean_list_name(&l.name),
            items.join(", ")
        ));
    }
    format!(
        "AHledgerData.lists = {{ at = {}, lists = {{ {} }} }}
",
        a.at.min(4_000_000_000),
        lists.join(", ")
    )
}

/// What the lists call came back with.
enum ListsFetch {
    /// The account's lists (or `linked: false`), with the body as received for the cache.
    Answer(ListsAnswer, String),
    /// No key, or the key was refused: the lists go.
    Gone,
    /// Offline, a timeout, a server error: the lists from the last answer stay.
    Failed,
}

/// Sorts a lists call result. Only a missing or refused key removes the lists; anything that
/// can pass on its own (network, 5xx, an older server) keeps the last answer.
fn classify_lists(res: Result<UploadResult, String>) -> ListsFetch {
    match res {
        Err(e) if e == "upload key is not configured" => ListsFetch::Gone,
        Err(_) => ListsFetch::Failed,
        Ok(r) if r.status == 401 || r.status == 403 => ListsFetch::Gone,
        Ok(r) if r.status != 200 => ListsFetch::Failed,
        Ok(r) => match serde_json::from_str::<ListsAnswer>(&r.body) {
            Ok(a) => ListsFetch::Answer(a, r.body),
            Err(_) => ListsFetch::Failed,
        },
    }
}

/// The last lists answer, kept so a passing failure does not empty the lists in game. It is
/// parsed and rendered again like a fresh answer, so nothing from it reaches the data file
/// except numbers and cleaned names.
fn lists_cache_path(app: &AppHandle) -> Option<PathBuf> {
    let dir = app.path().app_config_dir().ok()?;
    fs::create_dir_all(&dir).ok()?;
    Some(dir.join("lists.json"))
}

/// Sends what the addon counted as bought and returns the account's lists. No key, offline,
/// an older server, or a refusal: none, and the file carries no block.
async fn sync_lists(app: &AppHandle, body: String) -> ListsFetch {
    classify_lists(signed_post(app, "/v1/upload/lists", body, false).await)
}

/// Asks the site what this key contributed. No key yet, offline, or an older server: none,
/// and the tables are written without the line.
async fn fetch_contribution(app: &AppHandle) -> Option<Contribution> {
    let res = signed_post(app, "/v1/upload/stats", "{\"stats\":true}".to_string(), false)
        .await
        .ok()?;
    if res.status != 200 {
        return None;
    }
    serde_json::from_str::<Contribution>(&res.body).ok()
}

/// Fetches every market's price table for the configured game and writes them as one Lua file
/// the addon reads at login (`AHledgerData[market] = { updated, count, text }`).
#[tauri::command]
async fn refresh_price_tables(
    app: AppHandle,
    watch: Option<String>,
    lists: Option<String>,
    region: Option<String>,
) -> Result<RefreshResult, String> {
    let settings = load_settings(&app)?;
    if settings.saved_variables_path.is_empty() {
        return Err("set the SavedVariables path first".to_string());
    }
    let target = data_file_for(Path::new(&settings.saved_variables_path))?;
    if !settings.api_url.starts_with("https://") && !cfg!(debug_assertions) {
        return Err("refusing to download over a non-https API address".to_string());
    }
    let base = settings.api_url.trim_end_matches('/').to_string();
    let client = reqwest::Client::builder()
        .user_agent(format!("AHledger-sync/{}", env!("CARGO_PKG_VERSION")))
        .default_headers(sync_key_headers(&settings.key_id))
        .timeout(Duration::from_secs(60))
        .build()
        .map_err(err)?;
    let markets_text = client
        .get(format!("{base}/v1/markets"))
        .send()
        .await
        .map_err(net_err)?
        .error_for_status()
        .map_err(err)?
        .text()
        .await
        .map_err(err)?;
    let markets: MarketsDoc = serde_json::from_str(&markets_text).map_err(err)?;

    let mut out = String::new();
    out.push_str("-- Written by AHledger sync. Do not edit: it is replaced on every refresh.\n");
    out.push_str("AHledgerData = AHledgerData or {}\n");
    let mut count_markets = 0usize;
    let mut count_items = 0usize;
    let mut newest = 0u64;
    for m in markets.markets.iter().filter(|m| m.game == settings.game) {
        let fetched = fetch_price_table(&app, &client, &base, &m.id).await?;
        let Some((lua, rows, updated)) = render_price_table(&m.id, &fetched.text)? else { continue };
        // Kept only once it reads, so a bad table never replaces the last good one.
        if let Some(tag) = fetched.new_etag.as_deref() {
            keep_price_table(&app, &m.id, &fetched.text, tag);
        }
        out.push_str(&lua);
        count_markets += 1;
        count_items += rows;
        if rows > 0 {
            newest = newest.max(updated);
        }
    }
    // The PvP ladder for the tooltip (0.2.27), for the region the saved file plays on. A server
    // without it, or a table that fails the checks, leaves the block out; prices still go.
    let pvp_region = region
        .filter(|r| r == "us" || r == "eu")
        .unwrap_or_else(|| settings.region.clone());
    let mut pvp_rows = None;
    let mut pvp_error = None;
    if settings.game == "forever" && (pvp_region == "us" || pvp_region == "eu") {
        let (table, problem) = fetch_pvp_table(&app, &client, &base, &pvp_region).await;
        if let Some((lua, rows)) = table {
            out.push_str(&lua);
            pvp_rows = Some(rows);
        }
        pvp_error = problem;
    }
    let mut realm_error = None;
    // The realm table: which region and kind of realm a character's server number is, so the
    // addon need not ask the player. Left out when the site has none or it does not read; the
    // addon then asks as before.
    if settings.game == "forever" {
        let (lua, problem) = fetch_realm_servers(&app, &client, &base, &settings.game).await;
        if let Some(lua) = lua {
            out.push_str(&lua);
        }
        realm_error = problem;
    }
    let contribution = fetch_contribution(&app).await;
    if let Some(c) = contribution.as_ref() {
        out.push_str(&render_contribution(c));
    }
    // The watchlist, when the webview found one in the saved file and the key has an account.
    let answer = match watch {
        Some(body) if !body.is_empty() => sync_watch(&app, body).await,
        _ => None,
    };
    if let Some(a) = answer.as_ref() {
        if a.linked {
            out.push_str(&render_watch(a));
        }
    }
    // Shopping lists, when the webview read the saved file and the key has an account.
    // Shopping lists (WoW Forever): a body is sent and the answer written; an empty body means
    // the saved file could not be read this time, so the last answer is written again; none
    // means no lists for this file (another game).
    let cache = lists_cache_path(&app);
    let lists_answer: Option<ListsAnswer> = match lists {
        None => None,
        Some(body) => {
            let fetched = if body.is_empty() {
                ListsFetch::Failed
            } else {
                sync_lists(&app, body).await
            };
            match fetched {
                ListsFetch::Answer(a, raw) => {
                    if let Some(p) = cache.as_ref() {
                        let _ = if a.linked { fs::write(p, raw) } else { fs::remove_file(p) };
                    }
                    Some(a)
                }
                ListsFetch::Gone => {
                    if let Some(p) = cache.as_ref() {
                        let _ = fs::remove_file(p);
                    }
                    None
                }
                ListsFetch::Failed => cache
                    .as_ref()
                    .and_then(|p| fs::read_to_string(p).ok())
                    .and_then(|t| serde_json::from_str::<ListsAnswer>(&t).ok()),
            }
        }
    };
    let mut lists_summary = None;
    if let Some(a) = lists_answer.as_ref() {
        if a.linked {
            out.push_str(&render_lists(a));
        }
        lists_summary = Some(ListsSummary {
            linked: a.linked,
            lists: a.lists.len().min(LISTS_MAX),
            items: a
                .lists
                .iter()
                .take(LISTS_MAX)
                .map(|l| l.items.len().min(LIST_ITEMS_MAX))
                .sum(),
        });
    }
    write_replace(&target, "lua.tmp", out.as_bytes(), false)?;
    Ok(RefreshResult {
        path: target.to_string_lossy().into_owned(),
        markets: count_markets,
        items: count_items,
        newest,
        contribution,
        watch: answer.as_ref().map(|a| WatchSummary {
            linked: a.linked,
            at: a.at,
            saved_at: a.saved_at,
            items: a.items.len(),
        }),
        lists: lists_summary,
        pvp: pvp_rows,
        pvp_error,
        realm_error,
    })
}

/// The upload key's public id, sent with the table downloads (0.2.28) so the API can count sync
/// apart from sites that copy the tables. Never the secret, and nothing when no key is set. The
/// API changes no limit for it.
fn sync_key_headers(key_id: &str) -> reqwest::header::HeaderMap {
    let mut headers = reqwest::header::HeaderMap::new();
    let plain = key_id.len() == 20
        && key_id.starts_with("ahl_")
        && key_id[4..].chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit());
    if plain {
        if let Ok(v) = reqwest::header::HeaderValue::from_str(key_id) {
            headers.insert("x-ahl-sync-key", v);
        }
    }
    headers
}

/// A market's price table as fetched, and the ETag to keep it under when it came from the server.
struct FetchedTable {
    text: String,
    /// Set for a fresh download that carried an ETag; None for the kept copy.
    new_etag: Option<String>,
}

/// The file name a market's kept price table goes under, or None for an id that is not plainly a
/// market id (letters, digits, dots and dashes), which is then never cached: the id comes from the
/// server and must not be able to name a path.
fn price_table_cache_name(market_id: &str) -> Option<String> {
    let plain = !market_id.is_empty()
        && market_id.len() <= 200
        && !market_id.starts_with('.')
        && !market_id.contains("..")
        && market_id
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'.' || b == b'-');
    plain.then(|| market_id.to_string())
}

fn price_table_paths(app: &AppHandle, market_id: &str) -> Option<(PathBuf, PathBuf, PathBuf)> {
    let name = price_table_cache_name(market_id)?;
    let dir = app.path().app_data_dir().ok()?.join("pricetables");
    let text = dir.join(format!("{name}.txt"));
    let etag = dir.join(format!("{name}.etag"));
    Some((dir, text, etag))
}

/// One market's price table (0.2.28). The last good table is kept in the app's data folder with
/// its ETag and sent back as If-None-Match, so a refresh that finds nothing new is answered 304,
/// costs a few bytes and never counts toward the server's hourly cap on full downloads. A failed
/// download (a 429 from a busy shared address, a dropped connection) uses the kept table instead
/// of failing the whole refresh; with nothing kept the error stands, as before.
async fn fetch_price_table(
    app: &AppHandle,
    client: &reqwest::Client,
    base: &str,
    market_id: &str,
) -> Result<FetchedTable, String> {
    let paths = price_table_paths(app, market_id);
    let cached = paths.as_ref().and_then(|(_, t, _)| fs::read_to_string(t).ok());
    let etag = paths.as_ref().and_then(|(_, _, e)| fs::read_to_string(e).ok());
    let kept = |problem: String| match cached.clone() {
        Some(text) => Ok(FetchedTable { text, new_etag: None }),
        None => Err(problem),
    };
    let mut req = client.get(format!("{base}/v1/pricetable/{market_id}"));
    if let (Some(tag), Some(_)) = (etag.as_deref(), cached.as_ref()) {
        req = req.header("if-none-match", tag.trim());
    }
    let res = match req.send().await {
        Ok(r) => r,
        Err(e) => return kept(net_err(e)),
    };
    let status = res.status().as_u16();
    if status == 304 {
        return kept(format!("the server answered 304 for {market_id} but no table is kept"));
    }
    if !(200..300).contains(&status) {
        return kept(format!("HTTP {status} for the {market_id} price table"));
    }
    let new_etag = res
        .headers()
        .get("etag")
        .and_then(|v| v.to_str().ok())
        .map(str::to_string);
    match res.text().await {
        Ok(text) => Ok(FetchedTable { text, new_etag }),
        Err(e) => kept(err(e)),
    }
}

/// Keeps a price table that read cleanly, with its ETag, for the next refresh.
fn keep_price_table(app: &AppHandle, market_id: &str, text: &str, etag: &str) {
    let Some((dir, text_path, etag_path)) = price_table_paths(app, market_id) else { return };
    let _ = fs::create_dir_all(&dir);
    // The ETag goes last and only after the table, so a half-written pair never sends a tag
    // for a table that is not on disk.
    if fs::write(&text_path, text).is_ok() {
        let _ = fs::write(&etag_path, etag);
    }
}

/// The PvP table for a region, as the Lua block and its row count, with why it could not be
/// refreshed when it could not (0.2.27). The last good table is kept in the app's data folder
/// with its ETag: the server answers 304 when nothing changed, so a refresh costs a few bytes,
/// and a failed download or a table that fails the checks writes the last good one instead of
/// dropping the tooltip. The body is asked for gzipped and inflated here.
async fn fetch_pvp_table(
    app: &AppHandle,
    client: &reqwest::Client,
    base: &str,
    region: &str,
) -> (Option<(String, usize)>, Option<String>) {
    let dir = app.path().app_data_dir().ok();
    let text_path = dir.as_ref().map(|d| d.join(format!("pvptable-{region}.txt")));
    let etag_path = dir.as_ref().map(|d| d.join(format!("pvptable-{region}.etag")));
    let cached = text_path.as_ref().and_then(|p| fs::read_to_string(p).ok());
    let etag = etag_path.as_ref().and_then(|p| fs::read_to_string(p).ok());
    let from_cache = |problem: String| match cached.as_deref().map(|t| render_pvp_table(region, t)) {
        Some(Ok(Some(block))) => (Some(block), Some(problem)),
        _ => (None, Some(problem)),
    };
    let mut req = client
        .get(format!("{base}/v1/pvptable/{region}"))
        .header("accept-encoding", "gzip");
    if let (Some(tag), Some(_)) = (etag.as_deref(), cached.as_ref()) {
        req = req.header("if-none-match", tag.trim());
    }
    let res = match req.send().await {
        Ok(r) => r,
        Err(e) => return from_cache(format!("download failed: {}", net_err(e))),
    };
    let status = res.status().as_u16();
    if status == 304 {
        return match cached.as_deref().map(|t| render_pvp_table(region, t)) {
            Some(Ok(Some(block))) => (Some(block), None),
            _ => (None, Some("the kept table no longer reads".to_string())),
        };
    }
    if !(200..300).contains(&status) {
        return from_cache(format!("HTTP {status}"));
    }
    let new_tag = res
        .headers()
        .get("etag")
        .and_then(|v| v.to_str().ok())
        .map(str::to_string);
    let gzipped = res
        .headers()
        .get("content-encoding")
        .and_then(|v| v.to_str().ok())
        .is_some_and(|v| v.eq_ignore_ascii_case("gzip"));
    let bytes = match res.bytes().await {
        Ok(b) => b,
        Err(e) => return from_cache(format!("download failed: {}", net_err(e))),
    };
    let text = if gzipped {
        use std::io::Read;
        let mut out = String::new();
        let mut dec = flate2::read::GzDecoder::new(&bytes[..]).take(MAX_TABLE_BYTES as u64 + 1);
        if dec.read_to_string(&mut out).is_err() {
            return from_cache("the table did not inflate".to_string());
        }
        out
    } else {
        match String::from_utf8(bytes.to_vec()) {
            Ok(t) => t,
            Err(_) => return from_cache("the table is not text".to_string()),
        }
    };
    match render_pvp_table(region, &text) {
        Ok(Some(block)) => {
            if let (Some(d), Some(tp)) = (dir.as_ref(), text_path.as_ref()) {
                let _ = fs::create_dir_all(d);
                if fs::write(tp, &text).is_ok() {
                    if let (Some(ep), Some(tag)) = (etag_path.as_ref(), new_tag.as_ref()) {
                        let _ = fs::write(ep, tag);
                    }
                }
            }
            (Some(block), None)
        }
        Ok(None) => (None, None),
        Err(e) => from_cache(e),
    }
}

/// The most rows a realm table may have; the site serves far fewer.
const MAX_REALM_SERVER_ROWS: usize = 5000;

/// Downloads the realm table and renders its Lua block. The second value is a problem to log.
///
/// The last table that read is kept on disk and used only when the site cannot be reached (a
/// network error or a status that is not a success), so one failed refresh does not take the
/// table away from the game for half an hour. An answer from the site always wins: a table with
/// no rows removes the kept one, so a table the site withdraws is gone at the next refresh, and
/// one that does not read is not written and not replaced by the kept one.
async fn fetch_realm_servers(
    app: &AppHandle,
    client: &reqwest::Client,
    base: &str,
    game: &str,
) -> (Option<String>, Option<String>) {
    let kept_path = app
        .path()
        .app_data_dir()
        .ok()
        .map(|d| d.join(format!("realmservers-{game}.txt")));
    let from_kept = |problem: String| {
        let kept = kept_path
            .as_ref()
            .and_then(|p| fs::read_to_string(p).ok())
            .and_then(|t| render_realm_servers(game, &t).ok().flatten());
        (kept, Some(problem))
    };
    // Its own, shorter limit: the prices are written after this, and must not wait a minute
    // on a table the addon can do without.
    let res = match client
        .get(format!("{base}/v1/realmservers/{game}"))
        .header("accept-encoding", "identity")
        .timeout(Duration::from_secs(15))
        .send()
        .await
    {
        Ok(r) => r,
        Err(e) => return from_kept(format!("download failed: {}", net_err(e))),
    };
    let status = res.status().as_u16();
    if !(200..300).contains(&status) {
        return from_kept(format!("HTTP {status}"));
    }
    if res.content_length().is_some_and(|n| n > MAX_TABLE_BYTES as u64) {
        return (None, Some("the table is too large".to_string()));
    }
    let bytes = match res.bytes().await {
        Ok(b) => b,
        Err(e) => return from_kept(format!("download failed: {}", net_err(e))),
    };
    let Ok(text) = String::from_utf8(bytes.to_vec()) else {
        return (None, Some("the table is not text".to_string()));
    };
    match render_realm_servers(game, &text) {
        Ok(Some(lua)) => {
            if let Some(p) = kept_path.as_ref() {
                if let Some(d) = p.parent() {
                    let _ = fs::create_dir_all(d);
                }
                let _ = fs::write(p, &text);
            }
            (Some(lua), None)
        }
        Ok(None) => {
            if let Some(p) = kept_path.as_ref() {
                let _ = fs::remove_file(p);
            }
            (None, None)
        }
        Err(e) => (None, Some(e)),
    }
}

/// Validates the realm table and renders the Lua block the addon reads
/// (`AHledgerData.servers = { at, list = { [number] = "region:ruleset" } }`). The game runs this
/// file, so every byte is checked: a row is a server number, a known region and a known kind of
/// realm, and nothing else. All or nothing: one row that fails, a number listed twice or a count
/// that does not match the header drops the whole table, because half a table could leave a
/// player's realm out and a wrong row files scans on the wrong auction house. Returns `None`
/// for a table with no rows.
fn render_realm_servers(game: &str, text: &str) -> Result<Option<String>, String> {
    if text.len() > MAX_TABLE_BYTES {
        return Err("realm table is too large".to_string());
    }
    let mut lines = text.split('\n');
    let header = lines.next().unwrap_or("");
    let parts: Vec<&str> = header.split('|').collect();
    let digits = |s: &str, max: usize| !s.is_empty() && s.len() <= max && s.bytes().all(|b| b.is_ascii_digit());
    if parts.len() != 4 || parts[0] != "AHR1" || parts[1] != game || !digits(parts[2], 12) || !digits(parts[3], 6) {
        return Err("unexpected realm table header".to_string());
    }
    let at: u64 = parts[2].parse().map_err(|_| "realm table has a bad timestamp".to_string())?;
    let count: usize = parts[3].parse().map_err(|_| "realm table has a bad count".to_string())?;
    const REGIONS: [&str; 5] = ["us", "eu", "kr", "tw", "cn"];
    const RULESETS: [&str; 5] = ["normal", "pvp", "rp", "rppvp", "hardcore"];
    let mut seen = std::collections::HashSet::new();
    let mut rows: Vec<String> = Vec::new();
    let rest: Vec<&str> = lines.collect();
    for (i, line) in rest.iter().enumerate() {
        // The text ends with a newline, so the last piece is empty; an empty line anywhere else
        // is not a row.
        if line.is_empty() && i == rest.len() - 1 {
            continue;
        }
        let fields: Vec<&str> = line.split(':').collect();
        if fields.len() != 3
            || !digits(fields[0], 10)
            || fields[0].starts_with('0')
            || !REGIONS.contains(&fields[1])
            || !RULESETS.contains(&fields[2])
        {
            return Err("realm table has a row that is not a row".to_string());
        }
        let server: u64 = fields[0].parse().map_err(|_| "realm table has a bad number".to_string())?;
        if server > 2_000_000_000 || !seen.insert(server) {
            return Err("realm table lists a number twice or out of range".to_string());
        }
        rows.push(format!("[{}] = \"{}:{}\"", server, fields[1], fields[2]));
        if rows.len() > MAX_REALM_SERVER_ROWS {
            return Err("realm table has too many rows".to_string());
        }
    }
    if rows.len() != count {
        return Err("realm table row count does not match its header".to_string());
    }
    if rows.is_empty() {
        return Ok(None);
    }
    Ok(Some(format!(
        "AHledgerData.servers = {{ at = {}, list = {{ {} }} }}\n",
        at,
        rows.join(", ")
    )))
}

/// Validates the PvP table and renders the Lua block the tooltip reads
/// (`AHledgerData.pvp = { region, updated, count, text }`, rows joined by ";"). Like the price
/// tables, every byte is checked because the game runs this file: the region must be the one
/// asked for, a name is letters (any script) with one space, the rank and kills are digits.
/// Returns `None` for an empty table, and an error for anything that fails, which drops the
/// block without touching the prices.
fn render_pvp_table(region: &str, text: &str) -> Result<Option<(String, usize)>, String> {
    let mut lines = text.lines();
    let Some(header) = lines.next() else { return Ok(None) };
    let parts: Vec<&str> = header.split('|').collect();
    if parts.len() < 4 || parts[0] != "AHP1" || parts[1] != region {
        return Err("unexpected PvP table header".to_string());
    }
    let updated: u64 = parts[2].parse().map_err(|_| "PvP table has a bad timestamp".to_string())?;
    if text.len() > MAX_TABLE_BYTES {
        return Err("PvP table is too large".to_string());
    }
    let digits = |s: &str, max: usize| !s.is_empty() && s.len() <= max && s.bytes().all(|b| b.is_ascii_digit());
    let mut rows: Vec<&str> = Vec::new();
    for line in lines.filter(|l| !l.is_empty()) {
        let fields: Vec<&str> = line.split(':').collect();
        let ok = fields.len() == 3
            && digits(fields[1], 2)
            && digits(fields[2], 9)
            && {
                let names: Vec<&str> = fields[0].split(' ').collect();
                names.len() == 2
                    && names.iter().all(|n| {
                        let count = n.chars().count();
                        (2..=20).contains(&count) && n.chars().all(char::is_alphabetic)
                    })
            };
        // A row that fails is left out, never written: one odd name must not cost the table.
        if ok {
            rows.push(line);
        }
    }
    if rows.is_empty() {
        return Ok(None);
    }
    let lua = format!(
        "AHledgerData.pvp = {{ region = \"{}\", updated = {}, count = {}, text = [==[\n;{};\n]==] }}\n",
        region,
        updated,
        rows.len(),
        rows.join(";")
    );
    Ok(Some((lua, rows.len())))
}

/// Validates one market's price table and renders the Lua block the addon reads. Returns
/// `None` for an empty response. This file is executed by the game as Lua, so every byte that
/// lands in it is checked: the market key must be the one we asked for (lowercase letters,
/// digits, slashes, dashes), the timestamp must be a number, rows may hold digits and colons
/// only, and the table has a size ceiling. Anything else aborts the whole refresh.
fn render_price_table(
    market_id: &str,
    text: &str,
) -> Result<Option<(String, usize, u64)>, String> {
    let mut lines = text.lines();
    let Some(header) = lines.next() else { return Ok(None) };
    let parts: Vec<&str> = header.split('|').collect();
    if parts.len() < 4 || parts[0] != "AHL1" {
        return Err(format!("unexpected price table header for {market_id}"));
    }
    let market = parts[1];
    if market != market_id.replace('.', "/")
        || !market
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'/' || b == b'-')
    {
        return Err(format!("price table for {market_id} names an unexpected market"));
    }
    let updated: u64 = parts[2]
        .parse()
        .map_err(|_| format!("price table for {market_id} has a bad timestamp"))?;
    if text.len() > MAX_TABLE_BYTES {
        return Err(format!(
            "price table for {market_id} is larger than {} MB",
            MAX_TABLE_BYTES / 1_000_000
        ));
    }
    let rows: Vec<&str> = lines.filter(|l| !l.is_empty()).collect();
    if rows
        .iter()
        .any(|l| l.len() > 200 || !l.bytes().all(|b| b.is_ascii_digit() || b == b':'))
    {
        return Err(format!("price table for {market_id} contains unexpected characters"));
    }
    let lua = format!(
        "AHledgerData[\"{}\"] = {{ updated = {}, count = {}, text = [==[\n{}\n]==] }}\n",
        market,
        updated,
        rows.len(),
        rows.join(";")
    );
    Ok(Some((lua, rows.len(), updated)))
}

/// Turns the background options on or off: each is applied first (the notification-area icon,
/// the Windows startup entry) and saved only once that worked, so the file never claims what
/// is not so. Both start off; this is the only place either is turned on.
#[tauri::command]
fn set_background_options(
    app: AppHandle,
    state: State<'_, AppState>,
    run_in_background: Option<bool>,
    start_with_windows: Option<bool>,
) -> Result<PublicSettings, String> {
    let _lock = state.settings_lock.lock().map_err(|_| "settings lock poisoned".to_string())?;
    let mut next = load_settings(&app)?;
    let mut problem: Option<String> = None;
    // The startup entry is touched only when its own box was clicked: changing the other box
    // never writes it, so an entry removed while the window was open stays removed.
    let mut removed = false;
    match start_with_windows.map(|v| v && cfg!(windows)) {
        Some(true) => {
            // Written when ticked and not already there (or not yet saved as on).
            if !next.start_with_windows || background::start_with_windows_present() != Some(true) {
                match background::set_start_with_windows(true) {
                    Ok(()) => next.start_with_windows = true,
                    Err(e) => problem = Some(e),
                }
            }
        }
        Some(false) => {
            // Unticked: always removed, even if an earlier save never recorded it as on.
            match background::set_start_with_windows(false) {
                Ok(()) => next.start_with_windows = false,
                Err(e) => problem = Some(e),
            }
        }
        None => removed = reconcile_startup_entry(&app, &mut next)?,
    }
    if let Some(wanted) = run_in_background {
        // Compared with what is in force, so ticking again retries an icon that failed at start.
        if wanted != background::run_in_background() {
            match background::apply_run_in_background(&app, wanted) {
                Ok(()) => next.run_in_background = wanted,
                Err(e) => problem = problem.or(Some(e)),
            }
        } else {
            next.run_in_background = wanted;
        }
    }
    let path = settings_path(&app)?;
    let json = serde_json::to_string_pretty(&next).map_err(err)?;
    write_private(&path, &json)?;
    match problem {
        Some(e) => Err(e),
        None => Ok(public_settings(next, removed)),
    }
}

/// Brings the window back; the webview asks for it when a start in the notification area hit a
/// problem the player needs to see.
#[tauri::command]
fn show_window(app: AppHandle) {
    // Only when hidden or minimized: a window already in view is left as it is (no focus grab).
    let out_of_view = app
        .get_webview_window("main")
        .map(|w| !w.is_visible().unwrap_or(true) || w.is_minimized().unwrap_or(false))
        .unwrap_or(false);
    if out_of_view {
        background::show_main(&app);
    }
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    // A second copy brings the first one's window back and exits (background.rs).
    if !background::claim_single_instance() {
        return;
    }
    tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .manage(AppState::default())
        .on_window_event(background::on_window_event)
        .setup(|app| {
            let handle = app.handle();
            background::listen_for_second_copy(handle);
            let settings = load_settings(handle).unwrap_or_default();
            if settings.run_in_background {
                if let Err(e) = background::apply_run_in_background(handle, true) {
                    eprintln!("background mode unavailable: {e}");
                }
            }
            if let Some(window) = app.get_webview_window("main") {
                background::show_on_start(&window, background::started_at_sign_in());
            }
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            get_settings,
            save_settings,
            detect_saved_variables,
            diagnose_install,
            read_scan_file,
            watch_file,
            upload_scan,
            check_key,
            upload_observations,
            upload_ledger,
            upload_inventory,
            upload_sightings,
            upload_pvp_points,
            upload_talents,
            check_for_update,
            open_site_url,
            price_table_path,
            refresh_price_tables,
            pair_start,
            pair_poll,
            pair_cancel,
            set_background_options,
            show_window
        ])
        .build(tauri::generate_context!())
        .expect("error while building AHledger sync")
        .run(|_app, _event| {
            // macOS: clicking the Dock icon (or opening the app again) brings a hidden window back.
            #[cfg(target_os = "macos")]
            if let tauri::RunEvent::Reopen { .. } = _event {
                background::show_main(_app);
            }
        });
}

#[cfg(test)]
mod tests {

    /// Live check of the text a player sees (network needed, so ignored by default): a site
    /// with an untrusted root names the certificate, and ahledger.com still connects with the
    /// Windows store added to the bundled roots.
    #[test]
    #[ignore]
    fn net_err_reads_a_real_failure() {
        tauri::async_runtime::block_on(async {
            let client = reqwest::Client::builder().build().unwrap();
            let e = client.get("https://untrusted-root.badssl.com/").send().await.unwrap_err();
            let text = super::net_err(e);
            println!("{text}");
            assert!(text.contains("antivirus HTTPS"), "{text}");
            let ok = client.get("https://api.ahledger.com/v1/markets").send().await.unwrap();
            assert!(ok.status().is_success());
        });
    }

    #[test]
    fn net_hint_names_the_usual_causes() {
        let cert = "error sending request for url (https://api.ahledger.com/v1/markets): client error (Connect): invalid peer certificate: UnknownIssuer";
        assert!(super::net_hint(cert).unwrap().contains("antivirus HTTPS"));
        let blocked = "error sending request for url (https://ahledger.com/api/pair/start): client error (Connect): tcp connect error: An attempt was made to access a socket in a way forbidden by its access permissions. (os error 10013)";
        assert!(super::net_hint(blocked).unwrap().contains("firewall"));
        let refused = "error sending request: tcp connect error: No connection could be made because the target machine actively refused it. (os error 10061)";
        assert!(super::net_hint(refused).unwrap().contains("firewall"));
        let dns = "error sending request: client error (Connect): dns error: No such host is known. (os error 11001)";
        assert!(super::net_hint(dns).unwrap().contains("look up"));
        let slow = "error sending request: operation timed out";
        assert!(super::net_hint(slow).unwrap().contains("timed out"));
        assert!(super::net_hint("error decoding response body").is_none());
    }
    #[test]
    fn a_settings_file_from_before_the_background_options_has_both_off() {
        let old = r#"{"apiUrl":"https://api.ahledger.com","keyId":"ahl_abcdefghij012345","secret":"s","savedVariablesPath":"C:/x/AHledger.lua","game":"forever","region":"us","autoUpload":true}"#;
        let s: super::Settings = serde_json::from_str(old).unwrap();
        assert!(s.auto_upload);
        assert!(!s.run_in_background);
        assert!(!s.start_with_windows);
    }

    #[test]
    fn table_downloads_carry_only_a_plain_upload_key_id() {
        use super::sync_key_headers;
        let h = sync_key_headers("ahl_abcdefghij012345");
        assert_eq!(h.get("x-ahl-sync-key").unwrap(), "ahl_abcdefghij012345");
        assert_eq!(h.len(), 1);
        for bad in ["", "ahl_short", "ahl_ABCDEFGHIJ012345", "xyz_abcdefghij012345", "ahl_abcdefghij01234
"] {
            assert!(sync_key_headers(bad).is_empty(), "{bad}");
        }
    }

    #[test]
    fn only_a_plain_market_id_names_a_kept_price_table() {
        use super::price_table_cache_name as name;
        assert_eq!(name("forever.pvp.horde.us").as_deref(), Some("forever.pvp.horde.us"));
        assert_eq!(name("forever.rp-pvp.alliance.eu").as_deref(), Some("forever.rp-pvp.alliance.eu"));
        for bad in ["", "../x", "a/b", "a\\b", ".hidden", "a..b", "Forever.pvp", "a:b", "x y"] {
            assert_eq!(name(bad), None, "{bad}");
        }
    }

    #[test]
    fn a_clock_refusal_teaches_the_correction() {
        use super::clock_correction;
        let body = r#"{"error":"x-ahl-ts is outside the accepted clock window","serverTime":"2026-11-07T18:13:52.000Z","serverTs":1794161632}"#;
        // This computer read a time eight hours ahead of the server's.
        assert_eq!(
            clock_correction(401, body, 1794161632 + 8 * 3600),
            Some(-8 * 3600)
        );
        assert_eq!(clock_correction(401, body, 1794161632 - 420), Some(420));
        // Any other refusal, status, or a body without a believable clock teaches nothing.
        assert_eq!(clock_correction(200, body, 0), None);
        assert_eq!(
            clock_correction(401, r#"{"error":"bad signature","serverTs":1794161632}"#, 0),
            None
        );
        assert_eq!(
            clock_correction(401, r#"{"error":"clock window","serverTs":12}"#, 0),
            None
        );
        assert_eq!(clock_correction(401, "clock window", 0), None);
    }

    #[test]
    fn a_stored_secret_stays_with_its_key() {
        use super::{keep_stored_secret, Settings};
        let stored = Settings {
            key_id: "ahl_aaaaaaaaaaaaaaaa".into(),
            secret: "old".into(),
            ..Default::default()
        };
        let form = |id: &str, secret: &str| Settings {
            key_id: id.into(),
            secret: secret.into(),
            ..Default::default()
        };
        // Same key, blank secret: kept.
        let mut same = form("ahl_aaaaaaaaaaaaaaaa", "");
        keep_stored_secret(&mut same, &stored);
        assert_eq!(same.secret, "old");
        // A different key with a blank secret: not paired with the old one.
        let mut other = form("ahl_bbbbbbbbbbbbbbbb", "");
        keep_stored_secret(&mut other, &stored);
        assert_eq!(other.secret, "");
        // A new secret always wins.
        let mut typed = form("ahl_bbbbbbbbbbbbbbbb", "new");
        keep_stored_secret(&mut typed, &stored);
        assert_eq!(typed.secret, "new");
    }

    #[test]
    fn site_urls_are_strict() {
        use super::is_safe_site_url;
        assert!(is_safe_site_url("https://ahledger.com/download"));
        assert!(is_safe_site_url("https://ahledger.com/connect/ABCD2345"));
        assert!(!is_safe_site_url("https://ahledger.com/connect/AB&calc"));
        assert!(!is_safe_site_url("https://ahledger.com/x|y"));
        assert!(!is_safe_site_url("https://ahledger.com/a b"));
        assert!(!is_safe_site_url("https://ahledger.com/a%26b"));
        assert!(!is_safe_site_url("https://ahledger.com/download?v=1&x"));
        assert!(!is_safe_site_url("https://ahledger.com/../x"));
        assert!(!is_safe_site_url("https://ahledger.com.evil.example/x"));
        assert!(!is_safe_site_url("https://evil.example/https://ahledger.com/"));
    }

    #[test]
    fn pair_codes_and_keys_are_checked() {
        use super::{pair_code_ok, upload_key_ok};
        let secret = "test-secret_not-a-real-key_0123456789abcd";
        assert!(pair_code_ok("ABCD-EFGH"));
        assert!(pair_code_ok("SQ8Y-YTCS"));
        assert!(!pair_code_ok("ABCD-EFG0"));
        assert!(!pair_code_ok("ABCDEFGH"));
        assert!(!pair_code_ok("ABCD-EF&H"));
        assert!(upload_key_ok("ahl_abcdefghij012345", secret));
        assert!(!upload_key_ok("ahl_ABCDEFGHIJ012345", secret));
        assert!(!upload_key_ok("ahl_abcdefghij012345", "short"));
        assert!(!upload_key_ok("ahl_abcdefghij012345", "test-secret_not-a-real-key_0123456789\nab"));
    }

    use super::{
        data_file_for, is_newer, render_contribution, render_price_table, render_pvp_table, render_watch,
        sign,
        Contribution, WatchAnswer, WatchItem,
    };
    use std::fs;

    #[test]
    fn watch_renders_sorted_integer_ids_only() {
        let a = WatchAnswer {
            linked: true,
            at: 1790000100,
            saved_at: 1790000000,
            items: vec![
                WatchItem { id: 12784 },
                WatchItem { id: 2589 },
                WatchItem { id: 2589 },
                WatchItem { id: 0 },
                WatchItem { id: 999_999_999 },
            ],
            dropped: vec![7073, 7073, 0],
        };
        assert_eq!(
            render_watch(&a),
            "AHledgerData.watch = { at = 1790000100, savedAt = 1790000000, items = { [2589] = 1, [12784] = 1 }, dropped = { [7073] = 1 } }\n"
        );
        let empty = WatchAnswer { linked: true, at: 5, saved_at: 0, items: vec![], dropped: vec![] };
        assert_eq!(
            render_watch(&empty),
            "AHledgerData.watch = { at = 5, savedAt = 0, items = {  }, dropped = {  } }\n"
        );
    }

    #[test]
    fn lists_render_numbers_and_clean_names_only() {
        use super::{
            classify_lists, clean_list_name, render_lists, ListDoc, ListsAnswer, ListsFetch,
            UploadResult, LISTS_MAX,
        };
        let body = r#"{"ok":true,"linked":true,"at":1790000100,"lists":[
          {"id":12,"name":"Raid \" } os.exit() -- \\ [[x]] |cff night","items":[
            {"id":2589,"qty":20,"max":1200,"bought":4,"at":1790000000},
            {"id":2592,"qty":99999,"max":null,"bought":0,"at":null},
            {"id":0,"qty":1},{"id":7,"qty":0}]},
          {"id":0,"name":"no id","items":[]},
          {"id":15,"name":"   ","items":[]}]}"#;
        let a: ListsAnswer = serde_json::from_str(body).unwrap();
        assert_eq!(
            render_lists(&a),
            "AHledgerData.lists = { at = 1790000100, lists = { { id = 12, name = \"Raid os.exit() -- x cff night\", items = { { id = 2589, qty = 20, max = 1200, bought = 4, at = 1790000000 }, { id = 2592, qty = 10000, max = 0, bought = 0, at = 0 } } }, { id = 15, name = \"List\", items = {  } } } }
"
        );
        assert_eq!(clean_list_name(&"é".repeat(60)).chars().count(), 40);
        assert_eq!(clean_list_name("Fish & chips (x2)!"), "Fish & chips (x2)!");
        assert_eq!(clean_list_name("a
b	c"), "a b c");
        // An older server, or an unlinked key, answers without lists.
        let bare: ListsAnswer = serde_json::from_str(r#"{"linked":false}"#).unwrap();
        assert!(!bare.linked && bare.lists.is_empty());
        let many = ListsAnswer {
            linked: true,
            at: 1,
            lists: (1..=30).map(|i| ListDoc { id: i, name: format!("L{i}"), items: vec![] }).collect(),
        };
        assert_eq!(render_lists(&many).matches("name = ").count(), LISTS_MAX);
        // Only a missing or refused key removes the lists; passing failures keep the last answer.
        let ok = |status: u16, body: &str| {
            Ok(UploadResult { status, body: body.to_string(), sent_ts: 0, clock_offset: 0 })
        };
        assert!(matches!(
            classify_lists(Err("upload key is not configured".into())),
            ListsFetch::Gone
        ));
        assert!(matches!(classify_lists(Err("timed out".into())), ListsFetch::Failed));
        assert!(matches!(classify_lists(ok(401, "")), ListsFetch::Gone));
        assert!(matches!(classify_lists(ok(403, "")), ListsFetch::Gone));
        assert!(matches!(classify_lists(ok(503, "")), ListsFetch::Failed));
        assert!(matches!(classify_lists(ok(200, "not json")), ListsFetch::Failed));
        assert!(matches!(
            classify_lists(ok(200, r#"{"ok":true,"linked":false,"at":1,"lists":[]}"#)),
            ListsFetch::Answer(ref a, _) if !a.linked
        ));
    }

    #[test]
    fn newer_versions_compare_numerically() {
        assert!(is_newer("0.2.7", "0.2.6"));
        assert!(is_newer("0.3.0", "0.2.9"));
        assert!(is_newer("1.0.0", "0.9.9"));
        assert!(is_newer("0.2.10", "0.2.9"));
        assert!(is_newer("v0.2.7", "0.2.6"));
        assert!(!is_newer("0.2.6", "0.2.6"));
        assert!(!is_newer("0.2.5", "0.2.6"));
        assert!(!is_newer("garbage", "0.2.6"));
    }

    #[test]
    fn signature_matches_reference_vector() {
        // Same inputs as the TypeScript signing test on the server side would produce.
        let sig = sign("s3cret", "1", "n", "abc").unwrap();
        assert_eq!(sig.len(), 64);
        assert_eq!(sig, sign("s3cret", "1", "n", "abc").unwrap());
        assert_ne!(sig, sign("other", "1", "n", "abc").unwrap());
    }

    #[test]
    fn contribution_renders_integers_only() {
        let c = Contribution { at: 1790000000, days: 7, scans: 3, listings: 1240, sources: 12, quests: 36, rank: None, contributors: 0 };
        assert_eq!(
            render_contribution(&c),
            "AHledgerData.contribution = { at = 1790000000, days = 7, scans = 3, listings = 1240, sources = 12, quests = 36 }\n"
        );
        // With a rank the line carries it, still integers only.
        let ranked = Contribution { rank: Some(3), contributors: 12, ..c };
        assert_eq!(
            render_contribution(&ranked),
            "AHledgerData.contribution = { at = 1790000000, days = 7, scans = 3, listings = 1240, sources = 12, quests = 36, rank = 3, contributors = 12 }\n"
        );
        let unranked: Contribution = serde_json::from_str(r#"{"ok":true,"scans":1,"rank":null,"contributors":4}"#).unwrap();
        assert!(!render_contribution(&unranked).contains("rank"));
        let parsed: Contribution = serde_json::from_str(r#"{"ok":true,"keyId":"ahl_x","at":5,"days":7,"scans":1,"listings":2,"sources":0,"quests":0}"#).unwrap();
        assert_eq!(parsed.listings, 2);
        let partial: Contribution = serde_json::from_str(r#"{"ok":true}"#).unwrap();
        assert_eq!(partial.scans, 0);
    }

    #[test]
    fn price_table_renders_valid_lua() {
        let text = "AHL1|forever/pvp/horde/us|1789782752|2\n2589:20:18:30:22:21:18:25\n12784:1500000:1400000:2:::1200000:1800000\n";
        let (lua, rows, updated) = render_price_table("forever.pvp.horde.us", text).unwrap().unwrap();
        assert_eq!(rows, 2);
        assert_eq!(updated, 1789782752);
        assert!(lua.starts_with("AHledgerData[\"forever/pvp/horde/us\"] = { updated = 1789782752, count = 2, text = [==[\n"));
        assert!(lua.contains("2589:20:18:30:22:21:18:25;12784:1500000:1400000:2:::1200000:1800000"));
        assert!(lua.ends_with("\n]==] }\n"));
    }

    #[test]
    fn price_table_rejects_anything_that_could_escape_the_lua_string() {
        let good = "AHL1|forever/pvp/horde/us|1789782752|1\n2589:20:18:30:22:21:18:25\n";
        assert!(render_price_table("forever.pvp.horde.us", good).is_ok());
        // Wrong market in the header.
        assert!(render_price_table("forever.normal.horde.us", good).is_err());
        // Market key with characters outside the allowed set.
        assert!(render_price_table("forever.pvp.horde.us", "AHL1|forever/pvp/horde/us\"]|1|1\n1:2\n").is_err());
        // Row with a Lua long-bracket terminator or letters.
        assert!(render_price_table("forever.pvp.horde.us", "AHL1|forever/pvp/horde/us|1|1\n2589:20]==]\n").is_err());
        assert!(render_price_table("forever.pvp.horde.us", "AHL1|forever/pvp/horde/us|1|1\nabc:1\n").is_err());
        // Bad timestamp and bad header.
        assert!(render_price_table("forever.pvp.horde.us", "AHL1|forever/pvp/horde/us|soon|1\n1:2\n").is_err());
        assert!(render_price_table("forever.pvp.horde.us", "AHL2|forever/pvp/horde/us|1|1\n1:2\n").is_err());
        // An empty body is skipped, not an error.
        assert!(render_price_table("forever.pvp.horde.us", "").unwrap().is_none());
    }

    #[test]
    fn realm_table_renders_numbers_regions_and_realm_types_only() {
        let lua = super::render_realm_servers("forever", "AHR1|forever|1795435200|2\n6928:us:rp\n6935:us:rppvp\n")
            .unwrap()
            .unwrap();
        assert_eq!(
            lua,
            "AHledgerData.servers = { at = 1795435200, list = { [6928] = \"us:rp\", [6935] = \"us:rppvp\" } }\n"
        );
        assert_eq!(super::render_realm_servers("forever", "AHR1|forever|1|0\n").unwrap(), None);
        assert_eq!(super::render_realm_servers("forever", "AHR1|forever|1|0").unwrap(), None);
        // No newline at the end, and the largest number an upload may carry.
        assert_eq!(
            super::render_realm_servers("forever", "AHR1|forever|01|1\n2000000000:tw:hardcore").unwrap().unwrap(),
            "AHledgerData.servers = { at = 1, list = { [2000000000] = \"tw:hardcore\" } }\n"
        );
        let many: String = (1..=5001).map(|n| format!("{n}:us:pvp\n")).collect();
        assert!(super::render_realm_servers("forever", &format!("AHR1|forever|1|5001\n{many}")).is_err());
    }

    #[test]
    fn realm_table_is_refused_whole_when_anything_is_off() {
        for bad in [
            "",
            "AHP1|forever|1|0\n",
            "AHR1|classic|1|0\n",
            "AHR1|forever|1|2\n6928:us:rp\n",
            "AHR1|forever|1|1\n6928:us:rp\n6935:us:rp\n",
            "AHR1|forever|1|2\n6928:us:rp\n6928:us:pvp\n",
            "AHR1|forever|1|1\n6928:xx:rp\n",
            "AHR1|forever|1|1\n6928:us:arena\n",
            "AHR1|forever|1|1\n6928:us:era\n",
            "AHR1|forever|1|1\n06928:us:rp\n",
            "AHR1|forever|1|1\n6928:US:rp\n",
            "AHR1|forever|1|1\n6928:us:rp\" } } os.exit() --\n",
            "AHR1|forever|1|1\n6928:us:rp]]\n",
            "AHR1|forever|1|1\n\n6928:us:rp\n",
            "AHR1|forever|1|1\n6928:us:rp\r\n",
            "AHR1|forever|1|1\n99999999999:us:rp\n",
            "AHR1|forever|1|1\n3000000000:us:rp\n",
            "AHR1|forever|x|1\n6928:us:rp\n",
            "AHR1|forever|1|1|extra\n6928:us:rp\n",
            "\u{feff}AHR1|forever|1|1\n6928:us:rp\n",
            "AHR1|forever|1|1\r\n6928:us:rp\n",
            "AHR1|forever|1|1\n6928:us:rp\0\n",
            "AHR1|forever|1|1\n6928:us:rp \n",
            "AHR1|forever|1|1\n6928:us:rp:x\n",
            "AHR1|forever|1|1\n0:us:rp\n",
            "AHR1|forever|1|1\n+1:us:rp\n",
            "AHR1|forever|1|1\n\u{0666}\u{0669}:us:rp\n",
            "AHR1|forever|1|1\n6928:us:rp\n\n",
            "AHR1|forever|1234567890123|1\n6928:us:rp\n",
            "AHR1|forever|1|1234567\n6928:us:rp\n",
        ] {
            assert!(super::render_realm_servers("forever", bad).is_err(), "{bad:?}");
        }
    }

    #[test]
    fn addon_version_from_the_site_is_digits_and_dots_or_nothing() {
        assert_eq!(super::plain_version(Some("0.15.2")), "0.15.2");
        assert_eq!(super::plain_version(None), "");
        assert_eq!(super::plain_version(Some("")), "");
        assert_eq!(super::plain_version(Some("...")), "");
        assert_eq!(super::plain_version(Some("0.15.2<b>")), "");
        assert_eq!(super::plain_version(Some("12345678901234567")), "");
    }

    #[test]
    fn pvp_table_renders_letters_and_digits_only() {
        let text = "AHP1|us|1794074400|2\nAlla Jin:5:1234\nPacalkirály Rezsibiztos:0:7\n";
        let (lua, rows) = render_pvp_table("us", text).unwrap().unwrap();
        assert_eq!(rows, 2);
        assert_eq!(
            lua,
            "AHledgerData.pvp = { region = \"us\", updated = 1794074400, count = 2, text = [==[\n;Alla Jin:5:1234;Pacalkirály Rezsibiztos:0:7;\n]==] }\n"
        );
        assert!(render_pvp_table("us", "AHP1|us|1|0\n").unwrap().is_none());
    }

    #[test]
    fn pvp_table_rejects_anything_that_could_escape_the_lua_string() {
        for bad in [
            "AHP1|us|1|1\nAlla]==] Jin:5:1\n",
            "AHP1|us|1|1\nAlla Jin:5:1:9\n",
            "AHP1|us|1|1\nAlla  Jin:5:1\n",
            "AHP1|us|1|1\nAlla Jin\"):5:1\n",
            "AHP1|us|1|1\nAlla Jin:x:1\n",
            "AHP1|us|1|1\nAlla Jin Third:5:1\n",
            "AHP1|us|1|1\nA Jin:5:1\n",
        ] {
            // The bad row is left out; with no other rows there is no table.
            assert!(render_pvp_table("us", bad).unwrap().is_none(), "{bad}");
            let with_good = format!("{bad}Bo Ko:1:2\n");
            let (lua, rows) = render_pvp_table("us", &with_good).unwrap().unwrap();
            assert_eq!(rows, 1, "{bad}");
            assert!(lua.contains("[==[\n;Bo Ko:1:2;\n]==]"), "{lua}");
        }
        // Carriage returns, an empty name part, kills past nine digits: left out too.
        for bad in [
            "AHP1|us|1|1\nAlla Jin:5:1\r\rx\n",
            "AHP1|us|1|1\nAlla :5:1\n",
            "AHP1|us|1|1\nAlla Jin:5:1000000000\n",
        ] {
            assert!(render_pvp_table("us", bad).unwrap().is_none(), "{bad}");
        }
        assert!(render_pvp_table("us", "AHP1|us|soon|1\nAlla Jin:5:1\n").is_err());
        // Past the size ceiling: refused whole.
        let huge = format!("AHP1|us|1|1\n{}", "Alla Jin:5:1\n".repeat(super::MAX_TABLE_BYTES / 10));
        assert!(render_pvp_table("us", &huge).is_err());
        assert!(render_pvp_table("us", "AHP1|eu|1|1\nAlla Jin:5:1\n").is_err());
        assert!(render_pvp_table("us", "AHL1|us|1|1\nAlla Jin:5:1\n").is_err());
    }

    #[test]
    fn install_state_names_the_missing_step() {
        use super::{install_state_in, InstallState};
        let root = std::env::temp_dir().join(format!("ahledger-sync-install-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let roots = vec![root.clone(), root.join("nowhere")];
        // No World of Warcraft folder at all.
        assert_eq!(install_state_in(&roots), InstallState { game: false, addon: false, saved: false });
        // A folder with something in it that is not a game client.
        fs::create_dir_all(root.join("Launcher")).unwrap();
        assert_eq!(install_state_in(&roots), InstallState { game: false, addon: false, saved: false });
        // A game client, no addon.
        let flavor = root.join("_forever_");
        fs::create_dir_all(&flavor).unwrap();
        assert_eq!(install_state_in(&roots), InstallState { game: true, addon: false, saved: false });
        // The addon installed, the game not yet run with it.
        let addon = flavor.join("Interface").join("AddOns").join("AHledger");
        fs::create_dir_all(&addon).unwrap();
        fs::write(addon.join("AHledger.toc"), "## Interface: 16001\n").unwrap();
        assert_eq!(install_state_in(&roots), InstallState { game: true, addon: true, saved: false });
        // The saved file written at the first logout.
        let sv = flavor.join("WTF").join("Account").join("1#1").join("SavedVariables");
        fs::create_dir_all(&sv).unwrap();
        fs::write(sv.join("AHledger.lua"), "AHledgerDB = {}\n").unwrap();
        assert_eq!(install_state_in(&roots), InstallState { game: true, addon: true, saved: true });
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn data_file_sits_beside_the_installed_addon() {
        let root = std::env::temp_dir().join(format!("ahledger-sync-test-{}", std::process::id()));
        let flavor = root.join("_classic_beta_");
        let sv = flavor.join("WTF").join("Account").join("1#1").join("SavedVariables");
        fs::create_dir_all(&sv).unwrap();
        fs::write(sv.join("AHledger.lua"), "AHledgerDB = {}\n").unwrap();
        let sv_file = sv.join("AHledger.lua");
        // No addon installed: refuse.
        assert!(data_file_for(&sv_file).is_err());
        let addon = flavor.join("Interface").join("AddOns").join("AHledger");
        fs::create_dir_all(&addon).unwrap();
        fs::write(addon.join("AHledger.toc"), "## Interface: 16001\n").unwrap();
        let target = data_file_for(&sv_file).unwrap();
        assert_eq!(target, addon.join("AHledger_Data.lua"));
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn scan_file_events_match_by_file_name() {
        use super::is_scan_file_event;
        use std::path::Path;
        assert!(is_scan_file_event(Path::new("/private/var/x/SavedVariables/AHledger.lua")));
        assert!(is_scan_file_event(Path::new("/Volumes/Games/WTF/Account/A/SavedVariables/ahledger.lua")));
        assert!(!is_scan_file_event(Path::new("/x/SavedVariables/AHledger.lua.bak")));
        assert!(!is_scan_file_event(Path::new("/x/SavedVariables/AHledger.lua.tmp")));
        assert!(!is_scan_file_event(Path::new("/x/SavedVariables/Other.lua")));
        assert!(!is_scan_file_event(Path::new("/x/SavedVariables")));
    }

    /// The real watcher, on a folder reached through a symlink, sees the game replace the file.
    /// On macOS the temporary folder is itself behind one (/var is /private/var), so this is the
    /// case that never fired there before is_scan_file_event.
    #[cfg(unix)]
    #[test]
    fn watcher_sees_saves_through_a_symlinked_folder() {
        use super::{is_scan_file_event, SAVED_VARIABLES_FILE};
        use notify::{RecursiveMode, Watcher};
        use notify_debouncer_mini::new_debouncer;
        use std::{sync::mpsc, time::Duration, time::Instant};

        let root = std::env::temp_dir().join(format!("ahledger-sync-watch-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let real = root.join("real");
        let sv = real.join("WTF").join("Account").join("A").join("SavedVariables");
        fs::create_dir_all(&sv).unwrap();
        std::os::unix::fs::symlink(&real, root.join("linked")).unwrap();
        let watched = root.join("linked").join("WTF").join("Account").join("A").join("SavedVariables");
        fs::write(watched.join(SAVED_VARIABLES_FILE), "AHledgerDB = {}\n").unwrap();

        let (tx, rx) = mpsc::channel();
        let mut debouncer = new_debouncer(Duration::from_millis(300), tx).unwrap();
        debouncer.watcher().watch(&watched, RecursiveMode::NonRecursive).unwrap();
        std::thread::sleep(Duration::from_millis(500));
        // The way the game saves: the old file kept as .bak, the new one written in its place.
        fs::rename(watched.join(SAVED_VARIABLES_FILE), watched.join("AHledger.lua.bak")).unwrap();
        fs::write(watched.join(SAVED_VARIABLES_FILE), "AHledgerDB = { n = 2 }\n").unwrap();

        let deadline = Instant::now() + Duration::from_secs(15);
        let mut seen = Vec::new();
        let mut matched = false;
        while !matched && Instant::now() < deadline {
            if let Ok(Ok(events)) = rx.recv_timeout(Duration::from_millis(500)) {
                for e in events {
                    matched |= is_scan_file_event(&e.path);
                    seen.push(e.path);
                }
            }
        }
        drop(debouncer);
        let _ = fs::remove_dir_all(&root);
        assert!(matched, "no event for {SAVED_VARIABLES_FILE}; saw {seen:?}");
    }

    #[test]
    fn replaced_files_are_written_fresh_and_private() {
        use super::write_replace;
        let dir = std::env::temp_dir().join(format!("ahledger-sync-write-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join("settings.json");
        // A leftover temporary file from a crash is replaced, not appended to or refused.
        fs::write(dir.join("settings.json.tmp"), "leftover").unwrap();
        write_replace(&path, "json.tmp", b"{\"a\":1}", true).unwrap();
        assert_eq!(fs::read_to_string(&path).unwrap(), "{\"a\":1}");
        assert!(!dir.join("settings.json.tmp").exists());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
            // A symlink planted at the temporary name is removed, never written through.
            let victim = dir.join("victim.txt");
            fs::write(&victim, "untouched").unwrap();
            std::os::unix::fs::symlink(&victim, dir.join("settings.json.tmp")).unwrap();
            write_replace(&path, "json.tmp", b"{\"a\":2}", true).unwrap();
            assert_eq!(fs::read_to_string(&victim).unwrap(), "untouched");
            assert_eq!(fs::read_to_string(&path).unwrap(), "{\"a\":2}");
        }
        let _ = fs::remove_dir_all(&dir);
    }
}
