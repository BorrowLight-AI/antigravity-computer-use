use std::ffi::c_void;
use std::sync::mpsc;
use std::time::{Duration, Instant};

use jpeg_encoder::{ColorType, Encoder};
use sha2::{Digest, Sha256};
use tiny_skia::{Color, FillRule, Paint, PathBuilder, Pixmap, Rect as SkiaRect, Stroke, Transform};
use windows::core::Interface;
use windows::Foundation::TypedEventHandler;
use windows::Graphics::Capture::{
    Direct3D11CaptureFramePool, GraphicsCaptureItem, GraphicsCaptureSession,
};
use windows::Graphics::DirectX::Direct3D11::IDirect3DDevice;
use windows::Graphics::DirectX::DirectXPixelFormat;
use windows::Win32::Foundation::HWND;
use windows::Win32::Graphics::Direct3D::D3D_DRIVER_TYPE_HARDWARE;
use windows::Win32::Graphics::Direct3D11::{
    D3D11CreateDevice, ID3D11Device, ID3D11DeviceContext, ID3D11Texture2D,
    D3D11_CPU_ACCESS_READ, D3D11_CREATE_DEVICE_BGRA_SUPPORT, D3D11_MAPPED_SUBRESOURCE,
    D3D11_MAP_READ, D3D11_SDK_VERSION, D3D11_TEXTURE2D_DESC, D3D11_USAGE_STAGING,
};
use windows::Win32::Graphics::Dxgi::IDXGIDevice;
use windows::Win32::Graphics::Gdi::{
    BitBlt, CreateCompatibleDC, CreateDIBSection, DeleteDC, DeleteObject,
    GetDC, ReleaseDC, SelectObject, BITMAPINFO, BITMAPINFOHEADER, BI_RGB, DIB_RGB_COLORS, SRCCOPY,
};
use windows::Win32::Storage::Xps::{PrintWindow, PRINT_WINDOW_FLAGS};
use windows::Win32::System::WinRT::Direct3D11::{
    CreateDirect3D11DeviceFromDXGIDevice, IDirect3DDxgiInterfaceAccess,
};
use windows::Win32::System::WinRT::Graphics::Capture::IGraphicsCaptureItemInterop;
use windows::Win32::System::WinRT::{RoInitialize, RO_INIT_MULTITHREADED};
use windows::Win32::UI::WindowsAndMessaging::{
    GetSystemMetrics, IsIconic, SM_CXVIRTUALSCREEN, SM_CYVIRTUALSCREEN, SM_XVIRTUALSCREEN,
    SM_YVIRTUALSCREEN,
};

use crate::element_store::{CaptureCoordinateMap, ElementStore, StoredUIAElement};
use crate::error::EngineError;
use crate::geometry::Rect;
use crate::window_engine::{self, WindowInfo};

#[derive(Debug, Clone)]
pub struct RgbaImage {
    pub width: u32,
    pub height: u32,
    pub data: Vec<u8>, // RGBA8 unpremultiplied / opaque
}

#[derive(Debug, Clone)]
pub struct CapturedFrame {
    pub image: RgbaImage,
    pub logical_frame: Rect,
    pub description: String,
    pub app_name: String,
    pub bundle_id: String,
    pub pid: u32,
    pub window_id: u64,
}

#[derive(Debug, Clone)]
pub struct ScreenshotResult {
    pub jpeg_data: Vec<u8>,
    pub image_width: u32,
    pub image_height: u32,
    pub logical_frame: Rect,
    pub hash: String,
    pub unchanged: bool,
    pub description: String,
    pub elapsed_ms: u64,
    pub grid_drawn: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct WindowCandidate {
    pub window_id: u64,
    pub pid: u32,
    pub app_name: String,
    pub bundle_id: String,
    pub title: String,
    pub frame: Rect,
    pub layer: i32,
    pub is_on_screen: bool,
}

pub fn select_best_window(
    candidates: &[WindowCandidate],
    app_query: Option<&str>,
    preferred_window_id: Option<u64>,
) -> Option<WindowCandidate> {
    if let Some(wid) = preferred_window_id {
        if let Some(exact) = candidates.iter().find(|c| c.window_id == wid) {
            return Some(exact.clone());
        }
    }

    let eligible: Vec<&WindowCandidate> = candidates
        .iter()
        .filter(|c| c.layer == 0 && c.frame.width >= 80.0 && c.frame.height >= 80.0)
        .collect();

    let trimmed = app_query.map(str::trim).unwrap_or("");
    let matching: Vec<&WindowCandidate> = if !trimmed.is_empty() {
        let lower = trimmed.to_ascii_lowercase();
        eligible
            .into_iter()
            .filter(|c| {
                c.bundle_id.to_ascii_lowercase() == lower
                    || c.app_name.to_ascii_lowercase() == lower
                    || c.bundle_id.to_ascii_lowercase().contains(&lower)
                    || c.app_name.to_ascii_lowercase().contains(&lower)
                    || c.title.to_ascii_lowercase().contains(&lower)
            })
            .collect()
    } else {
        eligible
    };

    matching
        .into_iter()
        .max_by(|lhs, rhs| {
            lhs.is_on_screen.cmp(&rhs.is_on_screen).then_with(|| {
                let la = lhs.frame.width * lhs.frame.height;
                let ra = rhs.frame.width * rhs.frame.height;
                la.partial_cmp(&ra).unwrap_or(std::cmp::Ordering::Equal)
            })
        })
        .cloned()
}

pub fn should_fallback_to_display(app_query: Option<&str>, window_id: Option<u64>) -> bool {
    let has_app = !app_query.map(str::trim).unwrap_or("").is_empty();
    !has_app && window_id.is_none()
}

pub fn should_draw_grid(
    grid_requested: Option<bool>,
    annotate: bool,
    ax_element_count: usize,
) -> bool {
    if let Some(g) = grid_requested {
        return g;
    }
    annotate && ax_element_count == 0
}

pub fn capture_raw_image(
    target: &str,
    app_query: Option<&str>,
    window_id: Option<u64>,
    region: Option<Rect>,
    max_dim: i32,
) -> Result<CapturedFrame, EngineError> {
    let lower_target = target.to_ascii_lowercase();
    let safe_max_dim = max_dim.clamp(256, 4096) as u32;

    if lower_target == "window" {
        let windows = window_engine::visible_windows();
        let candidates: Vec<WindowCandidate> = windows
            .iter()
            .map(|w| WindowCandidate {
                window_id: w.window_id,
                pid: w.pid,
                app_name: w.app_name.clone(),
                bundle_id: w.bundle_id.clone(),
                title: w.title.clone(),
                frame: w.frame,
                layer: 0,
                is_on_screen: w.is_on_screen,
            })
            .collect();

        let fallback_win = window_engine::resolve_target_window(app_query, window_id);
        let chosen = select_best_window(
            &candidates,
            app_query.or_else(|| fallback_win.as_ref().map(|w| w.app_name.as_str())),
            window_id.or_else(|| fallback_win.as_ref().map(|w| w.window_id)),
        )
        .or_else(|| {
            fallback_win.as_ref().map(|w| WindowCandidate {
                window_id: w.window_id,
                pid: w.pid,
                app_name: w.app_name.clone(),
                bundle_id: w.bundle_id.clone(),
                title: w.title.clone(),
                frame: w.frame,
                layer: 0,
                is_on_screen: w.is_on_screen,
            })
        });

        if let Some(win) = chosen {
            let hwnd = window_engine::hwnd_from_u64(win.window_id);
            if unsafe { IsIconic(hwnd).as_bool() } {
                return Err(EngineError::ExecutionFailed(format!(
                    "Window #{} ('{}') is minimized and cannot be captured directly.",
                    win.window_id, win.app_name
                )));
            }
            let (raw_img, logical_frame) = capture_window_rgba(&WindowInfo {
                window_id: win.window_id,
                pid: win.pid,
                app_name: win.app_name.clone(),
                bundle_id: win.bundle_id.clone(),
                title: win.title.clone(),
                frame: win.frame,
                is_on_screen: win.is_on_screen,
            })?;
            let resized = scale_down_rgba(raw_img, safe_max_dim);
            let desc = format!("window={} app=\"{}\"", win.window_id, win.app_name);
            return Ok(CapturedFrame {
                image: resized,
                logical_frame,
                description: desc,
                app_name: win.app_name,
                bundle_id: win.bundle_id,
                pid: win.pid,
                window_id: win.window_id,
            });
        } else if should_fallback_to_display(app_query, window_id) {
            let displays = window_engine::all_displays_summary();
            let disp = displays.first().ok_or_else(|| {
                EngineError::NotFound("No active display found.".to_string())
            })?;
            let raw_img = capture_screen_region_rgba(disp.bounds)?;
            let resized = scale_down_rgba(raw_img, safe_max_dim);
            return Ok(CapturedFrame {
                image: resized,
                logical_frame: disp.bounds,
                description: format!("display={} (fallback)", disp.id),
                app_name: String::new(),
                bundle_id: String::new(),
                pid: 0,
                window_id: 0,
            });
        } else {
            let target_desc = app_query
                .map(|s| s.to_string())
                .or_else(|| window_id.map(|id| format!("window #{id}")))
                .unwrap_or_else(|| "target".to_string());
            return Err(EngineError::NotFound(format!(
                "No captureable window found for '{target_desc}'. Make sure the app is open with a visible window."
            )));
        }
    }

    if lower_target == "region" {
        let Some(reg) = region.filter(|r| r.width >= 4.0 && r.height >= 4.0) else {
            return Err(EngineError::InvalidArguments(
                "target=\"region\" requires valid {x, y, width, height}.".to_string(),
            ));
        };
        let v_rect = virtual_screen_rect();
        let clipped = reg.intersection(v_rect).ok_or_else(|| {
            EngineError::InvalidArguments("Region does not intersect any active display.".to_string())
        })?;
        if clipped.width < 4.0 || clipped.height < 4.0 {
            return Err(EngineError::InvalidArguments(
                "Region does not intersect any active display.".to_string(),
            ));
        }
        let raw_img = capture_screen_region_rgba(clipped)?;
        let resized = scale_down_rgba(raw_img, safe_max_dim);
        return Ok(CapturedFrame {
            image: resized,
            logical_frame: clipped,
            description: format!(
                "region=({},{},{},{})",
                clipped.x.round() as i64,
                clipped.y.round() as i64,
                clipped.width.round() as i64,
                clipped.height.round() as i64
            ),
            app_name: String::new(),
            bundle_id: String::new(),
            pid: 0,
            window_id: 0,
        });
    }

    // "screen"
    let displays = window_engine::all_displays_summary();
    let disp = displays.first().ok_or_else(|| {
        EngineError::NotFound("No active display found.".to_string())
    })?;
    let raw_img = capture_screen_region_rgba(disp.bounds)?;
    let resized = scale_down_rgba(raw_img, safe_max_dim);
    Ok(CapturedFrame {
        image: resized,
        logical_frame: disp.bounds,
        description: format!("display={}", disp.id),
        app_name: String::new(),
        bundle_id: String::new(),
        pid: 0,
        window_id: 0,
    })
}

pub fn capture_screenshot(
    target: &str,
    app_query: Option<&str>,
    window_id: Option<u64>,
    region: Option<Rect>,
    max_dim: i32,
    quality: f64,
    annotate: bool,
    skip_if_unchanged: bool,
    grid: Option<bool>,
) -> Result<ScreenshotResult, EngineError> {
    let start = Instant::now();
    let raw = capture_raw_image(target, app_query, window_id, region, max_dim)?;

    let elements = if annotate || grid.is_some() {
        ElementStore::shared().all_uia_elements()
    } else {
        Vec::new()
    };
    let draw_grid = should_draw_grid(grid, annotate, elements.len());
    let final_image = if draw_grid || (annotate && !elements.is_empty()) {
        render_overlays(&raw.image, raw.logical_frame, &elements, annotate, draw_grid, 100)
            .unwrap_or(raw.image)
    } else {
        raw.image
    };

    let clamped_quality = quality.clamp(0.1, 1.0);
    let q_u8 = (clamped_quality * 100.0).round().clamp(10.0, 100.0) as u8;
    let jpeg_data = encode_jpeg(&final_image, q_u8)?;

    let mut hasher = Sha256::new();
    hasher.update(&jpeg_data);
    let hash = format!("{:x}", hasher.finalize());

    let prev = ElementStore::shared().get_last_capture();
    let unchanged = skip_if_unchanged && prev.as_ref().map(|p| p.hash == hash).unwrap_or(false);

    ElementStore::shared().set_last_capture(CaptureCoordinateMap {
        logical_frame: raw.logical_frame,
        image_width: final_image.width,
        image_height: final_image.height,
        hash: hash.clone(),
        app_name: raw.app_name,
        bundle_id: raw.bundle_id,
        pid: raw.pid,
        window_id: raw.window_id,
    });

    Ok(ScreenshotResult {
        jpeg_data,
        image_width: final_image.width,
        image_height: final_image.height,
        logical_frame: raw.logical_frame,
        hash,
        unchanged,
        description: raw.description,
        elapsed_ms: start.elapsed().as_millis() as u64,
        grid_drawn: draw_grid,
    })
}

fn virtual_screen_rect() -> Rect {
    unsafe {
        let x = GetSystemMetrics(SM_XVIRTUALSCREEN) as f64;
        let y = GetSystemMetrics(SM_YVIRTUALSCREEN) as f64;
        let w = GetSystemMetrics(SM_CXVIRTUALSCREEN) as f64;
        let h = GetSystemMetrics(SM_CYVIRTUALSCREEN) as f64;
        Rect::new(x, y, w.max(1.0), h.max(1.0))
    }
}

fn capture_screen_region_rgba(region: Rect) -> Result<RgbaImage, EngineError> {
    let w = (region.width.round() as i32).max(1);
    let h = (region.height.round() as i32).max(1);
    let src_x = region.x.round() as i32;
    let src_y = region.y.round() as i32;

    unsafe {
        let screen_dc = GetDC(None);
        if screen_dc.0.is_null() {
            return Err(EngineError::ExecutionFailed(
                "GetDC(NULL) failed for screen capture.".to_string(),
            ));
        }
        let mem_dc = CreateCompatibleDC(screen_dc);
        if mem_dc.0.is_null() {
            let _ = ReleaseDC(None, screen_dc);
            return Err(EngineError::ExecutionFailed(
                "CreateCompatibleDC failed.".to_string(),
            ));
        }

        let mut bmi = BITMAPINFO::default();
        bmi.bmiHeader = BITMAPINFOHEADER {
            biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
            biWidth: w,
            biHeight: -h, // top-down
            biPlanes: 1,
            biBitCount: 32,
            biCompression: BI_RGB.0,
            ..Default::default()
        };

        let mut bits_ptr: *mut c_void = std::ptr::null_mut();
        let dib = CreateDIBSection(mem_dc, &bmi, DIB_RGB_COLORS, &mut bits_ptr, None, 0);
        let Ok(hbmp) = dib else {
            let _ = DeleteDC(mem_dc);
            let _ = ReleaseDC(None, screen_dc);
            return Err(EngineError::ExecutionFailed(
                "CreateDIBSection failed for screen capture.".to_string(),
            ));
        };

        let old_obj = SelectObject(mem_dc, hbmp);
        let blt_ok = BitBlt(mem_dc, 0, 0, w, h, screen_dc, src_x, src_y, SRCCOPY).is_ok();

        let byte_len = (w as usize) * (h as usize) * 4;
        let mut rgba = vec![0u8; byte_len];
        if blt_ok && !bits_ptr.is_null() {
            let bgra = std::slice::from_raw_parts(bits_ptr as *const u8, byte_len);
            bgra_to_opaque_rgba(bgra, &mut rgba);
        }

        SelectObject(mem_dc, old_obj);
        let _ = DeleteObject(hbmp);
        let _ = DeleteDC(mem_dc);
        let _ = ReleaseDC(None, screen_dc);

        if !blt_ok {
            return Err(EngineError::ExecutionFailed(
                "BitBlt screen capture failed.".to_string(),
            ));
        }
        Ok(RgbaImage {
            width: w as u32,
            height: h as u32,
            data: rgba,
        })
    }
}

fn capture_window_rgba(win: &WindowInfo) -> Result<(RgbaImage, Rect), EngineError> {
    let hwnd = window_engine::hwnd_from_u64(win.window_id);
    if let Some((img, rect)) = try_print_window_rgba(hwnd) {
        if !is_nearly_all_black(&img) {
            return Ok((img, rect));
        }
    }
    if let Ok((img, rect)) = try_wgc_window_rgba(hwnd, win.frame) {
        return Ok((img, rect));
    }
    // Last resort: if PrintWindow produced a buffer (e.g., genuinely black window), return it, or screen BitBlt if visible.
    if let Some((img, rect)) = try_print_window_rgba(hwnd) {
        return Ok((img, rect));
    }
    let rect = window_engine::window_rect_extended(hwnd).unwrap_or(win.frame);
    let img = capture_screen_region_rgba(rect)?;
    Ok((img, rect))
}

fn try_print_window_rgba(hwnd: HWND) -> Option<(RgbaImage, Rect)> {
    let raw_rect = window_engine::window_rect_raw(hwnd)?;
    let ext_rect = window_engine::window_rect_extended(hwnd).unwrap_or(raw_rect);
    let full_w = (raw_rect.width.round() as i32).max(1);
    let full_h = (raw_rect.height.round() as i32).max(1);

    unsafe {
        let screen_dc = GetDC(None);
        if screen_dc.0.is_null() {
            return None;
        }
        let mem_dc = CreateCompatibleDC(screen_dc);
        if mem_dc.0.is_null() {
            let _ = ReleaseDC(None, screen_dc);
            return None;
        }

        let mut bmi = BITMAPINFO::default();
        bmi.bmiHeader = BITMAPINFOHEADER {
            biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
            biWidth: full_w,
            biHeight: -full_h,
            biPlanes: 1,
            biBitCount: 32,
            biCompression: BI_RGB.0,
            ..Default::default()
        };

        let mut bits_ptr: *mut c_void = std::ptr::null_mut();
        let Ok(hbmp) = CreateDIBSection(mem_dc, &bmi, DIB_RGB_COLORS, &mut bits_ptr, None, 0) else {
            let _ = DeleteDC(mem_dc);
            let _ = ReleaseDC(None, screen_dc);
            return None;
        };

        let old_obj = SelectObject(mem_dc, hbmp);
        // PW_RENDERFULLCONTENT = 2 captures hardware-accelerated / DWM / Chromium windows in background
        let ok = PrintWindow(hwnd, mem_dc, PRINT_WINDOW_FLAGS(2)).as_bool();

        let result = if ok && !bits_ptr.is_null() {
            let byte_len = (full_w as usize) * (full_h as usize) * 4;
            let bgra = std::slice::from_raw_parts(bits_ptr as *const u8, byte_len);

            let crop_x = ((ext_rect.x - raw_rect.x).round() as i32).clamp(0, full_w - 1);
            let crop_y = ((ext_rect.y - raw_rect.y).round() as i32).clamp(0, full_h - 1);
            let crop_w = ((ext_rect.width.round() as i32).min(full_w - crop_x)).max(1);
            let crop_h = ((ext_rect.height.round() as i32).min(full_h - crop_y)).max(1);

            let mut rgba = vec![0u8; (crop_w as usize) * (crop_h as usize) * 4];
            for row in 0..crop_h as usize {
                let src_row = (crop_y as usize + row) * (full_w as usize) * 4 + (crop_x as usize) * 4;
                let dst_row = row * (crop_w as usize) * 4;
                let row_bytes = (crop_w as usize) * 4;
                bgra_to_opaque_rgba(
                    &bgra[src_row..src_row + row_bytes],
                    &mut rgba[dst_row..dst_row + row_bytes],
                );
            }
            Some((
                RgbaImage {
                    width: crop_w as u32,
                    height: crop_h as u32,
                    data: rgba,
                },
                Rect::new(
                    raw_rect.x + crop_x as f64,
                    raw_rect.y + crop_y as f64,
                    crop_w as f64,
                    crop_h as f64,
                ),
            ))
        } else {
            None
        };

        SelectObject(mem_dc, old_obj);
        let _ = DeleteObject(hbmp);
        let _ = DeleteDC(mem_dc);
        let _ = ReleaseDC(None, screen_dc);
        result
    }
}

fn is_nearly_all_black(img: &RgbaImage) -> bool {
    if img.data.is_empty() {
        return true;
    }
    let total_pixels = (img.width as usize) * (img.height as usize);
    let step = (total_pixels / 256).max(1);
    let mut non_black = 0usize;
    let mut idx = 0usize;
    while idx < total_pixels {
        let off = idx * 4;
        if img.data[off] > 2 || img.data[off + 1] > 2 || img.data[off + 2] > 2 {
            non_black += 1;
            if non_black >= 3 {
                return false;
            }
        }
        idx += step;
    }
    true
}

fn try_wgc_window_rgba(hwnd: HWND, fallback_rect: Rect) -> Result<(RgbaImage, Rect), EngineError> {
    let _ = unsafe { RoInitialize(RO_INIT_MULTITHREADED) };

    let mut d3d_device: Option<ID3D11Device> = None;
    let mut d3d_context: Option<ID3D11DeviceContext> = None;
    unsafe {
        D3D11CreateDevice(
            None,
            D3D_DRIVER_TYPE_HARDWARE,
            None,
            D3D11_CREATE_DEVICE_BGRA_SUPPORT,
            None,
            D3D11_SDK_VERSION,
            Some(&mut d3d_device),
            None,
            Some(&mut d3d_context),
        )
    }
    .map_err(|e| EngineError::ExecutionFailed(format!("D3D11CreateDevice failed: {e}")))?;

    let d3d_device = d3d_device.ok_or_else(|| {
        EngineError::ExecutionFailed("D3D11CreateDevice returned no device.".to_string())
    })?;
    let d3d_context = d3d_context.ok_or_else(|| {
        EngineError::ExecutionFailed("D3D11CreateDevice returned no context.".to_string())
    })?;

    let dxgi_device: IDXGIDevice = d3d_device
        .cast()
        .map_err(|e| EngineError::ExecutionFailed(format!("IDXGIDevice cast failed: {e}")))?;
    let inspectable = unsafe { CreateDirect3D11DeviceFromDXGIDevice(&dxgi_device) }
        .map_err(|e| EngineError::ExecutionFailed(format!("WinRT D3D device failed: {e}")))?;
    let winrt_device: IDirect3DDevice = inspectable
        .cast()
        .map_err(|e| EngineError::ExecutionFailed(format!("IDirect3DDevice cast failed: {e}")))?;

    let interop = windows::core::factory::<GraphicsCaptureItem, IGraphicsCaptureItemInterop>()
        .map_err(|e| EngineError::ExecutionFailed(format!("WGC interop factory failed: {e}")))?;
    let item: GraphicsCaptureItem = unsafe { interop.CreateForWindow(hwnd) }
        .map_err(|e| EngineError::ExecutionFailed(format!("WGC CreateForWindow failed: {e}")))?;

    let size = item
        .Size()
        .map_err(|e| EngineError::ExecutionFailed(format!("WGC item.Size failed: {e}")))?;
    if size.Width <= 0 || size.Height <= 0 {
        return Err(EngineError::ExecutionFailed(
            "WGC capture item has zero size.".to_string(),
        ));
    }

    let pool = Direct3D11CaptureFramePool::CreateFreeThreaded(
        &winrt_device,
        DirectXPixelFormat::B8G8R8A8UIntNormalized,
        1,
        size,
    )
    .map_err(|e| EngineError::ExecutionFailed(format!("WGC frame pool failed: {e}")))?;

    let session: GraphicsCaptureSession = pool
        .CreateCaptureSession(&item)
        .map_err(|e| EngineError::ExecutionFailed(format!("WGC CreateCaptureSession failed: {e}")))?;
    let _ = session.SetIsCursorCaptureEnabled(false);
    let _ = session.SetIsBorderRequired(false);

    let (tx, rx) = mpsc::channel();
    let token = pool
        .FrameArrived(&TypedEventHandler::<Direct3D11CaptureFramePool, _>::new(
            move |sender, _| {
                if let Some(pool_ref) = sender {
                    if let Ok(frame) = pool_ref.TryGetNextFrame() {
                        let _ = tx.send(frame);
                    }
                }
                Ok(())
            },
        ))
        .map_err(|e| EngineError::ExecutionFailed(format!("WGC FrameArrived failed: {e}")))?;

    session
        .StartCapture()
        .map_err(|e| EngineError::ExecutionFailed(format!("WGC StartCapture failed: {e}")))?;

    let frame = rx
        .recv_timeout(Duration::from_millis(2000))
        .map_err(|_| EngineError::ExecutionFailed("WGC capture timed out.".to_string()));

    let _ = pool.RemoveFrameArrived(token);
    let _ = session.Close();
    let _ = pool.Close();

    let frame = frame?;
    let surface = frame
        .Surface()
        .map_err(|e| EngineError::ExecutionFailed(format!("WGC frame.Surface failed: {e}")))?;
    let access: IDirect3DDxgiInterfaceAccess = surface
        .cast()
        .map_err(|e| EngineError::ExecutionFailed(format!("WGC surface access failed: {e}")))?;
    let tex: ID3D11Texture2D = unsafe { access.GetInterface() }
        .map_err(|e| EngineError::ExecutionFailed(format!("WGC GetInterface failed: {e}")))?;

    let mut desc = D3D11_TEXTURE2D_DESC::default();
    unsafe { tex.GetDesc(&mut desc) };
    desc.Usage = D3D11_USAGE_STAGING;
    desc.BindFlags = 0;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ.0 as u32;
    desc.MiscFlags = 0;

    let mut staging: Option<ID3D11Texture2D> = None;
    unsafe { d3d_device.CreateTexture2D(&desc, None, Some(&mut staging)) }
        .map_err(|e| EngineError::ExecutionFailed(format!("CreateTexture2D staging failed: {e}")))?;
    let staging = staging.ok_or_else(|| {
        EngineError::ExecutionFailed("Staging texture was null.".to_string())
    })?;

    unsafe {
        d3d_context.CopyResource(&staging, &tex);
        let mut mapped = D3D11_MAPPED_SUBRESOURCE::default();
        d3d_context
            .Map(&staging, 0, D3D11_MAP_READ, 0, Some(&mut mapped))
            .map_err(|e| EngineError::ExecutionFailed(format!("D3D11 Map failed: {e}")))?;

        let w = desc.Width as usize;
        let h = desc.Height as usize;
        let pitch = mapped.RowPitch as usize;
        let mut rgba = vec![0u8; w * h * 4];
        let src_base = mapped.pData as *const u8;
        for row in 0..h {
            let src_row = std::slice::from_raw_parts(src_base.add(row * pitch), w * 4);
            let dst_row = &mut rgba[row * w * 4..(row + 1) * w * 4];
            bgra_to_opaque_rgba(src_row, dst_row);
        }
        d3d_context.Unmap(&staging, 0);

        let logical = window_engine::window_rect_extended(hwnd).unwrap_or(fallback_rect);
        Ok((
            RgbaImage {
                width: desc.Width,
                height: desc.Height,
                data: rgba,
            },
            logical,
        ))
    }
}

fn bgra_to_opaque_rgba(bgra: &[u8], rgba: &mut [u8]) {
    for (src, dst) in bgra.chunks_exact(4).zip(rgba.chunks_exact_mut(4)) {
        dst[0] = src[2];
        dst[1] = src[1];
        dst[2] = src[0];
        dst[3] = 255;
    }
}

fn scale_down_rgba(img: RgbaImage, max_dim: u32) -> RgbaImage {
    let long_edge = img.width.max(img.height);
    if long_edge <= max_dim || img.width == 0 || img.height == 0 {
        return img;
    }
    let scale = (max_dim as f64) / (long_edge as f64);
    let out_w = ((img.width as f64 * scale).round() as u32).max(2);
    let out_h = ((img.height as f64 * scale).round() as u32).max(2);

    let mut out = vec![0u8; (out_w as usize) * (out_h as usize) * 4];
    let x_ratio = img.width as f64 / out_w as f64;
    let y_ratio = img.height as f64 / out_h as f64;
    let sw = img.width as usize;
    let sh = img.height as usize;

    for dy in 0..out_h as usize {
        let sy_f = (dy as f64 + 0.5) * y_ratio - 0.5;
        let y0 = sy_f.floor().clamp(0.0, (sh - 1) as f64) as usize;
        let y1 = (y0 + 1).min(sh - 1);
        let fy = (sy_f - y0 as f64).clamp(0.0, 1.0);

        for dx in 0..out_w as usize {
            let sx_f = (dx as f64 + 0.5) * x_ratio - 0.5;
            let x0 = sx_f.floor().clamp(0.0, (sw - 1) as f64) as usize;
            let x1 = (x0 + 1).min(sw - 1);
            let fx = (sx_f - x0 as f64).clamp(0.0, 1.0);

            let i00 = (y0 * sw + x0) * 4;
            let i10 = (y0 * sw + x1) * 4;
            let i01 = (y1 * sw + x0) * 4;
            let i11 = (y1 * sw + x1) * 4;

            let dst = (dy * (out_w as usize) + dx) * 4;
            for c in 0..3 {
                let top = img.data[i00 + c] as f64 * (1.0 - fx) + img.data[i10 + c] as f64 * fx;
                let bot = img.data[i01 + c] as f64 * (1.0 - fx) + img.data[i11 + c] as f64 * fx;
                let val = top * (1.0 - fy) + bot * fy;
                out[dst + c] = val.round().clamp(0.0, 255.0) as u8;
            }
            out[dst + 3] = 255;
        }
    }

    RgbaImage {
        width: out_w,
        height: out_h,
        data: out,
    }
}

pub fn encode_jpeg(img: &RgbaImage, quality: u8) -> Result<Vec<u8>, EngineError> {
    let mut rgb = Vec::with_capacity((img.width as usize) * (img.height as usize) * 3);
    for px in img.data.chunks_exact(4) {
        rgb.push(px[0]);
        rgb.push(px[1]);
        rgb.push(px[2]);
    }
    let mut out = Vec::new();
    let encoder = Encoder::new(&mut out, quality);
    encoder
        .encode(&rgb, img.width as u16, img.height as u16, ColorType::Rgb)
        .map_err(|e| EngineError::ExecutionFailed(format!("Failed to encode JPEG: {e}")))?;
    Ok(out)
}

pub fn render_overlays(
    img: &RgbaImage,
    logical_frame: Rect,
    elements: &[StoredUIAElement],
    annotate: bool,
    grid: bool,
    grid_step: u32,
) -> Option<RgbaImage> {
    if !grid && (!annotate || elements.is_empty()) {
        return None;
    }
    if logical_frame.width <= 0.0 || logical_frame.height <= 0.0 {
        return None;
    }
    let width = img.width;
    let height = img.height;
    let mut pixmap = Pixmap::new(width, height)?;
    pixmap.data_mut().copy_from_slice(&img.data);

    if grid {
        draw_coordinate_grid(&mut pixmap, width, height, grid_step.max(20));
    }

    if annotate && !elements.is_empty() {
        let scale_x = width as f64 / logical_frame.width;
        let scale_y = height as f64 / logical_frame.height;
        let mut box_paint = Paint::default();
        box_paint.set_color(Color::from_rgba8(255, 64, 38, 235));
        let mut stroke = Stroke::default();
        stroke.width = 1.5;

        for item in elements {
            let Some(inter) = item.frame.intersection(logical_frame) else {
                continue;
            };
            if inter.width < 4.0 || inter.height < 4.0 {
                continue;
            }
            let img_x = ((item.frame.min_x() - logical_frame.min_x()) * scale_x) as f32;
            let img_y = ((item.frame.min_y() - logical_frame.min_y()) * scale_y) as f32;
            let img_w = (item.frame.width * scale_x) as f32;
            let img_h = (item.frame.height * scale_y) as f32;

            if let Some(sk_rect) = SkiaRect::from_xywh(img_x, img_y, img_w.max(1.0), img_h.max(1.0)) {
                let mut pb = PathBuilder::new();
                pb.push_rect(sk_rect);
                if let Some(path) = pb.finish() {
                    pixmap.stroke_path(&path, &box_paint, &stroke, Transform::identity(), None);
                }
            }

            let label = item.element_ref.strip_prefix('@').unwrap_or(&item.element_ref);
            let tag_w = ((label.len() * 6 + 8).max(20)) as f32;
            let tag_h = 13.0f32;
            let tag_x = img_x.clamp(0.0, (width as f32 - tag_w).max(0.0));
            let tag_y = img_y.clamp(0.0, (height as f32 - tag_h).max(0.0));
            draw_badge(
                &mut pixmap,
                tag_x,
                tag_y,
                tag_w,
                tag_h,
                label,
                Color::from_rgba8(242, 46, 26, 235),
            );
        }
    }

    Some(RgbaImage {
        width,
        height,
        data: pixmap.take(),
    })
}

fn draw_line(pixmap: &mut Pixmap, x0: f32, y0: f32, x1: f32, y1: f32, paint: &Paint, width: f32) {
    let mut pb = PathBuilder::new();
    pb.move_to(x0, y0);
    pb.line_to(x1, y1);
    if let Some(path) = pb.finish() {
        let mut stroke = Stroke::default();
        stroke.width = width;
        pixmap.stroke_path(&path, paint, &stroke, Transform::identity(), None);
    }
}

fn draw_coordinate_grid(pixmap: &mut Pixmap, width: u32, height: u32, step: u32) {
    let w = width as f32;
    let h = height as f32;
    let step_f = step as f32;
    let half_step = step_f * 0.5;

    let mut line_paint = Paint::default();
    line_paint.set_color(Color::from_rgba8(235, 61, 46, 92));

    let mut x = step_f;
    while x < w {
        draw_line(pixmap, x + 0.5, 0.0, x + 0.5, h, &line_paint, 1.0);
        x += step_f;
    }
    let mut y = step_f;
    while y < h {
        draw_line(pixmap, 0.0, y + 0.5, w, y + 0.5, &line_paint, 1.0);
        y += step_f;
    }

    let mut tick_paint = Paint::default();
    tick_paint.set_color(Color::from_rgba8(235, 61, 46, 115));
    let mut tx = half_step;
    while tx < w {
        if (tx.round() as u32) % step != 0 {
            draw_line(pixmap, tx + 0.5, 0.0, tx + 0.5, 6.0f32.min(h), &tick_paint, 1.0);
            draw_line(pixmap, tx + 0.5, (h - 6.0).max(0.0), tx + 0.5, h, &tick_paint, 1.0);
        }
        tx += half_step;
    }
    let mut ty = half_step;
    while ty < h {
        if (ty.round() as u32) % step != 0 {
            draw_line(pixmap, 0.0, ty + 0.5, 6.0f32.min(w), ty + 0.5, &tick_paint, 1.0);
            draw_line(pixmap, (w - 6.0).max(0.0), ty + 0.5, w, ty + 0.5, &tick_paint, 1.0);
        }
        ty += half_step;
    }

    let edge_bg = Color::from_rgba8(15, 23, 41, 204);
    let tag_h = 13.0f32;

    let mut gx = step;
    while gx < width {
        let gx_f = gx as f32;
        if gx_f >= 36.0 && gx_f <= w - 36.0 {
            let label = format!("{gx}");
            let tag_w = (label.len() * 6 + 6).max(22) as f32;
            let bx = (gx_f - tag_w * 0.5).clamp(0.0, (w - tag_w).max(0.0));
            draw_badge(pixmap, bx, 2.0, tag_w, tag_h, &label, edge_bg);
            draw_badge(pixmap, bx, (h - tag_h - 2.0).max(0.0), tag_w, tag_h, &label, edge_bg);
        }
        gx += step;
    }

    let mut gy = step;
    while gy < height {
        let gy_f = gy as f32;
        if gy_f >= 24.0 && gy_f <= h - 24.0 {
            let label = format!("{gy}");
            let tag_w = (label.len() * 6 + 6).max(22) as f32;
            let by = (gy_f - tag_h * 0.5).clamp(0.0, (h - tag_h).max(0.0));
            draw_badge(pixmap, 2.0, by, tag_w, tag_h, &label, edge_bg);
            draw_badge(pixmap, (w - tag_w - 2.0).max(0.0), by, tag_w, tag_h, &label, edge_bg);
        }
        gy += step;
    }

    let interior_step = step * 2;
    let interior_bg = Color::from_rgba8(15, 23, 41, 166);
    let interior_h = 11.0f32;
    let mut ix = interior_step;
    while ix + 60 <= width {
        let mut iy = interior_step;
        while iy + 40 <= height {
            let label = format!("{ix},{iy}");
            let tag_w = (label.len() * 6 + 6).max(34) as f32;
            draw_badge(
                pixmap,
                ix as f32 + 2.0,
                iy as f32 + 2.0,
                tag_w,
                interior_h,
                &label,
                interior_bg,
            );
            iy += interior_step;
        }
        ix += interior_step;
    }
}

fn draw_badge(
    pixmap: &mut Pixmap,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    text: &str,
    bg_color: Color,
) {
    if let Some(rect) = SkiaRect::from_xywh(x, y, w, h) {
        let mut paint = Paint::default();
        paint.set_color(bg_color);
        pixmap.fill_rect(rect, &paint, Transform::identity(), None);
    }
    draw_bitmap_text(pixmap, x + 3.0, y + ((h - 7.0) * 0.5).max(1.0), text);
}

fn draw_bitmap_text(pixmap: &mut Pixmap, start_x: f32, start_y: f32, text: &str) {
    let mut paint = Paint::default();
    paint.set_color(Color::WHITE);
    let mut cx = start_x.round() as i32;
    let cy = start_y.round() as i32;
    let pw = pixmap.width() as i32;
    let ph = pixmap.height() as i32;

    for ch in text.chars() {
        let glyph = glyph_5x7(ch);
        let mut pb = PathBuilder::new();
        for (row_idx, row_bits) in glyph.iter().enumerate() {
            for col in 0..5 {
                if (row_bits >> (4 - col)) & 1 == 1 {
                    let px = cx + col;
                    let py = cy + row_idx as i32;
                    if px >= 0 && px < pw && py >= 0 && py < ph {
                        if let Some(r) = SkiaRect::from_xywh(px as f32, py as f32, 1.0, 1.0) {
                            pb.push_rect(r);
                        }
                    }
                }
            }
        }
        if let Some(path) = pb.finish() {
            pixmap.fill_path(&path, &paint, FillRule::Winding, Transform::identity(), None);
        }
        cx += 6;
    }
}

fn glyph_5x7(c: char) -> [u8; 7] {
    match c {
        '0' => [0b01110, 0b10001, 0b10011, 0b10101, 0b11001, 0b10001, 0b01110],
        '1' => [0b00100, 0b01100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110],
        '2' => [0b01110, 0b10001, 0b00001, 0b00110, 0b01000, 0b10000, 0b11111],
        '3' => [0b11110, 0b00001, 0b00001, 0b01110, 0b00001, 0b00001, 0b11110],
        '4' => [0b00010, 0b00110, 0b01010, 0b10010, 0b11111, 0b00010, 0b00010],
        '5' => [0b11111, 0b10000, 0b11110, 0b00001, 0b00001, 0b10001, 0b01110],
        '6' => [0b00110, 0b01000, 0b10000, 0b11110, 0b10001, 0b10001, 0b01110],
        '7' => [0b11111, 0b00001, 0b00010, 0b00100, 0b01000, 0b01000, 0b01000],
        '8' => [0b01110, 0b10001, 0b10001, 0b01110, 0b10001, 0b10001, 0b01110],
        '9' => [0b01110, 0b10001, 0b10001, 0b01111, 0b00001, 0b00010, 0b01100],
        ',' => [0b00000, 0b00000, 0b00000, 0b00000, 0b00110, 0b00100, 0b01000],
        'e' | 'E' => [0b11111, 0b10000, 0b10000, 0b11110, 0b10000, 0b10000, 0b11111],
        't' | 'T' => [0b11111, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100],
        '-' => [0b00000, 0b00000, 0b00000, 0b11111, 0b00000, 0b00000, 0b00000],
        _ => [0b00000, 0b00000, 0b00000, 0b00000, 0b00000, 0b00000, 0b00000],
    }
}
