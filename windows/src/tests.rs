use std::collections::HashSet;
use std::sync::Mutex;

use serde_json::json;

use crate::element_store::{CaptureCoordinateMap, ElementStore, StoredOCRElement};
use crate::geometry::{Point, Rect};
use crate::input_engine::{self, ActionStep};
use crate::mcp_server;
use crate::ocr_engine::{self, OCRSpeedMode};
use crate::safety_guard;
use crate::screen_engine::{self, WindowCandidate};
use crate::uia_engine;
use crate::user_activity_guard::{self, HookEventDisposition, UserYieldDecision};
use crate::virtual_cursor;
use crate::window_engine::{self, ExactAppCandidate, InputMode, WindowMatchCandidate};

static ENV_LOCK: Mutex<()> = Mutex::new(());

fn approx(actual: f64, expected: f64, msg: &str) {
    assert!(
        (actual - expected).abs() <= 0.001,
        "{msg}: expected {expected}±0.001, got {actual}"
    );
}

#[test]
fn slice_1_mcp_protocol_and_cu_status() {
    let init_resp = mcp_server::handle_request_object(&json!({
        "jsonrpc": "2.0",
        "id": 1,
        "method": "initialize",
        "params": {"protocolVersion": "2025-03-26"}
    }))
    .unwrap();
    assert_eq!(init_resp["result"]["protocolVersion"], "2025-03-26");
    assert_eq!(init_resp["result"]["serverInfo"]["name"], "computer-use");

    let notif = mcp_server::handle_request_object(&json!({
        "jsonrpc": "2.0",
        "method": "notifications/initialized"
    }));
    assert!(notif.is_none());

    let ping = mcp_server::handle_request_object(&json!({
        "jsonrpc": "2.0",
        "id": "ping-1",
        "method": "ping"
    }))
    .unwrap();
    assert_eq!(ping["id"], "ping-1");
    assert!(ping["result"].is_object());

    let tools_resp = mcp_server::handle_request_object(&json!({
        "jsonrpc": "2.0",
        "id": 2,
        "method": "tools/list"
    }))
    .unwrap();
    let tools = tools_resp["result"]["tools"].as_array().unwrap();
    assert_eq!(tools.len(), 8);
    let names: HashSet<&str> = tools
        .iter()
        .filter_map(|t| t["name"].as_str())
        .collect();
    let expected: HashSet<&str> = [
        "cu_status",
        "cu_ui_tree",
        "cu_find_text",
        "cu_screenshot",
        "cu_act",
        "cu_read_element",
        "cu_clipboard",
        "cu_window",
    ]
    .into_iter()
    .collect();
    assert_eq!(names, expected);

    let status_resp = mcp_server::handle_request_object(&json!({
        "jsonrpc": "2.0",
        "id": 3,
        "method": "tools/call",
        "params": {
            "name": "cu_status",
            "arguments": {"include_windows": true}
        }
    }))
    .unwrap();
    assert_eq!(status_resp["result"]["isError"], false);
    let text = status_resp["result"]["content"][0]["text"]
        .as_str()
        .unwrap();
    assert!(text.contains("permissions:"));
    assert!(text.contains("displays:"));
}

#[test]
fn slice_3_screenshot_pixel_mapping_and_missing_capture() {
    let store = ElementStore::new();
    assert!(store.resolve_image_point(100.0, 100.0).is_none());

    store.set_last_capture(CaptureCoordinateMap {
        logical_frame: Rect::new(150.0, 80.0, 1200.0, 800.0),
        image_width: 600,
        image_height: 400,
        hash: "abc123".to_string(),
        app_name: "QQMusic".to_string(),
        bundle_id: "QQMusic.exe".to_string(),
        pid: 1234,
        window_id: 99,
    });

    let pt = store.resolve_image_point(300.0, 100.0).unwrap();
    approx(pt.x, 750.0, "image->logical x");
    approx(pt.y, 280.0, "image->logical y");

    let target = store.resolve_image_target(300.0, 100.0).unwrap();
    assert_eq!(target.app_name, "QQMusic");
    assert_eq!(target.pid, 1234);
    assert_eq!(target.window_id, 99);

    store.reset();
    assert!(store.resolve_image_point(300.0, 100.0).is_none());
}

#[test]
fn slice_4_batch_wait_limits_and_hotkey_parsing() {
    let ok_resp = mcp_server::handle_request_object(&json!({
        "jsonrpc": "2.0",
        "id": 10,
        "method": "tools/call",
        "params": {
            "name": "cu_act",
            "arguments": {
                "actions": [
                    {"type": "wait", "ms": 5},
                    {"type": "wait", "ms": 5}
                ]
            }
        }
    }))
    .unwrap();
    assert_eq!(ok_resp["result"]["isError"], false);
    let ok_text = ok_resp["result"]["content"][0]["text"].as_str().unwrap();
    assert!(ok_text.contains("done steps=2"));

    let empty_resp = mcp_server::handle_request_object(&json!({
        "jsonrpc": "2.0",
        "id": 11,
        "method": "tools/call",
        "params": {"name": "cu_act", "arguments": {"actions": []}}
    }))
    .unwrap();
    assert_eq!(empty_resp["result"]["isError"], true);

    let too_many: Vec<_> = (0..21).map(|_| json!({"type": "wait", "ms": 1})).collect();
    let limit_resp = mcp_server::handle_request_object(&json!({
        "jsonrpc": "2.0",
        "id": 12,
        "method": "tools/call",
        "params": {"name": "cu_act", "arguments": {"actions": too_many}}
    }))
    .unwrap();
    assert_eq!(limit_resp["result"]["isError"], true);
    assert!(limit_resp["result"]["content"][0]["text"]
        .as_str()
        .unwrap()
        .contains("20"));

    let hk = input_engine::parse_hotkey("Command+Shift+P").unwrap();
    assert!(hk.cmd && hk.shift);
    let hk2 = input_engine::parse_hotkey("Ctrl+Alt+Delete").unwrap();
    assert!(hk2.ctrl && hk2.alt);
    assert!(input_engine::parse_hotkey("ctrl+nonexistent_key").is_none());
}

#[test]
fn slice_5_safety_guard() {
    let hotkey_resp = mcp_server::handle_request_object(&json!({
        "jsonrpc": "2.0",
        "id": 20,
        "method": "tools/call",
        "params": {
            "name": "cu_act",
            "arguments": {"type": "key", "key": "Option+Cmd+Esc"}
        }
    }))
    .unwrap();
    assert_eq!(hotkey_resp["result"]["isError"], true);
    let msg = hotkey_resp["result"]["content"][0]["text"].as_str().unwrap();
    assert!(msg.contains("Blocked dangerous hotkey"));

    assert!(!safety_guard::check_action("click", Some("1Password.exe"), None, false, None, false).allowed);
    assert!(!safety_guard::check_action("type", Some("KeePassXC.exe"), None, false, None, false).allowed);
    assert!(!safety_guard::check_action("click", Some("CredentialUIBroker.exe"), None, false, None, false).allowed);
    assert!(!safety_guard::check_action("type", Some("notepad.exe"), Some("AXSecureTextField"), true, None, false).allowed);
    assert!(!safety_guard::check_action("key", Some("notepad.exe"), None, false, Some("Alt+F4"), false).allowed);
    assert!(!safety_guard::check_action("key", Some("explorer.exe"), None, false, Some("Win+L"), false).allowed);
    assert!(safety_guard::check_action("key", Some("notepad.exe"), None, false, Some("Alt+F4"), true).allowed);
    assert!(safety_guard::check_action("click", Some("notepad.exe"), None, false, None, false).allowed);
}

#[test]
fn slice_a1_and_b1_ocr_zones_and_cjk_cleanup() {
    let win = Rect::new(100.0, 50.0, 1000.0, 800.0);
    let top = ocr_engine::crop_logical_rect(win, "top");
    approx(top.height, 160.0, "top height");

    let bottom = ocr_engine::crop_logical_rect(win, "bottom");
    approx(bottom.min_y(), 690.0, "bottom minY");
    approx(bottom.height, 160.0, "bottom height");

    let left = ocr_engine::crop_logical_rect(win, "left");
    approx(left.width, 280.0, "left width");

    let right = ocr_engine::crop_logical_rect(win, "right");
    approx(right.min_x(), 820.0, "right minX");

    assert_eq!(
        ocr_engine::effective_mode(true, &["zh-Hans".to_string(), "en-US".to_string()]),
        OCRSpeedMode::Accurate
    );
    assert_eq!(
        ocr_engine::effective_mode(true, &["en-US".to_string()]),
        OCRSpeedMode::Fast
    );
    assert_eq!(
        ocr_engine::clean_cjk_ocr_spaces("搜 索 音 乐"),
        "搜索音乐"
    );
    assert_eq!(
        ocr_engine::clean_cjk_ocr_spaces("Hello World 音 乐"),
        "Hello World 音乐"
    );
}

#[test]
fn slice_a2_and_a3_auto_ocr_and_focus_lifecycle() {
    let ocr = StoredOCRElement {
        element_ref: "@t1".to_string(),
        text: "搜索音乐".to_string(),
        frame: Rect::new(500.0, 80.0, 60.0, 20.0),
        confidence: 0.95,
        app_name: "QQMusic".to_string(),
        bundle_id: "QQMusic.exe".to_string(),
        pid: 1234,
        window_id: 174,
        window_frame: None,
    };
    assert_eq!(ocr.app_name, "QQMusic");
    assert!(uia_engine::should_auto_fallback_to_ocr(2, None, true));
    assert!(!uia_engine::should_auto_fallback_to_ocr(10, None, true));
    assert!(uia_engine::should_auto_fallback_to_ocr(0, Some("搜索"), true));
    assert!(!uia_engine::should_auto_fallback_to_ocr(1, Some("搜索"), true));

    let batch = vec![
        ActionStep::from_value(&json!({"type": "click", "ref": "@t1"})),
        ActionStep::from_value(&json!({"type": "wait", "ms": 150})),
        ActionStep::from_value(&json!({"type": "type", "text": "周杰伦", "submit": true})),
        ActionStep::from_value(&json!({"type": "wait", "ms": 1500})),
    ];
    let plan = input_engine::plan_focus_lifecycle(&batch, true, true);
    assert!(plan.needs_focus_restore);
    assert!(plan.needs_cursor_restore);
    assert!(plan.restore_before_step_indices.contains(&3));
    assert!(!plan.restore_before_step_indices.contains(&1));

    // Transient UI protection across right_click + wait
    let right_click_batch = vec![
        ActionStep::from_value(&json!({"type": "right_click", "image_x": 120, "image_y": 240})),
        ActionStep::from_value(&json!({"type": "wait", "ms": 400})),
        ActionStep::from_value(&json!({"type": "click", "image_x": 150, "image_y": 280})),
        ActionStep::from_value(&json!({"type": "wait", "ms": 1500})),
    ];
    let rc_plan = input_engine::plan_focus_lifecycle(&right_click_batch, true, true);
    assert!(rc_plan.needs_focus_restore);
    assert!(!rc_plan.restore_before_step_indices.contains(&1));
    assert!(rc_plan.restore_before_step_indices.contains(&3));
}

#[test]
fn slice_a4_and_b3_window_selection_and_observe_after() {
    let candidates = vec![
        WindowCandidate {
            window_id: 101,
            pid: 500,
            app_name: "QQMusic".to_string(),
            bundle_id: "QQMusic.exe".to_string(),
            title: "Mini".to_string(),
            frame: Rect::new(0.0, 0.0, 40.0, 40.0),
            layer: 0,
            is_on_screen: true,
        },
        WindowCandidate {
            window_id: 102,
            pid: 500,
            app_name: "QQMusic".to_string(),
            bundle_id: "QQMusic.exe".to_string(),
            title: "QQ音乐".to_string(),
            frame: Rect::new(100.0, 50.0, 1400.0, 900.0),
            layer: 0,
            is_on_screen: false,
        },
    ];
    let by_app = screen_engine::select_best_window(&candidates, Some("qqmusic.exe"), None);
    assert_eq!(by_app.map(|w| w.window_id), Some(102));
    assert!(!screen_engine::should_fallback_to_display(Some("QQMusic"), None));
    assert!(screen_engine::should_fallback_to_display(None, None));
    assert!(screen_engine::should_draw_grid(None, true, 0));
    assert!(!screen_engine::should_draw_grid(None, true, 5));

    assert!(input_engine::parse_observe_after(None).unwrap().is_none());
    let spec = input_engine::parse_observe_after(Some(&json!({"mode": "ocr", "zone": "bottom"})))
        .unwrap()
        .unwrap();
    assert_eq!(spec.mode, "ocr");
    assert_eq!(spec.zone, "bottom");
    assert!(input_engine::parse_observe_after(Some(&json!({"mode": "invalid"}))).is_err());
}

#[test]
fn slice_background_mode_and_candidate_selection() {
    let _guard = ENV_LOCK.lock().unwrap();
    let prev = std::env::var("AG_CU_INPUT_MODE").ok();

    std::env::remove_var("AG_CU_INPUT_MODE");
    assert_eq!(window_engine::resolved_input_mode(None), InputMode::Auto);
    assert_eq!(
        window_engine::resolved_input_mode(Some("background")),
        InputMode::Background
    );
    assert_eq!(
        window_engine::resolved_input_mode(Some("strict")),
        InputMode::Background
    );

    std::env::set_var("AG_CU_INPUT_MODE", "background");
    for t in ["focus_app", "drag", "double_click", "right_click", "scroll", "move"] {
        let res = mcp_server::dispatch_tool("cu_act", &json!({"type": t, "confirmed": true}));
        assert_eq!(res["isError"], true);
        let msg = res["content"][0]["text"].as_str().unwrap();
        assert!(msg.contains("foreground interaction"));
    }

    let paste_res = mcp_server::dispatch_tool(
        "cu_act",
        &json!({"type": "type", "text": "test", "method": "paste"}),
    );
    assert_eq!(paste_res["isError"], true);
    assert!(paste_res["content"][0]["text"]
        .as_str()
        .unwrap()
        .contains("clipboard"));

    let win_focus = mcp_server::dispatch_tool(
        "cu_window",
        &json!({"action": "focus", "confirmed": true}),
    );
    assert_eq!(win_focus["isError"], true);
    assert!(win_focus["content"][0]["text"]
        .as_str()
        .unwrap()
        .contains("interrupt"));

    if let Some(v) = prev {
        std::env::set_var("AG_CU_INPUT_MODE", v);
    } else {
        std::env::remove_var("AG_CU_INPUT_MODE");
    }

    let main = ExactAppCandidate {
        pid: 6007,
        bundle_id: "WeChat.exe".to_string(),
        localized_name: "WeChat".to_string(),
        bundle_basename: "WeChat".to_string(),
        is_regular: true,
        has_visible_window: true,
    };
    let helper = ExactAppCandidate {
        pid: 6008,
        bundle_id: "WeChatHelper.exe".to_string(),
        localized_name: "WeChat".to_string(),
        bundle_basename: "WeChatHelper".to_string(),
        is_regular: false,
        has_visible_window: false,
    };
    assert_eq!(
        window_engine::select_exact_app_candidate("WeChat", &[main, helper]).map(|c| c.pid),
        Some(6007)
    );
    assert_eq!(
        window_engine::max_window_index_match(
            &[
                WindowMatchCandidate {
                    index: 0,
                    title: "Widget".to_string(),
                    frame: Some(Rect::new(0.0, 0.0, 100.0, 100.0)),
                },
                WindowMatchCandidate {
                    index: 1,
                    title: "Main".to_string(),
                    frame: Some(Rect::new(36.0, 39.5, 1440.0, 895.5)),
                },
            ],
            Rect::new(36.0, 38.0, 1440.0, 897.0),
            "Main",
            true
        ),
        Some(1)
    );
}

#[test]
fn slice_user_activity_guard_and_virtual_cursor() {
    assert_eq!(
        user_activity_guard::classify_hook_event(true, false, 0, user_activity_guard::SYNTHETIC_EVENT_TAG, true),
        HookEventDisposition::PassSynthetic
    );
    assert_eq!(
        user_activity_guard::classify_hook_event(false, true, 0x1B, 0, false),
        HookEventDisposition::AbortByEscape
    );
    assert_eq!(
        user_activity_guard::classify_hook_event(true, false, 0, 0, true),
        HookEventDisposition::SuppressHumanPointer
    );
    assert_eq!(
        user_activity_guard::classify_hook_event(true, false, 0, 0, false),
        HookEventDisposition::RecordHumanActivity
    );

    let mut samples = vec![0.1, 0.2, 0.45].into_iter();
    let d = user_activity_guard::wait_for_user_idle(
        350,
        5000,
        50,
        || samples.next().unwrap_or(1.0),
        || false,
        |_| {},
    );
    assert_eq!(d, UserYieldDecision::Ready);

    let d_abort = user_activity_guard::wait_for_user_idle(
        350,
        5000,
        50,
        || 0.05,
        || true,
        |_| {},
    );
    assert_eq!(d_abort, UserYieldDecision::AbortedByUser);

    let d_busy = user_activity_guard::wait_for_user_idle(
        350,
        150,
        50,
        || 0.05,
        || false,
        |_| {},
    );
    assert_eq!(d_busy, UserYieldDecision::UserBusy { waited_ms: 150 });

    assert_eq!(virtual_cursor::resolve_idle_timeout_ms(None), 25_000);
    assert_eq!(virtual_cursor::resolve_idle_timeout_ms(Some("0")), 0);
    assert_eq!(virtual_cursor::resolve_idle_timeout_ms(Some("forever")), 0);
    assert_eq!(virtual_cursor::glide_duration(None, Point::new(100.0, 100.0)), 0.0);
    let d_glide = virtual_cursor::glide_duration(Some(Point::ZERO), Point::new(400.0, 300.0));
    assert!(d_glide >= 0.16 && d_glide <= 0.36);

    let pill = virtual_cursor::status_pill_frame(Rect::new(0.0, 0.0, 1440.0, 900.0), 220.0, 32.0);
    approx(pill.x, 610.0, "status pill centered x");
    approx(pill.y, 14.0, "status pill top y");
}

#[test]
fn slice_overlay_rendering_jpeg_and_winrt_ocr_languages() {
    use crate::element_store::StoredUIAElement;
    use crate::screen_engine::RgbaImage;

    let img = RgbaImage {
        width: 640,
        height: 480,
        data: vec![240u8; 640 * 480 * 4],
    };
    let elements = vec![StoredUIAElement {
        element_ref: "@e1".to_string(),
        hwnd: 1,
        runtime_id: vec![],
        role: "button".to_string(),
        raw_role: "AXButton".to_string(),
        title: "Save".to_string(),
        frame: Rect::new(100.0, 80.0, 120.0, 40.0),
        app_name: "Test".to_string(),
        bundle_id: "test.exe".to_string(),
        pid: 42,
        is_password: false,
    }];
    let rendered = screen_engine::render_overlays(
        &img,
        Rect::new(0.0, 0.0, 1280.0, 960.0),
        &elements,
        true,
        true,
        100,
    )
    .expect("overlay render must succeed");
    assert_eq!(rendered.width, 640);
    assert_eq!(rendered.height, 480);

    let jpeg = screen_engine::encode_jpeg(&rendered, 72).expect("JPEG encode must succeed");
    assert!(jpeg.len() > 1000);
    assert_eq!(jpeg[0], 0xFF);
    assert_eq!(jpeg[1], 0xD8);

    // Ensure WinRT OcrEngine::AvailableRecognizerLanguages executes without crashing
    let _langs = ocr_engine::available_language_tags();
}
