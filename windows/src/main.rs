#![recursion_limit = "256"]
#![allow(dead_code)]

mod background_input;
mod clipboard;
mod element_store;
mod error;
mod geometry;
mod input_engine;
mod mcp_server;
mod ocr_engine;
mod safety_guard;
mod screen_engine;
mod tool_schemas;
mod uia_engine;
mod user_activity_guard;
mod virtual_cursor;
mod window_engine;

#[cfg(test)]
mod tests;

use std::thread;
use std::time::Duration;

use windows::Win32::UI::HiDpi::{
    SetProcessDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2,
};

use geometry::Point;

fn main() {
    // Must be called before creating any window or querying monitor/window metrics.
    unsafe {
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    }

    let args: Vec<String> = std::env::args().collect();

    if args.iter().any(|a| a == "--version") {
        println!("ag-cu-mcp {}", mcp_server::SERVER_VERSION);
        return;
    }

    if args.iter().any(|a| a == "--self-test") {
        println!("=== ag-cu-mcp self-test ===");
        println!("{}", mcp_server::build_status_report(true));
        return;
    }

    if args.iter().any(|a| a == "--demo-overlay") {
        virtual_cursor::set_runtime_ui_active(true);
        let displays = window_engine::all_displays_summary();
        let center = displays
            .first()
            .map(|d| d.bounds.center())
            .unwrap_or_else(|| Point::new(600.0, 400.0));
        let points = [
            Point::new(center.x - 140.0, center.y - 60.0),
            Point::new(center.x + 140.0, center.y - 60.0),
            Point::new(center.x + 120.0, center.y + 90.0),
            Point::new(center.x - 80.0, center.y + 70.0),
        ];
        for (idx, pt) in points.into_iter().enumerate() {
            virtual_cursor::show_status("✦ AI 虚拟鼠标演示 · 常驻平滑滑行", Some(pt));
            virtual_cursor::pulse_cursor(pt, if idx == 2 { "right_click" } else { "click" });
            thread::sleep(Duration::from_millis(620));
        }
        thread::sleep(Duration::from_millis(700));
        virtual_cursor::dismiss_all();
        thread::sleep(Duration::from_millis(350));
        println!("DEMO_OVERLAY_OK");
        return;
    }

    virtual_cursor::set_runtime_ui_active(true);
    mcp_server::run();
}
