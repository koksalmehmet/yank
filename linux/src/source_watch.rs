// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use crate::config::{data_dir, ensure_private_dir, set_private_file_permissions};
use std::fs;
use std::io::Read;
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};
use zbus::interface;

const SOURCE_COMMAND_TIMEOUT: Duration = Duration::from_millis(200);
const KWIN_FIRST_REPORT_TIMEOUT: Duration = Duration::from_secs(3);
const KWIN_BUS_NAME: &str = "org.kde.KWin";
const KWIN_SCRIPT_PLUGIN: &str = "yank-focus";
const FOCUS_BUS_NAME: &str = "app.yank.Yank.Focus";
const FOCUS_OBJECT_PATH: &str = "/dev/yank/Focus";
pub const EXCLUSIONS_UNAVAILABLE_STATUS: &str = "App exclusions cannot work on this desktop";

const KWIN_FOCUS_SCRIPT: &str = r#"var SERVICE = "app.yank.Yank.Focus";
var PATH = "/dev/yank/Focus";
var IFACE = "dev.yank.Focus";

function yankText(value) {
    if (value === undefined || value === null) {
        return "";
    }
    return String(value);
}

function yankReport(window) {
    if (!window) {
        callDBus(SERVICE, PATH, IFACE, "Report", "", "", "", "0");
        return;
    }
    var desktop = yankText(window.desktopFileName);
    var cls = yankText(window.resourceClass);
    var name = yankText(window.resourceName);
    var pid = window.pid ? String(window.pid) : "0";
    callDBus(SERVICE, PATH, IFACE, "Report", desktop, cls, name, pid);
}

if (workspace.windowActivated) {
    workspace.windowActivated.connect(yankReport);
    yankReport(workspace.activeWindow);
} else if (workspace.clientActivated) {
    workspace.clientActivated.connect(yankReport);
    yankReport(workspace.activeClient);
}
"#;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ExclusionSupport {
    Working,
    Unknown,
    Unavailable,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum FocusProbe {
    Inactive,
    X11,
    Sway,
    Hyprland,
    Kwin,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PasteTarget {
    backend: FocusProbe,
    window_id: String,
}

#[derive(Debug, Clone)]
pub enum ResolvedFocus {
    Identified(SourceIdentity),
    Unestablished,
}

#[derive(Debug, Clone, Default)]
pub struct SourceIdentity {
    pub display_name: Option<String>,
    pub identifiers: Vec<String>,
}

struct SourceSnapshot {
    identity: SourceIdentity,
    kwin_target: Option<PasteTarget>,
    support: ExclusionSupport,
    probe: FocusProbe,
}

#[derive(Clone)]
pub struct SourceWatch {
    inner: Arc<Mutex<SourceSnapshot>>,
}

impl SourceWatch {
    pub fn inactive() -> Self {
        Self {
            inner: Arc::new(Mutex::new(SourceSnapshot {
                identity: SourceIdentity::default(),
                kwin_target: None,
                support: ExclusionSupport::Unknown,
                probe: FocusProbe::Inactive,
            })),
        }
    }

    pub fn spawn(is_wayland: bool) -> Self {
        let probe = if !is_wayland {
            FocusProbe::X11
        } else if sway_available() {
            FocusProbe::Sway
        } else if hyprland_available() {
            FocusProbe::Hyprland
        } else {
            FocusProbe::Kwin
        };
        let support = if probe == FocusProbe::Kwin {
            ExclusionSupport::Unknown
        } else {
            ExclusionSupport::Working
        };
        let watch = Self {
            inner: Arc::new(Mutex::new(SourceSnapshot {
                identity: SourceIdentity::default(),
                kwin_target: None,
                support,
                probe,
            })),
        };
        if probe == FocusProbe::Kwin {
            let cache = watch.inner.clone();
            if let Err(err) = thread::Builder::new().name("yank-source".to_string()).spawn(move || {
                let watch = SourceWatch { inner: cache };
                if let Err(err) = run_kwin_watch(watch.clone()) {
                    eprintln!(
                        "yank: KWin focused-window lookup is not available to an ordinary client: {err}"
                    );
                    watch.set_support(ExclusionSupport::Unavailable);
                }
            }) {
                eprintln!("yank: could not start focused-window lookup: {err}");
                watch.set_support(ExclusionSupport::Unavailable);
            }
        }
        watch
    }

    /// Caller must not be the UI thread: X11, Sway and Hyprland lookups block.
    pub fn resolve_for_capture(&self) -> ResolvedFocus {
        let probe = match self.inner.lock() {
            Ok(guard) => guard.probe,
            Err(err) => {
                eprintln!("yank: focused-window cache lock poisoned: {err}");
                return ResolvedFocus::Unestablished;
            }
        };
        match probe {
            FocusProbe::Inactive => ResolvedFocus::Unestablished,
            FocusProbe::X11 => established(detect_x11_active_source()),
            FocusProbe::Sway => established(detect_sway_source()),
            FocusProbe::Hyprland => established(detect_hyprland_source()),
            FocusProbe::Kwin => self.kwin_focus(),
        }
    }

    pub fn active_paste_target(&self) -> Option<PasteTarget> {
        let probe = match self.inner.lock() {
            Ok(guard) => {
                if guard.probe == FocusProbe::Kwin {
                    return if guard.support == ExclusionSupport::Working {
                        guard.kwin_target.clone()
                    } else {
                        None
                    };
                }
                guard.probe
            }
            Err(err) => {
                eprintln!("yank: focused-window cache lock poisoned: {err}");
                return None;
            }
        };
        match probe {
            FocusProbe::Inactive | FocusProbe::Kwin => None,
            FocusProbe::X11 => detect_x11_paste_target(),
            FocusProbe::Sway => detect_sway_paste_target(),
            FocusProbe::Hyprland => detect_hyprland_paste_target(),
        }
    }

    pub fn exclusion_status(&self) -> Option<&'static str> {
        match self.inner.lock() {
            Ok(guard) => match guard.support {
                ExclusionSupport::Unavailable => Some(EXCLUSIONS_UNAVAILABLE_STATUS),
                ExclusionSupport::Working | ExclusionSupport::Unknown => None,
            },
            Err(err) => {
                eprintln!("yank: focused-window cache lock poisoned: {err}");
                Some(EXCLUSIONS_UNAVAILABLE_STATUS)
            }
        }
    }

    fn note_kwin_silence(&self) {
        let still_unknown = match self.inner.lock() {
            Ok(guard) => guard.support == ExclusionSupport::Unknown,
            Err(err) => {
                eprintln!("yank: focused-window cache lock poisoned: {err}");
                false
            }
        };
        if still_unknown {
            eprintln!(
                "yank: KWin did not report the focused window; app exclusions cannot work on this desktop"
            );
            self.set_support(ExclusionSupport::Unavailable);
        }
    }

    fn set_support(&self, support: ExclusionSupport) {
        match self.inner.lock() {
            Ok(mut guard) => {
                guard.support = support;
                if support == ExclusionSupport::Unavailable {
                    guard.identity = SourceIdentity::default();
                    guard.kwin_target = None;
                }
            }
            Err(err) => eprintln!("yank: focused-window cache lock poisoned: {err}"),
        }
    }

    fn store_kwin_report(&self, identity: SourceIdentity, target: Option<PasteTarget>) {
        match self.inner.lock() {
            Ok(mut guard) => {
                guard.identity = identity;
                guard.kwin_target = target;
            }
            Err(err) => eprintln!("yank: focused-window cache lock poisoned: {err}"),
        }
    }

    fn kwin_focus(&self) -> ResolvedFocus {
        match self.inner.lock() {
            Ok(guard) => {
                if guard.support == ExclusionSupport::Unavailable
                    || guard.identity.identifiers.is_empty()
                {
                    ResolvedFocus::Unestablished
                } else {
                    ResolvedFocus::Identified(guard.identity.clone())
                }
            }
            Err(err) => {
                eprintln!("yank: focused-window cache lock poisoned: {err}");
                ResolvedFocus::Unestablished
            }
        }
    }
}

fn established(detected: Option<SourceIdentity>) -> ResolvedFocus {
    match detected {
        Some(identity) if !identity.identifiers.is_empty() => ResolvedFocus::Identified(identity),
        _ => ResolvedFocus::Unestablished,
    }
}

fn sway_available() -> bool {
    std::env::var_os("SWAYSOCK").is_some()
}

fn hyprland_available() -> bool {
    std::env::var_os("HYPRLAND_INSTANCE_SIGNATURE").is_some()
}

struct FocusReport {
    watch: SourceWatch,
}

#[interface(name = "dev.yank.Focus")]
impl FocusReport {
    #[zbus(name = "Report")]
    fn report(
        &self,
        desktop_file: &str,
        resource_class: &str,
        resource_name: &str,
        pid_text: &str,
    ) {
        self.watch.store_kwin_report(
            identity_from_kwin(desktop_file, resource_class, resource_name, pid_text),
            paste_target_from_kwin(desktop_file, resource_class, resource_name, pid_text),
        );
        self.watch.set_support(ExclusionSupport::Working);
    }
}

fn run_kwin_watch(watch: SourceWatch) -> Result<(), String> {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|err| err.to_string())?;
    runtime.block_on(serve_kwin_script(watch))
}

async fn serve_kwin_script(watch: SourceWatch) -> Result<(), String> {
    let conn = zbus::Connection::session()
        .await
        .map_err(|err| err.to_string())?;
    let dbus_proxy = zbus::fdo::DBusProxy::new(&conn)
        .await
        .map_err(|err| err.to_string())?;
    let kwin_name = zbus::names::BusName::try_from(KWIN_BUS_NAME)
        .map_err(|err| err.to_string())?;
    let kwin_present = dbus_proxy
        .name_has_owner(kwin_name)
        .await
        .map_err(|err| err.to_string())?;
    if !kwin_present {
        return Err("org.kde.KWin is not on the session bus".to_string());
    }

    let script_path = write_kwin_script()?;
    conn.object_server()
        .at(FOCUS_OBJECT_PATH, FocusReport { watch: watch.clone() })
        .await
        .map_err(|err| err.to_string())?;
    let focus_name = zbus::names::WellKnownName::try_from(FOCUS_BUS_NAME)
        .map_err(|err| err.to_string())?;
    conn.request_name(focus_name)
        .await
        .map_err(|err| err.to_string())?;

    let scripting = zbus::Proxy::new(
        &conn,
        KWIN_BUS_NAME,
        "/Scripting",
        "org.kde.kwin.Scripting",
    )
    .await
    .map_err(|err| err.to_string())?;
    let loaded: bool = match scripting
        .call("isScriptLoaded", &(KWIN_SCRIPT_PLUGIN,))
        .await
    {
        Ok(loaded) => loaded,
        Err(err) => {
            eprintln!("yank: could not ask KWin whether the focus script is loaded: {err}");
            false
        }
    };
    if loaded {
        let unloaded: bool = scripting
            .call("unloadScript", &(KWIN_SCRIPT_PLUGIN,))
            .await
            .map_err(|err| format!("unload previous focus script: {err}"))?;
        if !unloaded {
            return Err("KWin did not unload the previous focus script".to_string());
        }
    }
    let script_path_text = script_path.to_string_lossy().to_string();
    let script_id: i32 = scripting
        .call("loadScript", &(script_path_text, KWIN_SCRIPT_PLUGIN))
        .await
        .map_err(|err| format!("load focus script: {err}"))?;
    if script_id < 0 {
        return Err(format!("KWin refused the focus script ({script_id})"));
    }
    let script_object = format!("/Scripting/Script{script_id}");
    let script = zbus::Proxy::new(&conn, KWIN_BUS_NAME, script_object.as_str(), "org.kde.kwin.Script")
        .await
        .map_err(|err| err.to_string())?;
    script
        .call_noreply("run", &())
        .await
        .map_err(|err| format!("run focus script: {err}"))?;

    let waiting = watch.clone();
    tokio::spawn(async move {
        tokio::time::sleep(KWIN_FIRST_REPORT_TIMEOUT).await;
        waiting.note_kwin_silence();
    });
    std::future::pending::<()>().await;
    Ok(())
}

fn write_kwin_script() -> Result<std::path::PathBuf, String> {
    let dir = data_dir();
    ensure_private_dir(&dir).map_err(|err| err.to_string())?;
    let path = dir.join("kwin-focus.js");
    fs::write(&path, KWIN_FOCUS_SCRIPT).map_err(|err| err.to_string())?;
    set_private_file_permissions(&path).map_err(|err| err.to_string())?;
    Ok(path)
}

fn identity_from_kwin(
    desktop_file: &str,
    resource_class: &str,
    resource_name: &str,
    pid_text: &str,
) -> SourceIdentity {
    let mut source = SourceIdentity::default();
    let desktop = desktop_file.trim();
    if !desktop.is_empty() {
        let stem = Path::new(desktop)
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or(desktop);
        if !stem.is_empty() {
            source.display_name = Some(stem.to_string());
            source.identifiers.push(stem.to_string());
        }
        if desktop != stem {
            source.identifiers.push(desktop.to_string());
        }
    }
    for name in [resource_class.trim(), resource_name.trim()] {
        if name.is_empty() {
            continue;
        }
        if source.display_name.is_none() {
            source.display_name = Some(name.to_string());
        }
        source.identifiers.push(name.to_string());
    }
    if let Ok(pid) = pid_text.trim().parse::<u32>()
        && pid > 0
    {
        enrich_from_proc(&mut source, pid);
    }
    source
}

fn paste_target_from_kwin(
    desktop_file: &str,
    resource_class: &str,
    resource_name: &str,
    pid_text: &str,
) -> Option<PasteTarget> {
    let pid = pid_text.trim().parse::<u32>().ok().filter(|&p| p > 0);
    if pid == Some(std::process::id()) {
        return None;
    }
    let desktop = desktop_file.trim();
    let class = resource_class.trim();
    let name = resource_name.trim();
    if desktop.is_empty() && class.is_empty() && name.is_empty() && pid.is_none() {
        return None;
    }
    Some(PasteTarget {
        backend: FocusProbe::Kwin,
        window_id: format!(
            "{desktop}\0{class}\0{name}\0{}",
            pid.unwrap_or(0)
        ),
    })
}

fn log_lookup_once(key: &str, message: &str) {
    use std::collections::HashSet;
    use std::sync::OnceLock;
    static SEEN: OnceLock<Mutex<HashSet<String>>> = OnceLock::new();
    let seen = SEEN.get_or_init(|| Mutex::new(HashSet::new()));
    let Ok(mut guard) = seen.lock() else {
        eprintln!("yank: {message}");
        return;
    };
    if guard.insert(key.to_string()) {
        eprintln!("yank: {message}");
    }
}

fn command_stdout(program: &'static str, args: &[&str]) -> Option<Vec<u8>> {
    let mut child = match Command::new(program)
        .args(args)
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
    {
        Ok(child) => child,
        Err(err) => {
            log_lookup_once(
                &format!("spawn:{program}"),
                &format!("could not start {program}: {err}"),
            );
            return None;
        }
    };
    let Some(mut stdout_pipe) = child.stdout.take() else {
        log_lookup_once(
            &format!("stdout:{program}"),
            &format!("{program} produced no output pipe"),
        );
        if let Err(err) = child.kill() {
            eprintln!("yank: could not stop {program}: {err}");
        }
        return None;
    };
    let (tx, rx) = std::sync::mpsc::channel();
    thread::spawn(move || {
        let mut buf = Vec::new();
        if let Err(err) = stdout_pipe.read_to_end(&mut buf) {
            log_lookup_once(
                &format!("read:{program}"),
                &format!("could not read {program} output: {err}"),
            );
        }
        if tx.send(buf).is_err() {
            // The lookup timed out and dropped the receiver.
        }
    });
    let started = Instant::now();
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) if started.elapsed() >= SOURCE_COMMAND_TIMEOUT => {
                if let Err(err) = child.kill() {
                    eprintln!("yank: could not stop timed-out {program}: {err}");
                }
                if let Err(err) = child.wait() {
                    eprintln!("yank: could not reap timed-out {program}: {err}");
                }
                log_lookup_once(
                    &format!("timeout:{program}"),
                    &format!("{program} exceeded the focused-window lookup limit"),
                );
                return None;
            }
            Ok(None) => thread::sleep(Duration::from_millis(10)),
            Err(err) => {
                eprintln!("yank: could not wait for {program}: {err}");
                if let Err(kill_err) = child.kill() {
                    eprintln!("yank: could not stop {program}: {kill_err}");
                }
                return None;
            }
        }
    };
    let stdout = match rx.recv_timeout(Duration::from_millis(50)) {
        Ok(buf) => buf,
        Err(err) => {
            log_lookup_once(
                &format!("recv:{program}"),
                &format!("could not collect {program} output: {err}"),
            );
            Vec::new()
        }
    };
    if !status.success() {
        log_lookup_once(
            &format!("status:{program}"),
            &format!("{program} exited with {status}"),
        );
        return None;
    }
    Some(stdout)
}

fn detect_x11_active_source() -> Option<SourceIdentity> {
    let mut source = SourceIdentity::default();
    let root_out = command_stdout("xprop", &["-root", "_NET_ACTIVE_WINDOW"])?;
    let root_text = String::from_utf8_lossy(&root_out);
    let Some(win_id) = root_text
        .split_whitespace()
        .rev()
        .find(|tok| tok.starts_with("0x"))
    else {
        return Some(source);
    };
    if win_id == "0x0" {
        return Some(source);
    }

    let win_out = command_stdout("xprop", &["-id", win_id, "WM_CLASS", "_NET_WM_PID"])?;
    let win_text = String::from_utf8_lossy(&win_out);
    for line in win_text.lines() {
        if let Some(rest) = line.strip_prefix("WM_CLASS(STRING) = ") {
            let classes: Vec<String> = rest
                .split(',')
                .map(|s| s.trim().trim_matches('"').to_string())
                .filter(|s| !s.is_empty())
                .collect();
            if let Some(last) = classes.last() {
                source.display_name = Some(last.clone());
            }
            source.identifiers.extend(classes);
        } else if let Some(rest) = line.strip_prefix("_NET_WM_PID(CARDINAL) = ")
            && let Ok(pid) = rest.trim().parse::<u32>()
        {
            enrich_from_proc(&mut source, pid);
        }
    }
    Some(source)
}

fn enrich_from_proc(source: &mut SourceIdentity, pid: u32) {
    if let Ok(comm) = fs::read_to_string(format!("/proc/{pid}/comm")) {
        let name = comm.trim();
        if !name.is_empty() {
            if source.display_name.is_none() {
                source.display_name = Some(name.to_string());
            }
            source.identifiers.push(name.to_string());
        }
    }
    if let Ok(cmdline) = fs::read(format!("/proc/{pid}/cmdline"))
        && let Some(first) = cmdline.split(|&b| b == 0).next()
        && let Ok(arg0) = std::str::from_utf8(first)
        && let Some(base) = Path::new(arg0).file_name().and_then(|s| s.to_str())
    {
        source.identifiers.push(base.to_string());
    }
    if let Ok(cgroup) = fs::read_to_string(format!("/proc/{pid}/cgroup")) {
        for token in cgroup.split(['/', '-', '@']) {
            if token.contains('.') && token.len() > 4 {
                source.identifiers.push(token.trim().to_string());
            }
        }
    }
}

fn detect_sway_source() -> Option<SourceIdentity> {
    let out = command_stdout("swaymsg", &["-t", "get_tree"])?;
    let val: serde_json::Value = serde_json::from_slice(&out).ok()?;
    Some(find_sway_focused(&val).unwrap_or_default())
}

fn find_sway_focused(node: &serde_json::Value) -> Option<SourceIdentity> {
    if node.get("focused").and_then(|v| v.as_bool()) == Some(true) {
        let mut src = SourceIdentity::default();
        if let Some(app_id) = node.get("app_id").and_then(|v| v.as_str()).filter(|s| !s.is_empty())
        {
            src.display_name = Some(app_id.to_string());
            src.identifiers.push(app_id.to_string());
        }
        if let Some(class) = node
            .get("window_properties")
            .and_then(|wp| wp.get("class"))
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
        {
            if src.display_name.is_none() {
                src.display_name = Some(class.to_string());
            }
            src.identifiers.push(class.to_string());
        }
        if let Some(pid) = node.get("pid").and_then(|v| v.as_u64()) {
            enrich_from_proc(&mut src, pid as u32);
        }
        return Some(src);
    }
    for key in ["nodes", "floating_nodes"] {
        if let Some(children) = node.get(key).and_then(|v| v.as_array()) {
            for child in children {
                if let Some(found) = find_sway_focused(child) {
                    return Some(found);
                }
            }
        }
    }
    None
}

fn detect_hyprland_source() -> Option<SourceIdentity> {
    let out = command_stdout("hyprctl", &["activewindow", "-j"])?;
    let val: serde_json::Value = serde_json::from_slice(&out).ok()?;
    let mut src = SourceIdentity::default();
    for key in ["class", "initialClass"] {
        if let Some(s) = val.get(key).and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
            if src.display_name.is_none() {
                src.display_name = Some(s.to_string());
            }
            src.identifiers.push(s.to_string());
        }
    }
    if let Some(pid) = val.get("pid").and_then(|v| v.as_u64()) {
        enrich_from_proc(&mut src, pid as u32);
    }
    Some(src)
}

fn detect_x11_paste_target() -> Option<PasteTarget> {
    let win_id = detect_x11_active_window_id()?;
    if win_id == 0 {
        return None;
    }
    if detect_x11_window_pid(win_id) == Some(std::process::id()) {
        return None;
    }
    Some(PasteTarget {
        backend: FocusProbe::X11,
        window_id: win_id.to_string(),
    })
}

fn detect_x11_active_window_id() -> Option<u64> {
    if let Some(root_out) = command_stdout("xprop", &["-root", "_NET_ACTIVE_WINDOW"]) {
        let root_text = String::from_utf8_lossy(&root_out);
        if let Some(hex_id) = root_text
            .split_whitespace()
            .rev()
            .find_map(|tok| tok.strip_prefix("0x"))
            && let Ok(id) = u64::from_str_radix(hex_id, 16)
        {
            return Some(id);
        }
    }
    let out = command_stdout("xdotool", &["getactivewindow"])?;
    String::from_utf8_lossy(&out).trim().parse::<u64>().ok()
}

fn detect_x11_window_pid(win_id: u64) -> Option<u32> {
    let hex_id = format!("0x{win_id:x}");
    if let Some(win_out) = command_stdout("xprop", &["-id", &hex_id, "_NET_WM_PID"]) {
        let win_text = String::from_utf8_lossy(&win_out);
        for line in win_text.lines() {
            if let Some(rest) = line.strip_prefix("_NET_WM_PID(CARDINAL) = ")
                && let Ok(pid) = rest.trim().parse::<u32>()
            {
                return Some(pid);
            }
        }
    }
    let dec_id = win_id.to_string();
    let out = command_stdout("xdotool", &["getwindowpid", &dec_id])?;
    String::from_utf8_lossy(&out).trim().parse::<u32>().ok()
}

fn detect_sway_paste_target() -> Option<PasteTarget> {
    let out = command_stdout("swaymsg", &["-t", "get_tree"])?;
    let val: serde_json::Value = serde_json::from_slice(&out).ok()?;
    find_sway_focused_target(&val)
}

fn find_sway_focused_target(node: &serde_json::Value) -> Option<PasteTarget> {
    if node.get("focused").and_then(|v| v.as_bool()) == Some(true) {
        if node.get("pid").and_then(|v| v.as_u64()) == Some(u64::from(std::process::id())) {
            return None;
        }
        let id = node.get("id").and_then(|v| v.as_u64())?;
        return Some(PasteTarget {
            backend: FocusProbe::Sway,
            window_id: id.to_string(),
        });
    }
    for key in ["nodes", "floating_nodes"] {
        if let Some(children) = node.get(key).and_then(|v| v.as_array()) {
            for child in children {
                if let Some(found) = find_sway_focused_target(child) {
                    return Some(found);
                }
            }
        }
    }
    None
}

fn detect_hyprland_paste_target() -> Option<PasteTarget> {
    let out = command_stdout("hyprctl", &["activewindow", "-j"])?;
    let val: serde_json::Value = serde_json::from_slice(&out).ok()?;
    if val.get("pid").and_then(|v| v.as_u64()) == Some(u64::from(std::process::id())) {
        return None;
    }
    let addr = val
        .get("address")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty() && *s != "0x0")?;
    Some(PasteTarget {
        backend: FocusProbe::Hyprland,
        window_id: addr.to_string(),
    })
}
