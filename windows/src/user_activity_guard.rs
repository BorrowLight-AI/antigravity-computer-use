use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::mpsc;
use std::thread::{self, JoinHandle};
use std::time::Duration;

use windows::Win32::Foundation::{LPARAM, LRESULT, WPARAM};
use windows::Win32::System::SystemInformation::{GetTickCount, GetTickCount64};
use windows::Win32::System::Threading::GetCurrentThreadId;
use windows::Win32::UI::Input::KeyboardAndMouse::{GetLastInputInfo, LASTINPUTINFO, VK_ESCAPE};
use windows::Win32::UI::WindowsAndMessaging::{
    CallNextHookEx, DispatchMessageW, GetMessageW, PostThreadMessageW, SetWindowsHookExW,
    TranslateMessage, UnhookWindowsHookEx, HHOOK, KBDLLHOOKSTRUCT, MSG, MSLLHOOKSTRUCT,
    WH_KEYBOARD_LL, WH_MOUSE_LL, WM_KEYDOWN, WM_QUIT, WM_SYSKEYDOWN,
};

pub const SYNTHETIC_EVENT_TAG: usize = 0x4147_4355; // "AGCU"
pub const DEFAULT_IDLE_THRESHOLD_MS: u64 = 350;
pub const DEFAULT_MAX_WAIT_MS: u64 = 15_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum UserYieldDecision {
    Ready,
    UserBusy { waited_ms: u64 },
    AbortedByUser,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HookEventDisposition {
    PassSynthetic,
    AbortByEscape,
    SuppressHumanPointer,
    RecordHumanActivity,
    Ignore,
}

static HOOK_STARTED: AtomicBool = AtomicBool::new(false);
static ATOMIC_GUARD_ACTIVE: AtomicBool = AtomicBool::new(false);
static ABORTED_BY_USER: AtomicBool = AtomicBool::new(false);
static SAW_SYNTHETIC_EVENT: AtomicBool = AtomicBool::new(false);
static LAST_HUMAN_TICK_MS: AtomicU64 = AtomicU64::new(0);
static HOOK_ACTIVE_COUNT: AtomicU32 = AtomicU32::new(0);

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
    let val = std::env::var("AG_CU_USER_YIELD").ok();
    resolve_enabled(val.as_deref())
}

pub fn resolve_max_wait_ms(env_value: Option<&str>) -> u64 {
    let Some(raw) = env_value.map(str::trim).filter(|s| !s.is_empty()) else {
        return DEFAULT_MAX_WAIT_MS;
    };
    raw.parse::<u64>()
        .map(|v| v.clamp(500, 60_000))
        .unwrap_or(DEFAULT_MAX_WAIT_MS)
}

pub fn max_wait_ms() -> u64 {
    let val = std::env::var("AG_CU_YIELD_MAX_WAIT_MS").ok();
    resolve_max_wait_ms(val.as_deref())
}

pub fn classify_hook_event(
    is_mouse: bool,
    is_key_down: bool,
    vk_code: u32,
    extra_info: usize,
    atomic_guard_active: bool,
) -> HookEventDisposition {
    if extra_info == SYNTHETIC_EVENT_TAG {
        return HookEventDisposition::PassSynthetic;
    }
    if !is_mouse {
        if is_key_down {
            if vk_code == VK_ESCAPE.0 as u32 {
                return HookEventDisposition::AbortByEscape;
            }
            return HookEventDisposition::RecordHumanActivity;
        }
        return HookEventDisposition::Ignore;
    }
    if atomic_guard_active {
        HookEventDisposition::SuppressHumanPointer
    } else {
        HookEventDisposition::RecordHumanActivity
    }
}

pub fn wait_for_user_idle<FSec, FAbort, FSleep>(
    idle_threshold_ms: u64,
    max_wait: u64,
    poll_interval_ms: u64,
    mut seconds_since_human_input: FSec,
    mut is_aborted: FAbort,
    mut sleep_ms: FSleep,
) -> UserYieldDecision
where
    FSec: FnMut() -> f64,
    FAbort: FnMut() -> bool,
    FSleep: FnMut(u64),
{
    let threshold_sec = (idle_threshold_ms as f64) / 1000.0;
    let mut waited_ms = 0u64;
    loop {
        if is_aborted() {
            return UserYieldDecision::AbortedByUser;
        }
        if seconds_since_human_input() >= threshold_sec {
            return UserYieldDecision::Ready;
        }
        if waited_ms >= max_wait {
            return UserYieldDecision::UserBusy { waited_ms };
        }
        let step = poll_interval_ms.max(1).min(max_wait - waited_ms);
        sleep_ms(step);
        waited_ms += step;
    }
}

pub fn seconds_since_system_hid_input() -> f64 {
    let mut lii = LASTINPUTINFO {
        cbSize: std::mem::size_of::<LASTINPUTINFO>() as u32,
        dwTime: 0,
    };
    if unsafe { GetLastInputInfo(&mut lii) }.as_bool() {
        let now = unsafe { GetTickCount() };
        let elapsed_ms = now.wrapping_sub(lii.dwTime);
        return (elapsed_ms as f64) / 1000.0;
    }
    f64::MAX
}

unsafe extern "system" fn low_level_mouse_proc(
    code: i32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    if code >= 0 {
        let info = &*(lparam.0 as *const MSLLHOOKSTRUCT);
        let disp = classify_hook_event(
            true,
            false,
            0,
            info.dwExtraInfo,
            ATOMIC_GUARD_ACTIVE.load(Ordering::Acquire),
        );
        match disp {
            HookEventDisposition::PassSynthetic => {
                return CallNextHookEx(None, code, wparam, lparam);
            }
            HookEventDisposition::SuppressHumanPointer => {
                LAST_HUMAN_TICK_MS.store(GetTickCount64(), Ordering::Release);
                return LRESULT(1);
            }
            HookEventDisposition::RecordHumanActivity => {
                LAST_HUMAN_TICK_MS.store(GetTickCount64(), Ordering::Release);
            }
            HookEventDisposition::AbortByEscape | HookEventDisposition::Ignore => {}
        }
    }
    CallNextHookEx(None, code, wparam, lparam)
}

unsafe extern "system" fn low_level_keyboard_proc(
    code: i32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    if code >= 0 {
        let info = &*(lparam.0 as *const KBDLLHOOKSTRUCT);
        let msg = wparam.0 as u32;
        let is_key_down = msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN;
        let disp = classify_hook_event(
            false,
            is_key_down,
            info.vkCode,
            info.dwExtraInfo,
            ATOMIC_GUARD_ACTIVE.load(Ordering::Acquire),
        );
        match disp {
            HookEventDisposition::PassSynthetic => {
                return CallNextHookEx(None, code, wparam, lparam);
            }
            HookEventDisposition::AbortByEscape => {
                ABORTED_BY_USER.store(true, Ordering::Release);
                LAST_HUMAN_TICK_MS.store(GetTickCount64(), Ordering::Release);
                return LRESULT(1);
            }
            HookEventDisposition::RecordHumanActivity => {
                LAST_HUMAN_TICK_MS.store(GetTickCount64(), Ordering::Release);
            }
            HookEventDisposition::SuppressHumanPointer | HookEventDisposition::Ignore => {}
        }
    }
    CallNextHookEx(None, code, wparam, lparam)
}

pub struct InputTransactionGuard {
    hook_tid: Option<u32>,
    thread_handle: Option<JoinHandle<()>>,
}

impl InputTransactionGuard {
    pub fn new() -> Self {
        Self {
            hook_tid: None,
            thread_handle: None,
        }
    }

    pub fn is_aborted_by_user(&self) -> bool {
        ABORTED_BY_USER.load(Ordering::Acquire)
    }

    pub fn mark_synthetic_posted(&self) {
        SAW_SYNTHETIC_EVENT.store(true, Ordering::Release);
    }

    pub fn start(&mut self) {
        if self.thread_handle.is_some() {
            return;
        }
        ABORTED_BY_USER.store(false, Ordering::Release);
        ATOMIC_GUARD_ACTIVE.store(false, Ordering::Release);
        SAW_SYNTHETIC_EVENT.store(false, Ordering::Release);
        LAST_HUMAN_TICK_MS.store(0, Ordering::Release);
        HOOK_STARTED.store(true, Ordering::Release);

        let (ready_tx, ready_rx) = mpsc::channel::<u32>();
        let Ok(handle) = thread::Builder::new()
            .name("ag-cu-input-guard".to_string())
            .spawn(move || unsafe {
                let tid = GetCurrentThreadId();
                let mouse_hook: Option<HHOOK> =
                    SetWindowsHookExW(WH_MOUSE_LL, Some(low_level_mouse_proc), None, 0).ok();
                let kbd_hook: Option<HHOOK> =
                    SetWindowsHookExW(WH_KEYBOARD_LL, Some(low_level_keyboard_proc), None, 0).ok();
                let count = (mouse_hook.is_some() as u32) + (kbd_hook.is_some() as u32);
                HOOK_ACTIVE_COUNT.store(count, Ordering::Release);
                let _ = ready_tx.send(tid);

                let mut msg = MSG::default();
                while HOOK_STARTED.load(Ordering::Acquire) && GetMessageW(&mut msg, None, 0, 0).as_bool() {
                    let _ = TranslateMessage(&msg);
                    DispatchMessageW(&msg);
                }

                if let Some(h) = mouse_hook {
                    let _ = UnhookWindowsHookEx(h);
                }
                if let Some(h) = kbd_hook {
                    let _ = UnhookWindowsHookEx(h);
                }
                HOOK_ACTIVE_COUNT.store(0, Ordering::Release);
            }) else {
            return;
        };

        if let Ok(tid) = ready_rx.recv_timeout(Duration::from_millis(200)) {
            self.hook_tid = Some(tid);
        }
        self.thread_handle = Some(handle);
    }

    pub fn stop(&mut self) {
        ATOMIC_GUARD_ACTIVE.store(false, Ordering::Release);
        HOOK_STARTED.store(false, Ordering::Release);
        if let Some(tid) = self.hook_tid.take() {
            unsafe {
                let _ = PostThreadMessageW(tid, WM_QUIT, WPARAM(0), LPARAM(0));
            }
        }
        if let Some(handle) = self.thread_handle.take() {
            let _ = handle.join();
        }
    }

    pub fn ensure_user_idle<FStart, FEnd>(
        &self,
        idle_threshold_ms: u64,
        max_wait: u64,
        on_yield_start: FStart,
        on_yield_end: FEnd,
    ) -> UserYieldDecision
    where
        FStart: FnOnce(),
        FEnd: FnOnce(),
    {
        if !is_enabled() {
            return if self.is_aborted_by_user() {
                UserYieldDecision::AbortedByUser
            } else {
                UserYieldDecision::Ready
            };
        }

        let mut on_start = Some(on_yield_start);
        let mut yielded = false;
        let decision = wait_for_user_idle(
            idle_threshold_ms,
            max_wait,
            50,
            || self.seconds_since_last_human_input(),
            || self.is_aborted_by_user(),
            |ms| {
                if !yielded {
                    yielded = true;
                    if let Some(cb) = on_start.take() {
                        cb();
                    }
                }
                if ms > 0 {
                    thread::sleep(Duration::from_millis(ms));
                }
            },
        );
        if yielded {
            on_yield_end();
        }
        decision
    }

    pub fn with_atomic_input_guard<T, F: FnOnce() -> T>(&self, body: F) -> T {
        ATOMIC_GUARD_ACTIVE.store(true, Ordering::Release);
        SAW_SYNTHETIC_EVENT.store(true, Ordering::Release);
        struct Reset;
        impl Drop for Reset {
            fn drop(&mut self) {
                ATOMIC_GUARD_ACTIVE.store(false, Ordering::Release);
            }
        }
        let _reset = Reset;
        body()
    }

    fn seconds_since_last_human_input(&self) -> f64 {
        let has_hooks = HOOK_ACTIVE_COUNT.load(Ordering::Acquire) > 0;
        let human_tick = LAST_HUMAN_TICK_MS.load(Ordering::Acquire);
        let used_synthetic = SAW_SYNTHETIC_EVENT.load(Ordering::Acquire);

        let hook_elapsed = if human_tick > 0 {
            let now = unsafe { GetTickCount64() };
            (now.saturating_sub(human_tick) as f64) / 1000.0
        } else {
            f64::MAX
        };

        if has_hooks && used_synthetic {
            return hook_elapsed;
        }
        hook_elapsed.min(seconds_since_system_hid_input())
    }
}

impl Drop for InputTransactionGuard {
    fn drop(&mut self) {
        self.stop();
    }
}
