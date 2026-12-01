use std::time::Instant;

use windows::Globalization::Language;
use windows::Graphics::Imaging::{BitmapAlphaMode, BitmapPixelFormat, SoftwareBitmap};
use windows::Media::Ocr::OcrEngine;
use windows::Storage::Streams::{Buffer, IBuffer};
use windows::Win32::System::WinRT::{RoInitialize, RO_INIT_MULTITHREADED};

use crate::element_store::{ElementStore, StoredOCRElement};
use crate::error::EngineError;
use crate::geometry::Rect;
use crate::screen_engine::{self, RgbaImage};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OCRSpeedMode {
    Accurate,
    Fast,
}

pub fn effective_mode(fast_requested: bool, languages: &[String]) -> OCRSpeedMode {
    if !fast_requested {
        return OCRSpeedMode::Accurate;
    }
    let has_cjk = languages.iter().any(|lang| {
        let lower = lang.trim().to_ascii_lowercase();
        lower.starts_with("zh") || lower.starts_with("ja") || lower.starts_with("ko")
    });
    if has_cjk {
        OCRSpeedMode::Accurate
    } else {
        OCRSpeedMode::Fast
    }
}

pub fn recommended_capture_dim(fast: bool) -> i32 {
    if fast { 1280 } else { 1440 }
}

pub fn crop_logical_rect(frame: Rect, zone: &str) -> Rect {
    let norm = zone.trim().to_ascii_lowercase();
    match norm.as_str() {
        "top" => Rect::new(frame.min_x(), frame.min_y(), frame.width, frame.height * 0.20),
        "bottom" => Rect::new(
            frame.min_x(),
            frame.min_y() + frame.height * 0.80,
            frame.width,
            frame.height * 0.20,
        ),
        "left" => Rect::new(frame.min_x(), frame.min_y(), frame.width * 0.28, frame.height),
        "right" => Rect::new(
            frame.min_x() + frame.width * 0.72,
            frame.min_y(),
            frame.width * 0.28,
            frame.height,
        ),
        "top_half" => Rect::new(frame.min_x(), frame.min_y(), frame.width, frame.height * 0.50),
        "bottom_half" => Rect::new(
            frame.min_x(),
            frame.min_y() + frame.height * 0.50,
            frame.width,
            frame.height * 0.50,
        ),
        _ => frame,
    }
}

pub fn crop_pixel_rect(width: u32, height: u32, zone: &str) -> (u32, u32, u32, u32) {
    let full = Rect::new(0.0, 0.0, width as f64, height as f64);
    let c = crop_logical_rect(full, zone);
    let x = (c.x.floor() as i64).clamp(0, (width as i64 - 1).max(0)) as u32;
    let y = (c.y.floor() as i64).clamp(0, (height as i64 - 1).max(0)) as u32;
    let w = (c.width.floor() as u32).max(1).min(width.saturating_sub(x).max(1));
    let h = (c.height.floor() as u32).max(1).min(height.saturating_sub(y).max(1));
    (x, y, w, h)
}

fn crop_rgba_image(img: &RgbaImage, x: u32, y: u32, w: u32, h: u32) -> RgbaImage {
    let mut out = vec![0u8; (w as usize) * (h as usize) * 4];
    for row in 0..h as usize {
        let src_off = ((y as usize + row) * (img.width as usize) + (x as usize)) * 4;
        let dst_off = row * (w as usize) * 4;
        let len = (w as usize) * 4;
        out[dst_off..dst_off + len].copy_from_slice(&img.data[src_off..src_off + len]);
    }
    RgbaImage {
        width: w,
        height: h,
        data: out,
    }
}

fn is_cjk_or_wide_punct(ch: char) -> bool {
    let code = ch as u32;
    matches!(
        code,
        0x3000..=0x303F
            | 0x3040..=0x30FF
            | 0x3400..=0x4DBF
            | 0x4E00..=0x9FFF
            | 0xAC00..=0xD7AF
            | 0xF900..=0xFAFF
            | 0xFF00..=0xFFEF
    )
}

pub fn clean_cjk_ocr_spaces(raw: &str) -> String {
    let chars: Vec<char> = raw.chars().collect();
    let mut out = String::with_capacity(raw.len());
    let mut i = 0usize;
    while i < chars.len() {
        let ch = chars[i];
        if ch == ' ' {
            let prev = out.chars().last();
            let next = chars[i + 1..].iter().copied().find(|c| *c != ' ');
            if let (Some(p), Some(n)) = (prev, next) {
                if is_cjk_or_wide_punct(p) && is_cjk_or_wide_punct(n) {
                    i += 1;
                    continue;
                }
            }
        }
        out.push(ch);
        i += 1;
    }
    out.trim().to_string()
}

fn select_winrt_ocr_engine(requested_languages: &[String]) -> Result<OcrEngine, EngineError> {
    let available = OcrEngine::AvailableRecognizerLanguages().map_err(|e| {
        EngineError::ExecutionFailed(format!("Failed to list Windows OCR languages: {e}"))
    })?;
    let mut langs: Vec<Language> = Vec::new();
    for lang in available {
        langs.push(lang);
    }
    if langs.is_empty() {
        return Err(EngineError::ExecutionFailed(
            "No Windows OCR language packs are installed. Install one via PowerShell: Add-WindowsCapability -Online -Name \"Language.OCR~~~en-US~0.0.1.0\" (or zh-CN).".to_string(),
        ));
    }

    let find_matching = |req: &str| -> Option<Language> {
        let lower = req.trim().to_ascii_lowercase();
        if lower.is_empty() {
            return None;
        }
        if let Some(exact) = langs.iter().find(|l| {
            l.LanguageTag()
                .map(|t| t.to_string().to_ascii_lowercase() == lower)
                .unwrap_or(false)
        }) {
            return Some(exact.clone());
        }
        let prefix = lower.split('-').next().unwrap_or(&lower);
        langs
            .iter()
            .find(|l| {
                l.LanguageTag()
                    .map(|t| {
                        let tl = t.to_string().to_ascii_lowercase();
                        tl == prefix || tl.starts_with(&format!("{prefix}-"))
                    })
                    .unwrap_or(false)
            })
            .cloned()
    };

    // Prioritize CJK recognizer if requested (Chinese OCR pack recognizes mixed Chinese + English well)
    let mut ordered_reqs: Vec<&String> = Vec::new();
    for req in requested_languages {
        let l = req.trim().to_ascii_lowercase();
        if l.starts_with("zh") || l.starts_with("ja") || l.starts_with("ko") {
            ordered_reqs.push(req);
        }
    }
    for req in requested_languages {
        if !ordered_reqs.iter().any(|r| *r == req) {
            ordered_reqs.push(req);
        }
    }

    for req in ordered_reqs {
        if let Some(lang) = find_matching(req) {
            if let Ok(engine) = OcrEngine::TryCreateFromLanguage(&lang) {
                return Ok(engine);
            }
        }
    }

    if let Ok(engine) = OcrEngine::TryCreateFromUserProfileLanguages() {
        return Ok(engine);
    }

    for lang in langs {
        if let Ok(engine) = OcrEngine::TryCreateFromLanguage(&lang) {
            return Ok(engine);
        }
    }

    Err(EngineError::ExecutionFailed(
        "Unable to initialize Windows.Media.Ocr engine.".to_string(),
    ))
}

fn rgba_to_software_bitmap(img: &RgbaImage) -> Result<SoftwareBitmap, EngineError> {
    let byte_len = (img.width as usize) * (img.height as usize) * 4;
    let buf = Buffer::Create(byte_len as u32)
        .map_err(|e| EngineError::ExecutionFailed(format!("WinRT Buffer::Create failed: {e}")))?;
    buf.SetLength(byte_len as u32)
        .map_err(|e| EngineError::ExecutionFailed(format!("Buffer::SetLength failed: {e}")))?;

    let ibuf: IBuffer = windows::core::Interface::cast(&buf)
        .map_err(|e| EngineError::ExecutionFailed(format!("IBuffer cast failed: {e}")))?;

    // Write BGRA pixels directly into IBuffer via IBufferByteAccess
    unsafe {
        use windows::Win32::System::WinRT::IBufferByteAccess;
        let access: IBufferByteAccess = windows::core::Interface::cast(&ibuf)
            .map_err(|e| EngineError::ExecutionFailed(format!("IBufferByteAccess cast failed: {e}")))?;
        let ptr = access
            .Buffer()
            .map_err(|e| EngineError::ExecutionFailed(format!("IBufferByteAccess::Buffer failed: {e}")))?;
        let dst = std::slice::from_raw_parts_mut(ptr, byte_len);
        for (src, d) in img.data.chunks_exact(4).zip(dst.chunks_exact_mut(4)) {
            d[0] = src[2]; // B
            d[1] = src[1]; // G
            d[2] = src[0]; // R
            d[3] = src[3]; // A
        }
    }

    SoftwareBitmap::CreateCopyWithAlphaFromBuffer(
        &ibuf,
        BitmapPixelFormat::Bgra8,
        img.width as i32,
        img.height as i32,
        BitmapAlphaMode::Premultiplied,
    )
    .map_err(|e| EngineError::ExecutionFailed(format!("SoftwareBitmap creation failed: {e}")))
}

pub fn available_language_tags() -> Vec<String> {
    let _ = unsafe { RoInitialize(RO_INIT_MULTITHREADED) };
    let Ok(available) = OcrEngine::AvailableRecognizerLanguages() else {
        return Vec::new();
    };
    available
        .into_iter()
        .filter_map(|l| l.LanguageTag().ok().map(|t| t.to_string()))
        .collect()
}

pub fn find_text(
    query: Option<&str>,
    app_query: Option<&str>,
    exact: bool,
    languages: Option<&[String]>,
    zone: &str,
    fast: bool,
) -> Result<String, EngineError> {
    let start = Instant::now();
    let _ = unsafe { RoInitialize(RO_INIT_MULTITHREADED) };

    let resolved_languages: Vec<String> = match languages {
        Some(l) if !l.is_empty() => l.to_vec(),
        _ => vec!["zh-Hans".to_string(), "en-US".to_string()],
    };
    let use_fast = effective_mode(fast, &resolved_languages) == OCRSpeedMode::Fast;
    let capture_dim = recommended_capture_dim(use_fast);

    let captured = screen_engine::capture_raw_image(
        "window",
        app_query,
        None,
        None,
        capture_dim,
    )?;

    let norm_zone = zone.trim().to_ascii_lowercase();
    let (ocr_img, target_logical_frame) = if !norm_zone.is_empty() && norm_zone != "full" {
        let (cx, cy, cw, ch) = crop_pixel_rect(captured.image.width, captured.image.height, &norm_zone);
        (
            crop_rgba_image(&captured.image, cx, cy, cw, ch),
            crop_logical_rect(captured.logical_frame, &norm_zone),
        )
    } else {
        (captured.image, captured.logical_frame)
    };

    let bitmap = rgba_to_software_bitmap(&ocr_img)?;
    let engine = select_winrt_ocr_engine(&resolved_languages)?;
    let ocr_result = engine
        .RecognizeAsync(&bitmap)
        .map_err(|e| EngineError::ExecutionFailed(format!("WinRT OCR RecognizeAsync failed: {e}")))?
        .get()
        .map_err(|e| EngineError::ExecutionFailed(format!("WinRT OCR failed: {e}")))?;

    let lines_view = ocr_result
        .Lines()
        .map_err(|e| EngineError::ExecutionFailed(format!("WinRT OCR Lines failed: {e}")))?;

    let query_lower = query.map(|q| q.trim().to_ascii_lowercase()).unwrap_or_default();
    let has_query = !query_lower.is_empty();

    let img_w = (ocr_img.width as f64).max(1.0);
    let img_h = (ocr_img.height as f64).max(1.0);

    let mut raw_matches: Vec<(String, Rect, f32)> = Vec::new();
    for line in lines_view {
        let Ok(words) = line.Words() else { continue };
        let mut word_texts: Vec<String> = Vec::new();
        let mut min_x = f64::MAX;
        let mut min_y = f64::MAX;
        let mut max_x = f64::MIN;
        let mut max_y = f64::MIN;

        for word in words {
            if let Ok(t) = word.Text() {
                word_texts.push(t.to_string());
            }
            if let Ok(br) = word.BoundingRect() {
                min_x = min_x.min(br.X as f64);
                min_y = min_y.min(br.Y as f64);
                max_x = max_x.max((br.X + br.Width) as f64);
                max_y = max_y.max((br.Y + br.Height) as f64);
            }
        }

        let joined = if word_texts.is_empty() {
            line.Text().map(|t| t.to_string()).unwrap_or_default()
        } else {
            word_texts.join(" ")
        };
        let cleaned = clean_cjk_ocr_spaces(&joined);
        if cleaned.is_empty() || min_x >= max_x || min_y >= max_y {
            continue;
        }

        if has_query {
            let lower_text = cleaned.to_ascii_lowercase();
            let matched = if exact {
                lower_text == query_lower
            } else {
                lower_text.contains(&query_lower)
            };
            if !matched {
                continue;
            }
        }

        let lx = target_logical_frame.min_x() + (min_x / img_w) * target_logical_frame.width;
        let ly = target_logical_frame.min_y() + (min_y / img_h) * target_logical_frame.height;
        let lw = ((max_x - min_x) / img_w) * target_logical_frame.width;
        let lh = ((max_y - min_y) / img_h) * target_logical_frame.height;

        raw_matches.push((cleaned, Rect::new(lx, ly, lw, lh), 0.95));
    }

    raw_matches.sort_by(|lhs, rhs| {
        if (lhs.1.min_y() - rhs.1.min_y()).abs() > 10.0 {
            lhs.1
                .min_y()
                .partial_cmp(&rhs.1.min_y())
                .unwrap_or(std::cmp::Ordering::Equal)
        } else {
            lhs.1
                .min_x()
                .partial_cmp(&rhs.1.min_x())
                .unwrap_or(std::cmp::Ordering::Equal)
        }
    });

    let mut recognized: Vec<StoredOCRElement> = Vec::new();
    for (idx, (text, rect, conf)) in raw_matches.into_iter().take(80).enumerate() {
        recognized.push(StoredOCRElement {
            element_ref: format!("@t{}", idx + 1),
            text,
            frame: rect,
            confidence: conf,
            app_name: captured.app_name.clone(),
            bundle_id: captured.bundle_id.clone(),
            pid: captured.pid,
            window_id: captured.window_id,
            window_frame: Some(captured.logical_frame),
        });
    }

    ElementStore::shared().replace_ocr_elements(recognized.clone());
    let elapsed_ms = start.elapsed().as_millis() as u64;
    let zone_tag = if norm_zone.is_empty() {
        "full"
    } else {
        norm_zone.as_str()
    };
    let header = format!(
        "ocr {} zone={zone_tag} fast={use_fast} matches={} elapsed_ms={elapsed_ms}",
        captured.description,
        recognized.len()
    );
    if recognized.is_empty() {
        return Ok(format!("{header}\n(no text matched)"));
    }

    let mut out = Vec::with_capacity(recognized.len() + 1);
    out.push(header);
    for item in recognized {
        let cx = item.frame.mid_x().round() as i64;
        let cy = item.frame.mid_y().round() as i64;
        let w = item.frame.width.round() as i64;
        let h = item.frame.height.round() as i64;
        let safe_text = item.text.replace('"', "'");
        out.push(format!(
            "{} \"{}\" ({cx},{cy} {w}x{h}) conf={:.2}",
            item.element_ref, safe_text, item.confidence
        ));
    }
    Ok(out.join("\n"))
}
