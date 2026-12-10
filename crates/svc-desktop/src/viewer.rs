//! Zero-GL-safe local presentation & remote-control viewer server + window launcher.
//!
//! Features:
//! - Supports `Windowed` (窗口模式), `FullscreenLocked` (全屏强制模式), and `RemoteControl` (远程控制窗口).
//! - **Native GPU H.264 Decoding via Browser WebCodecs (`VideoDecoder` + `<canvas>`)** over `/stream.bin`
//!   with instant cached-GOP flush (zero static-screen wait) and automatic **MJPEG** fallback!
//! - Real-time Telemetry HUD: **编码器 (H.264 硬编 / MJPEG)**, **FPS**, **延迟 RTT**, **画质 (360p–4K/原画)**,
//!   **消耗网速**, **累计流量**, **当前策略**.
//! - Live Zero-Flicker Strategy Panel (`POST /policy`) + PLI keyframe trigger (`POST /keyframe`) + Input (`POST /input`).

use std::net::SocketAddr;
use std::process::Child;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Weak};
use std::time::{Duration, Instant};

use anyhow::Result;
use bytes::{BufMut, Bytes, BytesMut};
use parking_lot::{Mutex, RwLock};
use qlink_proto::signaling::PresentDisplayMode;
use serde::Serialize;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{broadcast, mpsc, watch};

use crate::InputEvent;
use crate::encoder::{EncodedFrameKind, unpack_media_payload};
use crate::present::{LivePolicyUpdate, LiveTelemetry};

const QLF1_MAGIC: &[u8; 4] = b"QLF1";
const MAX_CACHED_GOP_FRAMES: usize = 45;
const MAX_CACHED_GOP_BYTES: usize = 16 * 1024 * 1024;

#[derive(Debug, Clone, Serialize)]
pub struct ViewerStatus {
    pub active: bool,
    pub session_id: String,
    pub presenter_name: String,
    pub display_mode: PresentDisplayMode,
    pub display_mode_label: String,
    pub transport_label: String,
    pub codec_label: String,
    pub frames_received: u64,
    pub fps: f32,
    pub target_fps: u16,
    pub rtt_ms: u32,
    pub frame_width: u32,
    pub frame_height: u32,
    pub quality: u8,
    pub last_frame_kb: u32,
    pub bytes_per_sec: u64,
    pub total_bytes: u64,
    pub strategy_label: String,
    pub auto_fps: bool,
    pub auto_clarity: bool,
    pub auto_quality: bool,
    pub policy_fps: u16,
    pub policy_width: i32,
    pub policy_quality: u8,
    pub allow_policy_control: bool,
    pub is_remote_control: bool,
    pub theme: String,
    pub error_code: String,
    pub error_message: String,
    pub error_hint: String,
}

impl Default for ViewerStatus {
    fn default() -> Self {
        Self {
            active: false,
            session_id: String::new(),
            presenter_name: String::new(),
            display_mode: PresentDisplayMode::Windowed,
            display_mode_label: PresentDisplayMode::Windowed.label().to_string(),
            transport_label: String::new(),
            codec_label: "等待视频...".to_string(),
            frames_received: 0,
            fps: 0.0,
            target_fps: 0,
            rtt_ms: 0,
            frame_width: 0,
            frame_height: 0,
            quality: 0,
            last_frame_kb: 0,
            bytes_per_sec: 0,
            total_bytes: 0,
            strategy_label: "✨ 自动优化".to_string(),
            auto_fps: true,
            auto_clarity: true,
            auto_quality: true,
            policy_fps: 0,
            policy_width: -1,
            policy_quality: 0,
            allow_policy_control: false,
            is_remote_control: false,
            theme: "system".to_string(),
            error_code: String::new(),
            error_message: String::new(),
            error_hint: String::new(),
        }
    }
}

pub fn normalize_viewer_theme(raw: &str) -> String {
    match raw.trim().to_ascii_lowercase().as_str() {
        "light" | "day" => "light".to_string(),
        "dark" | "night" => "dark".to_string(),
        _ => "system".to_string(),
    }
}

struct CachedGop {
    last_seq: u64,
    truncated: bool,
    packets: Vec<Bytes>,
    total_bytes: usize,
}

struct Inner {
    status: RwLock<ViewerStatus>,
    latest_frame: RwLock<Option<Bytes>>,
    latest_gop: RwLock<CachedGop>,
    frame_tx: watch::Sender<u64>,
    bin_tx: broadcast::Sender<(u64, Bytes)>,
    fps_window_start: Mutex<Instant>,
    fps_window_frames: Mutex<u64>,
    bw_window_bytes: Mutex<u64>,
    last_frame_at: Mutex<Option<Instant>>,
    started_at: Instant,
    spawned_window: Mutex<Option<Child>>,
    policy_tx: Mutex<Option<mpsc::UnboundedSender<LivePolicyUpdate>>>,
    input_tx: Mutex<Option<mpsc::UnboundedSender<InputEvent>>>,
    keyframe_tx: Mutex<Option<mpsc::UnboundedSender<()>>>,
    closed_tx: Mutex<Option<mpsc::UnboundedSender<()>>>,
    ready_tx: Mutex<Option<mpsc::UnboundedSender<()>>>,
    has_viewer_connected: AtomicBool,
    active_streams: AtomicUsize,
    last_heartbeat_ms: AtomicU64,
    close_signaled: AtomicBool,
    close_notified: AtomicBool,
    ready_signaled: AtomicBool,
    auto_open: bool,
}

fn touch_client_heartbeat(inner: &Inner) {
    let ms = inner.started_at.elapsed().as_millis() as u64;
    inner.last_heartbeat_ms.store(ms, Ordering::Relaxed);
}

fn notify_window_closed(inner: &Inner) {
    if !inner.close_notified.swap(true, Ordering::SeqCst) {
        if let Some(ref tx) = *inner.closed_tx.lock() {
            let _ = tx.send(());
        }
    }
}

struct StreamGuard(Arc<Inner>);

impl Drop for StreamGuard {
    fn drop(&mut self) {
        self.0.active_streams.fetch_sub(1, Ordering::SeqCst);
        touch_client_heartbeat(&self.0);
    }
}

pub struct LocalViewerServer {
    addr: SocketAddr,
    inner: Arc<Inner>,
}

impl LocalViewerServer {
    pub async fn start(bind_port: u16, auto_open: bool) -> Result<Arc<Self>> {
        let listener = TcpListener::bind(("127.0.0.1", bind_port)).await?;
        let addr = listener.local_addr()?;
        let (frame_tx, _) = watch::channel(0u64);
        let (bin_tx, _) = broadcast::channel::<(u64, Bytes)>(160);

        let inner = Arc::new(Inner {
            status: RwLock::new(ViewerStatus::default()),
            latest_frame: RwLock::new(None),
            latest_gop: RwLock::new(CachedGop {
                last_seq: 0,
                truncated: false,
                packets: Vec::new(),
                total_bytes: 0,
            }),
            frame_tx,
            bin_tx,
            fps_window_start: Mutex::new(Instant::now()),
            fps_window_frames: Mutex::new(0),
            bw_window_bytes: Mutex::new(0),
            last_frame_at: Mutex::new(None),
            started_at: Instant::now(),
            spawned_window: Mutex::new(None),
            policy_tx: Mutex::new(None),
            input_tx: Mutex::new(None),
            keyframe_tx: Mutex::new(None),
            closed_tx: Mutex::new(None),
            ready_tx: Mutex::new(None),
            has_viewer_connected: AtomicBool::new(false),
            active_streams: AtomicUsize::new(0),
            last_heartbeat_ms: AtomicU64::new(0),
            close_signaled: AtomicBool::new(false),
            close_notified: AtomicBool::new(false),
            ready_signaled: AtomicBool::new(false),
            auto_open,
        });

        let srv = Arc::new(Self {
            addr,
            inner: inner.clone(),
        });

        // Backup watchdog: detects hard browser close/crash if `/close` beacon didn't arrive.
        let weak_inner: Weak<Inner> = Arc::downgrade(&inner);
        tokio::spawn(async move {
            let mut tick = tokio::time::interval(Duration::from_millis(500));
            tick.tick().await;
            loop {
                tick.tick().await;
                let Some(inner) = weak_inner.upgrade() else {
                    break;
                };
                if inner.close_notified.load(Ordering::Relaxed)
                    || !inner.has_viewer_connected.load(Ordering::Relaxed)
                {
                    continue;
                }
                if inner.closed_tx.lock().is_none() || !inner.status.read().active {
                    continue;
                }
                if inner.active_streams.load(Ordering::SeqCst) == 0 {
                    let now_ms = inner.started_at.elapsed().as_millis() as u64;
                    let last_ms = inner.last_heartbeat_ms.load(Ordering::Relaxed);
                    if now_ms.saturating_sub(last_ms) >= 2200 {
                        notify_window_closed(&inner);
                    }
                }
            }
        });

        tokio::spawn(async move {
            loop {
                let Ok((stream, _)) = listener.accept().await else {
                    continue;
                };
                let inner_c = inner.clone();
                tokio::spawn(async move {
                    let _ = handle_http(stream, inner_c).await;
                });
            }
        });

        Ok(srv)
    }

    pub fn url(&self) -> String {
        format!("http://127.0.0.1:{}/", self.addr.port())
    }

    pub fn mjpeg_url(&self) -> String {
        format!("http://127.0.0.1:{}/stream.mjpg", self.addr.port())
    }

    pub fn status(&self) -> ViewerStatus {
        let mut st = self.inner.status.read().clone();
        if let Some(last) = *self.inner.last_frame_at.lock() {
            if last.elapsed().as_secs_f32() > 1.8 {
                st.fps = 0.0;
                st.bytes_per_sec = 0;
            }
        }
        st
    }

    pub fn set_policy_handler(&self, tx: Option<mpsc::UnboundedSender<LivePolicyUpdate>>) {
        let has_handler = tx.is_some();
        *self.inner.policy_tx.lock() = tx;
        let mut st = self.inner.status.write();
        if !has_handler {
            st.allow_policy_control = false;
        }
    }

    pub fn set_allow_policy_control(&self, allow: bool) {
        self.inner.status.write().allow_policy_control = allow;
    }

    pub fn set_input_handler(&self, tx: Option<mpsc::UnboundedSender<InputEvent>>) {
        *self.inner.input_tx.lock() = tx;
    }

    pub fn set_keyframe_handler(&self, tx: Option<mpsc::UnboundedSender<()>>) {
        *self.inner.keyframe_tx.lock() = tx;
    }

    pub fn set_window_closed_handler(&self, tx: Option<mpsc::UnboundedSender<()>>) {
        *self.inner.closed_tx.lock() = tx;
    }

    pub fn set_first_frame_handler(&self, tx: Option<mpsc::UnboundedSender<()>>) {
        *self.inner.ready_tx.lock() = tx;
    }

    pub fn set_theme(&self, theme: &str) {
        self.inner.status.write().theme = normalize_viewer_theme(theme);
    }

    pub fn set_stream_error(&self, code: &str, message: &str, hint: &str) {
        let mut st = self.inner.status.write();
        if code.is_empty() || code == "ok" || message.is_empty() {
            st.error_code.clear();
            st.error_message.clear();
            st.error_hint.clear();
            if st.frames_received == 0 {
                st.codec_label = "等待视频...".to_string();
            }
        } else {
            st.error_code = code.to_string();
            st.error_message = message.to_string();
            st.error_hint = hint.to_string();
            st.codec_label = if code == "permission_denied" {
                "⚠️ 权限被拒".to_string()
            } else {
                "⚠️ 采集失败".to_string()
            };
        }
    }

    pub fn start_presentation(
        &self,
        session_id: String,
        presenter_name: String,
        display_mode: PresentDisplayMode,
        transport_label: String,
    ) {
        let has_policy = self.inner.policy_tx.lock().is_some();
        {
            let mut st = self.inner.status.write();
            st.active = true;
            st.session_id = session_id;
            st.presenter_name = presenter_name;
            st.display_mode = display_mode;
            st.display_mode_label = display_mode.label().to_string();
            st.transport_label = transport_label;
            st.frames_received = 0;
            st.fps = 0.0;
            st.bytes_per_sec = 0;
            st.total_bytes = 0;
            st.is_remote_control = false;
            st.allow_policy_control = has_policy && display_mode == PresentDisplayMode::Windowed;
            st.error_code.clear();
            st.error_message.clear();
            st.error_hint.clear();
            st.codec_label = "等待视频...".to_string();
        }
        {
            let mut gop = self.inner.latest_gop.write();
            gop.last_seq = 0;
            gop.truncated = false;
            gop.packets.clear();
            gop.total_bytes = 0;
        }
        *self.inner.latest_frame.write() = None;
        *self.inner.fps_window_start.lock() = Instant::now();
        *self.inner.fps_window_frames.lock() = 0;
        *self.inner.bw_window_bytes.lock() = 0;
        *self.inner.last_frame_at.lock() = None;
        self.inner.has_viewer_connected.store(false, Ordering::SeqCst);
        self.inner.close_signaled.store(false, Ordering::SeqCst);
        self.inner.close_notified.store(false, Ordering::SeqCst);
        self.inner.ready_signaled.store(false, Ordering::SeqCst);

        if self.inner.auto_open {
            self.kill_spawned_window();
            let child = launch_viewer_window(&self.url(), display_mode);
            *self.inner.spawned_window.lock() = child;
        }
    }

    pub fn start_remote_control(
        &self,
        session_id: String,
        target_name: String,
        transport_label: String,
    ) {
        {
            let mut st = self.inner.status.write();
            st.active = true;
            st.session_id = session_id;
            st.presenter_name = target_name;
            st.display_mode = PresentDisplayMode::Windowed;
            st.display_mode_label = "远程控制".to_string();
            st.transport_label = transport_label;
            st.frames_received = 0;
            st.fps = 0.0;
            st.bytes_per_sec = 0;
            st.total_bytes = 0;
            st.is_remote_control = true;
            st.allow_policy_control = true;
            st.error_code.clear();
            st.error_message.clear();
            st.error_hint.clear();
            st.codec_label = "等待视频...".to_string();
        }
        {
            let mut gop = self.inner.latest_gop.write();
            gop.last_seq = 0;
            gop.truncated = false;
            gop.packets.clear();
            gop.total_bytes = 0;
        }
        *self.inner.latest_frame.write() = None;
        *self.inner.fps_window_start.lock() = Instant::now();
        *self.inner.fps_window_frames.lock() = 0;
        *self.inner.bw_window_bytes.lock() = 0;
        *self.inner.last_frame_at.lock() = None;
        self.inner.has_viewer_connected.store(false, Ordering::SeqCst);
        self.inner.close_signaled.store(false, Ordering::SeqCst);
        self.inner.close_notified.store(false, Ordering::SeqCst);
        self.inner.ready_signaled.store(false, Ordering::SeqCst);

        if self.inner.auto_open {
            self.kill_spawned_window();
            let child = launch_viewer_window(&self.url(), PresentDisplayMode::Windowed);
            *self.inner.spawned_window.lock() = child;
        }
    }

    pub fn update_telemetry(&self, tel: &LiveTelemetry) {
        let mut st = self.inner.status.write();
        st.rtt_ms = tel.rtt_ms;
        st.target_fps = tel.target_fps;
        if tel.width > 0 {
            st.frame_width = tel.width;
        }
        if tel.height > 0 {
            st.frame_height = tel.height;
        }
        if tel.quality > 0 {
            st.quality = tel.quality;
        }
        if !tel.strategy_label.is_empty() {
            st.strategy_label = tel.strategy_label.clone();
        }
        if !tel.transport_label.is_empty() {
            st.transport_label = tel.transport_label.clone();
        }
        st.auto_fps = tel.auto_fps;
        st.auto_clarity = tel.auto_clarity;
        st.auto_quality = tel.auto_quality;
        st.policy_fps = tel.policy_fps;
        st.policy_width = tel.policy_width;
        st.policy_quality = tel.policy_quality;
        if st.total_bytes == 0 && tel.total_bytes > 0 {
            st.total_bytes = tel.total_bytes;
        }
        if st.bytes_per_sec == 0 && tel.bytes_per_sec > 0 {
            st.bytes_per_sec = tel.bytes_per_sec;
        }
    }

    pub fn stop_presentation(&self, session_id: Option<&str>) {
        {
            let mut st = self.inner.status.write();
            if let Some(sid) = session_id {
                if !st.session_id.is_empty() && st.session_id != sid {
                    return;
                }
            }
            st.active = false;
            st.fps = 0.0;
            st.bytes_per_sec = 0;
        }
        self.kill_spawned_window();
    }

    /// Push ANY encoded video payload (auto-detects `QH26` H.264 inter-frame vs legacy raw JPEG!).
    pub fn push_media_frame(
        &self,
        raw: Bytes,
        transport_label: Option<&str>,
        dims: Option<(u32, u32)>,
    ) {
        let wire_len = raw.len() as u64;
        let dec = unpack_media_payload(raw);
        let eff_w = if dec.width > 0 {
            dec.width
        } else {
            dims.map(|d| d.0).unwrap_or(0)
        };
        let eff_h = if dec.height > 0 {
            dec.height
        } else {
            dims.map(|d| d.1).unwrap_or(0)
        };
        let ts_ms = if dec.timestamp_ms > 0 {
            dec.timestamp_ms
        } else {
            self.inner.started_at.elapsed().as_millis() as u32
        };

        let qlf1 = build_qlf1_packet(dec.kind, eff_w, eff_h, ts_ms, &dec.payload);
        let kb = (wire_len / 1024) as u32;

        if dec.kind == EncodedFrameKind::Jpeg {
            *self.inner.latest_frame.write() = Some(dec.payload);
        }

        *self.inner.last_frame_at.lock() = Some(Instant::now());
        let seq = {
            let mut st = self.inner.status.write();
            st.frames_received += 1;
            st.last_frame_kb = kb;
            st.total_bytes = st.total_bytes.saturating_add(wire_len);
            st.error_code.clear();
            st.error_message.clear();
            st.error_hint.clear();
            st.codec_label = if dec.kind.is_hevc() {
                "HEVC 帧间硬编".to_string()
            } else if dec.kind.is_h264() {
                "H.264 帧间硬编".to_string()
            } else {
                "MJPEG".to_string()
            };
            if eff_w > 0 && eff_h > 0 {
                st.frame_width = eff_w;
                st.frame_height = eff_h;
            }
            if let Some(lbl) = transport_label {
                st.transport_label = lbl.to_string();
            }
            let mut win_frames = self.inner.fps_window_frames.lock();
            *win_frames += 1;
            let mut win_bytes = self.inner.bw_window_bytes.lock();
            *win_bytes = win_bytes.saturating_add(wire_len);
            let mut win_start = self.inner.fps_window_start.lock();
            let elapsed = win_start.elapsed().as_secs_f32();
            let min_win = if st.target_fps > 0 && st.target_fps <= 15 {
                0.95
            } else {
                0.5
            };
            if elapsed >= min_win {
                st.fps = (*win_frames as f32) / elapsed;
                let inst_bps = (*win_bytes as f64) / f64::from(elapsed);
                st.bytes_per_sec = if st.bytes_per_sec == 0 {
                    inst_bps as u64
                } else {
                    ((st.bytes_per_sec as f64) * 0.45 + inst_bps * 0.55) as u64
                };
                *win_frames = 0;
                *win_bytes = 0;
                *win_start = Instant::now();
            }
            st.frames_received
        };

        // Update GOP cache atomically with sequence tag, then broadcast `(seq, qlf1)` so late-joining
        // `/stream.bin` clients NEVER receive a duplicate P-frame or miss a boundary frame!
        {
            let mut gop = self.inner.latest_gop.write();
            match dec.kind {
                EncodedFrameKind::Jpeg
                | EncodedFrameKind::H264Key
                | EncodedFrameKind::HevcKey => {
                    gop.packets.clear();
                    gop.truncated = false;
                    gop.total_bytes = qlf1.len();
                    gop.packets.push(qlf1.clone());
                    gop.last_seq = seq;
                }
                EncodedFrameKind::H264Delta | EncodedFrameKind::HevcDelta => {
                    if !gop.truncated
                        && !gop.packets.is_empty()
                        && gop.packets.len() < MAX_CACHED_GOP_FRAMES
                        && gop.total_bytes + qlf1.len() <= MAX_CACHED_GOP_BYTES
                    {
                        gop.total_bytes += qlf1.len();
                        gop.packets.push(qlf1.clone());
                        gop.last_seq = seq;
                    } else if !gop.packets.is_empty() {
                        gop.truncated = true;
                    }
                }
            }
            let _ = self.inner.bin_tx.send((seq, qlf1));
        }

        if dec.kind == EncodedFrameKind::Jpeg {
            let _ = self.inner.frame_tx.send(seq);
        }
    }

    /// Backward-compatible alias for raw JPEG frames (also accepts `QH26` payloads seamlessly).
    pub fn push_jpeg_frame(
        &self,
        jpeg: Bytes,
        transport_label: Option<&str>,
        dims: Option<(u32, u32)>,
    ) {
        self.push_media_frame(jpeg, transport_label, dims);
    }

    fn kill_spawned_window(&self) {
        if let Some(mut child) = self.inner.spawned_window.lock().take() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

fn build_qlf1_packet(
    kind: EncodedFrameKind,
    width: u32,
    height: u32,
    ts_ms: u32,
    payload: &[u8],
) -> Bytes {
    let mut out = BytesMut::with_capacity(18 + payload.len());
    out.put_slice(QLF1_MAGIC);
    out.put_u8(kind as u8);
    out.put_u8(0);
    out.put_u16(width.min(u16::MAX as u32) as u16);
    out.put_u16(height.min(u16::MAX as u32) as u16);
    out.put_u32(ts_ms);
    out.put_u32(payload.len() as u32);
    out.put_slice(payload);
    out.freeze()
}

/// Read an HTTP request header + optional body (bounded to 16 KiB) from `stream`.
async fn read_http_request(stream: &mut TcpStream) -> Result<(String, String, Vec<u8>)> {
    let mut buf = Vec::with_capacity(2048);
    let mut tmp = [0u8; 2048];
    let header_end;
    loop {
        let n = stream.read(&mut tmp).await?;
        if n == 0 {
            anyhow::bail!("eof");
        }
        buf.extend_from_slice(&tmp[..n]);
        if let Some(pos) = find_subslice(&buf, b"\r\n\r\n") {
            header_end = pos + 4;
            break;
        }
        if buf.len() > 16 * 1024 {
            anyhow::bail!("headers too large");
        }
    }

    let head_str = String::from_utf8_lossy(&buf[..header_end]);
    let first_line = head_str.lines().next().unwrap_or("");
    let mut parts = first_line.split_whitespace();
    let method = parts.next().unwrap_or("GET").to_string();
    let raw_path = parts.next().unwrap_or("/");
    let clean_path = raw_path.split('?').next().unwrap_or("/").to_string();

    let mut content_len = 0usize;
    for line in head_str.lines().skip(1) {
        if let Some((k, v)) = line.split_once(':') {
            if k.trim().eq_ignore_ascii_case("content-length") {
                content_len = v.trim().parse::<usize>().unwrap_or(0).min(16 * 1024);
            }
        }
    }

    let mut body = buf[header_end..].to_vec();
    while body.len() < content_len {
        let need = (content_len - body.len()).min(tmp.len());
        let n = stream.read(&mut tmp[..need]).await?;
        if n == 0 {
            break;
        }
        body.extend_from_slice(&tmp[..n]);
    }
    body.truncate(content_len);
    Ok((method, clean_path, body))
}

fn find_subslice(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack.windows(needle.len()).position(|w| w == needle)
}

async fn handle_http(mut stream: TcpStream, inner: Arc<Inner>) -> Result<()> {
    let _ = stream.set_nodelay(true);
    let Ok((method, clean_path, body)) = read_http_request(&mut stream).await else {
        return Ok(());
    };

    if method == "OPTIONS" {
        stream
            .write_all(
                b"HTTP/1.1 204 No Content\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\nAccess-Control-Allow-Headers: Content-Type\r\nConnection: close\r\n\r\n",
            )
            .await?;
        return Ok(());
    }

    match (method.as_str(), clean_path.as_str()) {
        ("GET", "/") => {
            inner.has_viewer_connected.store(true, Ordering::SeqCst);
            inner.close_signaled.store(false, Ordering::SeqCst);
            touch_client_heartbeat(&inner);

            let theme = inner.status.read().theme.clone();
            let rendered_html = match theme.as_str() {
                "light" => VIEWER_HTML.replacen(
                    r#"<html lang="zh-CN">"#,
                    r#"<html lang="zh-CN" data-theme="light">"#,
                    1,
                ),
                "dark" => VIEWER_HTML.replacen(
                    r#"<html lang="zh-CN">"#,
                    r#"<html lang="zh-CN" data-theme="dark">"#,
                    1,
                ),
                _ => VIEWER_HTML.to_string(),
            };
            let html = rendered_html.as_bytes();
            let hdr = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                html.len()
            );
            stream.write_all(hdr.as_bytes()).await?;
            stream.write_all(html).await?;
        }
        ("GET", "/state") => {
            touch_client_heartbeat(&inner);
            let mut st = inner.status.read().clone();
            if let Some(last) = *inner.last_frame_at.lock() {
                if last.elapsed().as_secs_f32() > 1.8 {
                    st.fps = 0.0;
                    st.bytes_per_sec = 0;
                }
            }
            let json = serde_json::to_vec(&st)?;
            let hdr = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nCache-Control: no-store\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                json.len()
            );
            stream.write_all(hdr.as_bytes()).await?;
            stream.write_all(&json).await?;
        }
        ("POST", "/close") => {
            inner.has_viewer_connected.store(true, Ordering::SeqCst);
            inner.close_signaled.store(true, Ordering::SeqCst);
            let resp = br#"{"ok":true}"#;
            let hdr = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                resp.len()
            );
            let _ = stream.write_all(hdr.as_bytes()).await;
            let _ = stream.write_all(resp).await;
            let _ = stream.flush().await;

            // Brief 450ms reload-grace window: if user merely pressed Cmd+R / F5, `GET /` clears
            // `close_signaled`; if user closed the window, cleanly terminate the remote session!
            let inner_c = inner.clone();
            tokio::spawn(async move {
                tokio::time::sleep(Duration::from_millis(450)).await;
                for _ in 0..6 {
                    if !inner_c.close_signaled.load(Ordering::SeqCst) {
                        return;
                    }
                    if inner_c.active_streams.load(Ordering::SeqCst) == 0 {
                        notify_window_closed(&inner_c);
                        return;
                    }
                    tokio::time::sleep(Duration::from_millis(150)).await;
                }
                if inner_c.close_signaled.load(Ordering::SeqCst) {
                    notify_window_closed(&inner_c);
                }
            });
        }
        ("POST", "/ready") => {
            inner.has_viewer_connected.store(true, Ordering::SeqCst);
            touch_client_heartbeat(&inner);
            if !inner.ready_signaled.swap(true, Ordering::SeqCst) {
                if let Some(ref tx) = *inner.ready_tx.lock() {
                    let _ = tx.send(());
                }
            }
            let resp = br#"{"ok":true}"#;
            let hdr = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                resp.len()
            );
            stream.write_all(hdr.as_bytes()).await?;
            stream.write_all(resp).await?;
        }
        ("POST", "/policy") => {
            let allowed = inner.status.read().allow_policy_control;
            if !allowed {
                let resp = br#"{"ok":false,"error":"policy control disabled"}"#;
                let hdr = format!(
                    "HTTP/1.1 403 Forbidden\r\nContent-Type: application/json\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    resp.len()
                );
                stream.write_all(hdr.as_bytes()).await?;
                stream.write_all(resp).await?;
                return Ok(());
            }
            let ok = match serde_json::from_slice::<LivePolicyUpdate>(&body) {
                Ok(upd) => {
                    if let Some(ref tx) = *inner.policy_tx.lock() {
                        tx.send(upd).is_ok()
                    } else {
                        false
                    }
                }
                Err(_) => false,
            };
            let resp = if ok {
                br#"{"ok":true}"#.as_slice()
            } else {
                br#"{"ok":false,"error":"invalid policy payload"}"#.as_slice()
            };
            let code = if ok { "200 OK" } else { "400 Bad Request" };
            let hdr = format!(
                "HTTP/1.1 {code}\r\nContent-Type: application/json\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                resp.len()
            );
            stream.write_all(hdr.as_bytes()).await?;
            stream.write_all(resp).await?;
        }
        ("POST", "/keyframe") => {
            if let Some(ref tx) = *inner.keyframe_tx.lock() {
                let _ = tx.send(());
            }
            let resp = br#"{"ok":true}"#;
            let hdr = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                resp.len()
            );
            stream.write_all(hdr.as_bytes()).await?;
            stream.write_all(resp).await?;
        }
        ("POST", "/input") => {
            let ok = if inner.status.read().is_remote_control {
                match serde_json::from_slice::<InputEvent>(&body) {
                    Ok(ev) => {
                        if let Some(ref tx) = *inner.input_tx.lock() {
                            tx.send(ev).is_ok()
                        } else {
                            false
                        }
                    }
                    Err(_) => false,
                }
            } else {
                false
            };
            let resp = if ok {
                br#"{"ok":true}"#.as_slice()
            } else {
                br#"{"ok":false}"#.as_slice()
            };
            let hdr = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                resp.len()
            );
            stream.write_all(hdr.as_bytes()).await?;
            stream.write_all(resp).await?;
        }
        ("GET", "/stream.bin") => {
            inner.has_viewer_connected.store(true, Ordering::SeqCst);
            inner.active_streams.fetch_add(1, Ordering::SeqCst);
            touch_client_heartbeat(&inner);
            let _stream_guard = StreamGuard(inner.clone());

            let hdr = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nCache-Control: no-store\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n";
            stream.write_all(hdr.as_bytes()).await?;

            // Subscribe BEFORE snapshotting cached GOP, and dedupe by monotonic `seq` so we NEVER
            // drop a frame OR emit a duplicate P-frame at the cache->live handoff!
            let mut rx = inner.bin_tx.subscribe();
            let (cached_last_seq, cached_truncated, cached) = {
                let gop = inner.latest_gop.read();
                (gop.last_seq, gop.truncated, gop.packets.clone())
            };
            let mut waiting_for_key = false;
            if cached.is_empty() {
                if let Some(ref tx) = *inner.keyframe_tx.lock() {
                    let _ = tx.send(());
                }
            } else if cached_truncated {
                // Mid-GOP join past cache horizon: show initial keyframe immediately & request a fresh IDR!
                if let Some(first_key) = cached.first() {
                    if stream.write_all(first_key).await.is_err() {
                        return Ok(());
                    }
                    let _ = stream.flush().await;
                }
                waiting_for_key = true;
                if let Some(ref tx) = *inner.keyframe_tx.lock() {
                    let _ = tx.send(());
                }
            } else {
                for pkt in &cached {
                    if stream.write_all(pkt).await.is_err() {
                        return Ok(());
                    }
                }
                let _ = stream.flush().await;
            }

            let (mut rd, mut wr) = stream.into_split();
            let mut eof_buf = [0u8; 16];
            let mut last_kf_req: Option<Instant> = if cached.is_empty() || cached_truncated {
                Some(Instant::now())
            } else {
                None
            };
            loop {
                tokio::select! {
                    r = rd.read(&mut eof_buf) => {
                        // Browser closed TCP socket (even on a 0-fps static screen!) -> break immediately.
                        if matches!(r, Ok(0) | Err(_)) {
                            break;
                        }
                    }
                    ev = rx.recv() => {
                        match ev {
                            Ok((seq, pkt)) => {
                                if seq <= cached_last_seq {
                                    continue;
                                }
                                let kind = pkt.get(4).copied().unwrap_or(0);
                                if waiting_for_key {
                                    if kind == EncodedFrameKind::H264Delta as u8
                                        || kind == EncodedFrameKind::HevcDelta as u8
                                    {
                                        continue;
                                    }
                                    waiting_for_key = false;
                                }
                                if wr.write_all(&pkt).await.is_err() {
                                    break;
                                }
                                let _ = wr.flush().await;
                            }
                            Err(broadcast::error::RecvError::Lagged(_)) => {
                                waiting_for_key = true;
                                let should_req = last_kf_req
                                    .map(|t| t.elapsed() >= Duration::from_millis(1000))
                                    .unwrap_or(true);
                                if should_req {
                                    last_kf_req = Some(Instant::now());
                                    if let Some(ref tx) = *inner.keyframe_tx.lock() {
                                        let _ = tx.send(());
                                    }
                                }
                            }
                            Err(broadcast::error::RecvError::Closed) => break,
                        }
                    }
                }
            }
        }
        ("GET", "/latest.jpg") => {
            let frame = inner.latest_frame.read().clone();
            if let Some(bytes) = frame {
                let hdr = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nCache-Control: no-store\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    bytes.len()
                );
                stream.write_all(hdr.as_bytes()).await?;
                stream.write_all(&bytes).await?;
            } else {
                stream
                    .write_all(b"HTTP/1.1 204 No Content\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n")
                    .await?;
            }
        }
        ("GET", "/stream.mjpg") => {
            inner.has_viewer_connected.store(true, Ordering::SeqCst);
            inner.active_streams.fetch_add(1, Ordering::SeqCst);
            touch_client_heartbeat(&inner);
            let _stream_guard = StreamGuard(inner.clone());

            let hdr = "HTTP/1.1 200 OK\r\nContent-Type: multipart/x-mixed-replace; boundary=qlinkframe\r\nCache-Control: no-store\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n";
            stream.write_all(hdr.as_bytes()).await?;

            let mut rx = inner.frame_tx.subscribe();
            let (mut rd, mut wr) = stream.into_split();
            let initial = inner.latest_frame.read().clone();
            if let Some(bytes) = initial {
                write_mjpeg_part(&mut wr, &bytes).await?;
            }
            let mut eof_buf = [0u8; 16];
            loop {
                tokio::select! {
                    r = rd.read(&mut eof_buf) => {
                        if matches!(r, Ok(0) | Err(_)) {
                            break;
                        }
                    }
                    ch = rx.changed() => {
                        if ch.is_err() {
                            break;
                        }
                        let frame = inner.latest_frame.read().clone();
                        if let Some(bytes) = frame {
                            if write_mjpeg_part(&mut wr, &bytes).await.is_err() {
                                break;
                            }
                        }
                    }
                }
            }
        }
        _ => {
            stream
                .write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\nConnection: close\r\n\r\nNot Found")
                .await?;
        }
    }
    Ok(())
}

async fn write_mjpeg_part<W: tokio::io::AsyncWrite + Unpin>(
    stream: &mut W,
    jpeg: &[u8],
) -> Result<()> {
    let part_hdr = format!(
        "--qlinkframe\r\nContent-Type: image/jpeg\r\nContent-Length: {}\r\n\r\n",
        jpeg.len()
    );
    stream.write_all(part_hdr.as_bytes()).await?;
    stream.write_all(jpeg).await?;
    stream.write_all(b"\r\n").await?;
    stream.flush().await?;
    Ok(())
}

pub fn launch_viewer_window(url: &str, mode: PresentDisplayMode) -> Option<Child> {
    let _ = (url, mode);
    None
}

const VIEWER_HTML: &str = r#"<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1" />
<title>QLink 实时演示 / 远程控制</title>
<style>
  :root {
    --bg-canvas: #090d16;
    --bg-stage: #050811;
    --bg-hud: rgba(13, 19, 34, 0.94);
    --bg-panel: rgba(17, 24, 39, 0.95);
    --bg-metric: rgba(30, 41, 59, 0.85);
    --bg-chip: #0f172a;
    --bg-btn: #1e293b;
    --bg-btn-hover: #334155;
    --border-hud: #1f2a40;
    --border-metric: rgba(71, 85, 105, 0.55);
    --border-btn: #334155;
    --border-btn-hover: #475569;
    --border-panel: rgba(56, 189, 248, 0.36);
    --ink-primary: #f8fafc;
    --ink-body: #e2e8f0;
    --ink-secondary: #94a3b8;
    --ink-chip: #cbd5e1;
    --brand-accent: #38bdf8;
    --brand-btn: #2563eb;
    --brand-btn-hover: #1d4ed8;
    --brand-btn-border: #60a5fa;
    --chip-sel-bg: rgba(37, 99, 235, 0.28);
    --chip-sel-border: #60a5fa;
    --chip-sel-fg: #93c5fd;
    --strat-bg: rgba(59, 130, 246, 0.16);
    --strat-border: rgba(59, 130, 246, 0.45);
    --strat-fg: #93c5fd;
    --pill-win-bg: rgba(14, 165, 233, 0.16);
    --pill-win-fg: #7dd3fc;
    --pill-win-bd: rgba(14, 165, 233, 0.4);
    --pill-ctrl-bg: rgba(99, 102, 241, 0.2);
    --pill-ctrl-fg: #a5b4fc;
    --pill-ctrl-bd: rgba(99, 102, 241, 0.45);
    --pill-lock-bg: rgba(239, 68, 68, 0.2);
    --pill-lock-fg: #fca5a5;
    --pill-lock-bd: rgba(239, 68, 68, 0.45);
    --pill-link-bg: rgba(16, 185, 129, 0.15);
    --pill-link-fg: #6ee7b7;
    --pill-link-bd: rgba(16, 185, 129, 0.35);
    --pill-codec-bg: rgba(168, 85, 247, 0.18);
    --pill-codec-fg: #d8b4fe;
    --pill-codec-bd: rgba(168, 85, 247, 0.4);
    --good: #34d399;
    --warn: #fbbf24;
    --bad: #f87171;
    --shadow-panel: 0 18px 48px rgba(0, 0, 0, 0.55);
  }
  html[data-theme="light"] {
    --bg-canvas: #f5f7fb;
    --bg-stage: #e8eef6;
    --bg-hud: rgba(255, 255, 255, 0.95);
    --bg-panel: rgba(255, 255, 255, 0.97);
    --bg-metric: #f1f5f9;
    --bg-chip: #f8fafc;
    --bg-btn: #f1f5f9;
    --bg-btn-hover: #e2e8f0;
    --border-hud: #e2e8f0;
    --border-metric: #cbd5e1;
    --border-btn: #cbd5e1;
    --border-btn-hover: #94a3b8;
    --border-panel: rgba(37, 99, 235, 0.28);
    --ink-primary: #0f172a;
    --ink-body: #1e293b;
    --ink-secondary: #475569;
    --ink-chip: #334155;
    --brand-accent: #2563eb;
    --brand-btn: #2563eb;
    --brand-btn-hover: #1d4ed8;
    --brand-btn-border: #2563eb;
    --chip-sel-bg: #eff6ff;
    --chip-sel-border: #2563eb;
    --chip-sel-fg: #1d4ed8;
    --strat-bg: #eff6ff;
    --strat-border: rgba(37, 99, 235, 0.35);
    --strat-fg: #1d4ed8;
    --pill-win-bg: #e0f2fe;
    --pill-win-fg: #0369a1;
    --pill-win-bd: #bae6fd;
    --pill-ctrl-bg: #eff6ff;
    --pill-ctrl-fg: #1d4ed8;
    --pill-ctrl-bd: #bfdbfe;
    --pill-lock-bg: #fef2f2;
    --pill-lock-fg: #dc2626;
    --pill-lock-bd: #fecaca;
    --pill-link-bg: #ecfdf5;
    --pill-link-fg: #059669;
    --pill-link-bd: #a7f3d0;
    --pill-codec-bg: #f3e8ff;
    --pill-codec-fg: #7e22ce;
    --pill-codec-bd: #e9d5ff;
    --good: #059669;
    --warn: #d97706;
    --bad: #dc2626;
    --shadow-panel: 0 16px 40px rgba(15, 23, 42, 0.16);
  }
  * { box-sizing: border-box; margin: 0; padding: 0; }
  html, body {
    width: 100%; height: 100%; background: var(--bg-canvas); color: var(--ink-body);
    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", "Microsoft YaHei UI", "Microsoft YaHei", "Noto Sans CJK SC", "Source Han Sans SC", "WenQuanYi Micro Hei", system-ui, sans-serif;
    overflow: hidden; transition: background-color .18s ease, color .18s ease;
  }
  .shell { display: flex; flex-direction: column; width: 100%; height: 100%; }
  .hud {
    display: flex; align-items: center; justify-content: space-between; gap: 10px; flex-wrap: wrap;
    padding: 7px 14px; background: var(--bg-hud); border-bottom: 1px solid var(--border-hud); font-size: 12px;
    backdrop-filter: blur(12px); z-index: 20; transition: background-color .18s ease, border-color .18s ease;
  }
  .hud-group { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
  .brand-title { font-weight: 700; font-size: 13px; color: var(--ink-primary); }
  .pill { display: inline-flex; align-items: center; gap: 5px; padding: 3px 9px; border-radius: 999px; font-size: 11.5px; font-weight: 600; white-space: nowrap; }
  .pill-win { background: var(--pill-win-bg); color: var(--pill-win-fg); border: 1px solid var(--pill-win-bd); }
  .pill-ctrl { background: var(--pill-ctrl-bg); color: var(--pill-ctrl-fg); border: 1px solid var(--pill-ctrl-bd); }
  .pill-lock { background: var(--pill-lock-bg); color: var(--pill-lock-fg); border: 1px solid var(--pill-lock-bd); }
  .pill-link { background: var(--pill-link-bg); color: var(--pill-link-fg); border: 1px solid var(--pill-link-bd); }
  .pill-codec { background: var(--pill-codec-bg); color: var(--pill-codec-fg); border: 1px solid var(--pill-codec-bd); }
  .metric-strip { display: flex; align-items: center; gap: 6px; flex-wrap: wrap; }
  .metric {
    display: inline-flex; align-items: center; gap: 5px; padding: 3px 9px; border-radius: 8px;
    background: var(--bg-metric); border: 1px solid var(--border-metric);
    font-family: ui-monospace, "SFMono-Regular", Menlo, "Cascadia Mono", Consolas, "Noto Sans Mono CJK SC", "DejaVu Sans Mono", monospace; font-size: 11.5px;
  }
  .metric-k { color: var(--ink-secondary); font-family: "Segoe UI", "Microsoft YaHei UI", "Noto Sans CJK SC", system-ui, sans-serif; font-size: 11px; }
  .metric-v { color: var(--ink-primary); font-weight: 700; }
  .metric-good { color: var(--good); }
  .metric-warn { color: var(--warn); }
  .metric-bad { color: var(--bad); }
  .metric-strat {
    background: var(--strat-bg); border-color: var(--strat-border);
    color: var(--strat-fg); font-family: "Segoe UI", "Microsoft YaHei UI", "Noto Sans CJK SC", system-ui, sans-serif; font-weight: 600;
  }
  .btn {
    background: var(--bg-btn); color: var(--ink-primary); border: 1px solid var(--border-btn); border-radius: 8px;
    padding: 4px 10px; cursor: pointer; font-size: 12px; font-weight: 600; transition: all .15s;
  }
  .btn:hover { background: var(--bg-btn-hover); border-color: var(--border-btn-hover); }
  .btn-active { background: var(--brand-btn); border-color: var(--brand-btn-border); color: #fff; }
  .btn-active:hover { background: var(--brand-btn-hover); color: #fff; }
  .locked .fs-btn, .locked .policy-btn { display: none; }

  .stage {
    flex: 1; display: flex; align-items: center; justify-content: center; position: relative;
    background: var(--bg-stage); overflow: hidden; transition: background-color .18s ease;
  }
  .stage.native-scroll { overflow: auto; align-items: flex-start; justify-content: flex-start; }
  #screenCanvas, #screenImg { max-width: 100%; max-height: 100%; object-fit: contain; display: block; user-select: none; -webkit-user-drag: none; }
  .stage.native-scroll #screenCanvas, .stage.native-scroll #screenImg { max-width: none; max-height: none; }
  #screenCanvas.ctrl-active, #screenImg.ctrl-active { cursor: crosshair; }
  .idle { text-align: center; color: var(--ink-secondary); }
  .idle h2 { color: var(--ink-primary); margin-bottom: 8px; }

  .status-overlay {
    position: absolute; inset: 0; display: flex; align-items: center; justify-content: center;
    padding: 20px; z-index: 15; pointer-events: auto;
  }
  .status-card {
    width: 100%; max-width: 520px; background: var(--bg-panel); border: 1px solid var(--border-panel);
    border-radius: 16px; padding: 20px 22px; box-shadow: var(--shadow-panel);
    backdrop-filter: blur(18px); color: var(--ink-body);
  }
  .status-card.is-error { border-color: rgba(248, 113, 113, 0.58); }
  .status-card.is-warn { border-color: rgba(251, 191, 36, 0.52); }
  .status-head { display: flex; align-items: center; gap: 10px; margin-bottom: 10px; }
  .status-icon { font-size: 20px; line-height: 1; }
  .status-spinner {
    width: 18px; height: 18px; border-radius: 50%;
    border: 2.5px solid var(--border-btn); border-top-color: var(--brand-accent);
    animation: qspin .85s linear infinite; flex-shrink: 0;
  }
  @keyframes qspin { to { transform: rotate(360deg); } }
  .status-title { font-size: 15px; font-weight: 700; color: var(--ink-primary); }
  .status-msg { font-size: 13px; line-height: 1.55; color: var(--ink-body); }
  .status-hint {
    margin-top: 10px; padding: 10px 12px; border-radius: 10px; font-size: 12px; line-height: 1.55;
    background: var(--bg-metric); border: 1px solid var(--border-metric); color: var(--ink-secondary);
  }
  .status-actions { margin-top: 14px; display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }

  .policy-panel {
    position: absolute; top: 12px; right: 14px; width: 356px; max-width: calc(100% - 28px);
    background: var(--bg-panel); border: 1px solid var(--border-panel);
    border-radius: 14px; padding: 14px; box-shadow: var(--shadow-panel);
    backdrop-filter: blur(18px); z-index: 30; display: none;
  }
  .policy-panel.open { display: block; }
  .pp-head { display: flex; align-items: center; justify-content: space-between; margin-bottom: 10px; }
  .pp-title { font-weight: 700; font-size: 13px; color: var(--ink-primary); }
  .pp-toast { font-size: 11px; color: var(--good); opacity: 0; transition: opacity .2s; }
  .pp-toast.show { opacity: 1; }
  .pp-sec { margin-top: 10px; }
  .pp-label { font-size: 11px; color: var(--ink-secondary); margin-bottom: 6px; display: flex; justify-content: space-between; }
  .pp-cur-label { color: var(--brand-accent); font-weight: 600; }
  .pp-summary { font-size: 11px; color: var(--ink-secondary); cursor: pointer; user-select: none; }
  .chip-row { display: flex; flex-wrap: wrap; gap: 6px; }
  .chip {
    padding: 5px 9px; border-radius: 8px; border: 1px solid var(--border-btn); background: var(--bg-chip);
    color: var(--ink-chip); font-size: 11.5px; font-weight: 600; cursor: pointer; transition: all .12s;
  }
  .chip:hover { border-color: var(--brand-accent); color: var(--ink-primary); }
  .chip.sel { background: var(--chip-sel-bg); border-color: var(--chip-sel-border); color: var(--chip-sel-fg); }
  .slider-row { display: flex; align-items: center; gap: 8px; }
  .slider-row input[type="range"] { flex: 1; accent-color: var(--brand-btn); cursor: pointer; }
  .q-val { min-width: 44px; text-align: right; font-family: ui-monospace, "SFMono-Regular", Menlo, "Cascadia Mono", Consolas, "Noto Sans Mono CJK SC", "DejaVu Sans Mono", monospace; font-weight: 700; color: var(--ink-primary); font-size: 12px; }
</style>
</head>
<body>
<div class="shell" id="shell">
  <div class="hud">
    <div class="hud-group">
      <strong class="brand-title" id="title">QLink 实时画面</strong>
      <span class="pill pill-win" id="modePill">窗口模式</span>
      <span class="pill pill-link" id="linkPill">等待连接...</span>
      <span class="pill pill-codec" id="codecPill">H.264</span>
    </div>
    <div class="metric-strip" id="metrics">
      <span class="metric"><span class="metric-k">帧率</span><span class="metric-v" id="mFps">-- fps</span></span>
      <span class="metric"><span class="metric-k">延迟</span><span class="metric-v" id="mRtt">-- ms</span></span>
      <span class="metric"><span class="metric-k">画质</span><span class="metric-v" id="mQual">--</span></span>
      <span class="metric"><span class="metric-k">网速</span><span class="metric-v" id="mSpeed">0 KB/s</span></span>
      <span class="metric"><span class="metric-k">流量</span><span class="metric-v" id="mTraffic">0 KB</span></span>
      <span class="metric metric-strat" id="mStrat">✨ 自动优化</span>
    </div>
    <div class="hud-group">
      <button class="btn policy-btn" id="policyBtn" style="display:none" onclick="togglePolicyPanel(event)">⚙️ 调策略</button>
      <button class="btn" id="inputBtn" style="display:none" onclick="toggleInputControl()">🖱️ 键鼠控制: 开</button>
      <button class="btn" id="zoomBtn" onclick="toggleZoomMode()">🔍 适应</button>
      <button class="btn fs-btn" id="fsBtn" onclick="toggleFs()">全屏</button>
    </div>
  </div>

  <div class="stage" id="stage">
    <canvas id="screenCanvas" style="display:none"></canvas>
    <img id="screenImg" style="display:none" alt="QLink Fallback Stream" />
    <div class="idle" id="idle" style="display:none">
      <h2 id="idleTitle">会话已结束</h2>
      <p id="idleDesc">推流端已停止画面传输，您可以关闭窗口或等待下一次连接。</p>
    </div>
    <div class="status-overlay" id="statusOverlay" style="display:none">
      <div class="status-card" id="statusCard">
        <div class="status-head">
          <div class="status-spinner" id="statusSpinner"></div>
          <span class="status-icon" id="statusIcon" style="display:none">⚠️</span>
          <div class="status-title" id="statusTitle">正在等待远端视频流...</div>
        </div>
        <div class="status-msg" id="statusMsg">已建立 QUIC 连接，正在等待首帧画面到达。</div>
        <div class="status-hint" id="statusHint" style="display:none"></div>
        <div class="status-actions">
          <button class="btn btn-active" onclick="requestKeyframe(true)">🔄 重新请求画面</button>
        </div>
      </div>
    </div>

    <div class="policy-panel" id="policyPanel" onclick="event.stopPropagation()">
      <div class="pp-head">
        <span class="pp-title">⚙️ 实时调策略（零闪烁生效）</span>
        <span class="pp-toast" id="ppToast">✓ 已生效</span>
      </div>

      <div class="pp-sec">
        <div class="pp-label"><span>快捷预设</span><span id="ppCurLabel" class="pp-cur-label"></span></div>
        <div class="chip-row">
          <button class="chip" data-preset="auto" onclick="sendPolicy({preset:'auto'})">✨ 自动最佳</button>
          <button class="chip" data-preset="original" onclick="sendPolicy({preset:'original'})">🎯 原画高清</button>
          <button class="chip" data-preset="high_fps" onclick="sendPolicy({preset:'high_fps'})">⚡ 1080p高刷</button>
          <button class="chip" data-preset="eco" onclick="sendPolicy({preset:'eco'})">🪶 480p省流</button>
        </div>
      </div>

      <div class="pp-sec">
        <div class="pp-label"><span>画质清晰度</span></div>
        <div class="chip-row" id="widthChips">
          <button class="chip" data-w="-1" onclick="sendPolicy({max_width:-1})">✨ 自动</button>
          <button class="chip" data-w="640" onclick="sendPolicy({max_width:640})">360p</button>
          <button class="chip" data-w="854" onclick="sendPolicy({max_width:854})">480p</button>
          <button class="chip" data-w="1280" onclick="sendPolicy({max_width:1280})">720p</button>
          <button class="chip" data-w="1920" onclick="sendPolicy({max_width:1920})">1080p</button>
          <button class="chip" data-w="2560" onclick="sendPolicy({max_width:2560})">2K</button>
          <button class="chip" data-w="3840" onclick="sendPolicy({max_width:3840})">4K</button>
          <button class="chip" data-w="0" onclick="sendPolicy({max_width:0})">原画</button>
        </div>
      </div>

      <div class="pp-sec">
        <div class="pp-label"><span>目标帧率 (FPS)</span></div>
        <div class="chip-row" id="fpsChips">
          <button class="chip" data-fps="0" onclick="sendPolicy({fps:0})">✨ 自动</button>
          <button class="chip" data-fps="5" onclick="sendPolicy({fps:5})">5</button>
          <button class="chip" data-fps="10" onclick="sendPolicy({fps:10})">10</button>
          <button class="chip" data-fps="15" onclick="sendPolicy({fps:15})">15</button>
          <button class="chip" data-fps="30" onclick="sendPolicy({fps:30})">30</button>
          <button class="chip" data-fps="60" onclick="sendPolicy({fps:60})">60</button>
          <button class="chip" data-fps="120" onclick="sendPolicy({fps:120})">120</button>
          <button class="chip" data-fps="240" onclick="sendPolicy({fps:240})">240</button>
          <button class="chip" data-fps="999" onclick="sendPolicy({fps:999})">不限</button>
        </div>
      </div>

      <details class="pp-sec" style="margin-top:12px">
        <summary class="pp-summary">高级压缩微调 (JPEG Q / 码率权重)</summary>
        <div style="margin-top:8px">
          <div class="pp-label">
            <span>质量系数</span>
            <button class="chip" id="qAutoBtn" style="padding:2px 7px;font-size:10.5px" onclick="sendPolicy({quality:0})">✨ 自动</button>
          </div>
          <div class="slider-row">
            <input type="range" id="qSlider" min="40" max="100" step="2" value="90"
              oninput="onQualitySlide(this.value)" onchange="sendPolicy({quality: parseInt(this.value, 10)})" />
            <span class="q-val" id="qVal">自动</span>
          </div>
        </div>
      </details>
    </div>
  </div>
</div>
<script>
  let currentMode = 'windowed';
  let currentThemePref = document.documentElement.dataset.theme || 'system';
  let isRemoteControl = false;
  let inputEnabled = true;
  let slidingQuality = false;
  let suppressNextMouseUp = false;
  let lastMouseTs = 0;
  let decodedW = 0;
  let decodedH = 0;
  let streamActive = true;
  let sentCloseBeacon = false;
  let activeSinceMs = 0;
  let readyNotified = false;

  function notifyViewerReady() {
    if (readyNotified) return;
    readyNotified = true;
    fetch('/ready', { method: 'POST' }).catch(() => {});
  }

  const darkMediaQuery = window.matchMedia ? window.matchMedia('(prefers-color-scheme: dark)') : null;
  function applyTheme(pref) {
    const mode = (pref === 'light' || pref === 'dark' || pref === 'system') ? pref : 'system';
    currentThemePref = mode;
    const resolved = mode === 'system'
      ? (darkMediaQuery && darkMediaQuery.matches ? 'dark' : 'light')
      : mode;
    if (document.documentElement.dataset.theme !== resolved) {
      document.documentElement.dataset.theme = resolved;
    }
  }
  applyTheme(currentThemePref);
  if (darkMediaQuery && darkMediaQuery.addEventListener) {
    darkMediaQuery.addEventListener('change', () => {
      if (currentThemePref === 'system') applyTheme('system');
    });
  }

  function notifyWindowClosing() {
    if (sentCloseBeacon || !isRemoteControl) return;
    sentCloseBeacon = true;
    try {
      if (navigator.sendBeacon) {
        navigator.sendBeacon('/close', '1');
      } else {
        fetch('/close', { method: 'POST', body: '1', keepalive: true }).catch(() => {});
      }
    } catch (_) {}
  }
  window.addEventListener('pagehide', notifyWindowClosing);
  window.addEventListener('beforeunload', notifyWindowClosing);

  const stageEl = document.getElementById('stage');
  const canvasEl = document.getElementById('screenCanvas');
  const imgEl = document.getElementById('screenImg');
  imgEl.addEventListener('load', () => {
    if (streamActive && imgEl.style.display === 'block') {
      notifyViewerReady();
    }
  });
  let nativePixelMode = false;
  let stageW = stageEl.clientWidth || window.innerWidth;
  let stageH = stageEl.clientHeight || (window.innerHeight - 48);
  let lastLayoutKey = '';
  let canvasShown = false;

  // --- GPU WebGL2/WebGL1 renderer with automatic 2D Canvas fallback (zero layout reflow per frame) ---
  function initWebGLRenderer(canvas) {
    const opts = {
      alpha: false,
      antialias: false,
      depth: false,
      stencil: false,
      preserveDrawingBuffer: false,
      powerPreference: 'high-performance'
    };
    const gl = canvas.getContext('webgl2', opts) || canvas.getContext('webgl', opts);
    if (!gl) return null;

    let program = null;
    let tex = null;
    let vbo = null;
    let contextLost = false;

    function compileShader(type, src) {
      const sh = gl.createShader(type);
      gl.shaderSource(sh, src);
      gl.compileShader(sh);
      if (!gl.getShaderParameter(sh, gl.COMPILE_STATUS)) {
        gl.deleteShader(sh);
        return null;
      }
      return sh;
    }

    function setup() {
      const vs = compileShader(
        gl.VERTEX_SHADER,
        'attribute vec2 a_pos; varying vec2 v_uv; void main(){ v_uv = vec2(a_pos.x * 0.5 + 0.5, 0.5 - a_pos.y * 0.5); gl_Position = vec4(a_pos, 0.0, 1.0); }'
      );
      const fs = compileShader(
        gl.FRAGMENT_SHADER,
        'precision mediump float; varying vec2 v_uv; uniform sampler2D u_tex; void main(){ gl_FragColor = texture2D(u_tex, v_uv); }'
      );
      if (!vs || !fs) return false;
      program = gl.createProgram();
      gl.attachShader(program, vs);
      gl.attachShader(program, fs);
      gl.linkProgram(program);
      gl.deleteShader(vs);
      gl.deleteShader(fs);
      if (!gl.getProgramParameter(program, gl.LINK_STATUS)) return false;

      gl.useProgram(program);
      vbo = gl.createBuffer();
      gl.bindBuffer(gl.ARRAY_BUFFER, vbo);
      gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1]), gl.STATIC_DRAW);
      const loc = gl.getAttribLocation(program, 'a_pos');
      gl.enableVertexAttribArray(loc);
      gl.vertexAttribPointer(loc, 2, gl.FLOAT, false, 0, 0);

      tex = gl.createTexture();
      gl.bindTexture(gl.TEXTURE_2D, tex);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
      return true;
    }

    if (!setup()) return null;

    canvas.addEventListener('webglcontextlost', e => {
      e.preventDefault();
      contextLost = true;
    });
    canvas.addEventListener('webglcontextrestored', () => {
      contextLost = !setup();
      requestKeyframe(true);
    });

    return {
      isWebGL: true,
      draw(source, targetW, targetH) {
        if (contextLost || gl.isContextLost()) return;
        gl.viewport(0, 0, targetW, targetH);
        gl.bindTexture(gl.TEXTURE_2D, tex);
        gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, source);
        gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
      }
    };
  }

  let renderer = initWebGLRenderer(canvasEl);
  let ctx2d = null;
  if (!renderer) {
    ctx2d = canvasEl.getContext('2d', { alpha: false, desynchronized: true });
    renderer = {
      isWebGL: false,
      draw(source, fw, fh) {
        if (!ctx2d) return;
        ctx2d.imageSmoothingEnabled = false;
        ctx2d.drawImage(source, 0, 0, fw, fh);
      }
    };
  }

  if (typeof ResizeObserver === 'function') {
    const ro = new ResizeObserver(entries => {
      for (const entry of entries) {
        const cr = entry.contentRect;
        if (cr.width > 0 && cr.height > 0) {
          stageW = cr.width;
          stageH = cr.height;
          lastLayoutKey = '';
        }
      }
    });
    ro.observe(stageEl);
  }

  // --- WebCodecs HEVC (5K Retina) + H.264 GPU Decoder with automatic browser fallback ---
  let decoder = null;
  let decKey = '';
  let decMode = ''; // 'hevc' | 'h264'
  let gotKey = false;
  let decErrorCount = 0;
  let hevcSupported = true;
  let requestedH264Fallback = false;
  let pendingVideoFrame = null;
  let rafPending = false;
  let lastKeyframeReqTs = 0;

  function clearPendingVideoFrame() {
    if (pendingVideoFrame) {
      try { pendingVideoFrame.close(); } catch (_) {}
      pendingVideoFrame = null;
    }
  }
  window.addEventListener('pagehide', clearPendingVideoFrame);
  window.addEventListener('beforeunload', clearPendingVideoFrame);

  if (typeof VideoDecoder === 'function') {
    VideoDecoder.isConfigSupported({
      codec: 'hev1.1.6.L180.B0',
      optimizeForLatency: true,
      hardwareAcceleration: 'prefer-hardware'
    }).then(r => {
      hevcSupported = !!(r && r.supported);
    }).catch(() => {
      hevcSupported = false;
    });
  }

  function triggerH264Fallback() {
    if (requestedH264Fallback) return;
    requestedH264Fallback = true;
    fetch('/policy', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ codec: 'h264' })
    }).catch(() => {});
  }

  function drawFrameCrisp(source, fw, fh) {
    decodedW = fw;
    decodedH = fh;
    const dpr = window.devicePixelRatio || 1;
    let cssW, cssH, targetW, targetH;
    if (nativePixelMode) {
      cssW = fw / dpr;
      cssH = fh / dpr;
      targetW = fw;
      targetH = fh;
    } else {
      const sw = stageW || window.innerWidth;
      const sh = stageH || (window.innerHeight - 48);
      const fitScale = Math.min(sw / fw, sh / fh);
      cssW = Math.max(1, Math.floor(fw * fitScale));
      cssH = Math.max(1, Math.floor(fh * fitScale));
      if (renderer.isWebGL) {
        targetW = Math.min(fw, Math.max(1, Math.round(cssW * dpr)));
        targetH = Math.min(fh, Math.max(1, Math.round(cssH * dpr)));
      } else {
        targetW = fw;
        targetH = fh;
      }
    }

    const layoutKey = fw + 'x' + fh + ':' + targetW + 'x' + targetH + ':' + cssW + 'x' + cssH + ':' + (nativePixelMode ? 1 : 0);
    if (layoutKey !== lastLayoutKey) {
      lastLayoutKey = layoutKey;
      if (canvasEl.width !== targetW || canvasEl.height !== targetH) {
        canvasEl.width = targetW;
        canvasEl.height = targetH;
      }
      canvasEl.style.width = cssW + 'px';
      canvasEl.style.height = cssH + 'px';
    }

    try {
      renderer.draw(source, targetW, targetH);
    } catch (_) {}

    if (streamActive && !canvasShown) {
      canvasShown = true;
      canvasEl.style.display = 'block';
      imgEl.style.display = 'none';
      const ov = document.getElementById('statusOverlay');
      if (ov) ov.style.display = 'none';
      notifyViewerReady();
    }
  }

  function flushPendingVideoFrame() {
    rafPending = false;
    const frame = pendingVideoFrame;
    pendingVideoFrame = null;
    if (!frame) return;
    try {
      const fw = frame.displayWidth || frame.codedWidth;
      const fh = frame.displayHeight || frame.codedHeight;
      drawFrameCrisp(frame, fw, fh);
    } finally {
      try { frame.close(); } catch (_) {}
    }
  }

  function splitAnnexBNals(data) {
    const nals = [];
    let start = -1;
    for (let i = 0; i < data.length; i++) {
      if (i + 3 < data.length && data[i] === 0 && data[i + 1] === 0 && data[i + 2] === 0 && data[i + 3] === 1) {
        if (start >= 0) nals.push(data.subarray(start, i));
        start = i + 4;
        i += 3;
      } else if (i + 2 < data.length && data[i] === 0 && data[i + 1] === 0 && data[i + 2] === 1) {
        if (start >= 0) nals.push(data.subarray(start, i));
        start = i + 3;
        i += 2;
      }
    }
    if (start >= 0 && start < data.length) nals.push(data.subarray(start));
    return nals;
  }

  function buildAvcC(sps, pps) {
    const buf = new Uint8Array(11 + sps.length + pps.length);
    let o = 0;
    buf[o++] = 1;
    buf[o++] = sps[1];
    buf[o++] = sps[2];
    buf[o++] = sps[3];
    buf[o++] = 0xff;
    buf[o++] = 0xe1;
    buf[o++] = (sps.length >> 8) & 0xff;
    buf[o++] = sps.length & 0xff;
    buf.set(sps, o); o += sps.length;
    buf[o++] = 1;
    buf[o++] = (pps.length >> 8) & 0xff;
    buf[o++] = pps.length & 0xff;
    buf.set(pps, o);
    return buf;
  }

  function nalsToAvcc(nals) {
    const kept = [];
    let total = 0;
    for (const n of nals) {
      if (!n.length) continue;
      const t = n[0] & 0x1f;
      if (t === 7 || t === 8) continue;
      kept.push(n);
      total += 4 + n.length;
    }
    const out = new Uint8Array(total);
    let o = 0;
    for (const n of kept) {
      out[o++] = (n.length >>> 24) & 0xff;
      out[o++] = (n.length >>> 16) & 0xff;
      out[o++] = (n.length >>> 8) & 0xff;
      out[o++] = n.length & 0xff;
      out.set(n, o);
      o += n.length;
    }
    return out;
  }

  function requestKeyframe(force) {
    const now = performance.now();
    if (!force && now - lastKeyframeReqTs < 1000) return;
    lastKeyframeReqTs = now;
    fetch('/keyframe', { method: 'POST' }).catch(() => {});
  }

  function createVideoDecoder(mode, w) {
    return new VideoDecoder({
      output: frame => {
        decErrorCount = 0;
        clearPendingVideoFrame();
        pendingVideoFrame = frame;
        if (!rafPending) {
          rafPending = true;
          requestAnimationFrame(flushPendingVideoFrame);
        }
      },
      error: err => {
        console.warn('QLink VideoDecoder error:', err);
        gotKey = false;
        decKey = '';
        decErrorCount += 1;
        clearPendingVideoFrame();
        try { decoder?.close(); } catch (_) {}
        decoder = null;
        if (mode === 'hevc' && decErrorCount >= 1) {
          hevcSupported = false;
          triggerH264Fallback();
        } else if (decErrorCount === 2 && w > 1920) {
          fetch('/policy', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({ max_width: 1920 })
          }).catch(() => {});
        }
        setTimeout(() => requestKeyframe(true), Math.min(2000, decErrorCount * 250));
      }
    });
  }

  function configureH264Decoder(nals, w, h) {
    const sps = nals.find(n => n.length >= 4 && (n[0] & 0x1f) === 7);
    const pps = nals.find(n => n.length >= 1 && (n[0] & 0x1f) === 8);
    if (!sps || !pps) return false;
    const hex = b => b.toString(16).padStart(2, '0');
    const codecStr = 'avc1.' + hex(sps[1]) + hex(sps[2]) + hex(sps[3]);
    const avcC = buildAvcC(sps, pps);
    const keySig = 'h264:' + codecStr + ':' + w + 'x' + h + ':' + sps.length + ':' + pps.length;
    if (decoder && decoder.state === 'configured' && decKey === keySig) {
      return true;
    }
    try { decoder?.close(); } catch (_) {}
    gotKey = false;
    decKey = keySig;
    decMode = 'h264';
    decoder = createVideoDecoder('h264', w);
    decoder.configure({
      codec: codecStr,
      description: avcC,
      optimizeForLatency: true,
      hardwareAcceleration: 'prefer-hardware'
    });
    return true;
  }

  function configureHevcDecoder(w, h) {
    const codecStr = (w > 4096 || h > 2304) ? 'hev1.1.6.L180.B0' : 'hev1.1.6.L153.B0';
    const keySig = 'hevc:' + codecStr + ':' + w + 'x' + h;
    if (decoder && decoder.state === 'configured' && decKey === keySig) {
      return true;
    }
    try { decoder?.close(); } catch (_) {}
    gotKey = false;
    decKey = keySig;
    decMode = 'hevc';
    decoder = createVideoDecoder('hevc', w);
    decoder.configure({
      codec: codecStr,
      optimizeForLatency: true,
      hardwareAcceleration: 'prefer-hardware'
    });
    return true;
  }

  async function renderJpegOnCanvas(payload) {
    try {
      const bmp = await createImageBitmap(new Blob([payload], { type: 'image/jpeg' }));
      drawFrameCrisp(bmp, bmp.width, bmp.height);
      bmp.close();
    } catch (_) {}
  }

  function handleBinaryPacket(kind, w, h, tsMs, payload) {
    if (kind === 0) {
      renderJpegOnCanvas(payload.slice());
      return;
    }
    if (typeof VideoDecoder !== 'function') return;

    // HEVC (H.265) native 5K/4K/1080p path (kind 3 = Keyframe, kind 4 = Delta)
    if (kind === 3) {
      if (!hevcSupported) {
        triggerH264Fallback();
        return;
      }
      try {
        configureHevcDecoder(w, h);
        gotKey = true;
        decoder.decode(new EncodedVideoChunk({
          type: 'key',
          timestamp: tsMs * 1000,
          data: payload
        }));
      } catch (e) {
        console.warn('QLink HEVC key failed, falling back to H.264:', e);
        hevcSupported = false;
        gotKey = false;
        triggerH264Fallback();
      }
      return;
    }
    if (kind === 4) {
      if (!hevcSupported) {
        triggerH264Fallback();
        return;
      }
      if (!gotKey || decMode !== 'hevc' || !decoder || decoder.state !== 'configured') return;
      if (decoder.decodeQueueSize > 12) {
        gotKey = false;
        requestKeyframe(false);
        return;
      }
      try {
        decoder.decode(new EncodedVideoChunk({
          type: 'delta',
          timestamp: tsMs * 1000,
          data: payload
        }));
      } catch (e) {
        console.warn('QLink HEVC delta failed:', e);
        gotKey = false;
        requestKeyframe(false);
      }
      return;
    }

    // H.264 (AVC) universal fallback path (kind 1 = Keyframe, kind 2 = Delta)
    if (kind === 1) {
      const nals = splitAnnexBNals(payload);
      if (!configureH264Decoder(nals, w, h)) {
        requestKeyframe(false);
        return;
      }
      const avccData = nalsToAvcc(nals);
      if (avccData.length === 0) return;
      gotKey = true;
      try {
        decoder.decode(new EncodedVideoChunk({
          type: 'key',
          timestamp: tsMs * 1000,
          data: avccData
        }));
      } catch (e) {
        console.warn('QLink key decode failed:', e);
        gotKey = false;
        requestKeyframe(false);
      }
    } else if (kind === 2 && gotKey && decMode === 'h264' && decoder && decoder.state === 'configured') {
      if (decoder.decodeQueueSize > 12) {
        gotKey = false;
        requestKeyframe(false);
        return;
      }
      const avccData = nalsToAvcc(splitAnnexBNals(payload));
      if (avccData.length === 0) return;
      try {
        decoder.decode(new EncodedVideoChunk({
          type: 'delta',
          timestamp: tsMs * 1000,
          data: avccData
        }));
      } catch (e) {
        console.warn('QLink delta decode failed:', e);
        gotKey = false;
        requestKeyframe(false);
      }
    }
  }

  async function startBinaryStreamLoop() {
    if (typeof VideoDecoder !== 'function') {
      imgEl.src = '/stream.mjpg';
      imgEl.style.display = 'block';
      return;
    }
    let rxBuf = new Uint8Array(256 * 1024);
    while (true) {
      try {
        const resp = await fetch('/stream.bin', { cache: 'no-store' });
        if (!resp.ok || !resp.body) {
          await new Promise(r => setTimeout(r, 400));
          continue;
        }
        const reader = resp.body.getReader();
        let rxStart = 0;
        let rxEnd = 0;
        while (true) {
          const { value, done } = await reader.read();
          if (done) break;
          if (!value || value.length === 0) continue;

          if (rxEnd + value.length > rxBuf.length) {
            if (rxStart > 0) {
              rxBuf.copyWithin(0, rxStart, rxEnd);
              rxEnd -= rxStart;
              rxStart = 0;
            }
            if (rxEnd + value.length > rxBuf.length) {
              const nextCap = Math.max(rxBuf.length * 2, rxEnd + value.length);
              const next = new Uint8Array(nextCap);
              next.set(rxBuf.subarray(0, rxEnd), 0);
              rxBuf = next;
            }
          }
          rxBuf.set(value, rxEnd);
          rxEnd += value.length;

          while (rxStart + 18 <= rxEnd) {
            if (rxBuf[rxStart] !== 0x51 || rxBuf[rxStart + 1] !== 0x4c || rxBuf[rxStart + 2] !== 0x46 || rxBuf[rxStart + 3] !== 0x31) {
              rxStart += 1;
              continue;
            }
            const dv = new DataView(rxBuf.buffer, rxBuf.byteOffset + rxStart, 18);
            const kind = dv.getUint8(4);
            const w = dv.getUint16(6, false);
            const h = dv.getUint16(8, false);
            const tsMs = dv.getUint32(10, false);
            const len = dv.getUint32(14, false);
            if (rxStart + 18 + len > rxEnd) break;
            const payload = rxBuf.subarray(rxStart + 18, rxStart + 18 + len);
            rxStart += 18 + len;
            handleBinaryPacket(kind, w, h, tsMs, payload);
          }

          if (rxStart === rxEnd) {
            rxStart = 0;
            rxEnd = 0;
          } else if (rxStart > 65536 || rxStart > (rxBuf.length >> 1)) {
            rxBuf.copyWithin(0, rxStart, rxEnd);
            rxEnd -= rxStart;
            rxStart = 0;
          }
        }
      } catch (_) {}
      await new Promise(r => setTimeout(r, 350));
    }
  }
  startBinaryStreamLoop();

  function toggleZoomMode() {
    nativePixelMode = !nativePixelMode;
    lastLayoutKey = '';
    stageEl.classList.toggle('native-scroll', nativePixelMode);
    const btn = document.getElementById('zoomBtn');
    btn.textContent = nativePixelMode ? '🔍 1:1 原像素' : '🔍 适应';
    btn.classList.toggle('btn-active', nativePixelMode);
    requestKeyframe(true);
  }
  window.addEventListener('resize', () => {
    stageW = stageEl.clientWidth || window.innerWidth;
    stageH = stageEl.clientHeight || (window.innerHeight - 48);
    lastLayoutKey = '';
    clearTimeout(window._rszT);
    window._rszT = setTimeout(() => requestKeyframe(false), 120);
  });
  function toggleFs() {
    if (!document.fullscreenElement) {
      document.documentElement.requestFullscreen?.().catch(() => {});
    } else if (currentMode !== 'fullscreen_locked') {
      document.exitFullscreen?.().catch(() => {});
    }
  }
  function setPolicyPanelOpen(open) {
    const p = document.getElementById('policyPanel');
    const b = document.getElementById('policyBtn');
    p.classList.toggle('open', open);
    b.classList.toggle('btn-active', open);
  }
  function togglePolicyPanel(e) {
    if (e) e.stopPropagation();
    const p = document.getElementById('policyPanel');
    setPolicyPanelOpen(!p.classList.contains('open'));
  }
  // Clicking anywhere outside the policy panel & its toggle button closes it immediately.
  document.addEventListener('pointerdown', e => {
    const panel = document.getElementById('policyPanel');
    if (!panel || !panel.classList.contains('open')) return;
    const btn = document.getElementById('policyBtn');
    if (panel.contains(e.target) || (btn && btn.contains(e.target))) return;
    setPolicyPanelOpen(false);
    // If user clicked the remote screen to dismiss the panel, don't forward that click to remote host!
    if (canvasEl.contains(e.target) || imgEl.contains(e.target)) {
      suppressNextMouseUp = true;
      e.stopPropagation();
      e.preventDefault();
    }
  }, true);
  window.addEventListener('pointerup', () => {
    if (suppressNextMouseUp) {
      setTimeout(() => { suppressNextMouseUp = false; }, 0);
    }
  });
  function toggleInputControl() {
    inputEnabled = !inputEnabled;
    const btn = document.getElementById('inputBtn');
    btn.textContent = inputEnabled ? '🖱️ 键鼠控制: 开' : '🖱️ 键鼠控制: 关';
    btn.classList.toggle('btn-active', inputEnabled);
    canvasEl.classList.toggle('ctrl-active', isRemoteControl && inputEnabled);
    imgEl.classList.toggle('ctrl-active', isRemoteControl && inputEnabled);
  }
  function onQualitySlide(val) {
    slidingQuality = true;
    document.getElementById('qVal').textContent = 'Q' + val;
  }
  async function sendPolicy(payload) {
    slidingQuality = false;
    try {
      const r = await fetch('/policy', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(payload),
      });
      if (r.ok) {
        const toast = document.getElementById('ppToast');
        toast.classList.add('show');
        clearTimeout(window._ppTimer);
        window._ppTimer = setTimeout(() => toast.classList.remove('show'), 1400);
        setTimeout(poll, 120);
      }
    } catch (_) {}
  }

  function postInput(ev) {
    if (!isRemoteControl || !inputEnabled) return;
    fetch('/input', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(ev),
    }).catch(() => {});
  }
  function attachInputEvents(el) {
    el.addEventListener('mousemove', e => {
      if (!isRemoteControl || !inputEnabled) return;
      const now = performance.now();
      if (now - lastMouseTs < 16) return;
      lastMouseTs = now;
      const rect = el.getBoundingClientRect();
      if (rect.width <= 0 || rect.height <= 0) return;
      const natW = decodedW || el.naturalWidth || rect.width;
      const natH = decodedH || el.naturalHeight || rect.height;
      const nx = Math.round(((e.clientX - rect.left) / rect.width) * natW);
      const ny = Math.round(((e.clientY - rect.top) / rect.height) * natH);
      postInput({ kind: 'mouse_move', x: nx, y: ny, relative: false });
    });
    el.addEventListener('mousedown', e => {
      if (!isRemoteControl || !inputEnabled) return;
      if (document.getElementById('policyPanel').classList.contains('open')) return;
      if (suppressNextMouseUp) return;
      postInput({ kind: 'mouse_button', button: e.button, pressed: true });
    });
    el.addEventListener('mouseup', e => {
      if (suppressNextMouseUp) {
        suppressNextMouseUp = false;
        return;
      }
      if (!isRemoteControl || !inputEnabled) return;
      if (document.getElementById('policyPanel').classList.contains('open')) return;
      postInput({ kind: 'mouse_button', button: e.button, pressed: false });
    });
    el.addEventListener('wheel', e => {
      if (!isRemoteControl || !inputEnabled) return;
      e.preventDefault();
      postInput({ kind: 'mouse_wheel', dx: Math.round(e.deltaX), dy: Math.round(e.deltaY) });
    }, { passive: false });
  }
  attachInputEvents(canvasEl);
  attachInputEvents(imgEl);

  document.addEventListener('keydown', e => {
    if (e.key === 'Escape' && document.getElementById('policyPanel').classList.contains('open')) {
      setPolicyPanelOpen(false);
      return;
    }
    if (e.altKey && e.key.toLowerCase() === 'p') {
      const btn = document.getElementById('policyBtn');
      if (btn.style.display !== 'none') togglePolicyPanel();
      return;
    }
    if (!isRemoteControl || !inputEnabled) return;
    if (document.getElementById('policyPanel').classList.contains('open')) return;
    postInput({ kind: 'key', scancode: e.keyCode || 0, pressed: true });
  });
  document.addEventListener('keyup', e => {
    if (!isRemoteControl || !inputEnabled) return;
    if (document.getElementById('policyPanel').classList.contains('open')) return;
    postInput({ kind: 'key', scancode: e.keyCode || 0, pressed: false });
  });
  document.addEventListener('contextmenu', e => {
    if (currentMode === 'fullscreen_locked' || (isRemoteControl && inputEnabled)) e.preventDefault();
  });
  document.addEventListener('click', () => {
    if (currentMode === 'fullscreen_locked' && !document.fullscreenElement) {
      document.documentElement.requestFullscreen?.().catch(() => {});
    }
  });

  function syncPolicySelection(st) {
    document.querySelectorAll('#fpsChips .chip').forEach(el => {
      el.classList.toggle('sel', parseInt(el.dataset.fps, 10) === st.policy_fps);
    });
    document.querySelectorAll('#widthChips .chip').forEach(el => {
      el.classList.toggle('sel', parseInt(el.dataset.w, 10) === st.policy_width);
    });
    document.getElementById('qAutoBtn').classList.toggle('sel', st.auto_quality);
    if (!slidingQuality) {
      const slider = document.getElementById('qSlider');
      const qNum = st.quality > 0 ? st.quality : 90;
      slider.value = qNum;
      document.getElementById('qVal').textContent = st.auto_quality ? ('自动 Q' + qNum) : ('Q' + qNum);
    }
    document.getElementById('ppCurLabel').textContent = st.strategy_label || '';
  }

  async function poll() {
    try {
      const r = await fetch('/state', { cache: 'no-store' });
      const st = await r.json();
      currentMode = st.display_mode;
      isRemoteControl = !!st.is_remote_control;
      streamActive = !!st.active;
      if (st.theme) applyTheme(st.theme);

      const shell = document.getElementById('shell');
      const modePill = document.getElementById('modePill');
      const linkPill = document.getElementById('linkPill');
      const codecPill = document.getElementById('codecPill');
      const policyBtn = document.getElementById('policyBtn');
      const inputBtn = document.getElementById('inputBtn');
      const idle = document.getElementById('idle');

      policyBtn.style.display = st.allow_policy_control ? 'inline-block' : 'none';
      inputBtn.style.display = isRemoteControl ? 'inline-block' : 'none';
      inputBtn.classList.toggle('btn-active', isRemoteControl && inputEnabled);
      canvasEl.classList.toggle('ctrl-active', isRemoteControl && inputEnabled);
      imgEl.classList.toggle('ctrl-active', isRemoteControl && inputEnabled);

      if (st.active) {
        document.getElementById('title').textContent = isRemoteControl
          ? ('🖥️ 远控 · ' + (st.presenter_name || '远端设备'))
          : ((st.presenter_name || '教师') + ' 正在演示');
        modePill.textContent = isRemoteControl ? '远程控制' : (st.display_mode_label || st.display_mode);
        modePill.className = 'pill ' + (isRemoteControl ? 'pill-ctrl' : (st.display_mode === 'fullscreen_locked' ? 'pill-lock' : 'pill-win'));
        shell.className = 'shell' + (st.display_mode === 'fullscreen_locked' ? ' locked' : '');
        linkPill.textContent = st.transport_label || 'QUIC';
        codecPill.textContent = st.codec_label || 'H.264';

        const fpsVal = st.fps || 0;
        const tgtNum = st.target_fps || 0;
        const tgtStr = tgtNum >= 999 ? '不限' : (tgtNum > 0 ? tgtNum : 'Auto');
        const mFps = document.getElementById('mFps');
        mFps.textContent = fpsVal.toFixed(1) + ' / ' + tgtStr + ' fps';
        const goodCut = (tgtNum > 0 && tgtNum < 30) ? Math.max(1, tgtNum * 0.78) : 24;
        const warnCut = (tgtNum > 0 && tgtNum < 30) ? Math.max(1, tgtNum * 0.45) : 12;
        mFps.className = 'metric-v ' + (fpsVal >= goodCut || fpsVal === 0 ? 'metric-good' : (fpsVal >= warnCut ? 'metric-warn' : 'metric-bad'));

        const rtt = st.rtt_ms || 0;
        const mRtt = document.getElementById('mRtt');
        mRtt.textContent = rtt + ' ms';
        mRtt.className = 'metric-v ' + (rtt <= 20 ? 'metric-good' : (rtt <= 60 ? 'metric-warn' : 'metric-bad'));

        const w = decodedW || st.frame_width || 0;
        const h = decodedH || st.frame_height || 0;
        function formatVideoQuality(pxW, polW) {
          if (polW === 0) {
            if (pxW >= 4800) return '原画 · 5K';
            if (pxW >= 3600) return '原画 · 4K';
            if (pxW >= 2400) return '原画 · 2K+';
            return '原画';
          }
          if (pxW <= 0) return '等待画面';
          if (pxW <= 720) return '360p 极省流';
          if (pxW <= 1024) return '480p 标清';
          if (pxW <= 1500) return '720p 准清';
          if (pxW <= 2100) return '1080p 高清';
          if (pxW <= 2800) return '2K 超清';
          if (pxW <= 4096) return '4K 极清';
          return '5K 极清';
        }
        const mQual = document.getElementById('mQual');
        if (st.error_message && !canvasShown && imgEl.style.display !== 'block') {
          mQual.textContent = '采集受阻';
          mQual.className = 'metric-v metric-bad';
        } else {
          mQual.textContent = formatVideoQuality(w, st.policy_width);
          mQual.className = 'metric-v';
        }
        const detail = (w > 0 ? (w + '×' + h) : '')
          + (st.quality > 0 ? (' · Q' + st.quality) : '')
          + (st.last_frame_kb > 0 ? (' · ' + st.last_frame_kb + 'KB') : '');
        mQual.title = detail;

        function fmtRate(bps) {
          if (!bps || bps < 1024) return '0 KB/s';
          if (bps < 1024 * 1024) return Math.round(bps / 1024) + ' KB/s';
          return (bps / (1024 * 1024)).toFixed(1) + ' MB/s';
        }
        function fmtTraffic(b) {
          if (!b || b < 1024) return '0 KB';
          if (b < 1024 * 1024) return Math.round(b / 1024) + ' KB';
          if (b < 1024 * 1024 * 1024) return (b / (1024 * 1024)).toFixed(1) + ' MB';
          return (b / (1024 * 1024 * 1024)).toFixed(2) + ' GB';
        }
        document.getElementById('mSpeed').textContent = fmtRate(st.bytes_per_sec || 0);
        document.getElementById('mTraffic').textContent = fmtTraffic(st.total_bytes || 0);
        document.getElementById('mStrat').textContent = st.strategy_label || '✨ 自动优化';

        syncPolicySelection(st);
        idle.style.display = 'none';

        if (!activeSinceMs) activeSinceMs = Date.now();
        const statusOverlay = document.getElementById('statusOverlay');
        const statusCard = document.getElementById('statusCard');
        const statusSpinner = document.getElementById('statusSpinner');
        const statusIcon = document.getElementById('statusIcon');
        const statusTitle = document.getElementById('statusTitle');
        const statusMsg = document.getElementById('statusMsg');
        const statusHint = document.getElementById('statusHint');

        if (canvasShown || imgEl.style.display === 'block') {
          statusOverlay.style.display = 'none';
          notifyViewerReady();
        } else if (st.error_message) {
          statusOverlay.style.display = 'flex';
          statusCard.className = 'status-card is-error';
          statusSpinner.style.display = 'none';
          statusIcon.style.display = 'inline';
          statusIcon.textContent = st.error_code === 'permission_denied' ? '🔒' : '⚠️';
          statusTitle.textContent = st.error_code === 'permission_denied'
            ? '被控端录屏权限被拒绝'
            : '远端画面采集失败';
          statusMsg.textContent = st.error_message;
          if (st.error_hint) {
            statusHint.style.display = 'block';
            statusHint.textContent = st.error_hint;
          } else {
            statusHint.style.display = 'none';
          }
          notifyViewerReady();
        } else if (Date.now() - activeSinceMs >= 6000) {
          statusOverlay.style.display = 'flex';
          statusCard.className = 'status-card is-warn';
          statusSpinner.style.display = 'none';
          statusIcon.style.display = 'inline';
          statusIcon.textContent = '⏳';
          statusTitle.textContent = '已连接，但尚未收到视频画面';
          statusMsg.textContent = '控制链路已连通，但超过 6 秒未收到首帧视频数据。';
          statusHint.style.display = 'block';
          statusHint.textContent = '若被控端是 macOS，请确认其「系统设置 → 隐私与安全性 → 录屏与系统录音」已授权并重启被控端；或检查被控端是否处于锁屏/黑屏状态。';
        } else {
          statusOverlay.style.display = 'flex';
          statusCard.className = 'status-card';
          statusSpinner.style.display = 'inline-block';
          statusIcon.style.display = 'none';
          statusTitle.textContent = '正在等待远端视频流...';
          statusMsg.textContent = (st.transport_label || 'QUIC') + ' · 正在请求关键帧...';
          statusHint.style.display = 'none';
        }

        if (st.display_mode === 'fullscreen_locked' && !document.fullscreenElement) {
          document.documentElement.requestFullscreen?.().catch(() => {});
        }
      } else {
        activeSinceMs = 0;
        readyNotified = false;
        document.getElementById('statusOverlay').style.display = 'none';
        clearPendingVideoFrame();
        canvasShown = false;
        canvasEl.style.display = 'none';
        imgEl.style.display = 'none';
        idle.style.display = 'block';
        setPolicyPanelOpen(false);
        if (document.fullscreenElement) {
          document.exitFullscreen?.().catch(() => {});
        }
      }
    } catch (_) {}
  }
  poll();
  setInterval(poll, 500);
</script>
</body>
</html>
"#;

#[cfg(test)]
mod tests {
    use super::*;

    async fn http_req(port: u16, req: &str) -> String {
        let mut s = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
        s.write_all(req.as_bytes()).await.unwrap();
        let mut resp = String::new();
        s.read_to_string(&mut resp).await.unwrap();
        resp
    }

    #[tokio::test]
    async fn viewer_theme_sync_and_close_auto_exit_with_reload_grace() {
        let viewer = LocalViewerServer::start(0, false).await.unwrap();
        let (closed_tx, mut closed_rx) = mpsc::unbounded_channel::<()>();
        viewer.set_window_closed_handler(Some(closed_tx));
        viewer.set_theme("light");
        viewer.start_remote_control("rc-1".into(), "MacMini".into(), "QUIC-TLS".into());

        let port: u16 = viewer
            .url()
            .trim_start_matches("http://127.0.0.1:")
            .trim_end_matches('/')
            .parse()
            .unwrap();

        // 1. Initial GET / reflects Day (light) theme & contains outside-click + close beacon handlers
        let html = http_req(
            port,
            "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
        )
        .await;
        assert!(html.contains(r#"data-theme="light""#));
        assert!(html.contains("pointerdown"));
        assert!(html.contains("sendBeacon('/close'"));

        // 2. Live theme hot-switch -> /state reflects dark immediately
        viewer.set_theme("dark");
        let st_dark = http_req(
            port,
            "GET /state HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
        )
        .await;
        assert!(st_dark.contains(r#""theme":"dark""#));

        // 3. Reload grace: POST /close followed quickly by GET / must NOT terminate session
        let close_resp1 = http_req(
            port,
            "POST /close HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 1\r\nConnection: close\r\n\r\n1",
        )
        .await;
        assert!(close_resp1.contains("200 OK"));
        tokio::time::sleep(Duration::from_millis(80)).await;
        let _reloaded = http_req(
            port,
            "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
        )
        .await;
        assert!(
            tokio::time::timeout(Duration::from_millis(650), closed_rx.recv())
                .await
                .is_err(),
            "page reload within grace period must not close remote session"
        );

        // 4. Genuine window close: POST /close without reload MUST trigger auto-exit!
        let close_resp2 = http_req(
            port,
            "POST /close HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 1\r\nConnection: close\r\n\r\n1",
        )
        .await;
        assert!(close_resp2.contains("200 OK"));
        tokio::time::timeout(Duration::from_secs(2), closed_rx.recv())
            .await
            .expect("closing control window must trigger automatic remote exit")
            .expect("closed channel unexpectedly dropped");
    }

    #[tokio::test]
    async fn viewer_reports_capture_error_in_state_and_clears_on_frame() {
        let viewer = LocalViewerServer::start(0, false).await.unwrap();
        viewer.start_remote_control("rc-err".into(), "MacMini".into(), "QUIC-TLS".into());
        viewer.set_stream_error(
            "permission_denied",
            "被控端 macOS 录屏权限被系统拒绝（TCC）",
            "请在系统设置中重新勾选授权",
        );

        let port: u16 = viewer
            .url()
            .trim_start_matches("http://127.0.0.1:")
            .trim_end_matches('/')
            .parse()
            .unwrap();
        let st_err = http_req(
            port,
            "GET /state HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
        )
        .await;
        assert!(st_err.contains(r#""error_code":"permission_denied""#));
        assert!(st_err.contains("TCC"));

        viewer.push_jpeg_frame(Bytes::from_static(b"\xff\xd8\xff"), None, Some((1280, 720)));
        let st_ok = http_req(
            port,
            "GET /state HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
        )
        .await;
        assert!(st_ok.contains(r#""error_code":"""#));
        assert!(st_ok.contains(r#""error_message":"""#));
    }

    #[tokio::test]
    async fn viewer_ready_signal_fires_once_per_session_and_resets_on_restart() {
        let viewer = LocalViewerServer::start(0, false).await.unwrap();
        let (ready_tx, mut ready_rx) = mpsc::unbounded_channel::<()>();
        viewer.set_first_frame_handler(Some(ready_tx));
        viewer.start_remote_control("rc-ready-1".into(), "MacMini".into(), "QUIC-TLS".into());

        let port: u16 = viewer
            .url()
            .trim_start_matches("http://127.0.0.1:")
            .trim_end_matches('/')
            .parse()
            .unwrap();

        let r1 = http_req(
            port,
            "POST /ready HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        )
        .await;
        assert!(r1.contains("200 OK"));
        tokio::time::timeout(Duration::from_secs(1), ready_rx.recv())
            .await
            .expect("POST /ready must signal first frame")
            .unwrap();

        // Duplicate POST /ready within same session must not re-fire
        let r2 = http_req(
            port,
            "POST /ready HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        )
        .await;
        assert!(r2.contains("200 OK"));
        assert!(
            tokio::time::timeout(Duration::from_millis(80), ready_rx.recv())
                .await
                .is_err(),
            "duplicate POST /ready must be deduplicated"
        );

        // Starting a new remote control session resets ready_signaled
        viewer.start_remote_control("rc-ready-2".into(), "MacMini".into(), "QUIC-TLS".into());
        let r3 = http_req(
            port,
            "POST /ready HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        )
        .await;
        assert!(r3.contains("200 OK"));
        tokio::time::timeout(Duration::from_secs(1), ready_rx.recv())
            .await
            .expect("new session must allow POST /ready again")
            .unwrap();
    }
}
