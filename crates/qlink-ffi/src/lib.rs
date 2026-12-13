//! In-process Rust remote desktop client engine (`qlink-ffi`) for Android & Flutter UI.
//!
//! Replaces external `qlink-cli` subprocess + local HTTP `/stream.bin` + browser decoding with
//! direct QUIC RFC 9221 / MoQ GOP streaming into native GPU hardware decoders (`MediaCodec`).

#[cfg(target_os = "android")]
mod android_jni;

#[cfg(not(target_os = "android"))]
mod c_api;

use std::collections::{HashMap, VecDeque};
use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, anyhow};
use bytes::Bytes;
use parking_lot::{Mutex, RwLock};
use qlink_desktop::{
    InputEvent, LivePolicyUpdate, LiveTelemetry, encode_mouse_move_datagram, open_input_channel,
    send_reliable_input, unpack_media_payload,
};
use qlink_net::{
    ConnectOptions, KnownPeersBook, NodeIdentity, QlinkNode, QlinkSession, discover_lan,
    parse_connection_pin, parse_direct_target, read_len_prefixed, write_len_prefixed,
};
use qlink_proto::channel::{ChannelKind, DatagramKind, LinkKind, Permissions, TransportMode};
use qlink_proto::framepkt::FrameReassembler;
use qlink_proto::signaling::ControlMsg;
use qlink_proto::{DEFAULT_AGENT_UDP_PORT, DEFAULT_LAN_DISCOVER_PORT};
use serde::Deserialize;
use tokio::net::lookup_host;
use tokio::runtime::{Builder, Runtime};
use tokio::sync::{mpsc, watch};

static RUNTIME: OnceLock<Runtime> = OnceLock::new();
static MANAGER: OnceLock<SessionManager> = OnceLock::new();

pub fn runtime() -> &'static Runtime {
    RUNTIME.get_or_init(|| {
        Builder::new_multi_thread()
            .worker_threads(4)
            .thread_name("qlink-ffi-rt")
            .enable_all()
            .build()
            .expect("failed to build qlink-ffi Tokio runtime")
    })
}

pub fn session_manager() -> &'static SessionManager {
    MANAGER.get_or_init(SessionManager::new)
}

#[derive(Debug, Clone, Deserialize)]
pub struct RemoteSessionConfig {
    pub data_dir: String,
    pub target: String,
    #[serde(default)]
    pub pin: String,
    #[serde(default)]
    pub cert_fp: Option<String>,
    #[serde(default)]
    pub lan_hint: Option<String>,
    #[serde(default)]
    pub rendezvous: Option<String>,
    #[serde(default)]
    pub server_key: String,
    #[serde(default)]
    pub plaintext: bool,
    #[serde(default = "default_true")]
    pub allow_relay: bool,
    #[serde(default = "default_port")]
    pub port: u16,
    #[serde(default = "default_source")]
    pub source: String,
    #[serde(default)]
    pub fps: u16,
    #[serde(default)]
    pub quality: u8,
    #[serde(default = "default_max_width")]
    pub max_width: i32,
    #[serde(default)]
    pub count: Option<u32>,
    #[serde(default)]
    pub media_test: bool,
}

fn default_true() -> bool {
    true
}

fn default_port() -> u16 {
    DEFAULT_AGENT_UDP_PORT
}

fn default_source() -> String {
    "screen:0".to_string()
}

fn default_max_width() -> i32 {
    -1
}

pub trait SessionCallbacks: Send + Sync + 'static {
    fn on_connected(&self, peer_meta_json: &str);
    fn on_video_frame(&self, kind: u8, width: u32, height: u32, ts_ms: u32, payload: &[u8]);
    fn on_telemetry(&self, telemetry_json: &str);
    fn on_error(&self, message: &str);
    fn on_closed(&self, reason: &str);
}

struct ActiveSession {
    live_quic: Arc<RwLock<Option<QlinkSession>>>,
    policy_tx: mpsc::UnboundedSender<LivePolicyUpdate>,
    keyframe_tx: mpsc::UnboundedSender<()>,
    input_tx: mpsc::UnboundedSender<InputEvent>,
    stop_tx: watch::Sender<bool>,
}

pub struct SessionManager {
    next_id: AtomicU64,
    sessions: RwLock<HashMap<u64, Arc<ActiveSession>>>,
}

impl Default for SessionManager {
    fn default() -> Self {
        Self::new()
    }
}

impl SessionManager {
    pub fn new() -> Self {
        Self {
            next_id: AtomicU64::new(1),
            sessions: RwLock::new(HashMap::new()),
        }
    }

    pub fn active_count(&self) -> usize {
        self.sessions.read().len()
    }

    pub fn start_remote_control(
        &self,
        cfg: RemoteSessionConfig,
        callbacks: Arc<dyn SessionCallbacks>,
    ) -> u64 {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let (policy_tx, policy_rx) = mpsc::unbounded_channel();
        let (keyframe_tx, keyframe_rx) = mpsc::unbounded_channel();
        let (input_tx, input_rx) = mpsc::unbounded_channel();
        let (stop_tx, stop_rx) = watch::channel(false);
        let live_quic = Arc::new(RwLock::new(None));

        let entry = Arc::new(ActiveSession {
            live_quic: live_quic.clone(),
            policy_tx,
            keyframe_tx,
            input_tx,
            stop_tx,
        });
        self.sessions.write().insert(id, entry);

        runtime().spawn(async move {
            let res = run_remote_session(
                cfg,
                live_quic,
                policy_rx,
                keyframe_rx,
                input_rx,
                stop_rx,
                callbacks.clone(),
            )
            .await;
            session_manager().sessions.write().remove(&id);
            match res {
                Ok(reason) => callbacks.on_closed(&reason),
                Err(e) => {
                    let msg = format!("{e:#}");
                    callbacks.on_error(&msg);
                    callbacks.on_closed(&msg);
                }
            }
        });

        id
    }

    pub fn send_mouse_move(&self, handle: u64, x: i32, y: i32, relative: bool) -> bool {
        let sess = self.sessions.read().get(&handle).cloned();
        let Some(entry) = sess else {
            return false;
        };
        if let Some(ref quic) = *entry.live_quic.read() {
            let encoded = encode_mouse_move_datagram(x, y, relative);
            return quic
                .send_datagram_typed(DatagramKind::MouseMove, &encoded)
                .is_ok();
        }
        false
    }

    pub fn send_input_json(&self, handle: u64, json: &str) -> bool {
        let Ok(ev) = serde_json::from_str::<InputEvent>(json) else {
            return false;
        };
        let sess = self.sessions.read().get(&handle).cloned();
        let Some(entry) = sess else {
            return false;
        };
        if let InputEvent::MouseMove { x, y, relative } = ev {
            return self.send_mouse_move(handle, x, y, relative);
        }
        entry.input_tx.send(ev).is_ok()
    }

    pub fn send_policy_json(&self, handle: u64, json: &str) -> bool {
        let Ok(upd) = serde_json::from_str::<LivePolicyUpdate>(json) else {
            return false;
        };
        let sess = self.sessions.read().get(&handle).cloned();
        let Some(entry) = sess else {
            return false;
        };
        entry.policy_tx.send(upd).is_ok()
    }

    pub fn request_keyframe(&self, handle: u64) -> bool {
        let sess = self.sessions.read().get(&handle).cloned();
        let Some(entry) = sess else {
            return false;
        };
        entry.keyframe_tx.send(()).is_ok()
    }

    pub fn stop_session(&self, handle: u64) -> bool {
        let entry = self.sessions.write().remove(&handle);
        let Some(entry) = entry else {
            return false;
        };
        let _ = entry.input_tx.send(InputEvent::ReleaseAllKeys);
        let _ = entry.stop_tx.send(true);
        true
    }
}

const DROP_STATS_WINDOW: Duration = Duration::from_secs(5);

struct MediaStats {
    started_at: Instant,
    frames_received: u64,
    frames_dropped: u64,
    last_frame_id: Option<u32>,
    drop_window: VecDeque<(Instant, u64)>,
    win_5s_dropped: u64,
    frame_drop_pct: f32,
    win_start: Instant,
    win_frames: u64,
    win_bytes: u64,
    fps: f32,
    bytes_per_sec: u64,
    total_bytes: u64,
    width: u32,
    height: u32,
    last_frame_kb: u32,
}

impl MediaStats {
    fn new() -> Self {
        Self::new_at(Instant::now())
    }

    fn new_at(now: Instant) -> Self {
        Self {
            started_at: now,
            frames_received: 0,
            frames_dropped: 0,
            last_frame_id: None,
            drop_window: VecDeque::new(),
            win_5s_dropped: 0,
            frame_drop_pct: 0.0,
            win_start: now,
            win_frames: 0,
            win_bytes: 0,
            fps: 0.0,
            bytes_per_sec: 0,
            total_bytes: 0,
            width: 0,
            height: 0,
            last_frame_kb: 0,
        }
    }

    fn prune_drop_window(&mut self, now: Instant) {
        while let Some(&(ts, dropped)) = self.drop_window.front() {
            if now.saturating_duration_since(ts) > DROP_STATS_WINDOW {
                self.drop_window.pop_front();
                self.win_5s_dropped = self.win_5s_dropped.saturating_sub(dropped);
            } else {
                break;
            }
        }
        let received = self.drop_window.len() as u64;
        let expected = received.saturating_add(self.win_5s_dropped);
        self.frame_drop_pct = if expected == 0 {
            0.0
        } else {
            (((self.win_5s_dropped as f64) * 100.0 / (expected as f64)) * 10.0).round() as f32
                / 10.0
        };
    }

    fn record_frame(&mut self, frame_id: u32, wire_len: u64, width: u32, height: u32) -> u32 {
        self.record_frame_at(Instant::now(), frame_id, wire_len, width, height)
    }

    fn record_frame_at(
        &mut self,
        now: Instant,
        frame_id: u32,
        wire_len: u64,
        width: u32,
        height: u32,
    ) -> u32 {
        let mut dropped_gap = 0u64;
        if frame_id > 0 {
            match self.last_frame_id {
                None => {
                    self.last_frame_id = Some(frame_id);
                }
                Some(prev) if frame_id > prev => {
                    let gap = u64::from(frame_id - prev - 1);
                    // Guard against synthetic huge jumps (e.g. stream restart/wrap)
                    if gap <= 1000 {
                        dropped_gap = gap;
                    }
                    self.last_frame_id = Some(frame_id);
                }
                Some(prev) => {
                    // Out-of-order late packet: ignore for drop calculation.
                    // If frame_id restarted far below prev (new stream), reset baseline.
                    if prev.saturating_sub(frame_id) > 100 {
                        self.last_frame_id = Some(frame_id);
                    }
                }
            }
        }
        self.frames_received += 1;
        self.frames_dropped = self.frames_dropped.saturating_add(dropped_gap);
        self.drop_window.push_back((now, dropped_gap));
        self.win_5s_dropped = self.win_5s_dropped.saturating_add(dropped_gap);
        self.prune_drop_window(now);

        self.total_bytes = self.total_bytes.saturating_add(wire_len);
        self.last_frame_kb = (wire_len / 1024) as u32;
        if width > 0 && height > 0 {
            self.width = width;
            self.height = height;
        }
        self.win_frames += 1;
        self.win_bytes = self.win_bytes.saturating_add(wire_len);
        let elapsed = now.saturating_duration_since(self.win_start).as_secs_f32();
        if elapsed >= 0.45 {
            self.fps = (self.win_frames as f32) / elapsed;
            let inst_bps = (self.win_bytes as f64) / f64::from(elapsed);
            self.bytes_per_sec = if self.bytes_per_sec == 0 {
                inst_bps as u64
            } else {
                ((self.bytes_per_sec as f64) * 0.45 + inst_bps * 0.55) as u64
            };
            self.win_frames = 0;
            self.win_bytes = 0;
            self.win_start = now;
        }
        now.saturating_duration_since(self.started_at).as_millis() as u32
    }

    fn tick_idle(&mut self) {
        self.tick_idle_at(Instant::now());
    }

    fn tick_idle_at(&mut self, now: Instant) {
        self.prune_drop_window(now);
        if self.win_frames == 0
            && now.saturating_duration_since(self.win_start) >= Duration::from_millis(1200)
        {
            self.fps = 0.0;
            self.bytes_per_sec = 0;
            self.win_start = now;
        }
    }
}

fn handle_incoming_media_frame(
    frame_id: u32,
    raw: Bytes,
    stats: &Mutex<MediaStats>,
    callbacks: &dyn SessionCallbacks,
) {
    let wire_len = raw.len() as u64;
    let dec = unpack_media_payload(raw);
    let ts_ms = {
        let mut st = stats.lock();
        let fallback_ts = st.record_frame(frame_id, wire_len, dec.width, dec.height);
        if dec.timestamp_ms > 0 {
            dec.timestamp_ms
        } else {
            fallback_ts
        }
    };
    callbacks.on_video_frame(dec.kind as u8, dec.width, dec.height, ts_ms, &dec.payload);
}

async fn resolve_socket_addr(input: &str) -> Result<SocketAddr> {
    if let Ok(sa) = input.parse::<SocketAddr>() {
        return Ok(sa);
    }
    let mut addrs = lookup_host(input).await?;
    addrs
        .find(|a| a.is_ipv4())
        .ok_or_else(|| anyhow!("无法解析 IPv4 地址: {input}"))
}

async fn build_node_and_connect(
    cfg: &RemoteSessionConfig,
) -> Result<(Arc<QlinkNode>, qlink_net::IncomingSession, String)> {
    let data_dir = PathBuf::from(cfg.data_dir.trim());
    std::fs::create_dir_all(&data_dir).context("create data_dir")?;
    let identity = Arc::new(NodeIdentity::load_or_create(&data_dir, None, None)?);
    let mut book = KnownPeersBook::load(&data_dir);
    let node = QlinkNode::bind("0.0.0.0:0".parse()?, identity, false, true).await?;

    let rendezvous = match cfg
        .rendezvous
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        Some(rv) => Some(resolve_socket_addr(rv).await?),
        None => None,
    };

    let parsed_pin = parse_connection_pin(cfg.pin.trim(), cfg.cert_fp.as_deref())?;
    let default_port = if cfg.port == 0 {
        DEFAULT_AGENT_UDP_PORT
    } else {
        cfg.port
    };
    let lan_hint = cfg
        .lan_hint
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .and_then(|s| parse_direct_target(s, default_port));

    let opts = ConnectOptions {
        cert_fingerprint: parsed_pin.cert_fingerprint,
        access_secret: parsed_pin.access_secret,
        lan_hint,
        mode: if cfg.plaintext {
            TransportMode::QuicPlaintext
        } else {
            TransportMode::QuicEncrypted
        },
        rendezvous,
        server_key: cfg.server_key.clone(),
        allow_relay: cfg.allow_relay,
        force_relay: false,
        default_port,
        permissions: Permissions::default(),
        ..Default::default()
    };

    let target = cfg.target.trim().to_string();
    let inc = node
        .connect_smart(&target, opts, Some(&mut book), |_| {})
        .await?;
    Ok((node, inc, target))
}

async fn run_remote_session(
    cfg: RemoteSessionConfig,
    live_quic: Arc<RwLock<Option<QlinkSession>>>,
    mut policy_rx: mpsc::UnboundedReceiver<LivePolicyUpdate>,
    mut keyframe_rx: mpsc::UnboundedReceiver<()>,
    mut input_rx: mpsc::UnboundedReceiver<InputEvent>,
    mut stop_rx: watch::Receiver<bool>,
    callbacks: Arc<dyn SessionCallbacks>,
) -> Result<String> {
    let (_node, inc, resolved_target) = build_node_and_connect(&cfg).await?;
    let sess = inc.session;
    *live_quic.write() = Some(sess.clone());

    let meta = sess.meta().clone();
    let rtt_ms = (sess.rtt().as_secs_f64() * 1000.0 * 100.0).round() / 100.0;
    let peer_json = serde_json::json!({
        "target": resolved_target,
        "device_id": meta.peer_device_id,
        "hostname": meta.peer_name,
        "os": meta.peer_os,
        "arch": meta.peer_arch,
        "remote_addr": meta.remote_addr.to_string(),
        "link_kind": link_kind_slug(meta.link_kind),
        "transport_mode": transport_mode_slug(meta.transport_mode),
        "rtt_ms": rtt_ms,
        "cert_fingerprint": meta.peer_cert_fingerprint,
    });
    callbacks.on_connected(&peer_json.to_string());

    let session_id = uuid::Uuid::new_v4().to_string();
    let ctrl_send = Arc::new(tokio::sync::Mutex::new(inc.control_send));
    let mut ctrl_recv = inc.control_recv;

    let start_msg = ControlMsg::RemoteDesktopStart {
        session_id: session_id.clone(),
        source: if cfg.source.trim().is_empty() {
            "screen:0".to_string()
        } else {
            cfg.source.clone()
        },
        fps: cfg.fps,
        quality: cfg.quality,
        max_width: cfg.max_width,
    };
    {
        let mut g = ctrl_send.lock().await;
        write_len_prefixed(&mut g, &serde_json::to_vec(&start_msg)?).await?;
    }

    let stats = Arc::new(Mutex::new(MediaStats::new()));

    // 1. Datagram media receiver (JPEG fallback + XOR FEC)
    let dgram_task = {
        let s = sess.clone();
        let st = stats.clone();
        let cb = callbacks.clone();
        tokio::spawn(async move {
            let mut reasm = FrameReassembler::new(16, Duration::from_secs(2));
            while let Ok((kind, payload)) = s.recv_datagram_typed().await {
                if kind == DatagramKind::MediaChunk {
                    if let Some(frame) = reasm.push(&payload) {
                        handle_incoming_media_frame(frame.frame_id, frame.payload, &st, cb.as_ref());
                    }
                }
            }
        })
    };

    // 2. MoQ GOP UniStream receiver (HEVC / H.264 / HD JPEG)
    let uni_task = {
        let s = sess.clone();
        let st = stats.clone();
        let cb = callbacks.clone();
        tokio::spawn(async move {
            let _ = s
                .run_media_unistream_loop(move |fid, _tag, payload| {
                    handle_incoming_media_frame(fid, payload, &st, cb.as_ref());
                })
                .await;
        })
    };

    // 3. Keyframe PLI forwarder
    let kf_task = {
        let cs = ctrl_send.clone();
        let sid = session_id.clone();
        tokio::spawn(async move {
            while keyframe_rx.recv().await.is_some() {
                let msg = ControlMsg::RequestKeyframe {
                    session_id: sid.clone(),
                };
                if let Ok(raw) = serde_json::to_vec(&msg) {
                    let mut g = cs.lock().await;
                    if write_len_prefixed(&mut g, &raw).await.is_err() {
                        break;
                    }
                }
            }
        })
    };

    // 4. Policy forwarder
    let policy_task = {
        let cs = ctrl_send.clone();
        let sid = session_id.clone();
        tokio::spawn(async move {
            while let Some(upd) = policy_rx.recv().await {
                let msg = ControlMsg::PresentPolicyUpdate {
                    session_id: sid.clone(),
                    fps: upd.fps,
                    max_width: upd.max_width,
                    quality: upd.quality,
                    preset: upd.preset,
                    codec: upd.codec,
                };
                if let Ok(raw) = serde_json::to_vec(&msg) {
                    let mut g = cs.lock().await;
                    if write_len_prefixed(&mut g, &raw).await.is_err() {
                        break;
                    }
                }
            }
        })
    };

    // 5. Reliable input forwarder (keys, mouse clicks, wheel, text, release_all_keys)
    let input_task = {
        let s = sess.clone();
        tokio::spawn(async move {
            let mut reliable_send = open_input_channel(&s).await.ok().map(|(send, _)| send);
            while let Some(ev) = input_rx.recv().await {
                match ev {
                    InputEvent::MouseMove { x, y, relative } => {
                        let encoded = encode_mouse_move_datagram(x, y, relative);
                        let _ = s.send_datagram_typed(DatagramKind::MouseMove, &encoded);
                    }
                    other => {
                        if reliable_send.is_none() {
                            reliable_send = open_input_channel(&s).await.ok().map(|(send, _)| send);
                        }
                        if let Some(ref mut send) = reliable_send {
                            if send_reliable_input(send, &other).await.is_err() {
                                reliable_send = None;
                            }
                        }
                    }
                }
            }
            if let Some(ref mut send) = reliable_send {
                let _ = send_reliable_input(send, &InputEvent::ReleaseAllKeys).await;
                let _ = send.finish();
            }
        })
    };

    // 6. Control stats / error reader
    let mut stats_task = {
        let s = sess.clone();
        let st = stats.clone();
        let cb = callbacks.clone();
        tokio::spawn(async move {
            let disconnect_reason;
            loop {
                let raw = match read_len_prefixed(&mut ctrl_recv, 64 * 1024).await {
                    Ok(r) => r,
                    Err(e) => {
                        let msg = format!("控制通道断开: {e:#}");
                        cb.on_error(&msg);
                        disconnect_reason = msg;
                        break;
                    }
                };
                if let Ok(msg) = serde_json::from_slice::<ControlMsg>(&raw) {
                    match msg {
                        ControlMsg::PresentStats {
                            session_id,
                            rtt_ms,
                            actual_fps,
                            target_fps,
                            width,
                            height,
                            quality,
                            last_frame_kb,
                            strategy_label,
                            auto_fps,
                            auto_clarity,
                            auto_quality,
                            policy_fps,
                            policy_width,
                            policy_quality,
                            transport_label,
                            bytes_per_sec,
                            total_bytes,
                        } => {
                            let local_rtt = s.rtt().as_millis() as u32;
                            let eff_rtt = if local_rtt > 0 { local_rtt } else { rtt_ms };
                            let mut m = st.lock();
                            m.tick_idle();
                            let tel = LiveTelemetry {
                                session_id,
                                rtt_ms: eff_rtt,
                                actual_fps: if m.frames_received > 0 { m.fps } else { actual_fps },
                                target_fps,
                                width: if m.width > 0 { m.width } else { width },
                                height: if m.height > 0 { m.height } else { height },
                                quality,
                                last_frame_kb: if m.last_frame_kb > 0 {
                                    m.last_frame_kb
                                } else {
                                    last_frame_kb
                                },
                                strategy_label,
                                auto_fps,
                                auto_clarity,
                                auto_quality,
                                policy_fps,
                                policy_width,
                                policy_quality,
                                transport_label,
                                targets_count: 1,
                                frames_sent: m.frames_received,
                                bytes_per_sec: if m.frames_received > 0 {
                                    m.bytes_per_sec
                                } else {
                                    bytes_per_sec
                                },
                                total_bytes: if m.total_bytes > 0 {
                                    m.total_bytes
                                } else {
                                    total_bytes
                                },
                                frame_drop_pct: m.frame_drop_pct,
                                frames_dropped: m.frames_dropped,
                            };
                            if let Ok(j) = serde_json::to_string(&tel) {
                                cb.on_telemetry(&j);
                            }
                        }
                        ControlMsg::RemoteDesktopStatus {
                            code,
                            message,
                            hint,
                            ..
                        } => {
                            if code == "ok" || message.is_empty() {
                                cb.on_error("");
                            } else {
                                let combined = if hint.trim().is_empty() {
                                    message
                                } else {
                                    format!("{message}\n{hint}")
                                };
                                cb.on_error(&combined);
                            }
                        }
                        ControlMsg::Error { message } => {
                            cb.on_error(&message);
                            disconnect_reason = message;
                            break;
                        }
                        _ => {}
                    }
                }
            }
            disconnect_reason
        })
    };

    let mut stats_finished = false;
    let reason = tokio::select! {
        _ = stop_rx.changed() => "user_stopped".to_string(),
        res = &mut stats_task => {
            stats_finished = true;
            match res {
                Ok(r) if !r.trim().is_empty() => r,
                Ok(_) => "remote_disconnected".to_string(),
                Err(e) => format!("remote_stats_task_error: {e}"),
            }
        },
    };

    *live_quic.write() = None;
    if !stats_finished {
        stats_task.abort();
    }
    let stop_msg = ControlMsg::RemoteDesktopStop {
        session_id: session_id.clone(),
    };
    if let Ok(raw) = serde_json::to_vec(&stop_msg) {
        let mut g = ctrl_send.lock().await;
        let _ = write_len_prefixed(&mut g, &raw).await;
        let _ = g.finish();
    }
    tokio::time::sleep(Duration::from_millis(50)).await;
    dgram_task.abort();
    uni_task.abort();
    kf_task.abort();
    policy_task.abort();
    input_task.abort();
    sess.close("control_done");
    // Wait for every spawned task to finish before returning so `callbacks.on_closed`
    // is strictly the final callback and never races with in-flight media/error callbacks.
    if !stats_finished {
        let _ = stats_task.await;
    }
    let _ = dgram_task.await;
    let _ = uni_task.await;
    let _ = kf_task.await;
    let _ = policy_task.await;
    let _ = input_task.await;
    Ok(reason)
}

pub fn discover_lan_json(timeout_ms: u64) -> String {
    let list = runtime().block_on(async move {
        discover_lan(
            DEFAULT_LAN_DISCOVER_PORT,
            Duration::from_millis(timeout_ms.clamp(200, 5000)),
        )
        .await
        .unwrap_or_default()
    });
    let items: Vec<serde_json::Value> = list
        .into_iter()
        .map(|a| {
            serde_json::json!({
                "device_id": a.device_id,
                "address": format!("{}:{}", a.host_ip, a.udp_port),
                "name": a.name,
                "os": a.os,
                "supports_plaintext": a.supports_plaintext,
                "cert_fingerprint": a.cert_fingerprint,
            })
        })
        .collect();
    serde_json::to_string(&items).unwrap_or_else(|_| "[]".to_string())
}

pub fn probe_device_json(config_json: &str) -> String {
    let cfg: RemoteSessionConfig = match serde_json::from_str(config_json) {
        Ok(c) => c,
        Err(e) => {
            return serde_json::json!({
                "online": false,
                "status": "offline",
                "target": "",
                "error": format!("invalid probe config: {e}"),
            })
            .to_string();
        }
    };
    let target = cfg.target.trim().to_string();
    let count = cfg.count.unwrap_or(3).max(1);
    let media_test = cfg.media_test;

    runtime().block_on(async move {
        let (_node, inc, resolved_target) = match build_node_and_connect(&cfg).await {
            Ok(v) => v,
            Err(e) => {
                let (status, auth_error) = classify_connect_error(&e);
                return serde_json::json!({
                    "online": false,
                    "status": status,
                    "auth_error": auth_error,
                    "target": target,
                    "error": format!("{e:#}"),
                })
                .to_string();
            }
        };

        let sess = inc.session;
        let meta = sess.meta().clone();
        let mut rtts = Vec::with_capacity(count as usize);
        for i in 1..=count {
            let t0 = Instant::now();
            let seq = i.to_be_bytes();
            if sess.send_datagram_typed(DatagramKind::Ping, &seq).is_err() {
                continue;
            }
            let deadline = Instant::now() + Duration::from_secs(2);
            while Instant::now() < deadline {
                let rem = deadline.saturating_duration_since(Instant::now());
                match tokio::time::timeout(rem, sess.recv_datagram_typed()).await {
                    Ok(Ok((DatagramKind::Pong, payload))) if payload.as_ref() == seq => {
                        rtts.push(t0.elapsed().as_secs_f64() * 1000.0);
                        break;
                    }
                    Ok(Ok(_)) => continue,
                    _ => break,
                }
            }
        }

        let mut throughput_mbps: Option<f64> = None;
        if media_test {
            let frames = 10u32;
            let frame_bytes = 32 * 1024u32;
            let fec_group = 4u8;
            if let Ok((mut send, mut recv)) = sess.open_channel(ChannelKind::Benchmark).await {
                let mut req = [0u8; 9];
                req[0..4].copy_from_slice(&frames.to_be_bytes());
                req[4..8].copy_from_slice(&frame_bytes.to_be_bytes());
                req[8] = fec_group;
                let _ = send.write_all(&req).await;
                let _ = send.finish();

                let mut reassembler = FrameReassembler::new(16, Duration::from_secs(2));
                let mut got_frames = 0u32;
                let t0 = Instant::now();
                while got_frames < frames {
                    match tokio::time::timeout(
                        Duration::from_secs(3),
                        sess.recv_datagram_typed(),
                    )
                    .await
                    {
                        Ok(Ok((DatagramKind::MediaChunk, pkt))) => {
                            if let Some(f) = reassembler.push(&pkt) {
                                if f.payload.len() == frame_bytes as usize {
                                    got_frames += 1;
                                }
                            }
                        }
                        Ok(Ok(_)) => {}
                        _ => break,
                    }
                }
                let elapsed = t0.elapsed().as_secs_f64().max(0.001);
                let mut sent_pkts_buf = [0u8; 8];
                let _ = tokio::io::AsyncReadExt::read_exact(&mut recv, &mut sent_pkts_buf).await;
                let mbps = (f64::from(got_frames) * f64::from(frame_bytes) * 8.0)
                    / (elapsed * 1_000_000.0);
                throughput_mbps = Some((mbps * 10.0).round() / 10.0);
            }
        }

        let (rtt_min, rtt_avg, rtt_max, jitter) = if rtts.is_empty() {
            let base = sess.rtt().as_secs_f64() * 1000.0;
            (base, base, base, 0.0)
        } else {
            let min_v = rtts.iter().copied().fold(f64::INFINITY, f64::min);
            let max_v = rtts.iter().copied().fold(0.0_f64, f64::max);
            let avg_v = rtts.iter().sum::<f64>() / (rtts.len() as f64);
            let jit = if rtts.len() >= 2 {
                let sum_d: f64 = rtts.windows(2).map(|w| (w[1] - w[0]).abs()).sum();
                sum_d / ((rtts.len() - 1) as f64)
            } else {
                0.0
            };
            (min_v, avg_v, max_v, jit)
        };
        let loss_pct =
            ((count.saturating_sub(rtts.len() as u32) as f64) / f64::from(count)) * 100.0;
        let loss_rounded = (loss_pct * 10.0).round() / 10.0;
        let reachable = !rtts.is_empty() && loss_rounded < 100.0;
        sess.close("done");

        serde_json::json!({
            "online": reachable,
            "status": if reachable { "online" } else { "offline" },
            "auth_error": serde_json::Value::Null,
            "error": if reachable { serde_json::Value::Null } else { serde_json::Value::String("100% packet loss (no ping reply)".to_string()) },
            "target": resolved_target,
            "device_id": meta.peer_device_id,
            "hostname": meta.peer_name,
            "os": meta.peer_os,
            "arch": meta.peer_arch,
            "remote_addr": meta.remote_addr.to_string(),
            "link_kind": link_kind_slug(meta.link_kind),
            "transport_mode": transport_mode_slug(meta.transport_mode),
            "cert_fingerprint": meta.peer_cert_fingerprint,
            "rtt_min_ms": (rtt_min * 100.0).round() / 100.0,
            "rtt_avg_ms": (rtt_avg * 100.0).round() / 100.0,
            "rtt_max_ms": (rtt_max * 100.0).round() / 100.0,
            "jitter_ms": (jitter * 100.0).round() / 100.0,
            "loss_pct": loss_rounded,
            "throughput_mbps": throughput_mbps,
        })
        .to_string()
    })
}

fn link_kind_slug(kind: LinkKind) -> &'static str {
    match kind {
        LinkKind::LanDirect => "lan_direct",
        LinkKind::P2pPunch => "p2p_punch",
        LinkKind::Relay => "relay",
    }
}

fn transport_mode_slug(mode: TransportMode) -> &'static str {
    match mode {
        TransportMode::QuicEncrypted => "quic_encrypted",
        TransportMode::QuicPlaintext => "quic_plaintext",
    }
}

fn classify_connect_error(err: &anyhow::Error) -> (&'static str, Option<&'static str>) {
    let s = format!("{err:#}");
    let lower = s.to_ascii_lowercase();
    if lower.contains("certificate fingerprint mismatch")
        || s.contains("证书指纹")
        || s.contains("安全告警")
        || lower.contains("bad certificate")
        || lower.contains("invalid peer certificate")
        || s.contains("签名")
    {
        ("auth_failed", Some("cert_mismatch"))
    } else if s.contains("准入密码")
        || s.contains("认证失败")
        || lower.contains("bad access secret")
        || lower.contains("authentication rejected")
    {
        ("auth_failed", Some("bad_secret"))
    } else {
        ("offline", None)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn remote_session_config_parses_defaults_and_full_fields() {
        let raw = r#"{
            "data_dir": "/tmp/qlink-test",
            "target": "192.168.1.10:21116",
            "pin": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-MySecretKey1234",
            "fps": 60,
            "quality": 90,
            "max_width": 2560
        }"#;
        let cfg: RemoteSessionConfig = serde_json::from_str(raw).unwrap();
        assert_eq!(cfg.source, "screen:0");
        assert!(cfg.allow_relay);
        assert_eq!(cfg.port, DEFAULT_AGENT_UDP_PORT);
        assert_eq!(cfg.max_width, 2560);
    }

    #[test]
    fn session_manager_stop_and_invalid_handles_are_safe() {
        let mgr = SessionManager::new();
        assert!(!mgr.send_mouse_move(999, 10, 20, true));
        assert!(!mgr.send_input_json(999, r#"{"kind":"release_all_keys"}"#));
        assert!(!mgr.send_policy_json(999, r#"{"fps":60}"#));
        assert!(!mgr.request_keyframe(999));
        assert!(!mgr.stop_session(999));
    }

    #[test]
    fn media_stats_tracks_5s_rolling_frame_drop_rate() {
        let t0 = Instant::now();
        let mut st = MediaStats::new_at(t0);

        // Consecutive frames 1..=10 -> 0% drop
        for i in 1..=10u32 {
            st.record_frame_at(t0 + Duration::from_millis(u64::from(i) * 16), i, 1024, 1920, 1080);
        }
        assert_eq!(st.frames_dropped, 0);
        assert_eq!(st.frame_drop_pct, 0.0);

        // Jump from 10 to 16 -> 5 dropped frames; window has 11 received + 5 dropped = 16 -> 31.3%
        st.record_frame_at(t0 + Duration::from_secs(1), 16, 1024, 1920, 1080);
        assert_eq!(st.frames_dropped, 5);
        assert!((st.frame_drop_pct - 31.3).abs() < 0.05);

        // Out-of-order late packet (14 < 16) does not add drops or break baseline
        st.record_frame_at(t0 + Duration::from_secs(2), 14, 1024, 1920, 1080);
        assert_eq!(st.frames_dropped, 5);

        // After > 5s since the drop event at t0+1s, old drops expire from the 5s window -> 0.0%
        st.record_frame_at(t0 + Duration::from_secs(7), 17, 1024, 1920, 1080);
        assert_eq!(st.frames_dropped, 5); // cumulative preserved
        assert_eq!(st.frame_drop_pct, 0.0); // 5s rolling window back to 0%

        // Idle timeout also prunes expired drops to 0.0%
        st.record_frame_at(t0 + Duration::from_secs(8), 20, 1024, 1920, 1080);
        assert!(st.frame_drop_pct > 0.0);
        st.tick_idle_at(t0 + Duration::from_secs(14));
        assert_eq!(st.frame_drop_pct, 0.0);
    }
}
