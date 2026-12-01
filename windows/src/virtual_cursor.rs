use std::ffi::c_void;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, LazyLock, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use ab_glyph::{Font, FontArc, PxScale, ScaleFont};
use tiny_skia::{
    Color, FillRule, GradientStop, LinearGradient, Paint, PathBuilder, Pixmap, Point as SkPoint,
    SpreadMode, Stroke, Transform,
};
use windows::core::w;
use windows::Win32::Foundation::{COLORREF, HINSTANCE, HWND, LPARAM, LRESULT, POINT, SIZE, WPARAM};
use windows::Win32::Graphics::Gdi::{
    CreateCompatibleDC, CreateDIBSection, DeleteDC, DeleteObject, SelectObject, AC_SRC_ALPHA,
    AC_SRC_OVER, BITMAPINFO, BITMAPINFOHEADER, BI_RGB, BLENDFUNCTION, DIB_RGB_COLORS,
};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, DispatchMessageW, GetMessageW, KillTimer, PostMessageW,
    RegisterClassW, SetTimer, SetWindowDisplayAffinity, SetWindowPos, ShowWindow, TranslateMessage,
    UpdateLayeredWindow, HWND_TOPMOST, MSG, SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE, SW_HIDE,
    SW_SHOWNOACTIVATE, ULW_ALPHA, WINDOW_DISPLAY_AFFINITY, WM_APP, WM_TIMER, WNDCLASSW,
    WS_EX_LAYERED, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_EX_TRANSPARENT, WS_POPUP,
};

use crate::geometry::{Point, Rect};
use crate::window_engine;

pub const DEFAULT_IDLE_TIMEOUT_MS: u64 = 25_000;
const WM_OVERLAY_WAKE: u32 = WM_APP + 1;
const TIMER_ANIM: usize = 1;
const WDA_EXCLUDEFROMCAPTURE_FLAG: u32 = 0x0000_0011;

static RUNTIME_UI_ACTIVE: AtomicBool = AtomicBool::new(false);

pub fn set_runtime_ui_active(active: bool) {
    RUNTIME_UI_ACTIVE.store(active, Ordering::Release);
}

pub fn runtime_ui_active() -> bool {
    RUNTIME_UI_ACTIVE.load(Ordering::Acquire)
}

pub fn resolve_enabled(env_value: Option<&str>) -> bool {
    let Some(raw) = env_value.map(str::trim).filter(|s| !s.is_empty()) else {
        return true;
    };
    !matches!(
        raw.to_ascii_lowercase().as_str(),
        "0" | "false" | "off" | "no"
    )
}

pub fn is_enabled() -> bool {
    let val = std::env::var("AG_CU_OVERLAY").ok();
    resolve_enabled(val.as_deref())
}

pub fn resolve_idle_timeout_ms(env_value: Option<&str>) -> u64 {
    let Some(raw) = env_value.map(str::trim).filter(|s| !s.is_empty()) else {
        return DEFAULT_IDLE_TIMEOUT_MS;
    };
    let lower = raw.to_ascii_lowercase();
    if matches!(
        lower.as_str(),
        "0" | "forever" | "always" | "none" | "infinite"
    ) {
        return 0;
    }
    match raw.parse::<u64>() {
        Ok(v) if v > 0 => v.clamp(3_000, 300_000),
        _ => DEFAULT_IDLE_TIMEOUT_MS,
    }
}

pub fn idle_timeout_ms() -> u64 {
    let val = std::env::var("AG_CU_CURSOR_IDLE_MS").ok();
    resolve_idle_timeout_ms(val.as_deref())
}

pub fn glide_duration(from: Option<Point>, to: Point) -> f64 {
    let Some(origin) = from else {
        return 0.0;
    };
    let dx = to.x - origin.x;
    let dy = to.y - origin.y;
    let dist = dx.hypot(dy);
    if dist < 20.0 {
        0.12
    } else {
        (0.14 + dist / 3200.0).clamp(0.16, 0.36)
    }
}

pub fn status_pill_frame(visible_frame: Rect, width: f64, height: f64) -> Rect {
    Rect::new(
        visible_frame.min_x() + (visible_frame.width - width) * 0.5,
        visible_frame.min_y() + 14.0,
        width,
        height,
    )
}

enum OverlayCmd {
    ShowStatus { text: String, near: Option<Point> },
    HideStatus,
    PulseCursor { point: Point, kind: String },
    TouchActivity,
    DismissAll,
}

static OVERLAY_QUEUE: LazyLock<Mutex<Vec<OverlayCmd>>> = LazyLock::new(|| Mutex::new(Vec::new()));
static OVERLAY_HWND_TX: LazyLock<Mutex<Option<usize>>> = LazyLock::new(|| Mutex::new(None));
static OVERLAY_STARTED: AtomicBool = AtomicBool::new(false);

fn ensure_overlay_thread() {
    if OVERLAY_STARTED
        .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
        .is_ok()
    {
        let (tx, rx) = mpsc::channel::<usize>();
        let _ = thread::Builder::new()
            .name("ag-cu-overlay-ui".to_string())
            .spawn(move || run_overlay_ui_thread(tx));
        if let Ok(hwnd_val) = rx.recv_timeout(Duration::from_millis(500)) {
            if hwnd_val != 0 {
                *OVERLAY_HWND_TX.lock().unwrap() = Some(hwnd_val);
            }
        }
    }
}

fn push_cmd(cmd: OverlayCmd) {
    ensure_overlay_thread();
    {
        let mut q = OVERLAY_QUEUE.lock().unwrap();
        q.push(cmd);
    }
    if let Some(hwnd_val) = *OVERLAY_HWND_TX.lock().unwrap() {
        let hwnd = HWND(hwnd_val as *mut c_void);
        unsafe {
            let _ = PostMessageW(hwnd, WM_OVERLAY_WAKE, WPARAM(0), LPARAM(0));
        }
    }
}

pub fn show_status(text: &str, near: Option<Point>) {
    if !is_enabled() || !runtime_ui_active() {
        return;
    }
    push_cmd(OverlayCmd::ShowStatus {
        text: text.to_string(),
        near,
    });
}

pub fn hide_status() {
    if !runtime_ui_active() {
        return;
    }
    push_cmd(OverlayCmd::HideStatus);
}

pub fn touch_activity() {
    if !is_enabled() || !runtime_ui_active() {
        return;
    }
    push_cmd(OverlayCmd::TouchActivity);
}

pub fn dismiss_all() {
    if !runtime_ui_active() {
        return;
    }
    push_cmd(OverlayCmd::DismissAll);
}

pub fn pulse_cursor(pt: Point, kind: &str) {
    if !is_enabled() || !runtime_ui_active() {
        return;
    }
    push_cmd(OverlayCmd::PulseCursor {
        point: pt,
        kind: kind.to_string(),
    });
}

struct OverlayState {
    cursor_hwnd: HWND,
    status_hwnd: HWND,
    font: Option<FontArc>,

    cursor_visible: bool,
    cursor_pos: Point,
    cursor_from: Point,
    cursor_to: Point,
    glide_start: Option<Instant>,
    glide_dur_sec: f64,
    ripple_start: Option<Instant>,
    cursor_kind: String,
    cursor_alpha: f32,
    cursor_fade_at: Option<Instant>,
    cursor_fading_out: bool,

    status_visible: bool,
    status_text: String,
    status_near: Option<Point>,
    status_alpha: f32,
    status_fade_at: Option<Instant>,
    status_fading_out: bool,
    status_dirty: bool,
}

static UI_STATE_PTR: LazyLock<Mutex<usize>> = LazyLock::new(|| Mutex::new(0));

fn load_system_ui_font() -> Option<FontArc> {
    for path in [
        "C:\\Windows\\Fonts\\msyh.ttc",
        "C:\\Windows\\Fonts\\segoeui.ttf",
        "C:\\Windows\\Fonts\\arial.ttf",
    ] {
        if let Ok(bytes) = std::fs::read(path) {
            if let Ok(font) = FontArc::try_from_vec(bytes) {
                return Some(font);
            }
        }
    }
    None
}

unsafe extern "system" fn overlay_wnd_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    if msg == WM_OVERLAY_WAKE || msg == WM_TIMER {
        let ptr = *UI_STATE_PTR.lock().unwrap();
        if ptr != 0 {
            let state = &mut *(ptr as *mut OverlayState);
            if msg == WM_OVERLAY_WAKE {
                state.drain_commands();
            }
            state.tick_animation();
        }
        return LRESULT(0);
    }
    DefWindowProcW(hwnd, msg, wparam, lparam)
}

fn run_overlay_ui_thread(ready_tx: mpsc::Sender<usize>) {
    unsafe {
        let hinst: HINSTANCE = GetModuleHandleW(None).unwrap_or_default().into();
        let class_name = w!("AgCuVirtualOverlayClass");
        let wc = WNDCLASSW {
            lpfnWndProc: Some(overlay_wnd_proc),
            hInstance: hinst,
            lpszClassName: class_name,
            ..Default::default()
        };
        RegisterClassW(&wc);

        let ex_style = WS_EX_LAYERED
            | WS_EX_TRANSPARENT
            | WS_EX_TOPMOST
            | WS_EX_NOACTIVATE
            | WS_EX_TOOLWINDOW;

        let cursor_hwnd = CreateWindowExW(
            ex_style,
            class_name,
            w!("AgCuCursor"),
            WS_POPUP,
            0,
            0,
            116,
            116,
            None,
            None,
            hinst,
            None,
        )
        .unwrap_or_default();

        let status_hwnd = CreateWindowExW(
            ex_style,
            class_name,
            w!("AgCuStatus"),
            WS_POPUP,
            0,
            0,
            240,
            34,
            None,
            None,
            hinst,
            None,
        )
        .unwrap_or_default();

        if !cursor_hwnd.0.is_null() {
            let _ = SetWindowDisplayAffinity(
                cursor_hwnd,
                WINDOW_DISPLAY_AFFINITY(WDA_EXCLUDEFROMCAPTURE_FLAG),
            );
        }
        if !status_hwnd.0.is_null() {
            let _ = SetWindowDisplayAffinity(
                status_hwnd,
                WINDOW_DISPLAY_AFFINITY(WDA_EXCLUDEFROMCAPTURE_FLAG),
            );
        }

        let mut state = Box::new(OverlayState {
            cursor_hwnd,
            status_hwnd,
            font: load_system_ui_font(),
            cursor_visible: false,
            cursor_pos: Point::new(400.0, 400.0),
            cursor_from: Point::new(400.0, 400.0),
            cursor_to: Point::new(400.0, 400.0),
            glide_start: None,
            glide_dur_sec: 0.0,
            ripple_start: None,
            cursor_kind: "click".to_string(),
            cursor_alpha: 0.0,
            cursor_fade_at: None,
            cursor_fading_out: false,
            status_visible: false,
            status_text: String::new(),
            status_near: None,
            status_alpha: 0.0,
            status_fade_at: None,
            status_fading_out: false,
            status_dirty: false,
        });

        *UI_STATE_PTR.lock().unwrap() = (&mut *state as *mut OverlayState) as usize;
        let _ = ready_tx.send(cursor_hwnd.0 as usize);

        let mut msg = MSG::default();
        while GetMessageW(&mut msg, None, 0, 0).as_bool() {
            let _ = TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
        *UI_STATE_PTR.lock().unwrap() = 0;
    }
}

impl OverlayState {
    fn drain_commands(&mut self) {
        let cmds: Vec<OverlayCmd> = {
            let mut q = OVERLAY_QUEUE.lock().unwrap();
            std::mem::take(&mut *q)
        };
        if cmds.is_empty() {
            return;
        }
        let now = Instant::now();
        for cmd in cmds {
            match cmd {
                OverlayCmd::ShowStatus { text, near } => {
                    self.status_text = text;
                    self.status_near = near;
                    self.status_visible = true;
                    self.status_alpha = 1.0;
                    self.status_fade_at = None;
                    self.status_fading_out = false;
                    self.status_dirty = true;
                }
                OverlayCmd::HideStatus => {
                    if self.status_visible {
                        self.status_fade_at = Some(now + Duration::from_millis(1500));
                    }
                }
                OverlayCmd::PulseCursor { point, kind } => {
                    let origin = if self.cursor_visible {
                        Some(self.cursor_pos)
                    } else {
                        None
                    };
                    let dur = glide_duration(origin, point);
                    self.cursor_from = self.cursor_pos;
                    self.cursor_to = point;
                    self.glide_dur_sec = dur;
                    if dur <= 0.01 {
                        self.cursor_pos = point;
                        self.glide_start = None;
                    } else {
                        self.glide_start = Some(now);
                    }
                    self.ripple_start = Some(now);
                    self.cursor_kind = kind;
                    self.cursor_visible = true;
                    self.cursor_alpha = 1.0;
                    self.cursor_fading_out = false;
                    let idle = idle_timeout_ms();
                    self.cursor_fade_at = if idle > 0 {
                        Some(now + Duration::from_millis(idle))
                    } else {
                        None
                    };
                }
                OverlayCmd::TouchActivity => {
                    if self.cursor_visible {
                        let idle = idle_timeout_ms();
                        self.cursor_fade_at = if idle > 0 {
                            Some(now + Duration::from_millis(idle))
                        } else {
                            None
                        };
                        self.cursor_fading_out = false;
                        self.cursor_alpha = 1.0;
                    }
                }
                OverlayCmd::DismissAll => {
                    self.status_visible = false;
                    self.status_alpha = 0.0;
                    self.status_fade_at = None;
                    self.cursor_visible = false;
                    self.cursor_alpha = 0.0;
                    self.cursor_fade_at = None;
                    unsafe {
                        if !self.status_hwnd.0.is_null() {
                            let _ = ShowWindow(self.status_hwnd, SW_HIDE);
                        }
                        if !self.cursor_hwnd.0.is_null() {
                            let _ = ShowWindow(self.cursor_hwnd, SW_HIDE);
                        }
                    }
                }
            }
        }
        unsafe {
            let _ = SetTimer(self.cursor_hwnd, TIMER_ANIM, 16, None);
        }
    }

    fn tick_animation(&mut self) {
        let now = Instant::now();
        let mut keep_timer = false;

        // Cursor position & ripple
        if self.cursor_visible {
            if let Some(gs) = self.glide_start {
                let elapsed = now.duration_since(gs).as_secs_f64();
                let t = (elapsed / self.glide_dur_sec.max(0.01)).clamp(0.0, 1.0);
                // Cubic ease-out
                let ease = 1.0 - (1.0 - t).powi(3);
                self.cursor_pos = Point::new(
                    self.cursor_from.x + (self.cursor_to.x - self.cursor_from.x) * ease,
                    self.cursor_from.y + (self.cursor_to.y - self.cursor_from.y) * ease,
                );
                if t >= 1.0 {
                    self.glide_start = None;
                } else {
                    keep_timer = true;
                }
            }

            let ripple_progress = if let Some(rs) = self.ripple_start {
                let elapsed = now.duration_since(rs).as_secs_f32();
                if elapsed < 0.44 {
                    keep_timer = true;
                    Some(elapsed / 0.44)
                } else {
                    self.ripple_start = None;
                    None
                }
            } else {
                None
            };

            if let Some(fade_at) = self.cursor_fade_at {
                if now >= fade_at {
                    self.cursor_fading_out = true;
                    self.cursor_fade_at = None;
                } else {
                    keep_timer = true;
                }
            }
            if self.cursor_fading_out {
                self.cursor_alpha = (self.cursor_alpha - 0.08).max(0.0);
                if self.cursor_alpha <= 0.01 {
                    self.cursor_visible = false;
                    self.cursor_fading_out = false;
                    unsafe {
                        let _ = ShowWindow(self.cursor_hwnd, SW_HIDE);
                    }
                } else {
                    keep_timer = true;
                }
            }

            if self.cursor_visible {
                self.render_cursor_window(ripple_progress);
            }
        }

        // Status pill
        if self.status_visible {
            if let Some(fade_at) = self.status_fade_at {
                if now >= fade_at {
                    self.status_fading_out = true;
                    self.status_fade_at = None;
                } else {
                    keep_timer = true;
                }
            }
            if self.status_fading_out {
                self.status_alpha = (self.status_alpha - 0.08).max(0.0);
                self.status_dirty = true;
                if self.status_alpha <= 0.01 {
                    self.status_visible = false;
                    self.status_fading_out = false;
                    unsafe {
                        let _ = ShowWindow(self.status_hwnd, SW_HIDE);
                    }
                } else {
                    keep_timer = true;
                }
            }
            if self.status_visible && self.status_dirty {
                self.status_dirty = false;
                self.render_status_window();
            }
        }

        if !keep_timer {
            unsafe {
                let _ = KillTimer(self.cursor_hwnd, TIMER_ANIM);
            }
        }
    }

    fn render_cursor_window(&self, ripple_progress: Option<f32>) {
        let size = 116u32;
        let Some(mut pixmap) = Pixmap::new(size, size) else {
            return;
        };
        let cx = 58.0f32;
        let cy = 58.0f32;
        let is_right = self.cursor_kind == "right_click";

        // 1. Click ripple
        if let Some(p) = ripple_progress {
            let ease = 1.0 - (1.0 - p).powi(3);
            let radius = 6.0 + ease * 32.0;
            let alpha = ((1.0 - p) * 0.85 * self.cursor_alpha).clamp(0.0, 1.0);
            let mut pb = PathBuilder::new();
            pb.push_circle(cx, cy, radius);
            if let Some(path) = pb.finish() {
                let (r, g, b) = if is_right { (250, 191, 36) } else { (33, 212, 237) };
                let mut fill = Paint::default();
                fill.set_color(Color::from_rgba8(r, g, b, (alpha * 50.0) as u8));
                pixmap.fill_path(&path, &fill, FillRule::Winding, Transform::identity(), None);

                let mut stroke_paint = Paint::default();
                stroke_paint.set_color(Color::from_rgba8(r, g, b, (alpha * 240.0) as u8));
                let mut stroke = Stroke::default();
                stroke.width = 2.2;
                pixmap.stroke_path(&path, &stroke_paint, &stroke, Transform::identity(), None);
            }
        }

        // 2. Figma arrow pointer anchored at (cx, cy) extending +x, +y (top-left origin)
        let mut pb = PathBuilder::new();
        pb.move_to(cx, cy);
        pb.line_to(cx + 1.2, cy + 22.0);
        pb.line_to(cx + 6.6, cy + 16.8);
        pb.line_to(cx + 10.2, cy + 23.8);
        pb.line_to(cx + 13.4, cy + 22.2);
        pb.line_to(cx + 9.8, cy + 15.2);
        pb.line_to(cx + 17.5, cy + 14.5);
        pb.close();
        if let Some(arrow) = pb.finish() {
            let a_u8 = (self.cursor_alpha * 255.0).round() as u8;
            let stops = if is_right {
                vec![
                    GradientStop::new(0.0, Color::from_rgba8(245, 158, 11, a_u8)),
                    GradientStop::new(1.0, Color::from_rgba8(244, 63, 94, a_u8)),
                ]
            } else {
                vec![
                    GradientStop::new(0.0, Color::from_rgba8(79, 70, 229, a_u8)),
                    GradientStop::new(1.0, Color::from_rgba8(6, 182, 212, a_u8)),
                ]
            };
            if let Some(grad) = LinearGradient::new(
                SkPoint::from_xy(cx, cy),
                SkPoint::from_xy(cx + 18.0, cy + 24.0),
                stops,
                SpreadMode::Pad,
                Transform::identity(),
            ) {
                let paint = Paint {
                    shader: grad,
                    anti_alias: true,
                    ..Default::default()
                };
                pixmap.fill_path(&arrow, &paint, FillRule::Winding, Transform::identity(), None);
            }
            let mut border = Paint::default();
            border.set_color(Color::from_rgba8(255, 255, 255, (self.cursor_alpha * 245.0) as u8));
            border.anti_alias = true;
            let mut stroke = Stroke::default();
            stroke.width = 2.0;
            pixmap.stroke_path(&arrow, &border, &stroke, Transform::identity(), None);
        }

        // 3. "AI" pill badge tucked bottom-right
        let px = cx + 12.0;
        let py = cy + 16.0;
        let pw = 30.0f32;
        let ph = 18.0f32;
        if let Some(pill) = rounded_rect_path(px, py, pw, ph, 9.0) {
            let mut bg = Paint::default();
            bg.set_color(Color::from_rgba8(15, 23, 41, (self.cursor_alpha * 230.0) as u8));
            bg.anti_alias = true;
            pixmap.fill_path(&pill, &bg, FillRule::Winding, Transform::identity(), None);

            let (r, g, b) = if is_right { (250, 191, 36) } else { (33, 212, 237) };
            let mut bd = Paint::default();
            bd.set_color(Color::from_rgba8(r, g, b, (self.cursor_alpha * 220.0) as u8));
            bd.anti_alias = true;
            let mut st = Stroke::default();
            st.width = 1.0;
            pixmap.stroke_path(&pill, &bd, &st, Transform::identity(), None);
        }
        draw_text_on_pixmap(
            &mut pixmap,
            self.font.as_ref(),
            px + 8.0,
            py + 12.5,
            10.5,
            "AI",
            Color::from_rgba8(255, 255, 255, (self.cursor_alpha * 250.0) as u8),
        );

        let win_x = (self.cursor_pos.x - (cx as f64)).round() as i32;
        let win_y = (self.cursor_pos.y - (cy as f64)).round() as i32;
        update_layered_from_pixmap(self.cursor_hwnd, win_x, win_y, &pixmap);
    }

    fn render_status_window(&self) {
        let displays = window_engine::all_displays_summary();
        let target_visible = self
            .status_near
            .and_then(|pt| displays.iter().find(|d| d.bounds.contains(pt)))
            .or_else(|| displays.first())
            .map(|d| d.visible_frame)
            .unwrap_or_else(|| Rect::new(0.0, 0.0, 1280.0, 800.0));

        let text_w = measure_text_width(self.font.as_ref(), 13.0, &self.status_text);
        let width = (text_w + 48.0).max(210.0).ceil() as u32;
        let height = 32u32;
        let frame = status_pill_frame(target_visible, width as f64, height as f64);

        let Some(mut pixmap) = Pixmap::new(width, height) else {
            return;
        };
        let is_yield = self.status_text.contains("等待");
        if let Some(pill) = rounded_rect_path(0.5, 0.5, width as f32 - 1.0, height as f32 - 1.0, 15.5) {
            let mut bg = Paint::default();
            bg.set_color(Color::from_rgba8(15, 23, 41, (self.status_alpha * 224.0) as u8));
            bg.anti_alias = true;
            pixmap.fill_path(&pill, &bg, FillRule::Winding, Transform::identity(), None);

            let (r, g, b) = if is_yield { (250, 191, 36) } else { (56, 189, 248) };
            let mut bd = Paint::default();
            bd.set_color(Color::from_rgba8(r, g, b, (self.status_alpha * 140.0) as u8));
            bd.anti_alias = true;
            let mut st = Stroke::default();
            st.width = 1.0;
            pixmap.stroke_path(&pill, &bd, &st, Transform::identity(), None);
        }

        let mut dot_pb = PathBuilder::new();
        dot_pb.push_circle(17.0, 16.0, 4.0);
        if let Some(dot_path) = dot_pb.finish() {
            let (r, g, b) = if is_yield { (250, 191, 36) } else { (33, 212, 237) };
            let mut dp = Paint::default();
            dp.set_color(Color::from_rgba8(r, g, b, (self.status_alpha * 255.0) as u8));
            dp.anti_alias = true;
            pixmap.fill_path(&dot_path, &dp, FillRule::Winding, Transform::identity(), None);
        }

        draw_text_on_pixmap(
            &mut pixmap,
            self.font.as_ref(),
            28.0,
            20.5,
            13.0,
            &self.status_text,
            Color::from_rgba8(248, 250, 252, (self.status_alpha * 245.0) as u8),
        );

        update_layered_from_pixmap(
            self.status_hwnd,
            frame.x.round() as i32,
            frame.y.round() as i32,
            &pixmap,
        );
    }
}

fn rounded_rect_path(x: f32, y: f32, w: f32, h: f32, r: f32) -> Option<tiny_skia::Path> {
    let r = r.min(w * 0.5).min(h * 0.5);
    let k = r * 0.5522848;
    let mut pb = PathBuilder::new();
    pb.move_to(x + r, y);
    pb.line_to(x + w - r, y);
    pb.cubic_to(x + w - r + k, y, x + w, y + r - k, x + w, y + r);
    pb.line_to(x + w, y + h - r);
    pb.cubic_to(x + w, y + h - r + k, x + w - r + k, y + h, x + w - r, y + h);
    pb.line_to(x + r, y + h);
    pb.cubic_to(x + r - k, y + h, x, y + h - r + k, x, y + h - r);
    pb.line_to(x, y + r);
    pb.cubic_to(x, y + r - k, x + r - k, y, x + r, y);
    pb.close();
    pb.finish()
}

fn measure_text_width(font: Option<&FontArc>, size_px: f32, text: &str) -> f64 {
    let Some(font) = font else {
        return (text.chars().count() as f64) * 7.5;
    };
    let scaled = font.as_scaled(PxScale::from(size_px));
    let mut w = 0.0f32;
    for ch in text.chars() {
        let gid = font.glyph_id(ch);
        w += scaled.h_advance(gid);
    }
    w as f64
}

fn draw_text_on_pixmap(
    pixmap: &mut Pixmap,
    font: Option<&FontArc>,
    x: f32,
    baseline_y: f32,
    size_px: f32,
    text: &str,
    color: Color,
) {
    let Some(font) = font else {
        return;
    };
    let scaled = font.as_scaled(PxScale::from(size_px));
    let mut pen_x = x;
    let pw = pixmap.width() as i32;
    let ph = pixmap.height() as i32;
    let pixels = pixmap.pixels_mut();
    let cr = (color.red() * 255.0) as f32;
    let cg = (color.green() * 255.0) as f32;
    let cb = (color.blue() * 255.0) as f32;
    let ca = color.alpha();

    for ch in text.chars() {
        let gid = font.glyph_id(ch);
        let glyph = gid.with_scale_and_position(PxScale::from(size_px), ab_glyph::point(pen_x, baseline_y));
        if let Some(outlined) = font.outline_glyph(glyph) {
            let bounds = outlined.px_bounds();
            outlined.draw(|gx, gy, cov| {
                let px = bounds.min.x as i32 + gx as i32;
                let py = bounds.min.y as i32 + gy as i32;
                if px >= 0 && px < pw && py >= 0 && py < ph {
                    let a = (cov * ca).clamp(0.0, 1.0);
                    if a <= 0.001 {
                        return;
                    }
                    let idx = (py as usize) * (pw as usize) + (px as usize);
                    let dst = pixels[idx];
                    let inv = 1.0 - a;
                    let out_r = (cr * a + dst.red() as f32 * inv).round().clamp(0.0, 255.0) as u8;
                    let out_g = (cg * a + dst.green() as f32 * inv).round().clamp(0.0, 255.0) as u8;
                    let out_b = (cb * a + dst.blue() as f32 * inv).round().clamp(0.0, 255.0) as u8;
                    let out_a = (a * 255.0 + dst.alpha() as f32 * inv).round().clamp(0.0, 255.0) as u8;
                    if let Some(pm) = tiny_skia::PremultipliedColorU8::from_rgba(out_r, out_g, out_b, out_a) {
                        pixels[idx] = pm;
                    }
                }
            });
        }
        pen_x += scaled.h_advance(gid);
    }
}

fn update_layered_from_pixmap(hwnd: HWND, x: i32, y: i32, pixmap: &Pixmap) {
    if hwnd.0.is_null() {
        return;
    }
    let w = pixmap.width() as i32;
    let h = pixmap.height() as i32;
    unsafe {
        let mem_dc = CreateCompatibleDC(None);
        if mem_dc.0.is_null() {
            return;
        }
        let mut bmi = BITMAPINFO::default();
        bmi.bmiHeader = BITMAPINFOHEADER {
            biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
            biWidth: w,
            biHeight: -h,
            biPlanes: 1,
            biBitCount: 32,
            biCompression: BI_RGB.0,
            ..Default::default()
        };
        let mut bits_ptr: *mut c_void = std::ptr::null_mut();
        let Ok(hbmp) = CreateDIBSection(mem_dc, &bmi, DIB_RGB_COLORS, &mut bits_ptr, None, 0) else {
            let _ = DeleteDC(mem_dc);
            return;
        };
        if !bits_ptr.is_null() {
            let src = pixmap.data();
            let dst = std::slice::from_raw_parts_mut(bits_ptr as *mut u8, src.len());
            for (s, d) in src.chunks_exact(4).zip(dst.chunks_exact_mut(4)) {
                d[0] = s[2]; // B
                d[1] = s[1]; // G
                d[2] = s[0]; // R
                d[3] = s[3]; // A
            }
        }
        let old = SelectObject(mem_dc, hbmp);
        let dst_pt = POINT { x, y };
        let size = SIZE { cx: w, cy: h };
        let src_pt = POINT { x: 0, y: 0 };
        let blend = BLENDFUNCTION {
            BlendOp: AC_SRC_OVER as u8,
            BlendFlags: 0,
            SourceConstantAlpha: 255,
            AlphaFormat: AC_SRC_ALPHA as u8,
        };
        let _ = SetWindowPos(
            hwnd,
            HWND_TOPMOST,
            x,
            y,
            w,
            h,
            SWP_NOACTIVATE | SWP_NOMOVE | SWP_NOSIZE,
        );
        let _ = ShowWindow(hwnd, SW_SHOWNOACTIVATE);
        let _ = UpdateLayeredWindow(
            hwnd,
            None,
            Some(&dst_pt),
            Some(&size),
            mem_dc,
            Some(&src_pt),
            COLORREF(0),
            Some(&blend),
            ULW_ALPHA,
        );
        SelectObject(mem_dc, old);
        let _ = DeleteObject(hbmp);
        let _ = DeleteDC(mem_dc);
    }
}
