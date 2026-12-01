use std::collections::HashMap;
use std::sync::{LazyLock, Mutex};

use crate::geometry::{Point, Rect};

#[derive(Debug, Clone, PartialEq)]
pub struct StoredUIAElement {
    pub element_ref: String,
    pub hwnd: u64,
    pub runtime_id: Vec<i32>,
    pub role: String,
    pub raw_role: String,
    pub title: String,
    pub frame: Rect,
    pub app_name: String,
    pub bundle_id: String,
    pub pid: u32,
    pub is_password: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct StoredOCRElement {
    pub element_ref: String,
    pub text: String,
    pub frame: Rect,
    pub confidence: f32,
    pub app_name: String,
    pub bundle_id: String,
    pub pid: u32,
    pub window_id: u64,
    pub window_frame: Option<Rect>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct CaptureCoordinateMap {
    pub logical_frame: Rect,
    pub image_width: u32,
    pub image_height: u32,
    pub hash: String,
    pub app_name: String,
    pub bundle_id: String,
    pub pid: u32,
    pub window_id: u64,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ResolvedImageTarget {
    pub point: Point,
    pub app_name: String,
    pub bundle_id: String,
    pub pid: u32,
    pub window_id: u64,
    pub window_frame: Option<Rect>,
}

#[derive(Debug, Clone)]
pub enum ResolvedTarget {
    Uia(StoredUIAElement, Point),
    Ocr(StoredOCRElement, Point),
    Captured(ResolvedImageTarget),
    Point(Point),
}

#[derive(Default)]
struct StoreInner {
    uia_elements: HashMap<String, StoredUIAElement>,
    ocr_elements: HashMap<String, StoredOCRElement>,
    last_capture: Option<CaptureCoordinateMap>,
}

pub struct ElementStore {
    inner: Mutex<StoreInner>,
}

pub static SHARED_ELEMENT_STORE: LazyLock<ElementStore> = LazyLock::new(ElementStore::new);

impl ElementStore {
    pub fn new() -> Self {
        Self {
            inner: Mutex::new(StoreInner::default()),
        }
    }

    pub fn shared() -> &'static ElementStore {
        &SHARED_ELEMENT_STORE
    }

    pub fn replace_uia_elements(&self, items: Vec<StoredUIAElement>) {
        let mut guard = self.inner.lock().unwrap();
        let mut map = HashMap::with_capacity(items.len());
        for item in items {
            map.insert(item.element_ref.clone(), item);
        }
        guard.uia_elements = map;
    }

    pub fn get_uia_element(&self, element_ref: &str) -> Option<StoredUIAElement> {
        let norm = Self::normalize_ref(element_ref);
        let guard = self.inner.lock().unwrap();
        guard.uia_elements.get(&norm).cloned()
    }

    pub fn all_uia_elements(&self) -> Vec<StoredUIAElement> {
        let guard = self.inner.lock().unwrap();
        let mut items: Vec<StoredUIAElement> = guard.uia_elements.values().cloned().collect();
        items.sort_by_key(|e| Self::ref_index(&e.element_ref));
        items
    }

    pub fn replace_ocr_elements(&self, items: Vec<StoredOCRElement>) {
        let mut guard = self.inner.lock().unwrap();
        let mut map = HashMap::with_capacity(items.len());
        for item in items {
            map.insert(item.element_ref.clone(), item);
        }
        guard.ocr_elements = map;
    }

    pub fn get_ocr_element(&self, element_ref: &str) -> Option<StoredOCRElement> {
        let norm = Self::normalize_ref(element_ref);
        let guard = self.inner.lock().unwrap();
        guard.ocr_elements.get(&norm).cloned()
    }

    pub fn set_last_capture(&self, capture: CaptureCoordinateMap) {
        let mut guard = self.inner.lock().unwrap();
        guard.last_capture = Some(capture);
    }

    pub fn get_last_capture(&self) -> Option<CaptureCoordinateMap> {
        let guard = self.inner.lock().unwrap();
        guard.last_capture.clone()
    }

    pub fn resolve_image_point(&self, image_x: f64, image_y: f64) -> Option<Point> {
        let capture = self.get_last_capture()?;
        Some(Self::image_point_to_logical_point(image_x, image_y, &capture))
    }

    pub fn resolve_image_target(&self, image_x: f64, image_y: f64) -> Option<ResolvedImageTarget> {
        let capture = self.get_last_capture()?;
        let pt = Self::image_point_to_logical_point(image_x, image_y, &capture);
        Some(ResolvedImageTarget {
            point: pt,
            app_name: capture.app_name,
            bundle_id: capture.bundle_id,
            pid: capture.pid,
            window_id: capture.window_id,
            window_frame: Some(capture.logical_frame),
        })
    }

    pub fn reset(&self) {
        let mut guard = self.inner.lock().unwrap();
        guard.uia_elements.clear();
        guard.ocr_elements.clear();
        guard.last_capture = None;
    }

    pub fn normalize_ref(raw: &str) -> String {
        let trimmed = raw.trim();
        if trimmed.starts_with('@') {
            trimmed.to_string()
        } else {
            format!("@{trimmed}")
        }
    }

    fn ref_index(raw: &str) -> usize {
        let digits: String = raw.chars().skip_while(|c| !c.is_ascii_digit()).collect();
        digits.parse::<usize>().unwrap_or(usize::MAX)
    }

    pub fn image_point_to_logical_point(
        image_x: f64,
        image_y: f64,
        capture: &CaptureCoordinateMap,
    ) -> Point {
        let safe_w = (capture.image_width as f64).max(1.0);
        let safe_h = (capture.image_height as f64).max(1.0);
        let ratio_x = image_x / safe_w;
        let ratio_y = image_y / safe_h;
        Point::new(
            capture.logical_frame.min_x() + ratio_x * capture.logical_frame.width,
            capture.logical_frame.min_y() + ratio_y * capture.logical_frame.height,
        )
    }
}
