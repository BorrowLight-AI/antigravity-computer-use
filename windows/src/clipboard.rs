use std::ffi::c_void;
use std::ptr::{copy_nonoverlapping, null_mut};
use std::thread;
use std::time::Duration;

use windows::Win32::Foundation::{HANDLE, HGLOBAL};
use windows::Win32::System::DataExchange::{
    CloseClipboard, EmptyClipboard, GetClipboardData, IsClipboardFormatAvailable, OpenClipboard,
    SetClipboardData,
};
use windows::Win32::System::Memory::{GlobalAlloc, GlobalLock, GlobalUnlock, GMEM_MOVEABLE};

const CF_UNICODETEXT_FMT: u32 = 13;

use crate::error::EngineError;

fn open_clipboard_with_retry() -> Result<(), EngineError> {
    for attempt in 0..10 {
        if unsafe { OpenClipboard(None) }.is_ok() {
            return Ok(());
        }
        if attempt < 9 {
            thread::sleep(Duration::from_millis(5));
        }
    }
    Err(EngineError::ExecutionFailed(
        "Failed to open Windows clipboard (busy).".to_string(),
    ))
}

struct ClipboardGuard;
impl Drop for ClipboardGuard {
    fn drop(&mut self) {
        unsafe {
            let _ = CloseClipboard();
        }
    }
}

pub fn read_text() -> Result<String, EngineError> {
    open_clipboard_with_retry()?;
    let _guard = ClipboardGuard;

    if unsafe { IsClipboardFormatAvailable(CF_UNICODETEXT_FMT) }.is_err() {
        return Ok(String::new());
    }

    let handle = unsafe { GetClipboardData(CF_UNICODETEXT_FMT) }
        .map_err(|e| EngineError::ExecutionFailed(format!("GetClipboardData failed: {e}")))?;
    if handle.is_invalid() || handle.0.is_null() {
        return Ok(String::new());
    }

    let hglobal = HGLOBAL(handle.0);
    let ptr = unsafe { GlobalLock(hglobal) } as *const u16;
    if ptr.is_null() {
        return Ok(String::new());
    }

    let mut len = 0usize;
    unsafe {
        while *ptr.add(len) != 0 {
            len += 1;
            if len > 16 * 1024 * 1024 {
                break;
            }
        }
    }
    let slice = unsafe { std::slice::from_raw_parts(ptr, len) };
    let text = String::from_utf16_lossy(slice);
    unsafe {
        let _ = GlobalUnlock(hglobal);
    }
    Ok(text)
}

pub fn write_text(text: &str) -> Result<(), EngineError> {
    let utf16: Vec<u16> = text.encode_utf16().chain(std::iter::once(0)).collect();
    let byte_len = utf16.len() * std::mem::size_of::<u16>();

    open_clipboard_with_retry()?;
    let _guard = ClipboardGuard;

    unsafe { EmptyClipboard() }
        .map_err(|e| EngineError::ExecutionFailed(format!("EmptyClipboard failed: {e}")))?;

    let hmem = unsafe { GlobalAlloc(GMEM_MOVEABLE, byte_len) }
        .map_err(|e| EngineError::ExecutionFailed(format!("GlobalAlloc failed: {e}")))?;
    if hmem.0.is_null() {
        return Err(EngineError::ExecutionFailed(
            "GlobalAlloc returned null for clipboard write.".to_string(),
        ));
    }

    let ptr = unsafe { GlobalLock(hmem) } as *mut u16;
    if ptr.is_null() {
        return Err(EngineError::ExecutionFailed(
            "GlobalLock failed for clipboard write.".to_string(),
        ));
    }
    unsafe {
        copy_nonoverlapping(utf16.as_ptr(), ptr, utf16.len());
        let _ = GlobalUnlock(hmem);
    }

    let res = unsafe { SetClipboardData(CF_UNICODETEXT_FMT, HANDLE(hmem.0 as *mut c_void)) };
    if res.is_err() {
        return Err(EngineError::ExecutionFailed(
            "SetClipboardData failed.".to_string(),
        ));
    }
    // Ownership of hmem transfers to Windows upon successful SetClipboardData.
    let _ = null_mut::<c_void>();
    Ok(())
}
