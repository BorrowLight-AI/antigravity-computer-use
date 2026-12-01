use std::collections::{HashMap, HashSet};
use std::ffi::c_void;
use std::path::{Path, PathBuf};
use std::thread;
use std::time::{Duration, Instant};

use windows::core::{HSTRING, PCWSTR, PWSTR};
use windows::Win32::Foundation::{CloseHandle, BOOL, HANDLE, HWND, LPARAM, RECT, TRUE, WPARAM};
use windows::Win32::Graphics::Dwm::{
    DwmGetWindowAttribute, DWMWA_CLOAKED, DWMWA_EXTENDED_FRAME_BOUNDS,
};
use windows::Win32::Graphics::Gdi::{
    EnumDisplayMonitors, GetMonitorInfoW, HDC, HMONITOR, MONITORINFOEXW,
};
use windows::Win32::Security::{
    GetTokenInformation, TokenElevation, TOKEN_ELEVATION, TOKEN_QUERY,
};
use windows::Win32::Storage::Packaging::Appx::GetApplicationUserModelId;
use windows::Win32::System::Registry::{
    RegCloseKey, RegOpenKeyExW, RegQueryValueExW, HKEY, HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE,
    KEY_READ,
};
use windows::Win32::System::Threading::{
    AttachThreadInput, GetCurrentThreadId, OpenProcess, OpenProcessToken,
    QueryFullProcessImageNameW, PROCESS_NAME_WIN32, PROCESS_QUERY_LIMITED_INFORMATION,
};
use windows::Win32::UI::HiDpi::{GetDpiForMonitor, MDT_EFFECTIVE_DPI};
use windows::Win32::UI::Shell::{ShellExecuteExW, SEE_MASK_NOCLOSEPROCESS, SHELLEXECUTEINFOW};
use windows::Win32::UI::WindowsAndMessaging::{
    BringWindowToTop, EnumChildWindows, EnumWindows, GetClassNameW, GetForegroundWindow,
    GetWindow, GetWindowLongW, GetWindowRect, GetWindowTextLengthW, GetWindowTextW,
    GetWindowThreadProcessId, IsHungAppWindow, IsIconic, IsWindow, IsWindowVisible,
    PostMessageW, SetForegroundWindow, SetWindowPos, ShowWindow, ShowWindowAsync, GWL_EXSTYLE,
    GW_OWNER, SWP_NOACTIVATE, SWP_NOZORDER, SW_MINIMIZE, SW_RESTORE, SW_SHOWNOACTIVATE,
    SW_SHOWNORMAL, WM_CLOSE, WS_EX_TOOLWINDOW,
};

use crate::error::EngineError;
use crate::geometry::Rect;
use crate::safety_guard;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum InputMode {
    Auto,
    Background,
    Foreground,
}

impl InputMode {
    pub fn as_str(&self) -> &'static str {
        match self {
            InputMode::Auto => "auto",
            InputMode::Background => "background",
            InputMode::Foreground => "foreground",
        }
    }
}

pub fn resolved_input_mode(env_value: Option<&str>) -> InputMode {
    let norm = env_value.unwrap_or("").trim().to_ascii_lowercase();
    match norm.as_str() {
        "background" | "strict" => InputMode::Background,
        "foreground" => InputMode::Foreground,
        _ => InputMode::Auto,
    }
}

pub fn input_mode() -> InputMode {
    let val = std::env::var("AG_CU_INPUT_MODE").ok();
    resolved_input_mode(val.as_deref())
}

pub fn desktop_input_enabled() -> bool {
    input_mode() != InputMode::Background
}

#[derive(Debug, Clone)]
pub struct DisplayInfo {
    pub id: u64,
    pub bounds: Rect,
    pub visible_frame: Rect,
    pub scale: f64,
    pub is_primary: bool,
}

#[derive(Debug, Clone)]
pub struct WindowInfo {
    pub window_id: u64,
    pub pid: u32,
    pub app_name: String,
    pub bundle_id: String,
    pub title: String,
    pub frame: Rect,
    pub is_on_screen: bool,
}

#[derive(Debug, Clone)]
pub struct AppIdentity {
    pub pid: u32,
    pub name: String,
    pub bundle_id: String,
    pub hwnd: Option<u64>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ExactAppCandidate {
    pub pid: u32,
    pub bundle_id: String,
    pub localized_name: String,
    pub bundle_basename: String,
    pub is_regular: bool,
    pub has_visible_window: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct WindowMatchCandidate {
    pub index: usize,
    pub title: String,
    pub frame: Option<Rect>,
}

pub fn has_accessibility_permission() -> bool {
    true
}

pub fn has_screen_recording_permission() -> bool {
    true
}

pub fn is_current_process_elevated() -> bool {
    is_process_elevated(std::process::id()).unwrap_or(false)
}

pub fn is_process_elevated(pid: u32) -> Option<bool> {
    if pid == 0 {
        return None;
    }
    unsafe {
        let proc_handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid).ok()?;
        let mut token = HANDLE::default();
        let ok_tok = OpenProcessToken(proc_handle, TOKEN_QUERY, &mut token);
        let _ = CloseHandle(proc_handle);
        ok_tok.ok()?;

        let mut elevation = TOKEN_ELEVATION::default();
        let mut ret_len = 0u32;
        let ok_info = GetTokenInformation(
            token,
            TokenElevation,
            Some(&mut elevation as *mut _ as *mut c_void),
            std::mem::size_of::<TOKEN_ELEVATION>() as u32,
            &mut ret_len,
        );
        let _ = CloseHandle(token);
        ok_info.ok()?;
        Some(elevation.TokenIsElevated != 0)
    }
}

pub fn check_uipi_access(target_pid: u32) -> Result<(), EngineError> {
    if target_pid == 0 {
        return Ok(());
    }
    if !is_current_process_elevated() && is_process_elevated(target_pid) == Some(true) {
        return Err(EngineError::PermissionDenied(
            "Target application is running elevated (Administrator) while ag-cu-mcp is not. Windows UIPI blocks input to elevated windows; run the host as Administrator or handle this window manually.".to_string(),
        ));
    }
    Ok(())
}

pub fn all_displays_summary() -> Vec<DisplayInfo> {
    unsafe extern "system" fn enum_proc(
        hmon: HMONITOR,
        _hdc: HDC,
        _rect: *mut RECT,
        lparam: LPARAM,
    ) -> BOOL {
        let list = &mut *(lparam.0 as *mut Vec<DisplayInfo>);
        let mut info = MONITORINFOEXW::default();
        info.monitorInfo.cbSize = std::mem::size_of::<MONITORINFOEXW>() as u32;
        if GetMonitorInfoW(hmon, &mut info.monitorInfo as *mut _).as_bool() {
            let r = info.monitorInfo.rcMonitor;
            let w = info.monitorInfo.rcWork;
            let mut dpi_x = 96u32;
            let mut dpi_y = 96u32;
            let _ = GetDpiForMonitor(hmon, MDT_EFFECTIVE_DPI, &mut dpi_x, &mut dpi_y);
            let scale = (dpi_x as f64 / 96.0).max(1.0);
            let bounds = Rect::new(
                r.left as f64,
                r.top as f64,
                (r.right - r.left) as f64,
                (r.bottom - r.top) as f64,
            );
            let visible = Rect::new(
                w.left as f64,
                w.top as f64,
                (w.right - w.left) as f64,
                (w.bottom - w.top) as f64,
            );
            let is_primary = (info.monitorInfo.dwFlags & 1) != 0;
            list.push(DisplayInfo {
                id: hmon.0 as usize as u64,
                bounds,
                visible_frame: visible,
                scale,
                is_primary,
            });
        }
        TRUE
    }

    let mut displays: Vec<DisplayInfo> = Vec::new();
    unsafe {
        let _ = EnumDisplayMonitors(
            None,
            None,
            Some(enum_proc),
            LPARAM(&mut displays as *mut _ as isize),
        );
    }
    displays.sort_by_key(|d| (!d.is_primary, d.bounds.x as i64, d.bounds.y as i64));
    if displays.is_empty() {
        displays.push(DisplayInfo {
            id: 1,
            bounds: Rect::new(0.0, 0.0, 1920.0, 1080.0),
            visible_frame: Rect::new(0.0, 0.0, 1920.0, 1040.0),
            scale: 1.0,
            is_primary: true,
        });
    }
    displays
}

pub fn hwnd_from_u64(id: u64) -> HWND {
    HWND(id as usize as *mut c_void)
}

pub fn u64_from_hwnd(hwnd: HWND) -> u64 {
    hwnd.0 as usize as u64
}

pub fn window_rect_raw(hwnd: HWND) -> Option<Rect> {
    let mut r = RECT::default();
    unsafe { GetWindowRect(hwnd, &mut r).ok()? };
    Some(Rect::new(
        r.left as f64,
        r.top as f64,
        (r.right - r.left) as f64,
        (r.bottom - r.top) as f64,
    ))
}

pub fn window_rect_extended(hwnd: HWND) -> Option<Rect> {
    let mut r = RECT::default();
    let dwm_ok = unsafe {
        DwmGetWindowAttribute(
            hwnd,
            DWMWA_EXTENDED_FRAME_BOUNDS,
            &mut r as *mut _ as *mut c_void,
            std::mem::size_of::<RECT>() as u32,
        )
    }
    .is_ok();
    if dwm_ok {
        return Some(Rect::new(
            r.left as f64,
            r.top as f64,
            (r.right - r.left) as f64,
            (r.bottom - r.top) as f64,
        ));
    }
    window_rect_raw(hwnd)
}

fn is_window_cloaked(hwnd: HWND) -> bool {
    let mut cloaked = 0u32;
    let ok = unsafe {
        DwmGetWindowAttribute(
            hwnd,
            DWMWA_CLOAKED,
            &mut cloaked as *mut _ as *mut c_void,
            std::mem::size_of::<u32>() as u32,
        )
    }
    .is_ok();
    ok && cloaked != 0
}

fn window_title(hwnd: HWND) -> String {
    unsafe {
        let len = GetWindowTextLengthW(hwnd);
        if len <= 0 {
            return String::new();
        }
        let mut buf = vec![0u16; (len as usize) + 1];
        let copied = GetWindowTextW(hwnd, &mut buf);
        if copied <= 0 {
            return String::new();
        }
        String::from_utf16_lossy(&buf[..copied as usize])
    }
}

fn window_class_name(hwnd: HWND) -> String {
    let mut buf = [0u16; 256];
    let len = unsafe { GetClassNameW(hwnd, &mut buf) };
    if len <= 0 {
        return String::new();
    }
    String::from_utf16_lossy(&buf[..len as usize])
}

fn process_image_and_aumid(pid: u32) -> (String, String) {
    if pid == 0 {
        return (format!("pid:{pid}"), String::new());
    }
    unsafe {
        let Ok(handle) = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) else {
            return (format!("pid:{pid}"), String::new());
        };
        let mut buf = [0u16; 1024];
        let mut size = buf.len() as u32;
        let exe_path = if QueryFullProcessImageNameW(
            handle,
            PROCESS_NAME_WIN32,
            PWSTR(buf.as_mut_ptr()),
            &mut size,
        )
        .is_ok()
        {
            String::from_utf16_lossy(&buf[..size as usize])
        } else {
            String::new()
        };

        let mut aumid_buf = [0u16; 256];
        let mut aumid_len = aumid_buf.len() as u32;
        let aumid = if GetApplicationUserModelId(handle, &mut aumid_len, PWSTR(aumid_buf.as_mut_ptr())).is_ok()
            && aumid_len > 1
        {
            String::from_utf16_lossy(&aumid_buf[..(aumid_len as usize).saturating_sub(1)])
        } else {
            String::new()
        };

        let _ = CloseHandle(handle);

        let path = Path::new(&exe_path);
        let filename = path
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_string();
        let stem = path
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_string();

        let app_name = if !stem.is_empty() {
            stem
        } else {
            format!("pid:{pid}")
        };
        let bundle_id = if !aumid.is_empty() { aumid } else { filename };
        (app_name, bundle_id)
    }
}

fn unwrap_uwp_child_pid(host_hwnd: HWND, host_pid: u32) -> u32 {
    struct Search {
        host_pid: u32,
        found_pid: Option<u32>,
    }

    unsafe extern "system" fn child_proc(hwnd: HWND, lparam: LPARAM) -> BOOL {
        let state = &mut *(lparam.0 as *mut Search);
        let mut cpid = 0u32;
        GetWindowThreadProcessId(hwnd, Some(&mut cpid));
        if cpid != 0 && cpid != state.host_pid {
            let cls = window_class_name(hwnd);
            if cls == "Windows.UI.Core.CoreWindow" || state.found_pid.is_none() {
                state.found_pid = Some(cpid);
                if cls == "Windows.UI.Core.CoreWindow" {
                    return BOOL(0);
                }
            }
        }
        TRUE
    }

    let mut search = Search {
        host_pid,
        found_pid: None,
    };
    unsafe {
        let _ = EnumChildWindows(
            host_hwnd,
            Some(child_proc),
            LPARAM(&mut search as *mut _ as isize),
        );
    }
    search.found_pid.unwrap_or(host_pid)
}

fn resolve_window_identity(hwnd: HWND) -> (u32, String, String) {
    let mut raw_pid = 0u32;
    unsafe {
        GetWindowThreadProcessId(hwnd, Some(&mut raw_pid));
    }
    let (mut app_name, mut bundle_id) = process_image_and_aumid(raw_pid);
    if app_name.eq_ignore_ascii_case("ApplicationFrameHost") {
        let real_pid = unwrap_uwp_child_pid(hwnd, raw_pid);
        if real_pid != raw_pid {
            let (uwp_name, uwp_id) = process_image_and_aumid(real_pid);
            raw_pid = real_pid;
            app_name = uwp_name;
            bundle_id = uwp_id;
        }
    }
    (raw_pid, app_name, bundle_id)
}

pub fn visible_windows() -> Vec<WindowInfo> {
    enumerate_windows(None, false)
}

pub fn windows_for_pid(pid: u32, include_offscreen: bool) -> Vec<WindowInfo> {
    enumerate_windows(Some(pid), include_offscreen)
}

fn enumerate_windows(filter_pid: Option<u32>, include_offscreen: bool) -> Vec<WindowInfo> {
    struct EnumCtx {
        self_pid: u32,
        filter_pid: Option<u32>,
        include_offscreen: bool,
        proc_cache: HashMap<u32, (String, String)>,
        out: Vec<WindowInfo>,
    }

    unsafe extern "system" fn enum_proc(hwnd: HWND, lparam: LPARAM) -> BOOL {
        let ctx = &mut *(lparam.0 as *mut EnumCtx);

        if !IsWindowVisible(hwnd).as_bool() {
            return TRUE;
        }
        if !ctx.include_offscreen && IsIconic(hwnd).as_bool() {
            return TRUE;
        }
        if is_window_cloaked(hwnd) {
            return TRUE;
        }
        let ex_style = GetWindowLongW(hwnd, GWL_EXSTYLE);
        if (ex_style & WS_EX_TOOLWINDOW.0 as i32) != 0 {
            return TRUE;
        }
        if let Ok(owner) = GetWindow(hwnd, GW_OWNER) {
            if !owner.0.is_null() {
                return TRUE;
            }
        }

        let Some(frame) = window_rect_extended(hwnd) else {
            return TRUE;
        };
        if frame.width < 50.0 || frame.height < 50.0 {
            return TRUE;
        }

        let mut pid = 0u32;
        GetWindowThreadProcessId(hwnd, Some(&mut pid));
        if pid == 0 || pid == ctx.self_pid {
            return TRUE;
        }

        let (app_name, bundle_id) = {
            let entry = ctx
                .proc_cache
                .entry(pid)
                .or_insert_with(|| process_image_and_aumid(pid));
            if entry.0.eq_ignore_ascii_case("ApplicationFrameHost") {
                let real_pid = unwrap_uwp_child_pid(hwnd, pid);
                if real_pid != pid {
                    pid = real_pid;
                    ctx.proc_cache
                        .entry(pid)
                        .or_insert_with(|| process_image_and_aumid(pid))
                        .clone()
                } else {
                    entry.clone()
                }
            } else {
                entry.clone()
            }
        };

        if let Some(target_pid) = ctx.filter_pid {
            if pid != target_pid {
                return TRUE;
            }
        }

        let title = window_title(hwnd);
        let cls = window_class_name(hwnd);
        if title.is_empty() && (cls == "Progman" || cls == "WorkerW" || cls == "Shell_TrayWnd") {
            return TRUE;
        }
        if cls == "Windows.UI.Core.CoreWindow" && title.is_empty() {
            return TRUE;
        }

        ctx.out.push(WindowInfo {
            window_id: u64_from_hwnd(hwnd),
            pid,
            app_name,
            bundle_id,
            title,
            frame,
            is_on_screen: !IsIconic(hwnd).as_bool(),
        });
        TRUE
    }

    let mut ctx = EnumCtx {
        self_pid: std::process::id(),
        filter_pid,
        include_offscreen,
        proc_cache: HashMap::new(),
        out: Vec::new(),
    };
    unsafe {
        let _ = EnumWindows(Some(enum_proc), LPARAM(&mut ctx as *mut _ as isize));
    }
    ctx.out
}

pub fn frontmost_app() -> Option<AppIdentity> {
    let hwnd = unsafe { GetForegroundWindow() };
    if !hwnd.0.is_null() && unsafe { IsWindow(hwnd).as_bool() } {
        let (pid, name, bundle_id) = resolve_window_identity(hwnd);
        if pid != 0 {
            return Some(AppIdentity {
                pid,
                name,
                bundle_id,
                hwnd: Some(u64_from_hwnd(hwnd)),
            });
        }
    }
    if let Some(win) = visible_windows().into_iter().next() {
        return Some(AppIdentity {
            pid: win.pid,
            name: win.app_name,
            bundle_id: win.bundle_id,
            hwnd: Some(win.window_id),
        });
    }
    None
}

pub fn frames_approximately_equal(a: Rect, b: Rect, tolerance: f64) -> bool {
    a.approx_eq(b, tolerance)
}

pub fn select_exact_app_candidate<'a>(
    query: &str,
    candidates: &'a [ExactAppCandidate],
) -> Option<&'a ExactAppCandidate> {
    let name = query.trim();
    if name.is_empty() {
        return None;
    }
    let lower = name.to_ascii_lowercase();
    let matches = |c: &ExactAppCandidate| -> bool {
        c.bundle_id.to_ascii_lowercase() == lower
            || c.localized_name.to_ascii_lowercase() == lower
            || (!c.bundle_basename.is_empty() && c.bundle_basename.to_ascii_lowercase() == lower)
    };

    let regular_matches: Vec<&ExactAppCandidate> = candidates
        .iter()
        .filter(|c| c.is_regular && matches(c))
        .collect();
    if regular_matches.len() == 1 {
        return Some(regular_matches[0]);
    }
    if regular_matches.len() > 1 {
        let with_win: Vec<&ExactAppCandidate> = regular_matches
            .into_iter()
            .filter(|c| c.has_visible_window)
            .collect();
        return if with_win.len() == 1 {
            Some(with_win[0])
        } else {
            None
        };
    }

    let all_matches: Vec<&ExactAppCandidate> = candidates.iter().filter(|c| matches(c)).collect();
    if all_matches.len() == 1 {
        Some(all_matches[0])
    } else {
        None
    }
}

pub fn select_fuzzy_app_candidate<'a>(
    query: &str,
    candidates: &'a [ExactAppCandidate],
) -> Option<&'a ExactAppCandidate> {
    let trimmed = query.trim();
    if trimmed.is_empty() {
        return None;
    }
    let lower = trimmed.to_ascii_lowercase();

    let exact_match = |c: &ExactAppCandidate| -> bool {
        c.bundle_id.to_ascii_lowercase() == lower
            || c.localized_name.to_ascii_lowercase() == lower
            || (!c.bundle_basename.is_empty() && c.bundle_basename.to_ascii_lowercase() == lower)
    };
    let fuzzy_match = |c: &ExactAppCandidate| -> bool {
        c.localized_name.to_ascii_lowercase().contains(&lower)
            || c.bundle_id.to_ascii_lowercase().contains(&lower)
            || (!c.bundle_basename.is_empty()
                && c.bundle_basename.to_ascii_lowercase().contains(&lower))
    };
    let pick_best = |list: Vec<&'a ExactAppCandidate>| -> Option<&'a ExactAppCandidate> {
        list.iter()
            .copied()
            .find(|c| c.is_regular && c.has_visible_window)
            .or_else(|| list.iter().copied().find(|c| c.is_regular))
            .or_else(|| list.into_iter().next())
    };

    let exacts: Vec<&ExactAppCandidate> = candidates.iter().filter(|c| exact_match(c)).collect();
    if let Some(best) = pick_best(exacts) {
        return Some(best);
    }
    let fuzzies: Vec<&ExactAppCandidate> = candidates.iter().filter(|c| fuzzy_match(c)).collect();
    pick_best(fuzzies)
}

fn collect_running_app_candidates(windows: &[WindowInfo]) -> (Vec<ExactAppCandidate>, HashMap<u32, AppIdentity>) {
    let visible_pids: HashSet<u32> = windows.iter().map(|w| w.pid).collect();
    let mut by_pid: HashMap<u32, AppIdentity> = HashMap::new();
    let mut candidates: Vec<ExactAppCandidate> = Vec::new();
    let mut seen_pids: HashSet<u32> = HashSet::new();

    for win in windows {
        if !seen_pids.insert(win.pid) {
            continue;
        }
        let stem = win.app_name.clone();
        candidates.push(ExactAppCandidate {
            pid: win.pid,
            bundle_id: win.bundle_id.clone(),
            localized_name: win.app_name.clone(),
            bundle_basename: stem,
            is_regular: true,
            has_visible_window: visible_pids.contains(&win.pid),
        });
        by_pid.insert(
            win.pid,
            AppIdentity {
                pid: win.pid,
                name: win.app_name.clone(),
                bundle_id: win.bundle_id.clone(),
                hwnd: Some(win.window_id),
            },
        );
    }

    (candidates, by_pid)
}

pub fn resolve_app(query: Option<&str>) -> Option<AppIdentity> {
    let Some(q) = query.map(str::trim).filter(|s| !s.is_empty()) else {
        return frontmost_app();
    };
    let windows = visible_windows();
    let (candidates, by_pid) = collect_running_app_candidates(&windows);
    if let Some(matched) = select_fuzzy_app_candidate(q, &candidates) {
        return by_pid.get(&matched.pid).cloned();
    }
    // Also check window title substring if exe name didn't match
    let lower = q.to_ascii_lowercase();
    if let Some(win) = windows
        .into_iter()
        .find(|w| w.title.to_ascii_lowercase().contains(&lower))
    {
        return Some(AppIdentity {
            pid: win.pid,
            name: win.app_name,
            bundle_id: win.bundle_id,
            hwnd: Some(win.window_id),
        });
    }
    None
}

pub fn exact_app(query: &str) -> Result<AppIdentity, EngineError> {
    let windows = visible_windows();
    let (candidates, by_pid) = collect_running_app_candidates(&windows);
    let selected = select_exact_app_candidate(query, &candidates).ok_or_else(|| {
        EngineError::NotFound(format!(
            "Expected one running app matching '{query}'. Use its exact name or executable/app ID."
        ))
    })?;
    by_pid.get(&selected.pid).cloned().ok_or_else(|| {
        EngineError::NotFound(format!("Running app '{query}' no longer available."))
    })
}

pub fn require_background_app(target_pid: u32) -> Result<(), EngineError> {
    let Some(front) = frontmost_app() else {
        return Err(EngineError::ExecutionFailed(
            "Stopped: cannot identify the app receiving your keyboard input.".to_string(),
        ));
    };
    if front.pid == target_pid {
        return Err(EngineError::ExecutionFailed(
            "Stopped: the target is the app you are currently using. Switch to another app or enable AG_CU_INPUT_MODE=foreground.".to_string(),
        ));
    }
    Ok(())
}

pub fn resolve_target_window(app_query: Option<&str>, window_id: Option<u64>) -> Option<WindowInfo> {
    let windows = visible_windows();
    if let Some(wid) = window_id {
        if let Some(exact) = windows.iter().find(|w| w.window_id == wid) {
            return Some(exact.clone());
        }
    }
    if let Some(q) = app_query.map(str::trim).filter(|s| !s.is_empty()) {
        if let Some(app) = resolve_app(Some(q)) {
            if let Some(win) = windows.iter().find(|w| w.pid == app.pid) {
                return Some(win.clone());
            }
        }
        let lower = q.to_ascii_lowercase();
        if let Some(win) = windows.iter().find(|w| {
            w.app_name.to_ascii_lowercase().contains(&lower)
                || w.bundle_id.to_ascii_lowercase().contains(&lower)
                || w.title.to_ascii_lowercase().contains(&lower)
        }) {
            return Some(win.clone());
        }
        return None;
    }
    if let Some(front) = frontmost_app() {
        if let Some(fid) = front.hwnd {
            if let Some(win) = windows.iter().find(|w| w.window_id == fid) {
                return Some(win.clone());
            }
        }
        if let Some(win) = windows.iter().find(|w| w.pid == front.pid) {
            return Some(win.clone());
        }
    }
    windows.into_iter().next()
}

pub fn activate_hwnd(hwnd: HWND) -> bool {
    if hwnd.0.is_null() || !unsafe { IsWindow(hwnd).as_bool() } {
        return false;
    }
    unsafe {
        if IsIconic(hwnd).as_bool() {
            let _ = ShowWindow(hwnd, SW_RESTORE);
        }
        let fg = GetForegroundWindow();
        if fg == hwnd {
            return true;
        }
        let cur_tid = GetCurrentThreadId();
        let target_tid = GetWindowThreadProcessId(hwnd, None);
        let fg_tid = if !fg.0.is_null() && !IsHungAppWindow(fg).as_bool() {
            GetWindowThreadProcessId(fg, None)
        } else {
            0
        };

        let attached_fg = fg_tid != 0 && fg_tid != cur_tid && AttachThreadInput(cur_tid, fg_tid, true).as_bool();
        let attached_target =
            target_tid != 0 && target_tid != cur_tid && target_tid != fg_tid && AttachThreadInput(cur_tid, target_tid, true).as_bool();

        let _ = BringWindowToTop(hwnd);
        let ok = SetForegroundWindow(hwnd).as_bool();

        if attached_target {
            let _ = AttachThreadInput(cur_tid, target_tid, false);
        }
        if attached_fg {
            let _ = AttachThreadInput(cur_tid, fg_tid, false);
        }
        ok || GetForegroundWindow() == hwnd
    }
}

pub fn focus_app(query: &str) -> Result<AppIdentity, EngineError> {
    let app = resolve_app(Some(query))
        .ok_or_else(|| EngineError::NotFound(format!("Running application '{query}' not found.")))?;
    if let Some(hwnd_id) = app.hwnd {
        let _ = activate_hwnd(hwnd_from_u64(hwnd_id));
    }
    Ok(app)
}

fn resolve_app_launch_target(query: &str) -> Option<PathBuf> {
    let trimmed = query.trim();
    if trimmed.is_empty() {
        return None;
    }
    let direct = PathBuf::from(trimmed);
    if direct.exists() {
        return Some(direct);
    }

    let exe_name = if trimmed.to_ascii_lowercase().ends_with(".exe") {
        trimmed.to_string()
    } else {
        format!("{trimmed}.exe")
    };

    // 1. Check Registry App Paths
    if let Some(path) = query_app_paths_registry(&exe_name) {
        return Some(path);
    }

    // 2. Check PATH
    if let Ok(path_env) = std::env::var("PATH") {
        for dir in std::env::split_paths(&path_env) {
            let candidate = dir.join(&exe_name);
            if candidate.is_file() {
                return Some(candidate);
            }
        }
    }

    // 3. Scan Start Menu shortcuts (.lnk)
    let lower = trimmed.to_ascii_lowercase();
    let mut roots: Vec<PathBuf> = Vec::new();
    if let Ok(pd) = std::env::var("ProgramData") {
        roots.push(PathBuf::from(pd).join("Microsoft\\Windows\\Start Menu\\Programs"));
    }
    if let Ok(ad) = std::env::var("APPDATA") {
        roots.push(PathBuf::from(ad).join("Microsoft\\Windows\\Start Menu\\Programs"));
    }
    for root in roots {
        if let Some(found) = find_shortcut_recursive(&root, &lower, 3) {
            return Some(found);
        }
    }

    None
}

fn query_app_paths_registry(exe_name: &str) -> Option<PathBuf> {
    let subkey = format!("SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\App Paths\\{exe_name}");
    for root in [HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE] {
        let subkey_h = HSTRING::from(&subkey);
        let mut hkey = HKEY::default();
        if unsafe { RegOpenKeyExW(root, &subkey_h, 0, KEY_READ, &mut hkey) }.is_ok() {
            let mut buf = [0u16; 1024];
            let mut byte_len = (buf.len() * 2) as u32;
            let ok = unsafe {
                RegQueryValueExW(
                    hkey,
                    PCWSTR::null(),
                    None,
                    None,
                    Some(buf.as_mut_ptr() as *mut u8),
                    Some(&mut byte_len),
                )
            }
            .is_ok();
            unsafe {
                let _ = RegCloseKey(hkey);
            }
            if ok && byte_len >= 2 {
                let chars = (byte_len as usize / 2).min(buf.len());
                let raw = String::from_utf16_lossy(&buf[..chars]);
                let clean = raw.trim_end_matches('\0').trim_matches('"').trim();
                if !clean.is_empty() {
                    let p = PathBuf::from(clean);
                    if p.exists() {
                        return Some(p);
                    }
                }
            }
        }
    }
    None
}

fn find_shortcut_recursive(dir: &Path, lower_query: &str, depth: usize) -> Option<PathBuf> {
    if depth == 0 || !dir.is_dir() {
        return None;
    }
    let Ok(entries) = std::fs::read_dir(dir) else {
        return None;
    };
    let mut subdirs = Vec::new();
    for entry in entries.flatten() {
        let p = entry.path();
        if p.is_dir() {
            subdirs.push(p);
            continue;
        }
        let ext = p.extension().and_then(|e| e.to_str()).unwrap_or("");
        if ext.eq_ignore_ascii_case("lnk") {
            let stem = p
                .file_stem()
                .and_then(|s| s.to_str())
                .unwrap_or("")
                .to_ascii_lowercase();
            if stem == lower_query || stem.contains(lower_query) {
                return Some(p);
            }
        }
    }
    for sub in subdirs {
        if let Some(found) = find_shortcut_recursive(&sub, lower_query, depth - 1) {
            return Some(found);
        }
    }
    None
}

pub fn launch_app(query: &str, background: bool, wait_window_ms: u64) -> Result<String, EngineError> {
    let trimmed = query.trim();
    if trimmed.is_empty() {
        return Err(EngineError::InvalidArguments(
            "launch_app requires 'app'.".to_string(),
        ));
    }

    let previous_front = frontmost_app();

    if let Some(running) = resolve_app(Some(trimmed)) {
        if let Some(existing_win) = visible_windows().into_iter().find(|w| w.pid == running.pid) {
            if !background {
                let _ = activate_hwnd(hwnd_from_u64(existing_win.window_id));
            }
            return Ok(format!(
                "launch_app \"{}\" already visible (window_id={})",
                running.name, existing_win.window_id
            ));
        }
    }

    let Some(target_path) = resolve_app_launch_target(trimmed) else {
        return Err(EngineError::NotFound(format!(
            "Application '{trimmed}' not found in Start Menu, App Paths, PATH, or running processes."
        )));
    };

    let file_h = HSTRING::from(target_path.to_string_lossy().as_ref());
    let verb_h = HSTRING::from("open");
    let mut info = SHELLEXECUTEINFOW {
        cbSize: std::mem::size_of::<SHELLEXECUTEINFOW>() as u32,
        fMask: SEE_MASK_NOCLOSEPROCESS,
        lpVerb: PCWSTR(verb_h.as_ptr()),
        lpFile: PCWSTR(file_h.as_ptr()),
        nShow: if background {
            SW_SHOWNOACTIVATE.0
        } else {
            SW_SHOWNORMAL.0
        },
        ..Default::default()
    };

    unsafe { ShellExecuteExW(&mut info) }.map_err(|e| {
        EngineError::ExecutionFailed(format!("Failed to launch '{trimmed}': {e}"))
    })?;

    if !info.hProcess.is_invalid() && !info.hProcess.0.is_null() {
        unsafe {
            let _ = CloseHandle(info.hProcess);
        }
    }

    let deadline = Instant::now() + Duration::from_millis(wait_window_ms.clamp(200, 5000));
    let mut ready_window: Option<WindowInfo> = None;
    while Instant::now() < deadline {
        if let Some(win) = resolve_target_window(Some(trimmed), None) {
            ready_window = Some(win);
            break;
        }
        thread::sleep(Duration::from_millis(50));
    }

    if background {
        if let (Some(prev), Some(now)) = (&previous_front, frontmost_app()) {
            if now.pid != prev.pid {
                if let Some(prev_hwnd) = prev.hwnd {
                    let _ = activate_hwnd(hwnd_from_u64(prev_hwnd));
                }
            }
        }
    }

    let label = ready_window
        .as_ref()
        .map(|w| w.app_name.as_str())
        .unwrap_or(trimmed);
    if let Some(win) = &ready_window {
        Ok(format!(
            "launch_app \"{label}\" ready (window_id={}, background={background})",
            win.window_id
        ))
    } else {
        Ok(format!("launch_app \"{label}\" started (window pending)"))
    }
}

pub fn perform_window_action(
    action: &str,
    app_query: Option<&str>,
    window_id: Option<u64>,
    x: Option<f64>,
    y: Option<f64>,
    width: Option<f64>,
    height: Option<f64>,
    confirmed: bool,
) -> Result<String, EngineError> {
    let lower_action = action.trim().to_ascii_lowercase();
    let desktop_enabled = desktop_input_enabled();

    if !desktop_enabled {
        if lower_action == "focus" {
            return Err(EngineError::ExecutionFailed(
                "Stopped: focusing a window would interrupt your desktop.".to_string(),
            ));
        }
        if app_query.is_none() && window_id.is_none() {
            return Err(EngineError::InvalidArguments(
                "Specify the background app or window_id.".to_string(),
            ));
        }
    }

    let target_window = resolve_target_window(app_query, window_id);
    let target_app: Option<AppIdentity> = if let Some(ref w) = target_window {
        Some(AppIdentity {
            pid: w.pid,
            name: w.app_name.clone(),
            bundle_id: w.bundle_id.clone(),
            hwnd: Some(w.window_id),
        })
    } else {
        resolve_app(app_query)
    };

    let Some(app) = target_app else {
        return Err(EngineError::NotFound(
            "Target window/application not found.".to_string(),
        ));
    };

    if !desktop_enabled {
        if let Some(q) = app_query {
            let resolved = exact_app(q)?;
            if let Some(ref w) = target_window {
                if w.pid != resolved.pid {
                    return Err(EngineError::InvalidArguments(
                        "App and window identify different targets.".to_string(),
                    ));
                }
            } else {
                return Err(EngineError::NotFound(
                    "Background window is unavailable.".to_string(),
                ));
            }
            require_background_app(resolved.pid)?;
        } else {
            if target_window.is_none() {
                return Err(EngineError::NotFound(
                    "Background window is unavailable.".to_string(),
                ));
            }
            require_background_app(app.pid)?;
        }
        let Some(ref w) = target_window else {
            return Err(EngineError::NotFound(
                "Background window is unavailable.".to_string(),
            ));
        };
        if window_id.is_some() && window_id != Some(w.window_id) {
            return Err(EngineError::NotFound(
                "Background window is unavailable.".to_string(),
            ));
        }
    }

    let safety_action = if lower_action == "close" {
        "close".to_string()
    } else {
        format!("window_{lower_action}")
    };
    let safety_id = if app.bundle_id.is_empty() {
        app.name.as_str()
    } else {
        app.bundle_id.as_str()
    };
    let safety = safety_guard::check_action(&safety_action, Some(safety_id), None, false, None, confirmed);
    if !safety.allowed {
        return Err(EngineError::SafetyBlocked(
            safety.reason.unwrap_or_else(|| "Blocked by safety guard.".to_string()),
        ));
    }

    let Some(win) = target_window else {
        return Err(EngineError::NotFound(format!(
            "No accessible window found for {}.",
            app.name
        )));
    };
    let hwnd = hwnd_from_u64(win.window_id);

    match lower_action.as_str() {
        "focus" => {
            check_uipi_access(app.pid)?;
            let _ = activate_hwnd(hwnd);
            let title_part = if win.title.is_empty() {
                format!("window #{}", win.window_id)
            } else {
                win.title
            };
            Ok(format!("Focused {} ({title_part})", app.name))
        }
        "move_resize" => {
            check_uipi_access(app.pid)?;
            let raw = window_rect_raw(hwnd).unwrap_or(win.frame);
            let ext = window_rect_extended(hwnd).unwrap_or(raw);
            let pad_left = ext.x - raw.x;
            let pad_top = ext.y - raw.y;
            let pad_w = raw.width - ext.width;
            let pad_h = raw.height - ext.height;

            let target_x = x.map(|v| (v - pad_left).round() as i32).unwrap_or(raw.x.round() as i32);
            let target_y = y.map(|v| (v - pad_top).round() as i32).unwrap_or(raw.y.round() as i32);
            let target_w = width
                .map(|v| (v.max(50.0) + pad_w).round() as i32)
                .unwrap_or(raw.width.round() as i32);
            let target_h = height
                .map(|v| (v.max(50.0) + pad_h).round() as i32)
                .unwrap_or(raw.height.round() as i32);

            let flags = SWP_NOZORDER
                | SWP_NOACTIVATE
                | if x.is_none() || y.is_none() {
                    windows::Win32::UI::WindowsAndMessaging::SWP_NOMOVE
                } else {
                    Default::default()
                }
                | if width.is_none() || height.is_none() {
                    windows::Win32::UI::WindowsAndMessaging::SWP_NOSIZE
                } else {
                    Default::default()
                };

            unsafe { SetWindowPos(hwnd, None, target_x, target_y, target_w, target_h, flags) }
                .map_err(|e| EngineError::ExecutionFailed(format!("SetWindowPos failed: {e}")))?;
            Ok(format!("Updated window geometry for {}.", app.name))
        }
        "minimize" => {
            check_uipi_access(app.pid)?;
            let _ = unsafe { ShowWindowAsync(hwnd, SW_MINIMIZE) };
            Ok(format!("Minimized window of {}.", app.name))
        }
        "close" => {
            check_uipi_access(app.pid)?;
            unsafe { PostMessageW(hwnd, WM_CLOSE, WPARAM(0), LPARAM(0)) }.map_err(|e| {
                EngineError::ExecutionFailed(format!("Failed to close window: {e}"))
            })?;
            Ok(format!("Closed window of {}.", app.name))
        }
        _ => Err(EngineError::InvalidArguments(format!(
            "Unsupported window action '{action}'. Use focus, move_resize, minimize, or close."
        ))),
    }
}

pub fn is_window_alive(hwnd_id: u64) -> bool {
    if hwnd_id == 0 {
        return false;
    }
    unsafe { IsWindow(hwnd_from_u64(hwnd_id)).as_bool() }
}

pub fn max_window_index_match(
    candidates: &[WindowMatchCandidate],
    target_frame: Rect,
    target_title: &str,
    exact_frame: bool,
) -> Option<usize> {
    if exact_frame {
        let frame_matches: Vec<&WindowMatchCandidate> = candidates
            .iter()
            .filter(|c| {
                c.frame
                    .map(|f| frames_approximately_equal(f, target_frame, 4.0))
                    .unwrap_or(false)
            })
            .collect();
        if frame_matches.len() == 1 {
            return Some(frame_matches[0].index);
        }
        if frame_matches.len() > 1 && !target_title.is_empty() {
            let titled: Vec<&WindowMatchCandidate> = frame_matches
                .into_iter()
                .filter(|c| c.title == target_title)
                .collect();
            return if titled.len() == 1 {
                Some(titled[0].index)
            } else {
                None
            };
        }
        return None;
    }

    let frame_matches: Vec<&WindowMatchCandidate> = candidates
        .iter()
        .filter(|c| {
            c.frame
                .map(|f| frames_approximately_equal(f, target_frame, 6.0))
                .unwrap_or(false)
        })
        .collect();
    if !frame_matches.is_empty() {
        if !target_title.is_empty() {
            if let Some(titled) = frame_matches.iter().find(|c| c.title == target_title) {
                return Some(titled.index);
            }
        }
        return Some(frame_matches[0].index);
    }
    None
}
