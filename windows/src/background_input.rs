use crate::element_store::{ElementStore, ResolvedTarget};
use crate::error::EngineError;
use crate::geometry::Rect;
use crate::input_engine::{self, ActionStep};
use crate::safety_guard;
use crate::uia_engine;
use crate::window_engine::{self, AppIdentity};

fn target_app_for_step(
    target: Option<&ResolvedTarget>,
    app_query: Option<&str>,
) -> Result<Option<AppIdentity>, EngineError> {
    if let Some(t) = target {
        let (pid, bundle_id, app_name, hwnd) = match t {
            ResolvedTarget::Uia(item, _) => (item.pid, item.bundle_id.clone(), item.app_name.clone(), Some(item.hwnd)),
            ResolvedTarget::Ocr(item, _) => (item.pid, item.bundle_id.clone(), item.app_name.clone(), Some(item.window_id)),
            ResolvedTarget::Captured(item) => (item.pid, item.bundle_id.clone(), item.app_name.clone(), Some(item.window_id)),
            ResolvedTarget::Point(_) => return Ok(None),
        };
        if pid == 0 {
            return Err(EngineError::NotFound(
                "Target no longer identifies a running app. Inspect its window again.".to_string(),
            ));
        }
        let wins = window_engine::windows_for_pid(pid, true);
        if wins.is_empty() {
            return Err(EngineError::NotFound(
                "Target no longer identifies a running app. Inspect its window again.".to_string(),
            ));
        }
        return Ok(Some(AppIdentity {
            pid,
            name: app_name,
            bundle_id,
            hwnd,
        }));
    }
    if let Some(q) = app_query.map(str::trim).filter(|s| !s.is_empty()) {
        return Ok(window_engine::resolve_app(Some(q)));
    }
    Ok(None)
}

fn target_window_frame(target: Option<&ResolvedTarget>) -> Option<Rect> {
    match target {
        Some(ResolvedTarget::Ocr(item, _)) => item.window_frame,
        Some(ResolvedTarget::Captured(item)) => item.window_frame,
        _ => None,
    }
}

pub fn perform_background_step(
    step: &ActionStep,
    app_query: Option<&str>,
    previous_app: &mut Option<AppIdentity>,
    confirmed: bool,
) -> Result<String, EngineError> {
    match step.action_type.as_str() {
        "launch_app" => {
            let Some(q) = app_query.filter(|_| step.background) else {
                return Err(EngineError::InvalidArguments(
                    "Background launch needs a running app name and background=true.".to_string(),
                ));
            };
            let app = window_engine::exact_app(q)?;
            *previous_app = Some(app.clone());
            return Ok(format!("App already running (pid={}).", app.pid));
        }
        "focus_app" | "double_click" | "right_click" | "move" | "drag" | "scroll" => {
            return Err(EngineError::ExecutionFailed(format!(
                "Stopped: '{}' requires foreground interaction in this version.",
                step.action_type
            )));
        }
        "click" | "type" | "key" => {}
        other => {
            return Err(EngineError::InvalidArguments(format!(
                "Unknown action type '{other}'."
            )));
        }
    }

    if (step.action_type == "click" && !step.prefer_ax)
        || (step.action_type == "type" && step.method == "paste")
    {
        return Err(EngineError::ExecutionFailed(
            "Stopped: physical clicks and shared clipboard paste require foreground mode."
                .to_string(),
        ));
    }

    let check_initial = safety_guard::check_action(
        &step.action_type,
        None,
        None,
        false,
        step.key.as_deref(),
        confirmed,
    );
    if !check_initial.allowed {
        return Err(EngineError::SafetyBlocked(
            check_initial.reason.unwrap_or_else(|| "Blocked background input.".to_string()),
        ));
    }

    let target = if step.element_ref.is_some()
        || step.x.is_some()
        || step.y.is_some()
        || step.image_x.is_some()
        || step.image_y.is_some()
    {
        Some(input_engine::resolve_target(
            step.element_ref.as_deref(),
            step.x,
            step.y,
            step.image_x,
            step.image_y,
        )?)
    } else {
        None
    };

    let explicit_app = match app_query {
        Some(q) => Some(window_engine::exact_app(q)?),
        None => None,
    };

    let app = if let Some(ref_app) = target_app_for_step(target.as_ref(), None)? {
        if let Some(ref exp) = explicit_app {
            if exp.pid != ref_app.pid {
                return Err(EngineError::InvalidArguments(
                    "The ref or screenshot belongs to a different app.".to_string(),
                ));
            }
        }
        ref_app
    } else if let Some(bound) = explicit_app.or_else(|| previous_app.clone()) {
        bound
    } else {
        return Err(EngineError::InvalidArguments(
            "Specify the background app or a ref from its window.".to_string(),
        ));
    };

    window_engine::require_background_app(app.pid)?;
    window_engine::check_uipi_access(app.pid)?;

    let app_id = if app.bundle_id.is_empty() {
        app.name.as_str()
    } else {
        app.bundle_id.as_str()
    };
    let (raw_role, is_pw) = match target.as_ref() {
        Some(ResolvedTarget::Uia(stored, _)) => (Some(stored.raw_role.as_str()), stored.is_password),
        _ => (None, false),
    };
    let safety = safety_guard::check_action(
        &step.action_type,
        Some(app_id),
        raw_role,
        is_pw,
        step.key.as_deref(),
        confirmed,
    );
    if !safety.allowed {
        return Err(EngineError::SafetyBlocked(
            safety.reason.unwrap_or_else(|| "Blocked background input.".to_string()),
        ));
    }

    let message = match step.action_type.as_str() {
        "click" => {
            let Some(ref t) = target else {
                return Err(EngineError::InvalidArguments(
                    "A background click requires a target control.".to_string(),
                ));
            };
            window_engine::require_background_app(app.pid)?;
            uia_engine::silent_click(t, app.pid, target_window_frame(target.as_ref()))?
        }
        "key" => {
            return Err(EngineError::ExecutionFailed(
                "Stopped: background key dispatch without focusing the window is unsupported on Windows; switch to input_mode=auto.".to_string(),
            ));
        }
        _ => {
            let Some(ref text) = step.text else {
                return Err(EngineError::InvalidArguments("Missing text.".to_string()));
            };
            if step.submit {
                return Err(EngineError::ExecutionFailed(
                    "Stopped: submit=true requires sending Enter to the active window; use input_mode=auto.".to_string(),
                ));
            }
            uia_engine::silent_type(
                target.as_ref(),
                app.pid,
                target_window_frame(target.as_ref()),
                text,
                step.clear,
                &step.method,
            )?
        }
    };

    *previous_app = Some(app);
    Ok(message)
}

pub fn try_silent_ax_click(
    target: &ResolvedTarget,
    app_query: Option<&str>,
    confirmed: bool,
) -> Option<Result<String, EngineError>> {
    let check_initial = safety_guard::check_action("click", None, None, false, None, confirmed);
    if !check_initial.allowed {
        return Some(Err(EngineError::SafetyBlocked(
            check_initial.reason.unwrap_or_else(|| "Blocked.".to_string()),
        )));
    }
    let app = target_app_for_step(Some(target), app_query).ok().flatten()?;
    let app_id = if app.bundle_id.is_empty() {
        app.name.as_str()
    } else {
        app.bundle_id.as_str()
    };
    let (raw_role, is_pw) = match target {
        ResolvedTarget::Uia(stored, _) => (Some(stored.raw_role.as_str()), stored.is_password),
        _ => (None, false),
    };
    let safety = safety_guard::check_action("click", Some(app_id), raw_role, is_pw, None, confirmed);
    if !safety.allowed {
        return Some(Err(EngineError::SafetyBlocked(
            safety.reason.unwrap_or_else(|| "Blocked.".to_string()),
        )));
    }
    match uia_engine::silent_click(target, app.pid, target_window_frame(Some(target))) {
        Ok(msg) => Some(Ok(format!("{msg} (zero-focus)"))),
        Err(EngineError::SafetyBlocked(r)) => Some(Err(EngineError::SafetyBlocked(r))),
        Err(_) => None,
    }
}

pub fn try_silent_ax_type(
    step: &ActionStep,
    target: Option<&ResolvedTarget>,
    app_query: Option<&str>,
    confirmed: bool,
) -> Option<Result<String, EngineError>> {
    if step.method != "auto" && step.method != "ax" {
        return None;
    }
    if step.submit {
        // Return keystroke requires foreground focus on Windows
        return None;
    }
    let text = step.text.as_deref()?;
    let check_initial = safety_guard::check_action("type", None, None, false, None, confirmed);
    if !check_initial.allowed {
        return Some(Err(EngineError::SafetyBlocked(
            check_initial.reason.unwrap_or_else(|| "Blocked.".to_string()),
        )));
    }
    let app = target_app_for_step(target, app_query).ok().flatten()?;
    let app_id = if app.bundle_id.is_empty() {
        app.name.as_str()
    } else {
        app.bundle_id.as_str()
    };
    let (raw_role, is_pw) = match target {
        Some(ResolvedTarget::Uia(stored, _)) => (Some(stored.raw_role.as_str()), stored.is_password),
        _ => (None, false),
    };
    let safety = safety_guard::check_action("type", Some(app_id), raw_role, is_pw, None, confirmed);
    if !safety.allowed {
        return Some(Err(EngineError::SafetyBlocked(
            safety.reason.unwrap_or_else(|| "Blocked.".to_string()),
        )));
    }
    match uia_engine::silent_type(
        target,
        app.pid,
        target_window_frame(target),
        text,
        step.clear,
        &step.method,
    ) {
        Ok(msg) => Some(Ok(format!("{msg} (zero-focus)"))),
        Err(EngineError::SafetyBlocked(r)) => Some(Err(EngineError::SafetyBlocked(r))),
        Err(_) => None,
    }
}

#[allow(dead_code)]
pub fn app_query_for_ref(element_ref: &str) -> Option<String> {
    let norm = ElementStore::normalize_ref(element_ref);
    if norm.starts_with("@e") {
        if let Some(stored) = ElementStore::shared().get_uia_element(&norm) {
            return Some(if stored.bundle_id.is_empty() {
                stored.app_name
            } else {
                stored.bundle_id
            });
        }
    }
    if norm.starts_with("@t") {
        if let Some(stored) = ElementStore::shared().get_ocr_element(&norm) {
            if !stored.bundle_id.is_empty() {
                return Some(stored.bundle_id);
            }
            if !stored.app_name.is_empty() {
                return Some(stored.app_name);
            }
        }
    }
    None
}
