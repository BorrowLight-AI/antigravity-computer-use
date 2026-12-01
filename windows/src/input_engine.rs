use std::collections::HashSet;
use std::thread;
use std::time::{Duration, Instant};

use serde_json::Value;
use windows::Win32::Foundation::POINT;
use windows::Win32::UI::Input::KeyboardAndMouse::{
    MapVirtualKeyW, SendInput, INPUT, INPUT_0, INPUT_KEYBOARD, INPUT_MOUSE, KEYBDINPUT,
    KEYBD_EVENT_FLAGS, KEYEVENTF_EXTENDEDKEY, KEYEVENTF_KEYUP, KEYEVENTF_SCANCODE,
    KEYEVENTF_UNICODE, MAPVK_VK_TO_VSC, MOUSEEVENTF_ABSOLUTE, MOUSEEVENTF_HWHEEL,
    MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP, MOUSEEVENTF_MOVE, MOUSEEVENTF_RIGHTDOWN,
    MOUSEEVENTF_RIGHTUP, MOUSEEVENTF_VIRTUALDESK, MOUSEEVENTF_WHEEL, MOUSEINPUT, VIRTUAL_KEY,
    VK_0, VK_1, VK_2, VK_3, VK_4, VK_5, VK_6, VK_7, VK_8, VK_9, VK_A, VK_B, VK_BACK, VK_C,
    VK_CONTROL, VK_D, VK_DELETE, VK_DOWN, VK_E, VK_END, VK_ESCAPE, VK_F, VK_F1, VK_F10, VK_F11,
    VK_F12, VK_F2, VK_F3, VK_F4, VK_F5, VK_F6, VK_F7, VK_F8, VK_F9, VK_G, VK_H, VK_HOME, VK_I,
    VK_INSERT, VK_J, VK_K, VK_L, VK_LEFT, VK_LWIN, VK_M, VK_MENU, VK_N, VK_NEXT, VK_O,
    VK_OEM_1, VK_OEM_2, VK_OEM_3, VK_OEM_4, VK_OEM_5, VK_OEM_6, VK_OEM_7, VK_OEM_COMMA,
    VK_OEM_MINUS, VK_OEM_PERIOD, VK_OEM_PLUS, VK_P, VK_PRIOR, VK_Q, VK_R, VK_RETURN, VK_RIGHT,
    VK_S, VK_SHIFT, VK_SPACE, VK_T, VK_TAB, VK_U, VK_UP, VK_V, VK_W, VK_X, VK_Y, VK_Z,
};
use windows::Win32::UI::WindowsAndMessaging::{
    GetCursorPos, GetSystemMetrics, SetCursorPos, SM_CXVIRTUALSCREEN, SM_CYVIRTUALSCREEN,
    SM_XVIRTUALSCREEN, SM_YVIRTUALSCREEN,
};

use crate::background_input;
use crate::clipboard;
use crate::element_store::{ElementStore, ResolvedTarget};
use crate::error::EngineError;
use crate::geometry::Point;
use crate::safety_guard;
use crate::uia_engine;
use crate::user_activity_guard::{
    self, InputTransactionGuard, UserYieldDecision, DEFAULT_IDLE_THRESHOLD_MS, SYNTHETIC_EVENT_TAG,
};
use crate::virtual_cursor;
use crate::window_engine::{self, AppIdentity, InputMode};

#[derive(Debug, Clone)]
pub struct ActionStep {
    pub action_type: String,
    pub element_ref: Option<String>,
    pub x: Option<f64>,
    pub y: Option<f64>,
    pub image_x: Option<f64>,
    pub image_y: Option<f64>,
    pub to_ref: Option<String>,
    pub to_x: Option<f64>,
    pub to_y: Option<f64>,
    pub to_image_x: Option<f64>,
    pub to_image_y: Option<f64>,
    pub text: Option<String>,
    pub key: Option<String>,
    pub dx: Option<f64>,
    pub dy: Option<f64>,
    pub ms: Option<u64>,
    pub app: Option<String>,
    pub clear: bool,
    pub submit: bool,
    pub method: String,
    pub prefer_ax: bool,
    pub background: bool,
}

impl ActionStep {
    pub fn from_value(v: &Value) -> Self {
        Self {
            action_type: v
                .get("type")
                .and_then(|x| x.as_str())
                .unwrap_or("")
                .trim()
                .to_ascii_lowercase(),
            element_ref: v.get("ref").and_then(|x| x.as_str()).map(|s| s.to_string()),
            x: v.get("x").and_then(as_f64),
            y: v.get("y").and_then(as_f64),
            image_x: v.get("image_x").and_then(as_f64),
            image_y: v.get("image_y").and_then(as_f64),
            to_ref: v.get("to_ref").and_then(|x| x.as_str()).map(|s| s.to_string()),
            to_x: v.get("to_x").and_then(as_f64),
            to_y: v.get("to_y").and_then(as_f64),
            to_image_x: v.get("to_image_x").and_then(as_f64),
            to_image_y: v.get("to_image_y").and_then(as_f64),
            text: v.get("text").and_then(|x| x.as_str()).map(|s| s.to_string()),
            key: v.get("key").and_then(|x| x.as_str()).map(|s| s.to_string()),
            dx: v.get("dx").and_then(as_f64),
            dy: v.get("dy").and_then(as_f64),
            ms: v.get("ms").and_then(as_u64),
            app: v.get("app").and_then(|x| x.as_str()).map(|s| s.to_string()),
            clear: v.get("clear").and_then(|x| x.as_bool()).unwrap_or(false),
            submit: v.get("submit").and_then(|x| x.as_bool()).unwrap_or(false),
            method: v
                .get("method")
                .and_then(|x| x.as_str())
                .unwrap_or("auto")
                .trim()
                .to_ascii_lowercase(),
            prefer_ax: v.get("prefer_ax").and_then(|x| x.as_bool()).unwrap_or(true),
            background: v.get("background").and_then(|x| x.as_bool()).unwrap_or(true),
        }
    }
}

fn as_f64(v: &Value) -> Option<f64> {
    v.as_f64().or_else(|| v.as_i64().map(|i| i as f64))
}

fn as_u64(v: &Value) -> Option<u64> {
    v.as_u64()
        .or_else(|| v.as_i64().map(|i| i.max(0) as u64))
        .or_else(|| v.as_f64().map(|f| f.max(0.0) as u64))
}

#[derive(Debug, Clone, PartialEq)]
pub struct ObserveAfterSpec {
    pub mode: String,
    pub zone: String,
    pub app: Option<String>,
    pub query: Option<String>,
    pub fast: bool,
    pub annotate: bool,
    pub grid: Option<bool>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct FocusLifecyclePlan {
    pub needs_focus_restore: bool,
    pub needs_cursor_restore: bool,
    pub restore_before_step_indices: HashSet<usize>,
}

pub fn parse_observe_after(raw: Option<&Value>) -> Result<Option<ObserveAfterSpec>, EngineError> {
    let Some(raw) = raw else {
        return Ok(None);
    };
    if raw.is_null() {
        return Ok(None);
    }
    let Some(obj) = raw.as_object() else {
        return Err(EngineError::InvalidArguments(
            "observe_after must be an object.".to_string(),
        ));
    };
    let mode = obj
        .get("mode")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    if !matches!(mode.as_str(), "ocr" | "ui_tree" | "screenshot") {
        return Err(EngineError::InvalidArguments(format!(
            "observe_after.mode must be one of ocr, ui_tree, screenshot (got '{mode}')."
        )));
    }
    let zone = obj
        .get("zone")
        .and_then(|v| v.as_str())
        .unwrap_or("full")
        .trim()
        .to_ascii_lowercase();
    Ok(Some(ObserveAfterSpec {
        mode,
        zone: if zone.is_empty() {
            "full".to_string()
        } else {
            zone
        },
        app: obj.get("app").and_then(|v| v.as_str()).map(|s| s.to_string()),
        query: obj.get("query").and_then(|v| v.as_str()).map(|s| s.to_string()),
        fast: obj.get("fast").and_then(|v| v.as_bool()).unwrap_or(false),
        annotate: obj.get("annotate").and_then(|v| v.as_bool()).unwrap_or(false),
        grid: obj.get("grid").and_then(|v| v.as_bool()),
    }))
}

pub fn infer_target_app_query(args: &Value) -> Option<String> {
    if let Some(app) = args.get("app").and_then(|v| v.as_str()) {
        if !app.trim().is_empty() {
            return Some(app.to_string());
        }
    }
    if let Some(actions) = args.get("actions").and_then(|v| v.as_array()) {
        for item in actions.iter().rev() {
            if let Some(app) = item.get("app").and_then(|v| v.as_str()) {
                if !app.trim().is_empty() {
                    return Some(app.to_string());
                }
            }
            if let Some(r) = item.get("ref").and_then(|v| v.as_str()) {
                if let Some(found) = background_input::app_query_for_ref(r) {
                    return Some(found);
                }
            }
            if item.get("image_x").is_some() {
                if let Some(cap) = ElementStore::shared().get_last_capture() {
                    if !cap.bundle_id.is_empty() {
                        return Some(cap.bundle_id);
                    }
                    if !cap.app_name.is_empty() {
                        return Some(cap.app_name);
                    }
                }
            }
        }
    }
    if let Some(r) = args.get("ref").and_then(|v| v.as_str()) {
        if let Some(found) = background_input::app_query_for_ref(r) {
            return Some(found);
        }
    }
    if args.get("image_x").is_some() {
        if let Some(cap) = ElementStore::shared().get_last_capture() {
            if !cap.bundle_id.is_empty() {
                return Some(cap.bundle_id);
            }
            if !cap.app_name.is_empty() {
                return Some(cap.app_name);
            }
        }
    }
    None
}

pub fn should_try_background_ax_first(_mode: InputMode, step: &ActionStep) -> bool {
    match step.action_type.as_str() {
        "click" => step.prefer_ax,
        "type" => step.method == "auto" || step.method == "ax",
        _ => false,
    }
}

pub fn plan_focus_lifecycle(
    steps: &[ActionStep],
    restore_focus: bool,
    restore_cursor: bool,
) -> FocusLifecyclePlan {
    let is_pointer = |t: &str| {
        matches!(
            t,
            "click" | "double_click" | "right_click" | "move" | "drag" | "scroll"
        )
    };
    let is_interactive = |t: &str| is_pointer(t) || t == "type" || t == "key";
    let is_transient = |t: &str| matches!(t, "right_click" | "move");

    let has_pointer = steps.iter().any(|s| is_pointer(&s.action_type));
    let has_interactive = steps.iter().any(|s| is_interactive(&s.action_type));
    let explicit_focus_only =
        !has_interactive && steps.iter().any(|s| s.action_type == "focus_app");
    let last_interactive_idx = steps.iter().rposition(|s| is_interactive(&s.action_type));

    let mut restore_indices = HashSet::new();
    let mut saw_interactive = false;
    let mut preserving_transient = false;

    for (idx, step) in steps.iter().enumerate() {
        if is_transient(&step.action_type) {
            saw_interactive = true;
            preserving_transient = true;
        } else if is_interactive(&step.action_type) {
            saw_interactive = true;
            preserving_transient = false;
        } else if step.action_type == "wait" && saw_interactive && !preserving_transient {
            let ms = step.ms.unwrap_or(250);
            let is_trailing = last_interactive_idx.map(|li| idx > li).unwrap_or(false);
            if (is_trailing && ms >= 300) || (!is_trailing && ms >= 1500) {
                restore_indices.insert(idx);
            }
        }
    }

    FocusLifecyclePlan {
        needs_focus_restore: restore_focus
            && has_interactive
            && !explicit_focus_only
            && !preserving_transient,
        needs_cursor_restore: restore_cursor && has_pointer && !preserving_transient,
        restore_before_step_indices: restore_indices,
    }
}

pub fn format_batch_summary(
    step_count: usize,
    elapsed_ms: u64,
    cursor_restored: bool,
    focus_restored_to: Option<&str>,
) -> String {
    let mut summary = format!("done steps={step_count} elapsed_ms={elapsed_ms}");
    if cursor_restored {
        summary.push_str(" restored_cursor=true");
    }
    if let Some(name) = focus_restored_to {
        if !name.is_empty() {
            summary.push_str(&format!(" restored_focus=\"{name}\""));
        }
    }
    summary
}

pub fn should_mark_focus_switched(saved_front_pid: Option<u32>, target_pid: u32) -> bool {
    match saved_front_pid {
        Some(saved) if target_pid > 0 => saved != target_pid,
        _ => false,
    }
}

struct ExecutionSessionState {
    background_target: Option<AppIdentity>,
    saved_cursor: Option<Point>,
    saved_front_app: Option<AppIdentity>,
    did_move_cursor: bool,
    did_switch_focus: bool,
    active_target_pid: Option<u32>,
    guard: InputTransactionGuard,
}

fn current_cursor_pos() -> Option<Point> {
    let mut pt = POINT::default();
    if unsafe { GetCursorPos(&mut pt) }.is_ok() {
        Some(Point::new(pt.x as f64, pt.y as f64))
    } else {
        None
    }
}

fn restore_cursor_position(pt: Point) {
    unsafe {
        let _ = SetCursorPos(pt.x.round() as i32, pt.y.round() as i32);
    }
}

pub fn execute_batch(args: &Value) -> Result<String, EngineError> {
    let start = Instant::now();
    let confirmed = args.get("confirmed").and_then(|v| v.as_bool()).unwrap_or(false);
    let restore_focus = args
        .get("restore_focus")
        .and_then(|v| v.as_bool())
        .unwrap_or(true);
    let restore_cursor = args
        .get("restore_cursor")
        .and_then(|v| v.as_bool())
        .unwrap_or(true);
    let default_app_query = args.get("app").and_then(|v| v.as_str());

    let steps: Vec<ActionStep> = if let Some(raw_actions) = args.get("actions").and_then(|v| v.as_array()) {
        if raw_actions.is_empty() {
            return Err(EngineError::InvalidArguments(
                "actions array cannot be empty.".to_string(),
            ));
        }
        if raw_actions.len() > 20 {
            return Err(EngineError::InvalidArguments(format!(
                "Batch actions limit is 20 (received {}).",
                raw_actions.len()
            )));
        }
        raw_actions.iter().map(ActionStep::from_value).collect()
    } else {
        let single = ActionStep::from_value(args);
        if single.action_type.is_empty() {
            return Err(EngineError::InvalidArguments(
                "Missing action 'type' or 'actions' array.".to_string(),
            ));
        }
        vec![single]
    };

    let desktop_input = window_engine::desktop_input_enabled();
    let plan = plan_focus_lifecycle(
        &steps,
        desktop_input && restore_focus,
        desktop_input && restore_cursor,
    );
    let should_snapshot = plan.needs_focus_restore || plan.needs_cursor_restore;

    let saved_front = if should_snapshot {
        window_engine::frontmost_app()
    } else {
        None
    };
    let active_pid = saved_front.as_ref().map(|a| a.pid);

    let mut session = ExecutionSessionState {
        background_target: None,
        saved_cursor: if plan.needs_cursor_restore {
            current_cursor_pos()
        } else {
            None
        },
        saved_front_app: saved_front,
        did_move_cursor: false,
        did_switch_focus: false,
        active_target_pid: active_pid,
        guard: InputTransactionGuard::new(),
    };

    let should_start_guard = desktop_input
        && (plan.needs_cursor_restore
            || plan.needs_focus_restore
            || steps
                .iter()
                .any(|s| s.action_type != "wait" && s.action_type != "launch_app"));

    if should_start_guard {
        session.guard.start();
    }

    let mut logs = Vec::with_capacity(steps.len() + 2);
    let mut any_cursor_restored = false;
    let mut restored_focus_name: Option<String> = None;

    let mut restore_transient = |sess: &mut ExecutionSessionState| {
        if plan.needs_cursor_restore && sess.did_move_cursor {
            if let Some(pt) = sess.saved_cursor {
                restore_cursor_position(pt);
                sess.did_move_cursor = false;
                any_cursor_restored = true;
            }
        }
        if plan.needs_focus_restore && sess.did_switch_focus {
            if let Some(ref saved) = sess.saved_front_app {
                if let Some(hwnd_id) = saved.hwnd {
                    let _ = window_engine::activate_hwnd(window_engine::hwnd_from_u64(hwnd_id));
                }
                sess.did_switch_focus = false;
                sess.active_target_pid = Some(saved.pid);
                restored_focus_name = Some(saved.name.clone());
            }
        }
    };

    for (idx, step) in steps.iter().enumerate() {
        if plan.restore_before_step_indices.contains(&idx) {
            restore_transient(&mut session);
        }

        let res = if desktop_input || step.action_type == "wait" {
            execute_single(step, confirmed, default_app_query, &mut session)
        } else {
            background_input::perform_background_step(
                step,
                step.app.as_deref().or(default_app_query),
                &mut session.background_target,
                confirmed,
            )
        };

        match res {
            Ok(msg) => logs.push(format!("[{}/{}] {msg}", idx + 1, steps.len())),
            Err(err) => {
                restore_transient(&mut session);
                if should_start_guard {
                    session.guard.stop();
                }
                virtual_cursor::hide_status();
                let elapsed = start.elapsed().as_millis() as u64;
                let prefix = if logs.is_empty() {
                    String::new()
                } else {
                    format!("{}\n", logs.join("\n"))
                };
                return Err(EngineError::ExecutionFailed(format!(
                    "{prefix}[{}/{}] FAILED ({}): {err} (elapsed_ms={elapsed})",
                    idx + 1,
                    steps.len(),
                    step.action_type
                )));
            }
        }
    }

    restore_transient(&mut session);
    if should_start_guard {
        session.guard.stop();
    }
    virtual_cursor::hide_status();

    let elapsed = start.elapsed().as_millis() as u64;
    logs.push(format_batch_summary(
        steps.len(),
        elapsed,
        any_cursor_restored,
        restored_focus_name.as_deref(),
    ));
    Ok(logs.join("\n"))
}

fn execute_single(
    step: &ActionStep,
    confirmed: bool,
    default_app_query: Option<&str>,
    session: &mut ExecutionSessionState,
) -> Result<String, EngineError> {
    match step.action_type.as_str() {
        "wait" => {
            let clamped = step.ms.unwrap_or(250).min(5000);
            let mut remaining = clamped;
            while remaining > 0 {
                if session.guard.is_aborted_by_user() {
                    return Err(EngineError::ExecutionFailed(
                        "Aborted by user (Esc pressed).".to_string(),
                    ));
                }
                let slice = remaining.min(50);
                thread::sleep(Duration::from_millis(slice));
                remaining -= slice;
            }
            if session.guard.is_aborted_by_user() {
                return Err(EngineError::ExecutionFailed(
                    "Aborted by user (Esc pressed).".to_string(),
                ));
            }
            Ok(format!("wait {clamped}ms"))
        }

        "launch_app" => {
            let app_name = step
                .app
                .as_deref()
                .or(default_app_query)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| EngineError::InvalidArguments("launch_app requires 'app'.".to_string()))?;
            window_engine::launch_app(app_name, step.background, 2000)
        }

        "focus_app" => {
            let app_name = step
                .app
                .as_deref()
                .or(default_app_query)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| EngineError::InvalidArguments("focus_app requires 'app'.".to_string()))?;
            let app = window_engine::focus_app(app_name)?;
            window_engine::check_uipi_access(app.pid)?;
            if should_mark_focus_switched(session.saved_front_app.as_ref().map(|a| a.pid), app.pid) {
                session.did_switch_focus = true;
            }
            session.active_target_pid = Some(app.pid);
            Ok(format!("focus_app \"{}\" ({})", app.name, app.bundle_id))
        }

        "key" => {
            let key_spec = step
                .key
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| EngineError::InvalidArguments("key action requires 'key'.".to_string()))?;

            let target_app = step
                .app
                .as_deref()
                .or(default_app_query)
                .and_then(|q| window_engine::resolve_app(Some(q)));
            let target_bundle = target_app
                .as_ref()
                .map(|a| if a.bundle_id.is_empty() { a.name.clone() } else { a.bundle_id.clone() })
                .or_else(|| window_engine::frontmost_app().map(|a| if a.bundle_id.is_empty() { a.name } else { a.bundle_id }));

            let safety = safety_guard::check_action(
                "key",
                target_bundle.as_deref(),
                None,
                false,
                Some(key_spec),
                confirmed,
            );
            if !safety.allowed {
                return Err(EngineError::SafetyBlocked(
                    safety.reason.unwrap_or_else(|| "Blocked hotkey.".to_string()),
                ));
            }

            prepare_desktop_fallback(session, None)?;
            let target_pid = target_app.as_ref().map(|a| a.pid).or(session.active_target_pid);
            if let Some(pid) = target_pid {
                window_engine::check_uipi_access(pid)?;
                ensure_target_app_frontmost(pid, target_app.as_ref().and_then(|a| a.hwnd), session);
            }
            session.guard.mark_synthetic_posted();
            send_hotkey(key_spec)?;
            Ok(format!("key {key_spec}"))
        }

        "click" | "double_click" | "right_click" | "move" => {
            let resolved = resolve_target(
                step.element_ref.as_deref(),
                step.x,
                step.y,
                step.image_x,
                step.image_y,
            )?;

            let target_bundle = bundle_id_for(&resolved).or_else(|| {
                window_engine::frontmost_app().map(|a| if a.bundle_id.is_empty() { a.name } else { a.bundle_id })
            });
            let (raw_role, is_pw) = role_for(&resolved);
            let safety = safety_guard::check_action(
                &step.action_type,
                target_bundle.as_deref(),
                raw_role.as_deref(),
                is_pw,
                None,
                confirmed,
            );
            if !safety.allowed {
                return Err(EngineError::SafetyBlocked(
                    safety.reason.unwrap_or_else(|| "Blocked pointer action.".to_string()),
                ));
            }

            if should_try_background_ax_first(window_engine::input_mode(), step) {
                if let Some(silent_res) =
                    background_input::try_silent_ax_click(&resolved, step.app.as_deref().or(default_app_query), confirmed)
                {
                    if silent_res.is_ok() {
                        virtual_cursor::pulse_cursor(point_for(&resolved), &step.action_type);
                    }
                    return silent_res;
                }
            }

            let target_pt = point_for(&resolved);
            prepare_desktop_fallback(session, Some(target_pt))?;
            let explicit_app = step
                .app
                .as_deref()
                .or(default_app_query)
                .and_then(|q| window_engine::resolve_app(Some(q)));
            let target_pid = pid_for(&resolved).or_else(|| explicit_app.as_ref().map(|a| a.pid));
            if let Some(pid) = target_pid {
                window_engine::check_uipi_access(pid)?;
                ensure_target_app_frontmost(pid, hwnd_for(&resolved).or_else(|| explicit_app.and_then(|a| a.hwnd)), session);
            }

            session.did_move_cursor = true;
            virtual_cursor::pulse_cursor(target_pt, &step.action_type);

            let res = session.guard.with_atomic_input_guard(|| match step.action_type.as_str() {
                "move" => {
                    post_mouse_move(target_pt);
                    Ok(format!("move ({},{})", target_pt.x.round() as i64, target_pt.y.round() as i64))
                }
                "click" => {
                    post_left_click(target_pt, 1);
                    Ok(format!("click ({},{})", target_pt.x.round() as i64, target_pt.y.round() as i64))
                }
                "double_click" => {
                    post_left_click(target_pt, 2);
                    Ok(format!("double_click ({},{})", target_pt.x.round() as i64, target_pt.y.round() as i64))
                }
                "right_click" => {
                    post_right_click(target_pt);
                    Ok(format!("right_click ({},{})", target_pt.x.round() as i64, target_pt.y.round() as i64))
                }
                _ => Err(EngineError::InvalidArguments("Unsupported pointer type.".to_string())),
            });
            res
        }

        "drag" => {
            let from_target = resolve_target(
                step.element_ref.as_deref(),
                step.x,
                step.y,
                step.image_x,
                step.image_y,
            )?;
            let to_target = resolve_target(
                step.to_ref.as_deref(),
                step.to_x,
                step.to_y,
                step.to_image_x,
                step.to_image_y,
            )?;

            let target_bundle = bundle_id_for(&from_target).or_else(|| {
                window_engine::frontmost_app().map(|a| if a.bundle_id.is_empty() { a.name } else { a.bundle_id })
            });
            let safety = safety_guard::check_action("drag", target_bundle.as_deref(), None, false, None, confirmed);
            if !safety.allowed {
                return Err(EngineError::SafetyBlocked(
                    safety.reason.unwrap_or_else(|| "Blocked drag.".to_string()),
                ));
            }

            let p1 = point_for(&from_target);
            let p2 = point_for(&to_target);
            prepare_desktop_fallback(session, Some(p1))?;
            if let Some(pid) = pid_for(&from_target) {
                window_engine::check_uipi_access(pid)?;
                ensure_target_app_frontmost(pid, hwnd_for(&from_target), session);
            }
            session.did_move_cursor = true;
            virtual_cursor::pulse_cursor(p1, "drag");
            session.guard.with_atomic_input_guard(|| post_drag(p1, p2));
            Ok(format!(
                "drag ({},{})->({},{})",
                p1.x.round() as i64,
                p1.y.round() as i64,
                p2.x.round() as i64,
                p2.y.round() as i64
            ))
        }

        "scroll" => {
            let has_target = step.element_ref.is_some()
                || (step.x.is_some() && step.y.is_some())
                || (step.image_x.is_some() && step.image_y.is_some());
            let target_resolved = if has_target {
                Some(resolve_target(
                    step.element_ref.as_deref(),
                    step.x,
                    step.y,
                    step.image_x,
                    step.image_y,
                )?)
            } else {
                None
            };
            let scroll_pt = target_resolved.as_ref().map(point_for);
            prepare_desktop_fallback(session, scroll_pt)?;
            if let Some(ref tr) = target_resolved {
                if let Some(pid) = pid_for(tr) {
                    window_engine::check_uipi_access(pid)?;
                    ensure_target_app_frontmost(pid, hwnd_for(tr), session);
                }
                session.did_move_cursor = true;
                virtual_cursor::pulse_cursor(point_for(tr), "scroll");
            }
            let dx = step.dx.unwrap_or(0.0).round() as i32;
            let dy = step.dy.unwrap_or(-240.0).round() as i32;
            session.guard.with_atomic_input_guard(|| {
                if let Some(pt) = scroll_pt {
                    post_mouse_move(pt);
                    thread::sleep(Duration::from_millis(15));
                }
                post_scroll(dx, dy);
            });
            Ok(format!("scroll dx={dx} dy={dy}"))
        }

        "type" => {
            let text = step
                .text
                .as_deref()
                .ok_or_else(|| EngineError::InvalidArguments("type action requires 'text'.".to_string()))?;

            let has_explicit = step.element_ref.is_some()
                || (step.x.is_some() && step.y.is_some())
                || (step.image_x.is_some() && step.image_y.is_some());
            let resolved_target = if has_explicit {
                let res = resolve_target(
                    step.element_ref.as_deref(),
                    step.x,
                    step.y,
                    step.image_x,
                    step.image_y,
                )?;
                let target_bundle = bundle_id_for(&res).or_else(|| {
                    window_engine::frontmost_app().map(|a| if a.bundle_id.is_empty() { a.name } else { a.bundle_id })
                });
                let (raw_role, is_pw) = role_for(&res);
                let safety = safety_guard::check_action(
                    "type",
                    target_bundle.as_deref(),
                    raw_role.as_deref(),
                    is_pw,
                    None,
                    confirmed,
                );
                if !safety.allowed {
                    return Err(EngineError::SafetyBlocked(
                        safety.reason.unwrap_or_else(|| "Blocked typing.".to_string()),
                    ));
                }
                Some(res)
            } else {
                let app = step
                    .app
                    .as_deref()
                    .or(default_app_query)
                    .and_then(|q| window_engine::resolve_app(Some(q)))
                    .or_else(window_engine::frontmost_app);
                let target_bundle = app
                    .as_ref()
                    .map(|a| if a.bundle_id.is_empty() { a.name.clone() } else { a.bundle_id.clone() });
                let (focused_role, is_pw) = uia_engine::focused_element_role(app.as_ref().map(|a| a.pid))
                    .map(|(r, p)| (Some(r), p))
                    .unwrap_or((None, false));
                let safety = safety_guard::check_action(
                    "type",
                    target_bundle.as_deref(),
                    focused_role.as_deref(),
                    is_pw,
                    None,
                    confirmed,
                );
                if !safety.allowed {
                    return Err(EngineError::SafetyBlocked(
                        safety.reason.unwrap_or_else(|| "Blocked typing.".to_string()),
                    ));
                }
                None
            };

            if should_try_background_ax_first(window_engine::input_mode(), step) {
                if let Some(silent_res) = background_input::try_silent_ax_type(
                    step,
                    resolved_target.as_ref(),
                    step.app.as_deref().or(default_app_query),
                    confirmed,
                ) {
                    if silent_res.is_ok() {
                        if let Some(ref rt) = resolved_target {
                            virtual_cursor::pulse_cursor(point_for(rt), "click");
                        }
                    }
                    return silent_res;
                }
            }

            let target_pt = resolved_target.as_ref().map(point_for);
            prepare_desktop_fallback(session, target_pt)?;

            if let Some(ref rt) = resolved_target {
                if let ResolvedTarget::Uia(stored, pt) = rt {
                    if let Some(pid) = pid_for(rt) {
                        window_engine::check_uipi_access(pid)?;
                    }
                    if !uia_engine::focus_element(&stored.element_ref) {
                        ensure_target_app_frontmost(stored.pid, Some(stored.hwnd), session);
                        session.did_move_cursor = true;
                        virtual_cursor::pulse_cursor(*pt, "click");
                        session.guard.with_atomic_input_guard(|| post_left_click(*pt, 1));
                        thread::sleep(Duration::from_millis(35));
                    } else {
                        ensure_target_app_frontmost(stored.pid, Some(stored.hwnd), session);
                    }
                } else {
                    if let Some(pid) = pid_for(rt) {
                        window_engine::check_uipi_access(pid)?;
                        ensure_target_app_frontmost(pid, hwnd_for(rt), session);
                    }
                    let pt = point_for(rt);
                    session.did_move_cursor = true;
                    virtual_cursor::pulse_cursor(pt, "click");
                    session.guard.with_atomic_input_guard(|| post_left_click(pt, 1));
                    thread::sleep(Duration::from_millis(35));
                }
            } else {
                let explicit_app = step
                    .app
                    .as_deref()
                    .or(default_app_query)
                    .and_then(|q| window_engine::resolve_app(Some(q)));
                if let Some(pid) = explicit_app.as_ref().map(|a| a.pid).or(session.active_target_pid) {
                    window_engine::check_uipi_access(pid)?;
                    ensure_target_app_frontmost(pid, explicit_app.and_then(|a| a.hwnd), session);
                }
            }

            session.guard.mark_synthetic_posted();
            if step.clear {
                let _ = send_hotkey("ctrl+a");
                thread::sleep(Duration::from_millis(20));
                let _ = send_hotkey("delete");
                thread::sleep(Duration::from_millis(20));
            }

            let chosen = choose_type_method(&step.method, text);
            if chosen == "paste" {
                paste_text_safely(text)?;
            } else {
                type_unicode_chunks(text);
            }

            if step.submit {
                thread::sleep(Duration::from_millis(25));
                let _ = send_hotkey("return");
                thread::sleep(Duration::from_millis(40));
            }
            Ok(format!(
                "type {} chars via {chosen}{}",
                text.chars().count(),
                if step.submit { " +submit" } else { "" }
            ))
        }

        other => Err(EngineError::InvalidArguments(format!(
            "Unknown action type '{other}'."
        ))),
    }
}

fn prepare_desktop_fallback(
    session: &ExecutionSessionState,
    target_pt: Option<Point>,
) -> Result<(), EngineError> {
    let decision = session.guard.ensure_user_idle(
        DEFAULT_IDLE_THRESHOLD_MS,
        user_activity_guard::max_wait_ms(),
        || virtual_cursor::show_status("✦ 等待您完成操作… · 按 Esc 停止", target_pt),
        || virtual_cursor::show_status("✦ AI 控制中 · 按 Esc 停止", target_pt),
    );
    match decision {
        UserYieldDecision::Ready => {
            virtual_cursor::show_status("✦ AI 控制中 · 按 Esc 停止", target_pt);
            Ok(())
        }
        UserYieldDecision::AbortedByUser => {
            virtual_cursor::dismiss_all();
            Err(EngineError::ExecutionFailed(
                "Aborted by user (Esc pressed). Stop automation and hand control back to the user."
                    .to_string(),
            ))
        }
        UserYieldDecision::UserBusy { waited_ms } => {
            virtual_cursor::hide_status();
            Err(EngineError::ExecutionFailed(format!(
                "user_busy: User stayed active for {waited_ms}ms; do not stop the conversation—wait briefly and retry automatically."
            )))
        }
    }
}

fn ensure_target_app_frontmost(
    pid: u32,
    preferred_hwnd: Option<u64>,
    session: &mut ExecutionSessionState,
) {
    if pid == 0 {
        return;
    }
    if session.active_target_pid == Some(pid)
        && window_engine::frontmost_app().map(|a| a.pid) == Some(pid)
    {
        return;
    }
    if window_engine::frontmost_app().map(|a| a.pid) != Some(pid) {
        let hwnd_opt = preferred_hwnd.or_else(|| {
            window_engine::windows_for_pid(pid, true)
                .into_iter()
                .next()
                .map(|w| w.window_id)
        });
        if let Some(hid) = hwnd_opt {
            let _ = window_engine::activate_hwnd(window_engine::hwnd_from_u64(hid));
            let deadline = Instant::now() + Duration::from_millis(120);
            while Instant::now() < deadline {
                if window_engine::frontmost_app().map(|a| a.pid) == Some(pid) {
                    break;
                }
                thread::sleep(Duration::from_millis(15));
            }
            thread::sleep(Duration::from_millis(35));
            if should_mark_focus_switched(session.saved_front_app.as_ref().map(|a| a.pid), pid) {
                session.did_switch_focus = true;
            }
        }
    }
    session.active_target_pid = Some(pid);
}

pub fn resolve_target(
    element_ref: Option<&str>,
    x: Option<f64>,
    y: Option<f64>,
    image_x: Option<f64>,
    image_y: Option<f64>,
) -> Result<ResolvedTarget, EngineError> {
    if let Some(r) = element_ref.map(str::trim).filter(|s| !s.is_empty()) {
        let norm = ElementStore::normalize_ref(r);
        if norm.starts_with("@e") {
            if let Some(stored) = ElementStore::shared().get_uia_element(&norm) {
                let latest = uia_engine::refresh_frame(&norm).unwrap_or(stored.frame);
                return Ok(ResolvedTarget::Uia(stored, latest.center()));
            }
        }
        if norm.starts_with("@t") {
            if let Some(stored) = ElementStore::shared().get_ocr_element(&norm) {
                let center = stored.frame.center();
                return Ok(ResolvedTarget::Ocr(stored, center));
            }
        }
        return Err(EngineError::NotFound(format!(
            "Element ref '{r}' not found in current session. Run cu_ui_tree or cu_find_text first."
        )));
    }

    if let (Some(ix), Some(iy)) = (image_x, image_y) {
        let target = ElementStore::shared().resolve_image_target(ix, iy).ok_or_else(|| {
            EngineError::NotFound("No prior cu_screenshot found to map image_x/image_y coordinates.".to_string())
        })?;
        return Ok(ResolvedTarget::Captured(target));
    }

    if let (Some(px), Some(py)) = (x, y) {
        return Ok(ResolvedTarget::Point(Point::new(px, py)));
    }

    Err(EngineError::InvalidArguments(
        "Target required: provide ref (@eN/@tN), (x, y), or (image_x, image_y).".to_string(),
    ))
}

fn point_for(target: &ResolvedTarget) -> Point {
    match target {
        ResolvedTarget::Uia(_, pt) | ResolvedTarget::Ocr(_, pt) | ResolvedTarget::Point(pt) => *pt,
        ResolvedTarget::Captured(cap) => cap.point,
    }
}

fn bundle_id_for(target: &ResolvedTarget) -> Option<String> {
    match target {
        ResolvedTarget::Uia(s, _) => {
            if !s.bundle_id.is_empty() {
                Some(s.bundle_id.clone())
            } else if !s.app_name.is_empty() {
                Some(s.app_name.clone())
            } else {
                None
            }
        }
        ResolvedTarget::Ocr(s, _) => {
            if !s.bundle_id.is_empty() {
                Some(s.bundle_id.clone())
            } else if !s.app_name.is_empty() {
                Some(s.app_name.clone())
            } else {
                None
            }
        }
        ResolvedTarget::Captured(c) => {
            if !c.bundle_id.is_empty() {
                Some(c.bundle_id.clone())
            } else if !c.app_name.is_empty() {
                Some(c.app_name.clone())
            } else {
                None
            }
        }
        ResolvedTarget::Point(_) => None,
    }
}

fn pid_for(target: &ResolvedTarget) -> Option<u32> {
    match target {
        ResolvedTarget::Uia(s, _) if s.pid > 0 => Some(s.pid),
        ResolvedTarget::Ocr(s, _) if s.pid > 0 => Some(s.pid),
        ResolvedTarget::Captured(c) if c.pid > 0 => Some(c.pid),
        _ => None,
    }
}

fn hwnd_for(target: &ResolvedTarget) -> Option<u64> {
    match target {
        ResolvedTarget::Uia(s, _) if s.hwnd > 0 => Some(s.hwnd),
        ResolvedTarget::Ocr(s, _) if s.window_id > 0 => Some(s.window_id),
        ResolvedTarget::Captured(c) if c.window_id > 0 => Some(c.window_id),
        _ => None,
    }
}

fn role_for(target: &ResolvedTarget) -> (Option<String>, bool) {
    if let ResolvedTarget::Uia(s, _) = target {
        (Some(s.raw_role.clone()), s.is_password)
    } else {
        (None, false)
    }
}

fn choose_type_method(requested: &str, text: &str) -> &'static str {
    if requested == "unicode" {
        return "unicode";
    }
    if requested == "paste" {
        return "paste";
    }
    let is_short_ascii =
        text.len() <= 40 && !text.contains('\n') && !text.contains('\r') && text.is_ascii();
    if is_short_ascii {
        "unicode"
    } else {
        "paste"
    }
}

fn normalize_virtual_screen_point(pt: Point) -> (i32, i32) {
    unsafe {
        let vx = GetSystemMetrics(SM_XVIRTUALSCREEN) as f64;
        let vy = GetSystemMetrics(SM_YVIRTUALSCREEN) as f64;
        let vw = (GetSystemMetrics(SM_CXVIRTUALSCREEN) as f64 - 1.0).max(1.0);
        let vh = (GetSystemMetrics(SM_CYVIRTUALSCREEN) as f64 - 1.0).max(1.0);
        let nx = ((pt.x - vx) * 65535.0 / vw).round().clamp(0.0, 65535.0) as i32;
        let ny = ((pt.y - vy) * 65535.0 / vh).round().clamp(0.0, 65535.0) as i32;
        (nx, ny)
    }
}

fn send_mouse_input(pt: Point, flags: windows::Win32::UI::Input::KeyboardAndMouse::MOUSE_EVENT_FLAGS, mouse_data: u32) {
    let (nx, ny) = normalize_virtual_screen_point(pt);
    let input = INPUT {
        r#type: INPUT_MOUSE,
        Anonymous: INPUT_0 {
            mi: MOUSEINPUT {
                dx: nx,
                dy: ny,
                mouseData: mouse_data,
                dwFlags: flags | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK,
                time: 0,
                dwExtraInfo: SYNTHETIC_EVENT_TAG,
            },
        },
    };
    unsafe {
        SendInput(&[input], std::mem::size_of::<INPUT>() as i32);
    }
}

fn post_mouse_move(pt: Point) {
    send_mouse_input(pt, MOUSEEVENTF_MOVE, 0);
}

fn post_left_click(pt: Point, click_count: u32) {
    post_mouse_move(pt);
    thread::sleep(Duration::from_millis(8));
    for i in 0..click_count {
        send_mouse_input(pt, MOUSEEVENTF_LEFTDOWN, 0);
        thread::sleep(Duration::from_millis(12));
        send_mouse_input(pt, MOUSEEVENTF_LEFTUP, 0);
        if i + 1 < click_count {
            thread::sleep(Duration::from_millis(25));
        }
    }
}

fn post_right_click(pt: Point) {
    post_mouse_move(pt);
    thread::sleep(Duration::from_millis(8));
    send_mouse_input(pt, MOUSEEVENTF_RIGHTDOWN, 0);
    thread::sleep(Duration::from_millis(15));
    send_mouse_input(pt, MOUSEEVENTF_RIGHTUP, 0);
}

fn post_drag(p1: Point, p2: Point) {
    post_mouse_move(p1);
    thread::sleep(Duration::from_millis(15));
    send_mouse_input(p1, MOUSEEVENTF_LEFTDOWN, 0);
    thread::sleep(Duration::from_millis(30));
    let steps = 12;
    for i in 1..=steps {
        let t = (i as f64) / (steps as f64);
        let pt = Point::new(p1.x + (p2.x - p1.x) * t, p1.y + (p2.y - p1.y) * t);
        post_mouse_move(pt);
        thread::sleep(Duration::from_millis(10));
    }
    thread::sleep(Duration::from_millis(20));
    send_mouse_input(p2, MOUSEEVENTF_LEFTUP, 0);
}

fn post_scroll(dx: i32, dy: i32) {
    if dy != 0 {
        // Windows positive WHEEL_DELTA scrolls up, matching macOS positive pixel dy
        let delta = if dy.abs() < 40 {
            dy.signum() * 120
        } else {
            (dy * 3) / 2
        };
        let input = INPUT {
            r#type: INPUT_MOUSE,
            Anonymous: INPUT_0 {
                mi: MOUSEINPUT {
                    dx: 0,
                    dy: 0,
                    mouseData: delta as u32,
                    dwFlags: MOUSEEVENTF_WHEEL,
                    time: 0,
                    dwExtraInfo: SYNTHETIC_EVENT_TAG,
                },
            },
        };
        unsafe {
            SendInput(&[input], std::mem::size_of::<INPUT>() as i32);
        }
    }
    if dx != 0 {
        let delta = if dx.abs() < 40 {
            dx.signum() * 120
        } else {
            (dx * 3) / 2
        };
        let input = INPUT {
            r#type: INPUT_MOUSE,
            Anonymous: INPUT_0 {
                mi: MOUSEINPUT {
                    dx: 0,
                    dy: 0,
                    mouseData: delta as u32,
                    dwFlags: MOUSEEVENTF_HWHEEL,
                    time: 0,
                    dwExtraInfo: SYNTHETIC_EVENT_TAG,
                },
            },
        };
        unsafe {
            SendInput(&[input], std::mem::size_of::<INPUT>() as i32);
        }
    }
}

fn type_unicode_chunks(text: &str) {
    let units: Vec<u16> = text.encode_utf16().collect();
    for chunk in units.chunks(20) {
        let mut inputs: Vec<INPUT> = Vec::with_capacity(chunk.len() * 2);
        for &code_unit in chunk {
            if code_unit == b'\n' as u16 {
                inputs.push(vk_input(VK_RETURN, false));
                inputs.push(vk_input(VK_RETURN, true));
                continue;
            }
            if code_unit == b'\r' as u16 {
                continue;
            }
            inputs.push(INPUT {
                r#type: INPUT_KEYBOARD,
                Anonymous: INPUT_0 {
                    ki: KEYBDINPUT {
                        wVk: VIRTUAL_KEY(0),
                        wScan: code_unit,
                        dwFlags: KEYEVENTF_UNICODE,
                        time: 0,
                        dwExtraInfo: SYNTHETIC_EVENT_TAG,
                    },
                },
            });
            inputs.push(INPUT {
                r#type: INPUT_KEYBOARD,
                Anonymous: INPUT_0 {
                    ki: KEYBDINPUT {
                        wVk: VIRTUAL_KEY(0),
                        wScan: code_unit,
                        dwFlags: KEYEVENTF_UNICODE | KEYEVENTF_KEYUP,
                        time: 0,
                        dwExtraInfo: SYNTHETIC_EVENT_TAG,
                    },
                },
            });
        }
        if !inputs.is_empty() {
            unsafe {
                SendInput(&inputs, std::mem::size_of::<INPUT>() as i32);
            }
        }
        thread::sleep(Duration::from_millis(4));
    }
}

fn paste_text_safely(text: &str) -> Result<(), EngineError> {
    let prev = clipboard::read_text().ok();
    clipboard::write_text(text)?;
    thread::sleep(Duration::from_millis(15));
    let _ = send_hotkey("ctrl+v");
    thread::sleep(Duration::from_millis(80));
    if let Some(old) = prev {
        if !old.is_empty() {
            let _ = clipboard::write_text(&old);
        }
    }
    Ok(())
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedHotkey {
    pub vk: u16,
    pub cmd: bool,
    pub win: bool,
    pub ctrl: bool,
    pub alt: bool,
    pub shift: bool,
}

pub fn parse_hotkey(spec: &str) -> Option<ParsedHotkey> {
    let parts: Vec<&str> = spec
        .split('+')
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .collect();
    if parts.is_empty() {
        return None;
    }

    let mut cmd = false;
    let mut win = false;
    let mut ctrl = false;
    let mut alt = false;
    let mut shift = false;
    let mut main_key: Option<String> = None;

    for part in parts {
        let lower = part.to_ascii_lowercase();
        match lower.as_str() {
            "cmd" | "command" => cmd = true,
            "win" | "windows" | "super" | "meta" => win = true,
            "ctrl" | "control" => ctrl = true,
            "opt" | "option" | "alt" => alt = true,
            "shift" => shift = true,
            "fn" => {}
            _ => main_key = Some(lower),
        }
    }

    let key_name = main_key?;
    let vk = lookup_vk(&key_name)?;
    Some(ParsedHotkey {
        vk: vk.0,
        cmd,
        win,
        ctrl,
        alt,
        shift,
    })
}

fn is_extended_vk(vk: VIRTUAL_KEY) -> bool {
    matches!(
        vk,
        VK_UP
            | VK_DOWN
            | VK_LEFT
            | VK_RIGHT
            | VK_HOME
            | VK_END
            | VK_PRIOR
            | VK_NEXT
            | VK_INSERT
            | VK_DELETE
            | VK_LWIN
    )
}

fn vk_input(vk: VIRTUAL_KEY, key_up: bool) -> INPUT {
    let scan = unsafe { MapVirtualKeyW(vk.0 as u32, MAPVK_VK_TO_VSC) } as u16;
    let mut flags: KEYBD_EVENT_FLAGS = Default::default();
    if scan != 0 {
        flags |= KEYEVENTF_SCANCODE;
    }
    if is_extended_vk(vk) {
        flags |= KEYEVENTF_EXTENDEDKEY;
    }
    if key_up {
        flags |= KEYEVENTF_KEYUP;
    }
    INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wVk: if scan != 0 { VIRTUAL_KEY(0) } else { vk },
                wScan: scan,
                dwFlags: flags,
                time: 0,
                dwExtraInfo: SYNTHETIC_EVENT_TAG,
            },
        },
    }
}

pub fn send_hotkey(spec: &str) -> Result<(), EngineError> {
    let parsed = parse_hotkey(spec).ok_or_else(|| {
        EngineError::InvalidArguments(format!("Unsupported key specification '{spec}'."))
    })?;

    let mut mods: Vec<VIRTUAL_KEY> = Vec::new();
    if parsed.ctrl || parsed.cmd {
        mods.push(VK_CONTROL);
    }
    if parsed.win {
        mods.push(VK_LWIN);
    }
    if parsed.alt {
        mods.push(VK_MENU);
    }
    if parsed.shift {
        mods.push(VK_SHIFT);
    }

    let mut down_seq: Vec<INPUT> = mods.iter().map(|&m| vk_input(m, false)).collect();
    down_seq.push(vk_input(VIRTUAL_KEY(parsed.vk), false));

    let mut up_seq: Vec<INPUT> = vec![vk_input(VIRTUAL_KEY(parsed.vk), true)];
    for &m in mods.iter().rev() {
        up_seq.push(vk_input(m, true));
    }

    unsafe {
        SendInput(&down_seq, std::mem::size_of::<INPUT>() as i32);
    }
    thread::sleep(Duration::from_millis(12));
    unsafe {
        SendInput(&up_seq, std::mem::size_of::<INPUT>() as i32);
    }
    Ok(())
}

fn lookup_vk(name: &str) -> Option<VIRTUAL_KEY> {
    Some(match name {
        "a" => VK_A,
        "b" => VK_B,
        "c" => VK_C,
        "d" => VK_D,
        "e" => VK_E,
        "f" => VK_F,
        "g" => VK_G,
        "h" => VK_H,
        "i" => VK_I,
        "j" => VK_J,
        "k" => VK_K,
        "l" => VK_L,
        "m" => VK_M,
        "n" => VK_N,
        "o" => VK_O,
        "p" => VK_P,
        "q" => VK_Q,
        "r" => VK_R,
        "s" => VK_S,
        "t" => VK_T,
        "u" => VK_U,
        "v" => VK_V,
        "w" => VK_W,
        "x" => VK_X,
        "y" => VK_Y,
        "z" => VK_Z,
        "0" => VK_0,
        "1" => VK_1,
        "2" => VK_2,
        "3" => VK_3,
        "4" => VK_4,
        "5" => VK_5,
        "6" => VK_6,
        "7" => VK_7,
        "8" => VK_8,
        "9" => VK_9,
        "return" | "enter" => VK_RETURN,
        "tab" => VK_TAB,
        "space" => VK_SPACE,
        "escape" | "esc" => VK_ESCAPE,
        "backspace" => VK_BACK,
        "delete" | "del" | "forwarddelete" => VK_DELETE,
        "insert" => VK_INSERT,
        "up" => VK_UP,
        "down" => VK_DOWN,
        "left" => VK_LEFT,
        "right" => VK_RIGHT,
        "home" => VK_HOME,
        "end" => VK_END,
        "pageup" => VK_PRIOR,
        "pagedown" => VK_NEXT,
        "f1" => VK_F1,
        "f2" => VK_F2,
        "f3" => VK_F3,
        "f4" => VK_F4,
        "f5" => VK_F5,
        "f6" => VK_F6,
        "f7" => VK_F7,
        "f8" => VK_F8,
        "f9" => VK_F9,
        "f10" => VK_F10,
        "f11" => VK_F11,
        "f12" => VK_F12,
        "-" | "minus" => VK_OEM_MINUS,
        "=" | "equal" => VK_OEM_PLUS,
        "[" => VK_OEM_4,
        "]" => VK_OEM_6,
        "\\" => VK_OEM_5,
        ";" => VK_OEM_1,
        "'" => VK_OEM_7,
        "," => VK_OEM_COMMA,
        "." => VK_OEM_PERIOD,
        "/" => VK_OEM_2,
        "`" => VK_OEM_3,
        _ => return None,
    })
}
