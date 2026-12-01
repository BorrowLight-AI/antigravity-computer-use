use std::collections::HashMap;
use std::sync::{mpsc, LazyLock};
use std::thread;
use std::time::Instant;

use windows::core::BSTR;
use windows::Win32::Foundation::{POINT, RECT};
use windows::Win32::System::Com::{
    CoCreateInstance, CoInitializeEx, CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED,
};
use windows::Win32::UI::Accessibility::{
    CUIAutomation, IUIAutomation, IUIAutomationCacheRequest, IUIAutomationElement,
    IUIAutomationExpandCollapsePattern, IUIAutomationInvokePattern,
    IUIAutomationLegacyIAccessiblePattern, IUIAutomationSelectionItemPattern,
    IUIAutomationTogglePattern, IUIAutomationTreeWalker, IUIAutomationValuePattern,
    TreeScope_Element, UIA_AutomationIdPropertyId, UIA_BoundingRectanglePropertyId,
    UIA_ButtonControlTypeId, UIA_CheckBoxControlTypeId, UIA_ComboBoxControlTypeId,
    UIA_ControlTypePropertyId, UIA_DataItemControlTypeId, UIA_DocumentControlTypeId,
    UIA_EditControlTypeId, UIA_ExpandCollapsePatternId, UIA_HasKeyboardFocusPropertyId,
    UIA_HelpTextPropertyId, UIA_HyperlinkControlTypeId, UIA_InvokePatternId,
    UIA_IsEnabledPropertyId, UIA_IsOffscreenPropertyId, UIA_IsPasswordPropertyId,
    UIA_LegacyIAccessibleDescriptionPropertyId, UIA_LegacyIAccessiblePatternId,
    UIA_ListItemControlTypeId, UIA_MenuBarControlTypeId, UIA_MenuItemControlTypeId,
    UIA_NamePropertyId, UIA_RadioButtonControlTypeId, UIA_SelectionItemIsSelectedPropertyId,
    UIA_SelectionItemPatternId, UIA_SliderControlTypeId, UIA_SpinnerControlTypeId,
    UIA_SplitButtonControlTypeId, UIA_TabItemControlTypeId, UIA_TextControlTypeId,
    UIA_TogglePatternId, UIA_ToggleToggleStatePropertyId, UIA_TreeItemControlTypeId,
    UIA_ValuePatternId, UIA_ValueValuePropertyId,
};

use crate::element_store::{ElementStore, ResolvedTarget, StoredUIAElement};
use crate::error::EngineError;
use crate::geometry::{Point, Rect};
use crate::ocr_engine;
use crate::window_engine::{self, AppIdentity};

pub fn should_auto_fallback_to_ocr(element_count: usize, query: Option<&str>, auto_ocr: bool) -> bool {
    if !auto_ocr {
        return false;
    }
    let has_query = query.map(|q| !q.trim().is_empty()).unwrap_or(false);
    if has_query {
        element_count == 0
    } else {
        element_count < 5
    }
}

pub fn compact_role_for_control_type(control_type_id: i32, is_password: bool) -> (&'static str, &'static str) {
    if is_password {
        return ("AXSecureTextField", "password");
    }
    match control_type_id {
        x if x == UIA_ButtonControlTypeId.0 => ("AXButton", "button"),
        x if x == UIA_EditControlTypeId.0 => ("AXTextField", "textfield"),
        x if x == UIA_DocumentControlTypeId.0 => ("AXTextArea", "textarea"),
        x if x == UIA_CheckBoxControlTypeId.0 => ("AXCheckBox", "checkbox"),
        x if x == UIA_RadioButtonControlTypeId.0 => ("AXRadioButton", "radio"),
        x if x == UIA_ComboBoxControlTypeId.0 => ("AXComboBox", "combobox"),
        x if x == UIA_MenuItemControlTypeId.0 => ("AXMenuItem", "menuitem"),
        x if x == UIA_SplitButtonControlTypeId.0 => ("AXMenuButton", "menubutton"),
        x if x == UIA_TabItemControlTypeId.0 => ("AXTab", "tab"),
        x if x == UIA_HyperlinkControlTypeId.0 => ("AXLink", "link"),
        x if x == UIA_SliderControlTypeId.0 => ("AXSlider", "slider"),
        x if x == UIA_TreeItemControlTypeId.0 || x == UIA_ListItemControlTypeId.0 => ("AXRow", "row"),
        x if x == UIA_DataItemControlTypeId.0 => ("AXCell", "cell"),
        x if x == UIA_SpinnerControlTypeId.0 => ("AXIncrementor", "stepper"),
        x if x == UIA_MenuBarControlTypeId.0 => ("AXMenuBarItem", "menubaritem"),
        x if x == UIA_TextControlTypeId.0 => ("AXStaticText", "text"),
        _ => ("AXUnknown", "unknown"),
    }
}

fn is_interactive_control_type(control_type_id: i32) -> bool {
    matches!(
        control_type_id,
        x if x == UIA_ButtonControlTypeId.0
            || x == UIA_EditControlTypeId.0
            || x == UIA_DocumentControlTypeId.0
            || x == UIA_CheckBoxControlTypeId.0
            || x == UIA_RadioButtonControlTypeId.0
            || x == UIA_ComboBoxControlTypeId.0
            || x == UIA_MenuItemControlTypeId.0
            || x == UIA_SplitButtonControlTypeId.0
            || x == UIA_TabItemControlTypeId.0
            || x == UIA_HyperlinkControlTypeId.0
            || x == UIA_SliderControlTypeId.0
            || x == UIA_TreeItemControlTypeId.0
            || x == UIA_ListItemControlTypeId.0
            || x == UIA_DataItemControlTypeId.0
            || x == UIA_SpinnerControlTypeId.0
            || x == UIA_MenuBarControlTypeId.0
    )
}

fn is_text_control_type(control_type_id: i32) -> bool {
    control_type_id == UIA_TextControlTypeId.0
}

fn is_editable_control_type(control_type_id: i32) -> bool {
    control_type_id == UIA_EditControlTypeId.0
        || control_type_id == UIA_DocumentControlTypeId.0
        || control_type_id == UIA_ComboBoxControlTypeId.0
}

enum UiaCmd {
    InspectTree {
        hwnd: u64,
        app: AppIdentity,
        window_title: String,
        query: Option<String>,
        interactive_only: bool,
        max_depth: usize,
        max_elements: usize,
        include_text: bool,
        reply: mpsc::Sender<Result<String, EngineError>>,
    },
    ReadElementDetails {
        element_ref: Option<String>,
        app_query: Option<String>,
        max_chars: usize,
        reply: mpsc::Sender<Result<String, EngineError>>,
    },
    RefreshFrame {
        element_ref: String,
        reply: mpsc::Sender<Option<Rect>>,
    },
    FocusedRole {
        pid: Option<u32>,
        reply: mpsc::Sender<Option<(String, bool)>>,
    },
    SilentClick {
        target: ResolvedTarget,
        pid: u32,
        expected_window_frame: Option<Rect>,
        reply: mpsc::Sender<Result<String, EngineError>>,
    },
    SilentType {
        target: Option<ResolvedTarget>,
        pid: u32,
        expected_window_frame: Option<Rect>,
        text: String,
        clear: bool,
        method: String,
        reply: mpsc::Sender<Result<String, EngineError>>,
    },
    FocusElement {
        element_ref: String,
        reply: mpsc::Sender<bool>,
    },
}

struct UiaWorker {
    tx: mpsc::Sender<UiaCmd>,
}

static UIA_WORKER: LazyLock<UiaWorker> = LazyLock::new(UiaWorker::spawn);

impl UiaWorker {
    fn spawn() -> Self {
        let (tx, rx) = mpsc::channel::<UiaCmd>();
        thread::Builder::new()
            .name("ag-cu-uia-mta".to_string())
            .spawn(move || {
                let _ = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) };
                let automation: Result<IUIAutomation, _> =
                    unsafe { CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER) };
                let Ok(automation) = automation else {
                    for cmd in rx {
                        reply_init_error(cmd);
                    }
                    return;
                };

                let Ok(walker) = (unsafe { automation.ControlViewWalker() }) else {
                    for cmd in rx {
                        reply_init_error(cmd);
                    }
                    return;
                };
                let Ok(cache_req) = build_cache_request(&automation) else {
                    for cmd in rx {
                        reply_init_error(cmd);
                    }
                    return;
                };

                let mut elements: HashMap<String, IUIAutomationElement> = HashMap::new();

                for cmd in rx {
                    match cmd {
                        UiaCmd::InspectTree {
                            hwnd,
                            app,
                            window_title,
                            query,
                            interactive_only,
                            max_depth,
                            max_elements,
                            include_text,
                            reply,
                        } => {
                            let res = handle_inspect_tree(
                                &automation,
                                &walker,
                                &cache_req,
                                &mut elements,
                                hwnd,
                                app,
                                window_title,
                                query.as_deref(),
                                interactive_only,
                                max_depth,
                                max_elements,
                                include_text,
                            );
                            let _ = reply.send(res);
                        }
                        UiaCmd::ReadElementDetails {
                            element_ref,
                            app_query,
                            max_chars,
                            reply,
                        } => {
                            let res = handle_read_element_details(
                                &automation,
                                &elements,
                                element_ref.as_deref(),
                                app_query.as_deref(),
                                max_chars,
                            );
                            let _ = reply.send(res);
                        }
                        UiaCmd::RefreshFrame { element_ref, reply } => {
                            let norm = ElementStore::normalize_ref(&element_ref);
                            let rect = elements.get(&norm).and_then(|el| live_rect(el));
                            let _ = reply.send(rect);
                        }
                        UiaCmd::FocusedRole { pid, reply } => {
                            let res = handle_focused_role(&automation, pid);
                            let _ = reply.send(res);
                        }
                        UiaCmd::SilentClick {
                            target,
                            pid,
                            expected_window_frame,
                            reply,
                        } => {
                            let res = handle_silent_click(
                                &automation,
                                &walker,
                                &elements,
                                &target,
                                pid,
                                expected_window_frame,
                            );
                            let _ = reply.send(res);
                        }
                        UiaCmd::SilentType {
                            target,
                            pid,
                            expected_window_frame,
                            text,
                            clear,
                            method,
                            reply,
                        } => {
                            let res = handle_silent_type(
                                &automation,
                                &walker,
                                &elements,
                                target.as_ref(),
                                pid,
                                expected_window_frame,
                                &text,
                                clear,
                                &method,
                            );
                            let _ = reply.send(res);
                        }
                        UiaCmd::FocusElement { element_ref, reply } => {
                            let norm = ElementStore::normalize_ref(&element_ref);
                            let ok = elements
                                .get(&norm)
                                .map(|el| unsafe { el.SetFocus().is_ok() })
                                .unwrap_or(false);
                            let _ = reply.send(ok);
                        }
                    }
                }
            })
            .expect("failed to spawn UIA MTA worker thread");
        Self { tx }
    }
}

fn reply_init_error(cmd: UiaCmd) {
    let err = EngineError::ExecutionFailed("Failed to initialize Windows UI Automation.".to_string());
    match cmd {
        UiaCmd::InspectTree { reply, .. }
        | UiaCmd::ReadElementDetails { reply, .. }
        | UiaCmd::SilentClick { reply, .. }
        | UiaCmd::SilentType { reply, .. } => {
            let _ = reply.send(Err(err));
        }
        UiaCmd::RefreshFrame { reply, .. } => {
            let _ = reply.send(None);
        }
        UiaCmd::FocusedRole { reply, .. } => {
            let _ = reply.send(None);
        }
        UiaCmd::FocusElement { reply, .. } => {
            let _ = reply.send(false);
        }
    }
}

fn build_cache_request(automation: &IUIAutomation) -> windows::core::Result<IUIAutomationCacheRequest> {
    unsafe {
        let req = automation.CreateCacheRequest()?;
        req.SetTreeScope(TreeScope_Element)?;
        for prop in [
            UIA_NamePropertyId,
            UIA_ControlTypePropertyId,
            UIA_BoundingRectanglePropertyId,
            UIA_IsEnabledPropertyId,
            UIA_HasKeyboardFocusPropertyId,
            UIA_IsOffscreenPropertyId,
            UIA_IsPasswordPropertyId,
            UIA_AutomationIdPropertyId,
            UIA_HelpTextPropertyId,
            UIA_ValueValuePropertyId,
            UIA_ToggleToggleStatePropertyId,
            UIA_SelectionItemIsSelectedPropertyId,
            UIA_LegacyIAccessibleDescriptionPropertyId,
        ] {
            let _ = req.AddProperty(prop);
        }
        Ok(req)
    }
}

fn rect_from_uia(r: RECT) -> Rect {
    Rect::new(
        r.left as f64,
        r.top as f64,
        (r.right - r.left).max(0) as f64,
        (r.bottom - r.top).max(0) as f64,
    )
}

fn live_rect(el: &IUIAutomationElement) -> Option<Rect> {
    unsafe { el.CurrentBoundingRectangle().ok() }.map(rect_from_uia)
}

fn sanitize_inline(text: &str, max_len: usize) -> String {
    let one_line: String = text
        .replace("\r\n", " ")
        .replace('\n', " ")
        .replace('"', "'")
        .trim()
        .to_string();
    let count = one_line.chars().count();
    if count <= max_len {
        one_line
    } else {
        let mut s: String = one_line.chars().take(max_len.saturating_sub(1)).collect();
        s.push('…');
        s
    }
}

fn cached_string_prop(el: &IUIAutomationElement, prop_id: windows::Win32::UI::Accessibility::UIA_PROPERTY_ID) -> String {
    unsafe {
        el.GetCachedPropertyValue(prop_id)
            .ok()
            .and_then(|v| BSTR::try_from(&v).ok().map(|b| b.to_string()))
            .unwrap_or_default()
    }
}

fn cached_bool_prop(el: &IUIAutomationElement, prop_id: windows::Win32::UI::Accessibility::UIA_PROPERTY_ID) -> Option<bool> {
    unsafe {
        el.GetCachedPropertyValue(prop_id)
            .ok()
            .and_then(|v| bool::try_from(&v).ok())
    }
}

fn cached_i32_prop(el: &IUIAutomationElement, prop_id: windows::Win32::UI::Accessibility::UIA_PROPERTY_ID) -> Option<i32> {
    unsafe {
        el.GetCachedPropertyValue(prop_id)
            .ok()
            .and_then(|v| i32::try_from(&v).ok())
    }
}

fn handle_inspect_tree(
    automation: &IUIAutomation,
    walker: &IUIAutomationTreeWalker,
    cache_req: &IUIAutomationCacheRequest,
    store_handles: &mut HashMap<String, IUIAutomationElement>,
    hwnd_id: u64,
    app: AppIdentity,
    window_title: String,
    query: Option<&str>,
    interactive_only: bool,
    max_depth: usize,
    max_elements: usize,
    include_text: bool,
) -> Result<String, EngineError> {
    let start = Instant::now();
    let hwnd = window_engine::hwnd_from_u64(hwnd_id);
    let root = unsafe { automation.ElementFromHandleBuildCache(hwnd, cache_req) }.map_err(|e| {
        EngineError::ExecutionFailed(format!(
            "UI Automation failed to bind to window #{hwnd_id}: {e}"
        ))
    })?;

    let screen_union = window_engine::all_displays_summary()
        .into_iter()
        .fold(Rect::ZERO, |acc, d| acc.union(d.bounds));
    let query_lower = query
        .map(|q| q.trim().to_ascii_lowercase())
        .filter(|q| !q.is_empty());

    let visit_budget = (max_elements * 25).max(2500);
    let mut visited = 0usize;
    let mut collected: Vec<StoredUIAElement> = Vec::new();
    let mut new_handles: HashMap<String, IUIAutomationElement> = HashMap::new();
    let mut lines: Vec<String> = Vec::new();

    struct TraverseCtx<'a> {
        walker: &'a IUIAutomationTreeWalker,
        cache_req: &'a IUIAutomationCacheRequest,
        screen_union: Rect,
        query_lower: Option<&'a str>,
        interactive_only: bool,
        max_depth: usize,
        max_elements: usize,
        include_text: bool,
        visit_budget: usize,
        visited: &'a mut usize,
        collected: &'a mut Vec<StoredUIAElement>,
        new_handles: &'a mut HashMap<String, IUIAutomationElement>,
        lines: &'a mut Vec<String>,
        app: &'a AppIdentity,
        hwnd_id: u64,
    }

    fn traverse(el: &IUIAutomationElement, depth: usize, ctx: &mut TraverseCtx<'_>) {
        if depth > ctx.max_depth
            || ctx.collected.len() >= ctx.max_elements
            || *ctx.visited >= ctx.visit_budget
        {
            return;
        }
        *ctx.visited += 1;

        let ctrl_type = unsafe { el.CachedControlType() }.map(|c| c.0).unwrap_or(0);
        let is_password = unsafe { el.CachedIsPassword() }
            .map(|b| b.as_bool())
            .unwrap_or(false);
        let (raw_role, role_str) = compact_role_for_control_type(ctrl_type, is_password);

        let frame = unsafe { el.CachedBoundingRectangle() }
            .map(rect_from_uia)
            .unwrap_or(Rect::ZERO);
        let is_offscreen = unsafe { el.CachedIsOffscreen() }
            .map(|b| b.as_bool())
            .unwrap_or(false);

        let is_visible_on_screen = if frame.width <= 0.0 || frame.height <= 0.0 {
            depth == 0
        } else if ctx.screen_union.is_empty() {
            !is_offscreen
        } else {
            !is_offscreen && frame.intersects(ctx.screen_union)
        };

        let is_interactive = is_interactive_control_type(ctrl_type);
        let is_text = is_text_control_type(ctrl_type);
        let should_include_role = if !ctx.interactive_only {
            is_interactive || is_text || ctrl_type != 0
        } else {
            is_interactive || (ctx.include_text && is_text)
        };

        let name = unsafe { el.CachedName() }.map(|b| b.to_string()).unwrap_or_default();
        let help = cached_string_prop(el, UIA_HelpTextPropertyId);
        let legacy_desc = cached_string_prop(el, UIA_LegacyIAccessibleDescriptionPropertyId);
        let val = if is_password {
            String::new()
        } else {
            cached_string_prop(el, UIA_ValueValuePropertyId)
        };

        let label = [name, help, legacy_desc, val]
            .into_iter()
            .find(|s| !s.trim().is_empty())
            .map(|s| sanitize_inline(&s, 60))
            .unwrap_or_default();

        if is_visible_on_screen && should_include_role && frame.width > 1.0 && frame.height > 1.0 {
            let matches_query = if let Some(ql) = ctx.query_lower {
                format!("{} {}", role_str, label).to_ascii_lowercase().contains(ql)
            } else {
                true
            };

            let is_input_like = is_editable_control_type(ctrl_type) || is_password;
            if matches_query && (!label.is_empty() || is_input_like || !ctx.interactive_only) {
                let ref_str = format!("@e{}", ctx.collected.len() + 1);
                let mut flags: Vec<&'static str> = Vec::new();
                if unsafe { el.CachedHasKeyboardFocus() }
                    .map(|b| b.as_bool())
                    .unwrap_or(false)
                {
                    flags.push("focused");
                }
                if !unsafe { el.CachedIsEnabled() }
                    .map(|b| b.as_bool())
                    .unwrap_or(true)
                {
                    flags.push("disabled");
                }
                if cached_bool_prop(el, UIA_SelectionItemIsSelectedPropertyId) == Some(true) {
                    flags.push("selected");
                }
                if ctrl_type == UIA_CheckBoxControlTypeId.0
                    && cached_i32_prop(el, UIA_ToggleToggleStatePropertyId) == Some(1)
                {
                    flags.push("checked");
                }

                let cx = frame.mid_x().round() as i64;
                let cy = frame.mid_y().round() as i64;
                let w = frame.width.round() as i64;
                let h = frame.height.round() as i64;
                let label_part = if label.is_empty() {
                    String::new()
                } else {
                    format!(" \"{label}\"")
                };
                let flag_part = if flags.is_empty() {
                    String::new()
                } else {
                    format!(" [{}]", flags.join(","))
                };
                ctx.lines
                    .push(format!("{ref_str} {role_str}{label_part} ({cx},{cy} {w}x{h}){flag_part}"));

                ctx.collected.push(StoredUIAElement {
                    element_ref: ref_str.clone(),
                    hwnd: ctx.hwnd_id,
                    runtime_id: Vec::new(),
                    role: role_str.to_string(),
                    raw_role: raw_role.to_string(),
                    title: label,
                    frame,
                    app_name: ctx.app.name.clone(),
                    bundle_id: ctx.app.bundle_id.clone(),
                    pid: ctx.app.pid,
                    is_password,
                });
                ctx.new_handles.insert(ref_str, el.clone());
            }
        }

        if depth >= ctx.max_depth || ctx.collected.len() >= ctx.max_elements {
            return;
        }
        let mut child_opt = unsafe { ctx.walker.GetFirstChildElementBuildCache(el, ctx.cache_req) }.ok();
        while let Some(child) = child_opt {
            if ctx.collected.len() >= ctx.max_elements || *ctx.visited >= ctx.visit_budget {
                break;
            }
            traverse(&child, depth + 1, ctx);
            child_opt = unsafe { ctx.walker.GetNextSiblingElementBuildCache(&child, ctx.cache_req) }.ok();
        }
    }

    let mut ctx = TraverseCtx {
        walker,
        cache_req,
        screen_union,
        query_lower: query_lower.as_deref(),
        interactive_only,
        max_depth,
        max_elements,
        include_text,
        visit_budget,
        visited: &mut visited,
        collected: &mut collected,
        new_handles: &mut new_handles,
        lines: &mut lines,
        app: &app,
        hwnd_id,
    };

    traverse(&root, 0, &mut ctx);
    *store_handles = new_handles;
    let count = collected.len();
    ElementStore::shared().replace_uia_elements(collected);

    let elapsed_ms = start.elapsed().as_millis() as u64;
    let mut header = format!("app=\"{}\"", app.name);
    if !app.bundle_id.is_empty() {
        header.push_str(&format!(" bundle=\"{}\"", app.bundle_id));
    }
    if !window_title.is_empty() {
        header.push_str(&format!(" window=\"{}\"", sanitize_inline(&window_title, 50)));
    }
    header.push_str(&format!(
        " window_id={hwnd_id} count={count} elapsed_ms={elapsed_ms}"
    ));

    if lines.is_empty() {
        Ok(format!("{header}\n(no matching accessible elements)"))
    } else {
        let mut all = Vec::with_capacity(lines.len() + 1);
        all.push(header);
        all.extend(lines);
        Ok(all.join("\n"))
    }
}

fn handle_read_element_details(
    automation: &IUIAutomation,
    handles: &HashMap<String, IUIAutomationElement>,
    element_ref: Option<&str>,
    app_query: Option<&str>,
    max_chars: usize,
) -> Result<String, EngineError> {
    let (target, header_prefix) = if let Some(r) = element_ref.map(str::trim).filter(|s| !s.is_empty()) {
        let norm = ElementStore::normalize_ref(r);
        let el = handles.get(&norm).ok_or_else(|| {
            EngineError::NotFound(format!("Unknown element ref '{r}'. Run cu_ui_tree first."))
        })?;
        let app_name = ElementStore::shared()
            .get_uia_element(&norm)
            .map(|s| s.app_name)
            .unwrap_or_default();
        (el.clone(), format!("ref={norm} app=\"{app_name}\""))
    } else {
        let el = unsafe { automation.GetFocusedElement() }.map_err(|_| {
            EngineError::NotFound("No focused UI element found.".to_string())
        })?;
        let app_name = window_engine::resolve_app(app_query)
            .map(|a| a.name)
            .unwrap_or_else(|| "system".to_string());
        (el, format!("focused_element app=\"{app_name}\""))
    };

    let ctrl_type = unsafe { target.CurrentControlType() }.map(|c| c.0).unwrap_or(0);
    let is_password = unsafe { target.CurrentIsPassword() }
        .map(|b| b.as_bool())
        .unwrap_or(false);
    let (raw_role, compact) = compact_role_for_control_type(ctrl_type, is_password);
    let title = unsafe { target.CurrentName() }.map(|b| b.to_string()).unwrap_or_default();
    let desc = unsafe { target.CurrentHelpText() }.map(|b| b.to_string()).unwrap_or_default();
    let frame = live_rect(&target).unwrap_or(Rect::ZERO);
    let enabled = unsafe { target.CurrentIsEnabled() }.map(|b| b.as_bool()).unwrap_or(true);
    let focused = unsafe { target.CurrentHasKeyboardFocus() }.map(|b| b.as_bool()).unwrap_or(false);

    let value = if is_password {
        String::new()
    } else if let Ok(vp) = unsafe { target.GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId) } {
        unsafe { vp.CurrentValue() }.map(|b| b.to_string()).unwrap_or_default()
    } else {
        String::new()
    };

    let mut actions: Vec<&'static str> = Vec::new();
    unsafe {
        if target.GetCurrentPatternAs::<IUIAutomationInvokePattern>(UIA_InvokePatternId).is_ok() {
            actions.push("Invoke");
        }
        if target.GetCurrentPatternAs::<IUIAutomationTogglePattern>(UIA_TogglePatternId).is_ok() {
            actions.push("Toggle");
        }
        if target.GetCurrentPatternAs::<IUIAutomationSelectionItemPattern>(UIA_SelectionItemPatternId).is_ok() {
            actions.push("SelectionItem");
        }
        if target.GetCurrentPatternAs::<IUIAutomationExpandCollapsePattern>(UIA_ExpandCollapsePatternId).is_ok() {
            actions.push("ExpandCollapse");
        }
        if target.GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId).is_ok() {
            actions.push("Value");
        }
        if target.GetCurrentPatternAs::<IUIAutomationLegacyIAccessiblePattern>(UIA_LegacyIAccessiblePatternId).is_ok() {
            actions.push("LegacyIAccessible");
        }
    }

    let clipped_val = if value.chars().count() > max_chars {
        let prefix: String = value.chars().take(max_chars).collect();
        format!("{prefix}...[truncated]")
    } else {
        value
    };

    let mut out = vec![
        format!("{header_prefix} role={compact} ({raw_role})"),
        format!(
            "frame=({},{},{},{}) enabled={enabled} focused={focused}",
            frame.x.round() as i64,
            frame.y.round() as i64,
            frame.width.round() as i64,
            frame.height.round() as i64
        ),
    ];
    if !title.is_empty() {
        out.push(format!("title: {title}"));
    }
    if !desc.is_empty() {
        out.push(format!("description: {desc}"));
    }
    if !actions.is_empty() {
        out.push(format!("actions: {}", actions.join(", ")));
    }
    if !clipped_val.is_empty() {
        out.push(format!("value:\n{clipped_val}"));
    }
    Ok(out.join("\n"))
}

fn handle_focused_role(automation: &IUIAutomation, pid: Option<u32>) -> Option<(String, bool)> {
    let el = unsafe { automation.GetFocusedElement() }.ok()?;
    if let Some(target_pid) = pid {
        let el_pid = unsafe { el.CurrentProcessId() }.ok()? as u32;
        if el_pid != target_pid {
            return None;
        }
    }
    let ctrl_type = unsafe { el.CurrentControlType() }.map(|c| c.0).unwrap_or(0);
    let is_password = unsafe { el.CurrentIsPassword() }
        .map(|b| b.as_bool())
        .unwrap_or(false);
    let (raw_role, _) = compact_role_for_control_type(ctrl_type, is_password);
    Some((raw_role.to_string(), is_password))
}

fn resolve_uia_element_for_target(
    automation: &IUIAutomation,
    handles: &HashMap<String, IUIAutomationElement>,
    target: &ResolvedTarget,
    pid: u32,
    expected_window_frame: Option<Rect>,
) -> Result<IUIAutomationElement, EngineError> {
    match target {
        ResolvedTarget::Uia(stored, _) => {
            let norm = ElementStore::normalize_ref(&stored.element_ref);
            let el = handles.get(&norm).ok_or_else(|| {
                EngineError::NotFound("Stale UIA ref. Inspect the window again.".to_string())
            })?;
            let owner_pid = unsafe { el.CurrentProcessId() }.unwrap_or(0) as u32;
            if owner_pid != pid {
                return Err(EngineError::NotFound(
                    "Stale UIA ref (process changed). Inspect the window again.".to_string(),
                ));
            }
            Ok(el.clone())
        }
        ResolvedTarget::Point(pt) => hit_test_in_pid(automation, *pt, pid, None, expected_window_frame),
        ResolvedTarget::Ocr(item, pt) => hit_test_in_pid(
            automation,
            *pt,
            pid,
            Some(item.window_id),
            expected_window_frame.or(item.window_frame),
        ),
        ResolvedTarget::Captured(item) => hit_test_in_pid(
            automation,
            item.point,
            pid,
            Some(item.window_id),
            expected_window_frame.or(item.window_frame),
        ),
    }
}

fn hit_test_in_pid(
    automation: &IUIAutomation,
    pt: Point,
    pid: u32,
    window_id: Option<u64>,
    capture_frame: Option<Rect>,
) -> Result<IUIAutomationElement, EngineError> {
    let mut windows: Vec<_> = window_engine::visible_windows()
        .into_iter()
        .filter(|w| w.pid == pid && w.frame.contains(pt))
        .collect();
    if windows.is_empty() && window_id.is_some() {
        windows = window_engine::windows_for_pid(pid, true)
            .into_iter()
            .filter(|w| w.frame.contains(pt))
            .collect();
    }
    let candidates: Vec<_> = windows
        .iter()
        .filter(|w| window_id.map(|id| w.window_id == id).unwrap_or(true))
        .collect();
    if candidates.len() != 1 {
        return Err(EngineError::NotFound(
            "Cannot bind point to one unchanged target window. Inspect the window again.".to_string(),
        ));
    }
    let win = candidates[0];
    if let Some(cf) = capture_frame {
        if !window_engine::frames_approximately_equal(cf, win.frame, 4.0) {
            return Err(EngineError::NotFound(
                "Target window moved or resized since last capture. Inspect the window again.".to_string(),
            ));
        }
    }

    let el = unsafe {
        automation.ElementFromPoint(POINT {
            x: pt.x.round() as i32,
            y: pt.y.round() as i32,
        })
    }
    .map_err(|_| {
        EngineError::ExecutionFailed(
            "Stopped: no accessible control at this point in the target window.".to_string(),
        )
    })?;

    let el_pid = unsafe { el.CurrentProcessId() }.unwrap_or(0) as u32;
    if el_pid != pid {
        return Err(EngineError::ExecutionFailed(
            "Stopped: hit control belongs to a different process (occluded by another window).".to_string(),
        ));
    }
    Ok(el)
}

fn try_invoke_pattern_chain(el: &IUIAutomationElement) -> Option<&'static str> {
    unsafe {
        if let Ok(p) = el.GetCurrentPatternAs::<IUIAutomationInvokePattern>(UIA_InvokePatternId) {
            if p.Invoke().is_ok() {
                return Some("Clicked via UIA Invoke");
            }
        }
        if let Ok(p) = el.GetCurrentPatternAs::<IUIAutomationTogglePattern>(UIA_TogglePatternId) {
            if p.Toggle().is_ok() {
                return Some("Clicked via UIA Toggle");
            }
        }
        if let Ok(p) = el.GetCurrentPatternAs::<IUIAutomationSelectionItemPattern>(UIA_SelectionItemPatternId) {
            if p.Select().is_ok() {
                return Some("Clicked via UIA Select");
            }
        }
        if let Ok(p) = el.GetCurrentPatternAs::<IUIAutomationExpandCollapsePattern>(UIA_ExpandCollapsePatternId) {
            if p.Expand().is_ok() {
                return Some("Clicked via UIA Expand");
            }
        }
        if let Ok(p) = el.GetCurrentPatternAs::<IUIAutomationLegacyIAccessiblePattern>(UIA_LegacyIAccessiblePatternId) {
            if p.DoDefaultAction().is_ok() {
                return Some("Clicked via UIA DefaultAction");
            }
        }
    }
    None
}

fn handle_silent_click(
    automation: &IUIAutomation,
    walker: &IUIAutomationTreeWalker,
    handles: &HashMap<String, IUIAutomationElement>,
    target: &ResolvedTarget,
    pid: u32,
    expected_window_frame: Option<Rect>,
) -> Result<String, EngineError> {
    let el = resolve_uia_element_for_target(automation, handles, target, pid, expected_window_frame)?;
    let mut cur = Some(el);
    for _ in 0..8 {
        let Some(node) = cur else { break };
        let node_pid = unsafe { node.CurrentProcessId() }.unwrap_or(0) as u32;
        if node_pid != pid {
            break;
        }
        if let Some(msg) = try_invoke_pattern_chain(&node) {
            return Ok(msg.to_string());
        }
        let ctrl_type = unsafe { node.CurrentControlType() }.map(|c| c.0).unwrap_or(0);
        if is_editable_control_type(ctrl_type) && unsafe { node.SetFocus().is_ok() } {
            return Ok("Focused background control via UIA SetFocus".to_string());
        }
        cur = unsafe { walker.GetParentElement(&node) }.ok();
    }
    Err(EngineError::ExecutionFailed(
        "Stopped: this control has no background UIA action.".to_string(),
    ))
}

fn handle_silent_type(
    automation: &IUIAutomation,
    walker: &IUIAutomationTreeWalker,
    handles: &HashMap<String, IUIAutomationElement>,
    target: Option<&ResolvedTarget>,
    pid: u32,
    expected_window_frame: Option<Rect>,
    text: &str,
    _clear: bool,
    _method: &str,
) -> Result<String, EngineError> {
    let field = if let Some(t) = target {
        resolve_uia_element_for_target(automation, handles, t, pid, expected_window_frame)?
    } else {
        let el = unsafe { automation.GetFocusedElement() }.map_err(|_| {
            EngineError::ExecutionFailed("No editable control identified in the background app.".to_string())
        })?;
        let el_pid = unsafe { el.CurrentProcessId() }.unwrap_or(0) as u32;
        if el_pid != pid {
            return Err(EngineError::ExecutionFailed(
                "No editable control focused in the target background app.".to_string(),
            ));
        }
        el
    };

    let mut cur = Some(field);
    for _ in 0..5 {
        let Some(node) = cur else { break };
        let node_pid = unsafe { node.CurrentProcessId() }.unwrap_or(0) as u32;
        if node_pid != pid {
            break;
        }
        let is_pw = unsafe { node.CurrentIsPassword() }.map(|b| b.as_bool()).unwrap_or(false);
        if is_pw {
            return Err(EngineError::SafetyBlocked(
                "Blocked typing into password field (UIA_Password).".to_string(),
            ));
        }
        if let Ok(vp) = unsafe { node.GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId) } {
            let read_only = unsafe { vp.CurrentIsReadOnly() }.map(|b| b.as_bool()).unwrap_or(true);
            if !read_only {
                let bstr = BSTR::from(text);
                if unsafe { vp.SetValue(&bstr) }.is_ok() {
                    let _ = unsafe { node.SetFocus() };
                    return Ok(format!("type {} chars via UIA ValuePattern", text.chars().count()));
                }
            }
        }
        cur = unsafe { walker.GetParentElement(&node) }.ok();
    }

    Err(EngineError::ExecutionFailed(
        "Stopped: control does not expose writable UIA ValuePattern.".to_string(),
    ))
}

pub fn inspect_tree(
    app_query: Option<&str>,
    window_id: Option<u64>,
    query: Option<&str>,
    interactive_only: bool,
    max_depth: usize,
    max_elements: usize,
    include_text: bool,
    auto_ocr: bool,
    ocr_zone: &str,
) -> Result<String, EngineError> {
    let target_win = window_engine::resolve_target_window(app_query, window_id).ok_or_else(|| {
        EngineError::NotFound("No matching running application found for UI tree inspection.".to_string())
    })?;

    let app = AppIdentity {
        pid: target_win.pid,
        name: target_win.app_name.clone(),
        bundle_id: target_win.bundle_id.clone(),
        hwnd: Some(target_win.window_id),
    };

    let (reply_tx, reply_rx) = mpsc::channel();
    UIA_WORKER
        .tx
        .send(UiaCmd::InspectTree {
            hwnd: target_win.window_id,
            app: app.clone(),
            window_title: target_win.title.clone(),
            query: query.map(|s| s.to_string()),
            interactive_only,
            max_depth,
            max_elements,
            include_text,
            reply: reply_tx,
        })
        .map_err(|_| EngineError::ExecutionFailed("UIA worker channel closed.".to_string()))?;

    let tree_text = reply_rx
        .recv()
        .map_err(|_| EngineError::ExecutionFailed("UIA worker failed to reply.".to_string()))??;

    let count = ElementStore::shared().all_uia_elements().len();
    if should_auto_fallback_to_ocr(count, query, auto_ocr) {
        let ocr_app = if app.bundle_id.is_empty() {
            app.name.as_str()
        } else {
            app.bundle_id.as_str()
        };
        if let Ok(ocr_text) = ocr_engine::find_text(query, Some(ocr_app), false, None, ocr_zone, false) {
            return Ok(format!(
                "{tree_text}\nfallback_ocr=true (UIA sparse; auto-ran local OCR in same call)\n{ocr_text}"
            ));
        }
    }

    Ok(tree_text)
}

pub fn read_element_details(
    element_ref: Option<&str>,
    app_query: Option<&str>,
    max_chars: usize,
) -> Result<String, EngineError> {
    let (reply_tx, reply_rx) = mpsc::channel();
    UIA_WORKER
        .tx
        .send(UiaCmd::ReadElementDetails {
            element_ref: element_ref.map(|s| s.to_string()),
            app_query: app_query.map(|s| s.to_string()),
            max_chars,
            reply: reply_tx,
        })
        .map_err(|_| EngineError::ExecutionFailed("UIA worker channel closed.".to_string()))?;
    reply_rx
        .recv()
        .map_err(|_| EngineError::ExecutionFailed("UIA worker failed to reply.".to_string()))?
}

pub fn refresh_frame(element_ref: &str) -> Option<Rect> {
    let (reply_tx, reply_rx) = mpsc::channel();
    UIA_WORKER
        .tx
        .send(UiaCmd::RefreshFrame {
            element_ref: element_ref.to_string(),
            reply: reply_tx,
        })
        .ok()?;
    reply_rx.recv().ok().flatten()
}

pub fn focused_element_role(pid: Option<u32>) -> Option<(String, bool)> {
    let (reply_tx, reply_rx) = mpsc::channel();
    UIA_WORKER
        .tx
        .send(UiaCmd::FocusedRole {
            pid,
            reply: reply_tx,
        })
        .ok()?;
    reply_rx.recv().ok().flatten()
}

pub fn silent_click(
    target: &ResolvedTarget,
    pid: u32,
    expected_window_frame: Option<Rect>,
) -> Result<String, EngineError> {
    let (reply_tx, reply_rx) = mpsc::channel();
    UIA_WORKER
        .tx
        .send(UiaCmd::SilentClick {
            target: target.clone(),
            pid,
            expected_window_frame,
            reply: reply_tx,
        })
        .map_err(|_| EngineError::ExecutionFailed("UIA worker channel closed.".to_string()))?;
    reply_rx
        .recv()
        .map_err(|_| EngineError::ExecutionFailed("UIA worker failed to reply.".to_string()))?
}

pub fn silent_type(
    target: Option<&ResolvedTarget>,
    pid: u32,
    expected_window_frame: Option<Rect>,
    text: &str,
    clear: bool,
    method: &str,
) -> Result<String, EngineError> {
    let (reply_tx, reply_rx) = mpsc::channel();
    UIA_WORKER
        .tx
        .send(UiaCmd::SilentType {
            target: target.cloned(),
            pid,
            expected_window_frame,
            text: text.to_string(),
            clear,
            method: method.to_string(),
            reply: reply_tx,
        })
        .map_err(|_| EngineError::ExecutionFailed("UIA worker channel closed.".to_string()))?;
    reply_rx
        .recv()
        .map_err(|_| EngineError::ExecutionFailed("UIA worker failed to reply.".to_string()))?
}

pub fn focus_element(element_ref: &str) -> bool {
    let (reply_tx, reply_rx) = mpsc::channel();
    if UIA_WORKER
        .tx
        .send(UiaCmd::FocusElement {
            element_ref: element_ref.to_string(),
            reply: reply_tx,
        })
        .is_err()
    {
        return false;
    }
    reply_rx.recv().unwrap_or(false)
}
