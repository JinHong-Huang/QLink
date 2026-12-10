//! Cross-platform OS mouse & keyboard input injection:
//! - Windows: native Win32 `SendInput`
//! - Linux: pure-Rust X11 `XTEST` (+ Wayland `ydotool` fallback)
//! - macOS: native `CoreGraphics` `CGEventPost`

use std::sync::atomic::{AtomicU32, Ordering};

use crate::InputEvent;

static LAST_FRAME_W: AtomicU32 = AtomicU32::new(0);
static LAST_FRAME_H: AtomicU32 = AtomicU32::new(0);

/// Record the active remote-desktop stream dimensions so absolute pointer coordinates from the
/// controller's `<canvas>` map accurately onto the host screen across HiDPI scaling.
pub fn set_active_desktop_dims(width: u32, height: u32) {
    if width > 0 && height > 0 {
        LAST_FRAME_W.store(width, Ordering::Relaxed);
        LAST_FRAME_H.store(height, Ordering::Relaxed);
    }
}

pub fn active_desktop_dims() -> (u32, u32) {
    (
        LAST_FRAME_W.load(Ordering::Relaxed),
        LAST_FRAME_H.load(Ordering::Relaxed),
    )
}

/// Inject an interactive mouse/keyboard event into the local host OS.
pub fn inject_input_event(ev: &InputEvent) {
    let (fw, fh) = active_desktop_dims();

    #[cfg(target_os = "windows")]
    {
        crate::platform_win::inject_input_win(ev, fw, fh);
    }

    #[cfg(target_os = "linux")]
    {
        crate::platform_linux::inject_input_linux(ev, fw, fh);
    }

    #[cfg(target_os = "macos")]
    {
        inject_input_macos(ev, fw, fh);
    }
}

#[cfg(target_os = "macos")]
fn inject_input_macos(ev: &InputEvent, frame_w: u32, frame_h: u32) {
    use std::ffi::c_void;
    use std::sync::atomic::{AtomicI32, Ordering};

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct CGPoint {
        x: f64,
        y: f64,
    }

    #[link(name = "CoreGraphics", kind = "framework")]
    unsafe extern "C" {
        fn CGMainDisplayID() -> u32;
        fn CGDisplayPixelsWide(display: u32) -> usize;
        fn CGDisplayPixelsHigh(display: u32) -> usize;
        fn CGEventCreateMouseEvent(
            source: *const c_void,
            mouse_type: u32,
            mouse_cursor_position: CGPoint,
            mouse_button: u32,
        ) -> *mut c_void;
        fn CGEventCreateScrollWheelEvent(
            source: *const c_void,
            units: u32,
            wheel_count: u32,
            wheel1: i32,
            wheel2: i32,
        ) -> *mut c_void;
        fn CGEventCreateKeyboardEvent(
            source: *const c_void,
            virtual_key: u16,
            key_down: bool,
        ) -> *mut c_void;
        fn CGEventPost(tap: u32, event: *mut c_void);
    }

    #[link(name = "CoreFoundation", kind = "framework")]
    unsafe extern "C" {
        fn CFRelease(cf: *const c_void);
    }

    static LAST_X: AtomicI32 = AtomicI32::new(100);
    static LAST_Y: AtomicI32 = AtomicI32::new(100);

    unsafe {
        let did = CGMainDisplayID();
        let disp_w = CGDisplayPixelsWide(did).max(1) as f64;
        let disp_h = CGDisplayPixelsHigh(did).max(1) as f64;

        let post_and_release = |ev_ref: *mut c_void| {
            if !ev_ref.is_null() {
                CGEventPost(0, ev_ref); // kCGHIDEventTap = 0
                CFRelease(ev_ref as *const c_void);
            }
        };

        match *ev {
            InputEvent::MouseMove { x, y, relative } => {
                let (px, py) = if relative {
                    (
                        (LAST_X.load(Ordering::Relaxed) + x).clamp(0, disp_w as i32) as f64,
                        (LAST_Y.load(Ordering::Relaxed) + y).clamp(0, disp_h as i32) as f64,
                    )
                } else {
                    let sx = if frame_w > 0 {
                        (f64::from(x) / f64::from(frame_w)) * disp_w
                    } else {
                        f64::from(x)
                    };
                    let sy = if frame_h > 0 {
                        (f64::from(y) / f64::from(frame_h)) * disp_h
                    } else {
                        f64::from(y)
                    };
                    (sx.clamp(0.0, disp_w), sy.clamp(0.0, disp_h))
                };
                LAST_X.store(px.round() as i32, Ordering::Relaxed);
                LAST_Y.store(py.round() as i32, Ordering::Relaxed);
                // kCGEventMouseMoved = 5
                let e = CGEventCreateMouseEvent(std::ptr::null(), 5, CGPoint { x: px, y: py }, 0);
                post_and_release(e);
            }
            InputEvent::MouseButton { button, pressed } => {
                let pos = CGPoint {
                    x: f64::from(LAST_X.load(Ordering::Relaxed)),
                    y: f64::from(LAST_Y.load(Ordering::Relaxed)),
                };
                // LeftDown=1, LeftUp=2, RightDown=3, RightUp=4, OtherDown=25, OtherUp=26
                let (etype, mbtn) = match (button, pressed) {
                    (0, true) => (1u32, 0u32),
                    (0, false) => (2u32, 0u32),
                    (2, true) => (3u32, 1u32),
                    (2, false) => (4u32, 1u32),
                    (1, true) => (25u32, 2u32),
                    (1, false) => (26u32, 2u32),
                    _ => return,
                };
                let e = CGEventCreateMouseEvent(std::ptr::null(), etype, pos, mbtn);
                post_and_release(e);
            }
            InputEvent::MouseWheel { dx, dy } => {
                // kCGScrollEventUnitPixel = 0
                let e = CGEventCreateScrollWheelEvent(
                    std::ptr::null(),
                    0,
                    2,
                    -i32::from(dy),
                    -i32::from(dx),
                );
                post_and_release(e);
            }
            InputEvent::Key { scancode, pressed } => {
                if let Some(vk) = js_keycode_to_macos_vk(scancode) {
                    let e = CGEventCreateKeyboardEvent(std::ptr::null(), vk, pressed);
                    post_and_release(e);
                }
            }
            InputEvent::Text { .. } => {}
        }
    }
}

#[cfg(target_os = "macos")]
fn js_keycode_to_macos_vk(code: u32) -> Option<u16> {
    Some(match code {
        8 => 0x33,  // Backspace
        9 => 0x30,  // Tab
        13 => 0x24, // Return
        16 => 0x38, // Shift
        17 => 0x3B, // Control
        18 => 0x3A, // Option/Alt
        27 => 0x35, // Escape
        32 => 0x31, // Space
        37 => 0x7B, // Left
        38 => 0x7E, // Up
        39 => 0x7C, // Right
        40 => 0x7D, // Down
        46 => 0x75, // Forward Delete
        48 => 0x1D, // 0
        49 => 0x12, // 1
        50 => 0x13, // 2
        51 => 0x14, // 3
        52 => 0x15, // 4
        53 => 0x17, // 5
        54 => 0x16, // 6
        55 => 0x1A, // 7
        56 => 0x1C, // 8
        57 => 0x19, // 9
        65 => 0x00, // A
        66 => 0x0B, // B
        67 => 0x08, // C
        68 => 0x02, // D
        69 => 0x0E, // E
        70 => 0x03, // F
        71 => 0x05, // G
        72 => 0x04, // H
        73 => 0x22, // I
        74 => 0x26, // J
        75 => 0x28, // K
        76 => 0x25, // L
        77 => 0x2E, // M
        78 => 0x2D, // N
        79 => 0x1F, // O
        80 => 0x23, // P
        81 => 0x0C, // Q
        82 => 0x0F, // R
        83 => 0x01, // S
        84 => 0x11, // T
        85 => 0x20, // U
        86 => 0x09, // V
        87 => 0x0D, // W
        88 => 0x07, // X
        89 => 0x10, // Y
        90 => 0x06, // Z
        91 | 93 => 0x37, // Command
        _ => return None,
    })
}
