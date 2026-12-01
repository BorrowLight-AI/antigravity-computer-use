use std::io::{self, BufRead, Write};

use base64::Engine;
use serde_json::{json, Value};

use crate::clipboard;
use crate::error::EngineError;
use crate::geometry::Rect;
use crate::input_engine;
use crate::ocr_engine;
use crate::screen_engine::{self, ScreenshotResult};
use crate::tool_schemas;
use crate::uia_engine;
use crate::user_activity_guard;
use crate::virtual_cursor;
use crate::window_engine;

pub const SERVER_VERSION: &str = "0.1.0";
const SUPPORTED_PROTOCOLS: &[&str] = &["2025-03-26", "2024-11-05"];

pub fn run() {
    let stdin = io::stdin();
    let stdout = io::stdout();
    let mut out = io::BufWriter::new(stdout.lock());

    for line_res in stdin.lock().lines() {
        let Ok(line) = line_res else { break };
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }

        let parsed: Result<Value, _> = serde_json::from_str(trimmed);
        let Ok(req) = parsed else {
            let err_obj = json!({
                "jsonrpc": "2.0",
                "id": Value::Null,
                "error": {"code": -32700, "message": "Parse error"}
            });
            let _ = writeln!(out, "{err_obj}");
            let _ = out.flush();
            continue;
        };

        if let Some(resp) = handle_request_object(&req) {
            let _ = writeln!(out, "{resp}");
            let _ = out.flush();
        }
    }
}

pub fn handle_request_object(req: &Value) -> Option<Value> {
    let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
    let id = req.get("id")?;
    if id.is_null() {
        // Notifications or null-id requests without response expectation? Wait: JSON-RPC notifications omit `id`.
    }
    let params = req.get("params").cloned().unwrap_or_else(|| json!({}));

    match method {
        "initialize" => {
            let client_proto = params.get("protocolVersion").and_then(|v| v.as_str());
            let chosen = match client_proto {
                Some(p) if SUPPORTED_PROTOCOLS.contains(&p) => p,
                _ => "2025-03-26",
            };
            Some(json!({
                "jsonrpc": "2.0",
                "id": id,
                "result": {
                    "protocolVersion": chosen,
                    "capabilities": {
                        "tools": {}
                    },
                    "serverInfo": {
                        "name": "computer-use",
                        "version": SERVER_VERSION
                    }
                }
            }))
        }
        "ping" => Some(json!({
            "jsonrpc": "2.0",
            "id": id,
            "result": {}
        })),
        "tools/list" => Some(json!({
            "jsonrpc": "2.0",
            "id": id,
            "result": {
                "tools": tool_schemas::all_tools()
            }
        })),
        "tools/call" => {
            let tool_name = params.get("name").and_then(|v| v.as_str()).unwrap_or("");
            let args = params.get("arguments").cloned().unwrap_or_else(|| json!({}));
            let payload = dispatch_tool(tool_name, &args);
            Some(json!({
                "jsonrpc": "2.0",
                "id": id,
                "result": payload
            }))
        }
        _ => Some(json!({
            "jsonrpc": "2.0",
            "id": id,
            "error": {
                "code": -32601,
                "message": format!("Method not found: {method}")
            }
        })),
    }
}

pub fn dispatch_tool(name: &str, args: &Value) -> Value {
    match name {
        "cu_status" => {
            let include_windows = args
                .get("include_windows")
                .and_then(|v| v.as_bool())
                .unwrap_or(true);
            text_result(&build_status_report(include_windows), false)
        }

        "cu_ui_tree" => {
            virtual_cursor::touch_activity();
            let app = args.get("app").and_then(|v| v.as_str());
            let window_id = args.get("window_id").and_then(as_u64);
            let query = args.get("query").and_then(|v| v.as_str());
            let interactive_only = args
                .get("interactive_only")
                .and_then(|v| v.as_bool())
                .unwrap_or(true);
            let max_depth = args
                .get("max_depth")
                .and_then(as_usize)
                .unwrap_or(24)
                .clamp(1, 40);
            let max_elements = args
                .get("max_elements")
                .and_then(as_usize)
                .unwrap_or(80)
                .clamp(1, 300);
            let include_text = args
                .get("include_text")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let auto_ocr = args
                .get("auto_ocr")
                .and_then(|v| v.as_bool())
                .unwrap_or(true);
            let ocr_zone = args
                .get("ocr_zone")
                .and_then(|v| v.as_str())
                .unwrap_or("full");

            from_engine_result(uia_engine::inspect_tree(
                app,
                window_id,
                query,
                interactive_only,
                max_depth,
                max_elements,
                include_text,
                auto_ocr,
                ocr_zone,
            ))
        }

        "cu_find_text" => {
            virtual_cursor::touch_activity();
            let query = args.get("query").and_then(|v| v.as_str());
            let app = args.get("app").and_then(|v| v.as_str());
            let exact = args.get("exact").and_then(|v| v.as_bool()).unwrap_or(false);
            let languages: Option<Vec<String>> = args
                .get("languages")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|x| x.as_str().map(|s| s.to_string()))
                        .collect()
                });
            let zone = args.get("zone").and_then(|v| v.as_str()).unwrap_or("full");
            let fast = args.get("fast").and_then(|v| v.as_bool()).unwrap_or(false);

            from_engine_result(ocr_engine::find_text(
                query,
                app,
                exact,
                languages.as_deref(),
                zone,
                fast,
            ))
        }

        "cu_screenshot" => {
            virtual_cursor::touch_activity();
            let target = args
                .get("target")
                .and_then(|v| v.as_str())
                .unwrap_or("window");
            let app = args.get("app").and_then(|v| v.as_str());
            let window_id = args.get("window_id").and_then(as_u64);
            let region = parse_region(args.get("region"));
            let max_dim = args.get("max_dim").and_then(as_i32).unwrap_or(1280);
            let quality = args.get("quality").and_then(as_f64).unwrap_or(0.72);
            let annotate = args
                .get("annotate")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let grid = args.get("grid").and_then(|v| v.as_bool());
            let skip_if_unchanged = args
                .get("skip_if_unchanged")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);

            match screen_engine::capture_screenshot(
                target,
                app,
                window_id,
                region,
                max_dim,
                quality,
                annotate,
                skip_if_unchanged,
                grid,
            ) {
                Ok(shot) => screenshot_mcp_result(&shot, "", false),
                Err(err) => text_result(&err.to_string(), true),
            }
        }

        "cu_act" => {
            virtual_cursor::touch_activity();
            let observe_spec = match input_engine::parse_observe_after(args.get("observe_after")) {
                Ok(spec) => spec,
                Err(err) => return text_result(&err.to_string(), true),
            };

            let action_text = match input_engine::execute_batch(args) {
                Ok(txt) => txt,
                Err(err) => return text_result(&err.to_string(), true),
            };

            let Some(spec) = observe_spec else {
                return text_result(&action_text, false);
            };

            let inferred = input_engine::infer_target_app_query(args);
            let target_app = spec.app.as_deref().or(inferred.as_deref());

            match spec.mode.as_str() {
                "ocr" => match ocr_engine::find_text(
                    spec.query.as_deref(),
                    target_app,
                    false,
                    None,
                    &spec.zone,
                    spec.fast,
                ) {
                    Ok(ocr_out) => text_result(
                        &format!("{action_text}\n--- observe_after (ocr) ---\n{ocr_out}"),
                        false,
                    ),
                    Err(err) => text_result(
                        &format!("{action_text}\n--- observe_after (ocr) FAILED ---\n{err}"),
                        true,
                    ),
                },
                "ui_tree" => match uia_engine::inspect_tree(
                    target_app,
                    None,
                    spec.query.as_deref(),
                    true,
                    24,
                    80,
                    false,
                    true,
                    &spec.zone,
                ) {
                    Ok(tree_out) => text_result(
                        &format!("{action_text}\n--- observe_after (ui_tree) ---\n{tree_out}"),
                        false,
                    ),
                    Err(err) => text_result(
                        &format!("{action_text}\n--- observe_after (ui_tree) FAILED ---\n{err}"),
                        true,
                    ),
                },
                "screenshot" => match screen_engine::capture_screenshot(
                    "window",
                    target_app,
                    None,
                    None,
                    1280,
                    0.72,
                    spec.annotate,
                    false,
                    spec.grid,
                ) {
                    Ok(shot) => screenshot_mcp_result(
                        &shot,
                        &format!("{action_text}\n--- observe_after (screenshot) ---\n"),
                        true,
                    ),
                    Err(err) => text_result(
                        &format!("{action_text}\n--- observe_after (screenshot) FAILED ---\n{err}"),
                        true,
                    ),
                },
                _ => text_result(&action_text, false),
            }
        }

        "cu_read_element" => {
            virtual_cursor::touch_activity();
            let element_ref = args.get("ref").and_then(|v| v.as_str());
            let app = args.get("app").and_then(|v| v.as_str());
            let max_chars = args
                .get("max_chars")
                .and_then(as_usize)
                .unwrap_or(4000)
                .clamp(100, 50_000);
            from_engine_result(uia_engine::read_element_details(element_ref, app, max_chars))
        }

        "cu_clipboard" => {
            let action = args
                .get("action")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim()
                .to_ascii_lowercase();
            if action == "read" {
                let max_chars = args
                    .get("max_chars")
                    .and_then(as_usize)
                    .unwrap_or(8000)
                    .clamp(100, 50_000);
                match clipboard::read_text() {
                    Ok(text) => {
                        let count = text.chars().count();
                        let clipped = if count > max_chars {
                            let prefix: String = text.chars().take(max_chars).collect();
                            format!("{prefix}...[truncated]")
                        } else {
                            text
                        };
                        text_result(&format!("clipboard chars={count}\n{clipped}"), false)
                    }
                    Err(err) => text_result(&err.to_string(), true),
                }
            } else if action == "write" {
                let Some(text) = args.get("text").and_then(|v| v.as_str()) else {
                    return text_result("clipboard write requires 'text'.", true);
                };
                match clipboard::write_text(text) {
                    Ok(()) => text_result(
                        &format!("clipboard updated chars={}", text.chars().count()),
                        false,
                    ),
                    Err(err) => text_result(&err.to_string(), true),
                }
            } else {
                text_result(
                    &format!("Unsupported clipboard action '{action}'. Use read or write."),
                    true,
                )
            }
        }

        "cu_window" => {
            let action = args.get("action").and_then(|v| v.as_str()).unwrap_or("");
            let app = args.get("app").and_then(|v| v.as_str());
            let window_id = args.get("window_id").and_then(as_u64);
            let x = args.get("x").and_then(as_f64);
            let y = args.get("y").and_then(as_f64);
            let width = args.get("width").and_then(as_f64);
            let height = args.get("height").and_then(as_f64);
            let confirmed = args
                .get("confirmed")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            from_engine_result(window_engine::perform_window_action(
                action, app, window_id, x, y, width, height, confirmed,
            ))
        }

        _ => text_result(&format!("Unknown tool '{name}'."), true),
    }
}

pub fn build_status_report(include_windows: bool) -> String {
    let ax_ok = window_engine::has_accessibility_permission();
    let scr_ok = window_engine::has_screen_recording_permission();
    let elevated = window_engine::is_current_process_elevated();
    let displays = window_engine::all_displays_summary();
    let front = window_engine::frontmost_app();

    let mut lines = vec![
        format!(
            "input_mode: {} user_yield={} overlay={}",
            window_engine::input_mode().as_str(),
            user_activity_guard::is_enabled(),
            virtual_cursor::is_enabled()
        ),
        format!("permissions: accessibility={ax_ok} screen_recording={scr_ok} elevated={elevated}"),
    ];

    let display_str = displays
        .iter()
        .map(|d| {
            format!(
                "display#{}={}x{}@{:.1}x origin=({},{})",
                d.id,
                d.bounds.width.round() as i64,
                d.bounds.height.round() as i64,
                d.scale,
                d.bounds.min_x().round() as i64,
                d.bounds.min_y().round() as i64
            )
        })
        .collect::<Vec<_>>()
        .join("; ");
    lines.push(format!("displays: {display_str}"));

    if let Some(f) = front {
        lines.push(format!(
            "frontmost: \"{}\" bundle={} pid={}",
            f.name, f.bundle_id, f.pid
        ));
    } else {
        lines.push("frontmost: none".to_string());
    }

    if include_windows {
        let windows = window_engine::visible_windows();
        lines.push(format!("visible_windows ({}):", windows.len()));
        for win in windows.iter().take(25) {
            let title_part = if win.title.is_empty() {
                String::new()
            } else {
                let prefix: String = win.title.chars().take(40).collect();
                format!(" \"{prefix}\"")
            };
            lines.push(format!(
                "  #{} [{}]{} ({},{} {}x{})",
                win.window_id,
                win.app_name,
                title_part,
                win.frame.min_x().round() as i64,
                win.frame.min_y().round() as i64,
                win.frame.width.round() as i64,
                win.frame.height.round() as i64
            ));
        }
    }
    lines.join("\n")
}

fn from_engine_result(res: Result<String, EngineError>) -> Value {
    match res {
        Ok(text) => text_result(&text, false),
        Err(err) => text_result(&err.to_string(), true),
    }
}

fn screenshot_mcp_result(shot: &ScreenshotResult, prefix_text: &str, ignore_unchanged: bool) -> Value {
    let kb = (shot.jpeg_data.len() as f64) / 1024.0;
    let grid_tag = if shot.grid_drawn { " grid=100px" } else { "" };
    let hash_prefix: String = shot.hash.chars().take(12).collect();
    let meta = format!(
        "{prefix_text}{} image={}x{} logical=({},{},{},{}) size_kb={kb:.1}{grid_tag} hash={hash_prefix} elapsed_ms={}",
        shot.description,
        shot.image_width,
        shot.image_height,
        shot.logical_frame.min_x().round() as i64,
        shot.logical_frame.min_y().round() as i64,
        shot.logical_frame.width.round() as i64,
        shot.logical_frame.height.round() as i64,
        shot.elapsed_ms
    );
    if !ignore_unchanged && shot.unchanged {
        return text_result(
            &format!("{meta}\n(unchanged since last screenshot; image payload skipped)"),
            false,
        );
    }
    let b64 = base64::engine::general_purpose::STANDARD.encode(&shot.jpeg_data);
    json!({
        "content": [
            {"type": "text", "text": meta},
            {"type": "image", "data": b64, "mimeType": "image/jpeg"}
        ],
        "isError": false
    })
}

fn text_result(text: &str, is_error: bool) -> Value {
    json!({
        "content": [
            {"type": "text", "text": text}
        ],
        "isError": is_error
    })
}

fn parse_region(val: Option<&Value>) -> Option<Rect> {
    let obj = val?.as_object()?;
    let x = obj.get("x").and_then(as_f64)?;
    let y = obj.get("y").and_then(as_f64)?;
    let w = obj.get("width").and_then(as_f64)?;
    let h = obj.get("height").and_then(as_f64)?;
    Some(Rect::new(x, y, w, h))
}

fn as_f64(v: &Value) -> Option<f64> {
    v.as_f64().or_else(|| v.as_i64().map(|i| i as f64))
}

fn as_i32(v: &Value) -> Option<i32> {
    v.as_i64()
        .map(|i| i as i32)
        .or_else(|| v.as_f64().map(|f| f as i32))
}

fn as_u64(v: &Value) -> Option<u64> {
    v.as_u64()
        .or_else(|| v.as_i64().filter(|i| *i >= 0).map(|i| i as u64))
        .or_else(|| v.as_f64().filter(|f| *f >= 0.0).map(|f| f as u64))
}

fn as_usize(v: &Value) -> Option<usize> {
    as_u64(v).map(|u| u as usize)
}
