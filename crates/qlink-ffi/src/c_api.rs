//! Desktop C-ABI exports for Flutter runners (macOS / Linux / Windows).
//!
//! - `qlink_ffi_start_session_raw`: streams raw Annex-B HEVC/H.264/JPEG payloads directly into
//!   native hardware decoders (macOS `VTDecompressionSession` -> zero-copy `CVPixelBuffer`).
//! - `qlink_ffi_start_session_rgba`: decodes H.264 (OpenH264 SIMD) / JPEG into RGBA8888 pixel
//!   buffers inside `qlink-ffi`, automatically negotiating H.264 if the host starts with HEVC.

use std::collections::VecDeque;
use std::ffi::{CStr, CString, c_char, c_void};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex as StdMutex};
use std::time::{Duration, Instant};

use openh264::OpenH264API;
use openh264::decoder::{Decoder, DecoderConfig, Flush};
use openh264::formats::YUVSource;
use parking_lot::Mutex;

use crate::{RemoteSessionConfig, SessionCallbacks, session_manager};

pub type OnCStrCallback = unsafe extern "C" fn(user_data: *mut c_void, json_or_msg: *const c_char);
pub type OnRawVideoCallback = unsafe extern "C" fn(
    user_data: *mut c_void,
    kind: u8,
    width: u32,
    height: u32,
    ts_ms: u32,
    data: *const u8,
    len: usize,
);
pub type OnRgbaVideoCallback = unsafe extern "C" fn(
    user_data: *mut c_void,
    width: u32,
    height: u32,
    codec_label: *const c_char,
    rgba_ptr: *const u8,
    rgba_len: usize,
);

#[derive(Clone, Copy)]
struct UserPtr(usize);

impl UserPtr {
    fn as_ptr(self) -> *mut c_void {
        self.0 as *mut c_void
    }
}

fn cstr_to_string(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .ok()
        .map(ToOwned::to_owned)
}

fn emit_cstr(cb: Option<OnCStrCallback>, ud: UserPtr, msg: &str) {
    let Some(cb) = cb else { return };
    if let Ok(c) = CString::new(msg.replace('\0', " ")) {
        unsafe { cb(ud.as_ptr(), c.as_ptr()) };
    }
}

struct RawCallbacks {
    user_data: UserPtr,
    closed: AtomicBool,
    on_connected: Option<OnCStrCallback>,
    on_video_frame: Option<OnRawVideoCallback>,
    on_telemetry: Option<OnCStrCallback>,
    on_error: Option<OnCStrCallback>,
    on_closed: Option<OnCStrCallback>,
}

impl SessionCallbacks for RawCallbacks {
    fn on_connected(&self, peer_meta_json: &str) {
        if self.closed.load(Ordering::Acquire) {
            return;
        }
        emit_cstr(self.on_connected, self.user_data, peer_meta_json);
    }

    fn on_video_frame(&self, kind: u8, width: u32, height: u32, ts_ms: u32, payload: &[u8]) {
        if self.closed.load(Ordering::Acquire) {
            return;
        }
        if let Some(cb) = self.on_video_frame {
            unsafe {
                cb(
                    self.user_data.as_ptr(),
                    kind,
                    width,
                    height,
                    ts_ms,
                    payload.as_ptr(),
                    payload.len(),
                );
            }
        }
    }

    fn on_telemetry(&self, telemetry_json: &str) {
        if self.closed.load(Ordering::Acquire) {
            return;
        }
        emit_cstr(self.on_telemetry, self.user_data, telemetry_json);
    }

    fn on_error(&self, message: &str) {
        if self.closed.load(Ordering::Acquire) {
            return;
        }
        emit_cstr(self.on_error, self.user_data, message);
    }

    fn on_closed(&self, reason: &str) {
        if self.closed.swap(true, Ordering::AcqRel) {
            return;
        }
        emit_cstr(self.on_closed, self.user_data, reason);
    }
}

struct DecodePacket {
    kind: u8,
    payload: Vec<u8>,
}

struct DecodeQueueInner {
    packets: VecDeque<DecodePacket>,
    closed: bool,
}

struct DecodeQueue {
    inner: StdMutex<DecodeQueueInner>,
    cond: Condvar,
}

impl DecodeQueue {
    fn new() -> Self {
        Self {
            inner: StdMutex::new(DecodeQueueInner {
                packets: VecDeque::with_capacity(16),
                closed: false,
            }),
            cond: Condvar::new(),
        }
    }

    fn push(&self, pkt: DecodePacket) {
        let Ok(mut g) = self.inner.lock() else {
            return;
        };
        if g.closed {
            return;
        }
        // Jump straight to fresh keyframes (1) or JPEG frames (0) to eliminate stale latency.
        if pkt.kind == 1 || pkt.kind == 0 || g.packets.len() >= 60 {
            g.packets.clear();
        }
        g.packets.push_back(pkt);
        self.cond.notify_one();
    }

    fn pop_with_backlog(&self) -> Option<(DecodePacket, usize)> {
        let mut g = self.inner.lock().ok()?;
        while g.packets.is_empty() && !g.closed {
            g = self.cond.wait(g).ok()?;
        }
        let pkt = g.packets.pop_front()?;
        let remaining = g.packets.len();
        Some((pkt, remaining))
    }

    fn close(&self) {
        if let Ok(mut g) = self.inner.lock() {
            g.closed = true;
            g.packets.clear();
        }
        self.cond.notify_all();
    }
}

struct RgbaCallbacks {
    user_data: UserPtr,
    closed: AtomicBool,
    queue: Arc<DecodeQueue>,
    decode_thread: Mutex<Option<std::thread::JoinHandle<()>>>,
    on_connected: Option<OnCStrCallback>,
    on_telemetry: Option<OnCStrCallback>,
    on_error: Option<OnCStrCallback>,
    on_closed: Option<OnCStrCallback>,
}

impl SessionCallbacks for RgbaCallbacks {
    fn on_connected(&self, peer_meta_json: &str) {
        if self.closed.load(Ordering::Acquire) {
            return;
        }
        emit_cstr(self.on_connected, self.user_data, peer_meta_json);
    }

    fn on_video_frame(&self, kind: u8, _width: u32, _height: u32, _ts_ms: u32, payload: &[u8]) {
        if self.closed.load(Ordering::Acquire) {
            return;
        }
        self.queue.push(DecodePacket {
            kind,
            payload: payload.to_vec(),
        });
    }

    fn on_telemetry(&self, telemetry_json: &str) {
        if self.closed.load(Ordering::Acquire) {
            return;
        }
        emit_cstr(self.on_telemetry, self.user_data, telemetry_json);
    }

    fn on_error(&self, message: &str) {
        if self.closed.load(Ordering::Acquire) {
            return;
        }
        emit_cstr(self.on_error, self.user_data, message);
    }

    fn on_closed(&self, reason: &str) {
        if self.closed.swap(true, Ordering::AcqRel) {
            return;
        }
        // Close queue & join decode worker before notifying runner so user_data stays valid
        // for all rgba frame callbacks!
        self.queue.close();
        if let Some(th) = self.decode_thread.lock().take() {
            let _ = th.join();
        }
        emit_cstr(self.on_closed, self.user_data, reason);
    }
}

fn build_h264_decoder() -> Option<Decoder> {
    let cfg = DecoderConfig::new().flush_after_decode(Flush::NoFlush);
    Decoder::with_api_config(OpenH264API::from_source(), cfg).ok()
}

fn spawn_rgba_decode_worker(
    handle: Arc<AtomicU64>,
    user_data: UserPtr,
    queue: Arc<DecodeQueue>,
    on_rgba: Option<OnRgbaVideoCallback>,
) -> Option<std::thread::JoinHandle<()>> {
    std::thread::Builder::new()
        .name("qlink-ffi-rgba-dec".into())
        .spawn(move || {
            let mut h264_dec: Option<Decoder> = None;
            let mut waiting_for_key = true;
            let mut requested_jpeg = false;
            let mut h264_decoded_any = false;
            let mut h264_consecutive_errors: u32 = 0;
            let mut last_codec_req = Instant::now() - Duration::from_secs(5);
            let mut last_kf_req = Instant::now() - Duration::from_secs(5);
            let mut last_display_at = Instant::now() - Duration::from_secs(1);
            let mut rgba_buf: Vec<u8> = Vec::new();
            let h264_lbl = CString::new("H.264 SIMD").unwrap();
            let jpeg_lbl = CString::new("JPEG").unwrap();

            while let Some((pkt, remaining)) = queue.pop_with_backlog() {
                match pkt.kind {
                    3 | 4 => {
                        if !requested_jpeg && last_codec_req.elapsed() >= Duration::from_millis(1200) {
                            let h = handle.load(Ordering::Acquire);
                            if h != 0
                                && session_manager().send_policy_json(h, r#"{"codec":"h264"}"#)
                            {
                                last_codec_req = Instant::now();
                            }
                        }
                    }
                    1 | 2 => {
                        if requested_jpeg {
                            if last_codec_req.elapsed() >= Duration::from_millis(2000) {
                                let h = handle.load(Ordering::Acquire);
                                if h != 0
                                    && session_manager().send_policy_json(h, r#"{"codec":"jpeg"}"#)
                                {
                                    last_codec_req = Instant::now();
                                }
                            }
                            continue;
                        }
                        if pkt.kind == 2 && waiting_for_key {
                            if last_kf_req.elapsed() >= Duration::from_millis(400) {
                                last_kf_req = Instant::now();
                                let h = handle.load(Ordering::Acquire);
                                if h != 0 {
                                    session_manager().request_keyframe(h);
                                }
                            }
                            continue;
                        }
                        if h264_dec.is_none() {
                            h264_dec = build_h264_decoder();
                        }
                        let Some(ref mut dec) = h264_dec else {
                            h264_consecutive_errors = h264_consecutive_errors.saturating_add(1);
                            if !h264_decoded_any && h264_consecutive_errors >= 3 {
                                requested_jpeg = true;
                                last_codec_req = Instant::now();
                                let h = handle.load(Ordering::Acquire);
                                if h != 0 {
                                    session_manager().send_policy_json(h, r#"{"codec":"jpeg"}"#);
                                }
                            }
                            continue;
                        };
                        let payload = &pkt.payload;
                        let skip_rgba =
                            remaining > 0 && last_display_at.elapsed() < Duration::from_millis(80);
                        let dec_outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(
                            || match dec.decode(payload) {
                                Ok(Some(yuv)) => {
                                    if skip_rgba {
                                        Ok(Some((0usize, 0usize)))
                                    } else {
                                        let (w, h) = yuv.dimensions();
                                        if w >= 2 && h >= 2 {
                                            rgba_buf.resize(w * h * 4, 0);
                                            yuv.write_rgba8(&mut rgba_buf);
                                            Ok(Some((w, h)))
                                        } else {
                                            Ok(None)
                                        }
                                    }
                                }
                                Ok(None) => Ok(None),
                                Err(_) => Err(()),
                            },
                        ));
                        match dec_outcome {
                            Ok(Ok(Some((w, h)))) => {
                                waiting_for_key = false;
                                h264_consecutive_errors = 0;
                                h264_decoded_any = true;
                                if !skip_rgba && w >= 2 && h >= 2 {
                                    last_display_at = Instant::now();
                                    if let Some(cb) = on_rgba {
                                        unsafe {
                                            cb(
                                                user_data.as_ptr(),
                                                w as u32,
                                                h as u32,
                                                h264_lbl.as_ptr(),
                                                rgba_buf.as_ptr(),
                                                rgba_buf.len(),
                                            );
                                        }
                                    }
                                }
                            }
                            Ok(Ok(None)) => {}
                            Ok(Err(())) | Err(_) => {
                                h264_consecutive_errors = h264_consecutive_errors.saturating_add(1);
                                waiting_for_key = true;
                                if h264_consecutive_errors >= 3 {
                                    h264_dec = None;
                                }
                                if !h264_decoded_any && h264_consecutive_errors >= 5 {
                                    requested_jpeg = true;
                                    last_codec_req = Instant::now();
                                    let h = handle.load(Ordering::Acquire);
                                    if h != 0 {
                                        session_manager()
                                            .send_policy_json(h, r#"{"codec":"jpeg"}"#);
                                    }
                                } else if last_kf_req.elapsed() >= Duration::from_millis(400) {
                                    last_kf_req = Instant::now();
                                    let h = handle.load(Ordering::Acquire);
                                    if h != 0 {
                                        session_manager().request_keyframe(h);
                                    }
                                }
                            }
                        }
                    }
                    0 => {
                        let jpg_outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(
                            || {
                                image::load_from_memory(&pkt.payload).ok().map(|img| {
                                    let rgba = img.to_rgba8();
                                    let w = rgba.width();
                                    let h = rgba.height();
                                    (w, h, rgba.into_raw())
                                })
                            },
                        ));
                        if let Ok(Some((w, h, raw))) = jpg_outcome {
                            h264_consecutive_errors = 0;
                            if w >= 2 && h >= 2 {
                                last_display_at = Instant::now();
                                if let Some(cb) = on_rgba {
                                    unsafe {
                                        cb(
                                            user_data.as_ptr(),
                                            w,
                                            h,
                                            jpeg_lbl.as_ptr(),
                                            raw.as_ptr(),
                                            raw.len(),
                                        );
                                    }
                                }
                            }
                        }
                    }
                    _ => {}
                }
            }
        })
        .ok()
}

/// Start an in-process QUIC remote desktop session streaming raw video frames to a native decoder.
/// Returns a positive session handle (`> 0`), or `0` if `config_json` is invalid.
///
/// # Safety
/// `config_json` must be a valid NUL-terminated UTF-8 C string, and any provided callback/user_data
/// must remain valid until `on_closed` completes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn qlink_ffi_start_session_raw(
    config_json: *const c_char,
    user_data: *mut c_void,
    on_connected: Option<OnCStrCallback>,
    on_video_frame: Option<OnRawVideoCallback>,
    on_telemetry: Option<OnCStrCallback>,
    on_error: Option<OnCStrCallback>,
    on_closed: Option<OnCStrCallback>,
) -> u64 {
    let Some(cfg_str) = cstr_to_string(config_json) else {
        return 0;
    };
    let Ok(cfg) = serde_json::from_str::<RemoteSessionConfig>(&cfg_str) else {
        return 0;
    };
    let cb = Arc::new(RawCallbacks {
        user_data: UserPtr(user_data as usize),
        closed: AtomicBool::new(false),
        on_connected,
        on_video_frame,
        on_telemetry,
        on_error,
        on_closed,
    });
    session_manager().start_remote_control(cfg, cb)
}

/// Start an in-process QUIC remote desktop session decoding H.264/JPEG into RGBA8888 inside Rust.
/// Returns a positive session handle (`> 0`), or `0` if `config_json` is invalid.
///
/// # Safety
/// `config_json` must be a valid NUL-terminated UTF-8 C string, and any provided callback/user_data
/// must remain valid until `on_closed` completes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn qlink_ffi_start_session_rgba(
    config_json: *const c_char,
    user_data: *mut c_void,
    on_connected: Option<OnCStrCallback>,
    on_rgba_frame: Option<OnRgbaVideoCallback>,
    on_telemetry: Option<OnCStrCallback>,
    on_error: Option<OnCStrCallback>,
    on_closed: Option<OnCStrCallback>,
) -> u64 {
    let Some(cfg_str) = cstr_to_string(config_json) else {
        return 0;
    };
    let Ok(cfg) = serde_json::from_str::<RemoteSessionConfig>(&cfg_str) else {
        return 0;
    };

    let ud = UserPtr(user_data as usize);
    let handle_cell = Arc::new(AtomicU64::new(0));
    let queue = Arc::new(DecodeQueue::new());
    let decode_thread = spawn_rgba_decode_worker(handle_cell.clone(), ud, queue.clone(), on_rgba_frame);

    let cb = Arc::new(RgbaCallbacks {
        user_data: ud,
        closed: AtomicBool::new(false),
        queue,
        decode_thread: Mutex::new(decode_thread),
        on_connected,
        on_telemetry,
        on_error,
        on_closed,
    });
    let id = session_manager().start_remote_control(cfg, cb);
    handle_cell.store(id, Ordering::Release);
    id
}

#[unsafe(no_mangle)]
pub extern "C" fn qlink_ffi_stop_session(handle: u64) {
    session_manager().stop_session(handle);
}

#[unsafe(no_mangle)]
pub extern "C" fn qlink_ffi_send_mouse_move(handle: u64, x: i32, y: i32, relative: bool) {
    session_manager().send_mouse_move(handle, x, y, relative);
}

/// # Safety
/// `json` must be a valid NUL-terminated UTF-8 C string or null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn qlink_ffi_send_input_json(handle: u64, json: *const c_char) {
    if let Some(s) = cstr_to_string(json) {
        session_manager().send_input_json(handle, &s);
    }
}

/// # Safety
/// `json` must be a valid NUL-terminated UTF-8 C string or null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn qlink_ffi_send_policy_json(handle: u64, json: *const c_char) {
    if let Some(s) = cstr_to_string(json) {
        session_manager().send_policy_json(handle, &s);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn qlink_ffi_request_keyframe(handle: u64) {
    session_manager().request_keyframe(handle);
}

#[cfg(test)]
mod tests {
    use super::*;
    use openh264::encoder::Encoder;
    use openh264::formats::YUVBuffer;

    #[test]
    fn c_api_handles_null_and_openh264_rgba_decode_roundtrip() {
        unsafe {
            assert_eq!(
                qlink_ffi_start_session_raw(
                    std::ptr::null(),
                    std::ptr::null_mut(),
                    None,
                    None,
                    None,
                    None,
                    None,
                ),
                0
            );
            assert_eq!(
                qlink_ffi_start_session_rgba(
                    std::ptr::null(),
                    std::ptr::null_mut(),
                    None,
                    None,
                    None,
                    None,
                    None,
                ),
                0
            );
            qlink_ffi_stop_session(0);
            qlink_ffi_send_mouse_move(0, 10, 20, false);
            qlink_ffi_send_input_json(0, std::ptr::null());
            qlink_ffi_send_policy_json(0, std::ptr::null());
            qlink_ffi_request_keyframe(0);
        }

        let (w, h) = (64usize, 48usize);
        let rgb = vec![0x88u8; w * h * 3];
        let yuv = YUVBuffer::from_rgb_source(openh264::formats::RgbSliceU8::new(&rgb, (w, h)));
        let mut enc = Encoder::new().unwrap();
        let bitstream = enc.encode(&yuv).unwrap().to_vec();

        let mut dec = build_h264_decoder().unwrap();
        let decoded = dec.decode(&bitstream).unwrap().expect("decoded frame");
        let (dw, dh) = decoded.dimensions();
        assert_eq!((dw, dh), (w, h));
        let mut rgba = vec![0u8; dw * dh * 4];
        decoded.write_rgba8(&mut rgba);
        assert_eq!(rgba.len(), w * h * 4);
        assert_eq!(rgba[3], 255);
    }

    #[test]
    fn decode_queue_coalesces_stale_frames_on_keyframe_and_reports_backlog() {
        let q = DecodeQueue::new();
        q.push(DecodePacket { kind: 2, payload: vec![1] });
        q.push(DecodePacket { kind: 2, payload: vec![2] });
        q.push(DecodePacket { kind: 2, payload: vec![3] });
        // Incoming keyframe drops all stale P-frames before it.
        q.push(DecodePacket { kind: 1, payload: vec![9] });
        q.push(DecodePacket { kind: 2, payload: vec![10] });

        let (first, rem1) = q.pop_with_backlog().expect("first frame");
        assert_eq!(first.kind, 1);
        assert_eq!(first.payload, vec![9]);
        assert_eq!(rem1, 1);

        let (second, rem2) = q.pop_with_backlog().expect("second frame");
        assert_eq!(second.kind, 2);
        assert_eq!(second.payload, vec![10]);
        assert_eq!(rem2, 0);

        q.close();
        assert!(q.pop_with_backlog().is_none());
    }
}
