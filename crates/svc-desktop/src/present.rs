//! Teacher/Presenter multi-target screen presentation & Remote Desktop host engine
//! with **Real-Time Adaptive Auto ABR** and **Live Zero-Flicker Policy Tuning**.
//!
//! Features:
//! - **Unrestricted FPS & Clarity** (supports 1..=1000 fps, Q30..=100, and native unscaled Original)
//! - **Auto-Optimizer (default)**: monitors live QUIC RTT, link type (`LanDirect`/`P2pPunch`/`Relay`),
//!   and frame send backpressure to automatically tune `(max_width, fps, quality)` on the fly —
//!   live-updating macOS `ScreenCaptureKit` via `SCStream.updateConfiguration` with zero flicker!
//! - **Live Policy Tuning**: accepts `LivePolicyUpdate` at any time from Flutter UI, Viewer HUD,
//!   or remote peer (`ControlMsg::PresentPolicyUpdate`), applying instantly without dropping frames.
//! - **Live Telemetry**: pushes FPS, QUIC RTT, resolution, JPEG quality, frame size & active strategy
//!   both to local callbacks (`[遥测]` JSON for Flutter) and over QUIC (`ControlMsg::PresentStats`).
//! - Adaptive QUIC transport: `<=120 KB` via RFC 9221 Datagram + XOR FEC, `>120 KB` via MoQ-lite per-frame UniStream.

use std::net::Ipv4Addr;
#[cfg(target_os = "macos")]
use std::path::PathBuf;
#[cfg(target_os = "macos")]
use std::process::Stdio;
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::Result;
use bytes::Bytes;
use futures_util::future::join_all;
use qlink_classroom::MulticastSender;
use qlink_net::{MediaGopSender, QlinkSession, write_len_prefixed};
use qlink_proto::channel::{LinkKind, STREAM_BROADCAST, STREAM_DESKTOP};
use qlink_proto::signaling::{ControlMsg, PresentDisplayMode};
use qlink_proto::{DEFAULT_MCAST_GROUP, DEFAULT_MCAST_PORT};
use quinn::SendStream;
use serde::{Deserialize, Serialize};
#[cfg(target_os = "macos")]
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::sync::{Mutex, mpsc, watch};

use crate::capture::{CaptureSourceSpec, capture_sources_jpeg};
use crate::encoder::{EncodedFrameKind, pack_qh26_frame, target_h264_bitrate_kbps};
use crate::input::set_active_desktop_dims;
use crate::viewer::LocalViewerServer;

/// Threshold above which a crisp HD/Original frame automatically uses a dedicated per-frame
/// QUIC UniStream (MoQ-lite) instead of bursting hundreds of UDP datagrams at once.
const UNISTREAM_FRAME_THRESHOLD: usize = 120 * 1024;

/// Live runtime strategy / quality / FPS update command (can be sent mid-stream with zero flicker).
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct LivePolicyUpdate {
    /// `Some(0)` = Auto FPS, `Some(1..=1000)` = manual FPS, `None` = unchanged
    #[serde(default)]
    pub fps: Option<u16>,
    /// `Some(-1)` = Auto Clarity, `Some(0)` = Native Original unscaled, `Some(>0)` = manual width
    #[serde(default)]
    pub max_width: Option<i32>,
    /// `Some(0)` = Auto Quality, `Some(30..=100)` = manual JPEG quality
    #[serde(default)]
    pub quality: Option<u8>,
    /// Optional quick preset: `"auto"`, `"original"`, `"high_fps"`, `"balanced"`, `"eco"`
    #[serde(default)]
    pub preset: Option<String>,
    /// Picture Loss Indication (PLI): force encoder to emit an immediate H.264/HEVC IDR keyframe.
    #[serde(default)]
    pub request_keyframe: bool,
    /// Optional codec switch (`"hevc"`, `"h264"`, `"jpeg"`), used for automatic browser fallback.
    #[serde(default)]
    pub codec: Option<String>,
}

/// Real-time streaming telemetry emitted ~2 Hz and on every policy/ABR shift.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct LiveTelemetry {
    pub session_id: String,
    pub rtt_ms: u32,
    pub actual_fps: f32,
    pub target_fps: u16,
    pub width: u32,
    pub height: u32,
    pub quality: u8,
    pub last_frame_kb: u32,
    pub strategy_label: String,
    pub auto_fps: bool,
    pub auto_clarity: bool,
    pub auto_quality: bool,
    pub policy_fps: u16,
    pub policy_width: i32,
    pub policy_quality: u8,
    pub transport_label: String,
    pub targets_count: usize,
    pub frames_sent: u64,
    #[serde(default)]
    pub bytes_per_sec: u64,
    #[serde(default)]
    pub total_bytes: u64,
    #[serde(default)]
    pub frame_drop_pct: f32,
    #[serde(default)]
    pub frames_dropped: u64,
}

impl LiveTelemetry {
    pub fn to_control_msg(&self) -> ControlMsg {
        ControlMsg::PresentStats {
            session_id: self.session_id.clone(),
            rtt_ms: self.rtt_ms,
            actual_fps: self.actual_fps,
            target_fps: self.target_fps,
            width: self.width,
            height: self.height,
            quality: self.quality,
            last_frame_kb: self.last_frame_kb,
            strategy_label: self.strategy_label.clone(),
            auto_fps: self.auto_fps,
            auto_clarity: self.auto_clarity,
            auto_quality: self.auto_quality,
            policy_fps: self.policy_fps,
            policy_width: self.policy_width,
            policy_quality: self.policy_quality,
            transport_label: self.transport_label.clone(),
            bytes_per_sec: self.bytes_per_sec,
            total_bytes: self.total_bytes,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct QualityTier {
    name: &'static str,
    max_width: u32, // 0 = Native original resolution (zero scaling)
    fps: u16,
    quality: u8,
    max_rtt_ms: u64,
}

const ABR_TIERS: [QualityTier; 7] = [
    QualityTier {
        name: "360p 极省流",
        max_width: 640,
        fps: 15,
        quality: 62,
        max_rtt_ms: 260,
    },
    QualityTier {
        name: "480p 标清",
        max_width: 854,
        fps: 20,
        quality: 68,
        max_rtt_ms: 170,
    },
    QualityTier {
        name: "720p 准清",
        max_width: 1280,
        fps: 30,
        quality: 76,
        max_rtt_ms: 95,
    },
    QualityTier {
        name: "1080p 高清",
        max_width: 1920,
        fps: 45,
        quality: 84,
        max_rtt_ms: 48,
    },
    QualityTier {
        name: "2K 超清",
        max_width: 2560,
        fps: 60,
        quality: 90,
        max_rtt_ms: 22,
    },
    QualityTier {
        name: "原画",
        max_width: 0,
        fps: 60,
        quality: 94,
        max_rtt_ms: 10,
    },
    QualityTier {
        name: "原画高刷",
        max_width: 0,
        fps: 120,
        quality: 96,
        max_rtt_ms: 4,
    },
];

pub fn width_to_video_label(w: u32) -> &'static str {
    match w {
        0 => "原画",
        1..=720 => "360p",
        721..=1024 => "480p",
        1025..=1500 => "720p",
        1501..=2100 => "1080p",
        2101..=2800 => "2K",
        _ => "4K",
    }
}

pub fn default_quality_for_width(w: i32) -> u8 {
    match w {
        ..=-1 => 0,
        0 => 96,
        1..=720 => 62,
        721..=1024 => 68,
        1025..=1500 => 76,
        1501..=2100 => 84,
        2101..=2800 => 90,
        _ => 93,
    }
}

/// Live smoothed AIMD Adaptive Bitrate, Resolution & Frame-Rate controller with anti-oscillation
/// EWMA filtering, Schmitt-trigger hysteresis, sustained-window gating, and exponential upshift backoff.
pub struct AdaptiveController {
    auto_fps: bool,
    auto_clarity: bool,
    auto_quality: bool,
    policy_fps: u16,
    policy_width: i32,
    policy_quality: u8,
    tier_idx: usize,
    ewma_rtt_ms: f64,
    ewma_send_ms: f64,
    ewma_seeded: bool,
    congested_since: Option<Instant>,
    congested_frames: u32,
    healthy_since: Instant,
    healthy_frames: u32,
    last_adjust: Instant,
    /// Exponential backoff seconds required before attempting an upshift (prevents ping-pong!).
    upshift_hold_secs: u64,
    /// Remember tier that just caused a downshift so retrying it requires longer stability.
    last_failed_tier: Option<usize>,
}

impl AdaptiveController {
    pub fn from_sessions(
        init_fps: u16,
        init_max_width: i32,
        init_quality: u8,
        sessions: &[&QlinkSession],
        has_multicast: bool,
    ) -> Self {
        let initial_rtt = sessions
            .iter()
            .map(|s| s.rtt().as_millis() as u64)
            .max()
            .unwrap_or(5);
        let initial_tier = if sessions.is_empty() {
            4
        } else {
            let any_relay = sessions
                .iter()
                .any(|s| s.meta().link_kind == LinkKind::Relay);
            let any_wan = sessions
                .iter()
                .any(|s| s.meta().link_kind == LinkKind::P2pPunch);

            if any_relay || initial_rtt >= 120 {
                1 // 480p 标清
            } else if initial_rtt >= 65 {
                2 // 720p 准清
            } else if any_wan || initial_rtt >= 22 {
                3 // 1080p 高清
            } else if sessions.len() >= 3 && !has_multicast {
                4 // 2K 超清
            } else if initial_rtt <= 8 {
                5 // 原画 60fps
            } else {
                4 // 2K 超清
            }
        };

        let now = Instant::now();
        Self {
            auto_fps: init_fps == 0,
            auto_clarity: init_max_width < 0,
            auto_quality: init_quality == 0,
            policy_fps: init_fps,
            policy_width: init_max_width,
            policy_quality: init_quality,
            tier_idx: initial_tier,
            ewma_rtt_ms: initial_rtt as f64,
            ewma_send_ms: 4.0,
            ewma_seeded: false,
            congested_since: None,
            congested_frames: 0,
            healthy_since: now,
            healthy_frames: 0,
            last_adjust: now,
            upshift_hold_secs: 12,
            last_failed_tier: None,
        }
    }

    pub fn is_auto(&self) -> bool {
        self.auto_fps || self.auto_clarity || self.auto_quality
    }

    pub fn current_params(&self) -> (u32, u16, u8, &'static str) {
        let tier = ABR_TIERS[self.tier_idx];
        let w = if self.auto_clarity {
            tier.max_width
        } else {
            self.policy_width.max(0) as u32
        };
        let q = if self.auto_quality {
            tier.quality
        } else {
            self.policy_quality.clamp(30, 100)
        };
        let f = if self.auto_fps {
            tier.fps
        } else {
            self.policy_fps.clamp(1, 1000)
        };
        (w, f, q, tier.name)
    }

    pub fn strategy_label(&self) -> String {
        let (w, f, _q, tier_name) = self.current_params();
        if self.auto_fps && self.auto_clarity && self.auto_quality {
            format!("✨ 自动 · {tier_name}")
        } else if self.is_auto() {
            let mut manual_parts = Vec::new();
            if !self.auto_clarity {
                manual_parts.push(width_to_video_label(w).to_string());
            }
            if !self.auto_fps {
                manual_parts.push(if f >= 999 {
                    "不限帧".to_string()
                } else {
                    format!("{f}fps")
                });
            }
            if manual_parts.is_empty() {
                format!("⚡ 混合自动 · {tier_name}")
            } else {
                format!("⚡ 混合 · {}", manual_parts.join(" · "))
            }
        } else {
            let w_str = width_to_video_label(w);
            let f_str = if f >= 999 {
                "不限帧".to_string()
            } else {
                format!("{f}fps")
            };
            format!("🎛️ 手动 · {w_str} · {f_str}")
        }
    }

    /// Apply a live policy update immediately (returns `(new_w, new_fps, new_quality, reason)`).
    pub fn apply_policy(&mut self, upd: &LivePolicyUpdate) -> (u32, u16, u8, String) {
        if let Some(ref preset) = upd.preset {
            match preset.as_str() {
                "auto" => {
                    self.policy_fps = 0;
                    self.policy_width = -1;
                    self.policy_quality = 0;
                }
                "original" | "ultra" => {
                    self.policy_fps = 60;
                    self.policy_width = 0;
                    self.policy_quality = 96;
                }
                "high_fps" | "smooth_high_fps" => {
                    self.policy_fps = 120;
                    self.policy_width = 1920;
                    self.policy_quality = 84;
                }
                "balanced" => {
                    self.policy_fps = 60;
                    self.policy_width = 2560;
                    self.policy_quality = 90;
                }
                "eco" | "low_bandwidth" => {
                    self.policy_fps = 30;
                    self.policy_width = 854;
                    self.policy_quality = 68;
                }
                _ => {}
            }
        }

        if let Some(f) = upd.fps {
            self.policy_fps = if f == 0 { 0 } else { f.clamp(1, 1000) };
        }
        if let Some(w) = upd.max_width {
            self.policy_width = if w < 0 { -1 } else { w };
            // Automatically pair optimal JPEG compression quality when clarity tier changes without explicit quality override.
            if upd.quality.is_none() {
                self.policy_quality = default_quality_for_width(self.policy_width);
            }
        }
        if let Some(q) = upd.quality {
            self.policy_quality = if q == 0 { 0 } else { q.clamp(30, 100) };
        }

        self.auto_fps = self.policy_fps == 0;
        self.auto_clarity = self.policy_width < 0;
        self.auto_quality = self.policy_quality == 0;
        self.congested_since = None;
        self.congested_frames = 0;
        self.healthy_since = Instant::now();
        self.healthy_frames = 0;
        self.last_adjust = Instant::now();
        self.upshift_hold_secs = 12;
        self.last_failed_tier = None;

        let (w, f, q, _) = self.current_params();
        let label = self.strategy_label();
        (w, f, q, format!("实时策略切换 → {label}"))
    }

    /// Observe latest send duration & worst-case QUIC RTT across targets.
    /// Uses EWMA smoothing + sustained-duration gating + exponential upshift backoff so quality
    /// stays rock-steady instead of oscillating on minor network/CPU jitter.
    pub fn observe(
        &mut self,
        send_dur: Duration,
        max_rtt_ms: u64,
    ) -> Option<(u32, u16, u8, String)> {
        self.observe_at(Instant::now(), send_dur, max_rtt_ms)
    }

    /// Deterministic clock-injected observer (also used in unit tests for ABR stability).
    pub fn observe_at(
        &mut self,
        now: Instant,
        send_dur: Duration,
        max_rtt_ms: u64,
    ) -> Option<(u32, u16, u8, String)> {
        if !self.is_auto() {
            return None;
        }
        let send_ms = send_dur.as_secs_f64() * 1000.0;
        let rtt_f = max_rtt_ms as f64;
        if !self.ewma_seeded {
            self.ewma_rtt_ms = rtt_f;
            self.ewma_send_ms = send_ms;
            self.ewma_seeded = true;
        } else {
            self.ewma_rtt_ms = self.ewma_rtt_ms * 0.85 + rtt_f * 0.15;
            self.ewma_send_ms = self.ewma_send_ms * 0.80 + send_ms * 0.20;
        }

        // Minimum 5-second cool-down after any tier switch to prevent rapid flapping!
        if now.saturating_duration_since(self.last_adjust) < Duration::from_secs(5) {
            return None;
        }

        let (_, cur_fps, _, _) = self.current_params();
        let frame_budget_ms = (1000.0 / f64::from(cur_fps.max(1))).max(6.0);
        let tier = ABR_TIERS[self.tier_idx];

        // Generous deadband / hysteresis thresholds (require true sustained congestion, not jitter):
        let send_limit_ms = (frame_budget_ms * 1.15).max(28.0);
        let rtt_limit_ms = (tier.max_rtt_ms as f64) * 2.5 + 12.0;
        let congested = self.ewma_send_ms > send_limit_ms || self.ewma_rtt_ms > rtt_limit_ms;

        if congested {
            self.healthy_since = now;
            self.healthy_frames = 0;
            self.congested_frames += 1;
            let start = *self.congested_since.get_or_insert(now);
            // Must remain congested continuously for >= 2.5 seconds AND >= 8 frames before stepping down!
            if self.tier_idx > 0
                && self.congested_frames >= 8
                && now.saturating_duration_since(start) >= Duration::from_millis(2500)
            {
                let prev_tier = self.tier_idx;
                self.tier_idx -= 1;
                self.congested_since = None;
                self.congested_frames = 0;
                self.healthy_since = now;
                self.healthy_frames = 0;
                self.last_adjust = now;
                // Exponential backoff on upshift hold time (12s -> 24s -> 48s -> 60s) to stop ping-pong!
                self.upshift_hold_secs = if self.last_failed_tier == Some(prev_tier) {
                    (self.upshift_hold_secs * 2).min(60)
                } else {
                    18
                };
                self.last_failed_tier = Some(prev_tier);
                let (w, f, q, name) = self.current_params();
                return Some((
                    w,
                    f,
                    q,
                    format!(
                        "稳态降档 → {name} · {f}fps (平滑RTT {:.0}ms, 发送 {:.1}ms)",
                        self.ewma_rtt_ms, self.ewma_send_ms
                    ),
                ));
            }
        } else {
            self.congested_since = None;
            self.congested_frames = 0;
            self.healthy_frames = self.healthy_frames.saturating_add(1);

            let healthy_elapsed = now.saturating_duration_since(self.healthy_since);
            // Reset upshift backoff after 60s of rock-solid streaming.
            if healthy_elapsed >= Duration::from_secs(60) && self.upshift_hold_secs > 12 {
                self.upshift_hold_secs = 12;
                self.last_failed_tier = None;
            }

            // Probe upward conservatively only after sustained headroom (>= upshift_hold_secs AND >= 15 active frames).
            if self.tier_idx + 1 < ABR_TIERS.len()
                && self.healthy_frames >= 15
                && healthy_elapsed >= Duration::from_secs(self.upshift_hold_secs)
            {
                let next = ABR_TIERS[self.tier_idx + 1];
                let next_budget = (1000.0 / f64::from(next.fps.max(1))).max(6.0);
                let rtt_headroom = self.ewma_rtt_ms <= (next.max_rtt_ms as f64) * 0.8 + 1.0;
                let send_headroom = self.ewma_send_ms <= (next_budget * 0.45).max(8.0);
                if rtt_headroom && send_headroom {
                    self.tier_idx += 1;
                    self.healthy_since = now;
                    self.healthy_frames = 0;
                    self.last_adjust = now;
                    let (w, f, q, name) = self.current_params();
                    return Some((
                        w,
                        f,
                        q,
                        format!(
                            "稳态升档 → {name} · {f}fps (平滑RTT {:.0}ms, 发送 {:.1}ms)",
                            self.ewma_rtt_ms, self.ewma_send_ms
                        ),
                    ));
                }
            }
        }
        None
    }

    #[allow(clippy::too_many_arguments)]
    pub fn snapshot_telemetry(
        &self,
        session_id: &str,
        rtt_ms: u32,
        actual_fps: f32,
        width: u32,
        height: u32,
        last_frame_kb: u32,
        transport_label: &str,
        targets_count: usize,
        frames_sent: u64,
        bytes_per_sec: u64,
        total_bytes: u64,
    ) -> LiveTelemetry {
        let (_, target_fps, quality, _) = self.current_params();
        LiveTelemetry {
            session_id: session_id.to_string(),
            rtt_ms,
            actual_fps,
            target_fps,
            width,
            height,
            quality,
            last_frame_kb,
            strategy_label: self.strategy_label(),
            auto_fps: self.auto_fps,
            auto_clarity: self.auto_clarity,
            auto_quality: self.auto_quality,
            policy_fps: self.policy_fps,
            policy_width: self.policy_width,
            policy_quality: self.policy_quality,
            transport_label: transport_label.to_string(),
            targets_count,
            frames_sent,
            bytes_per_sec,
            total_bytes,
            frame_drop_pct: 0.0,
            frames_dropped: 0,
        }
    }
}

pub struct PresentTarget {
    pub session: QlinkSession,
    pub control_send: SendStream,
}

#[derive(Debug, Clone)]
pub struct PresentConfig {
    pub presenter_name: String,
    pub display_mode: PresentDisplayMode,
    pub sources: Vec<CaptureSourceSpec>,
    /// Target FPS: `0` = Auto-optimize (default), `1..=1000` = unrestricted manual FPS.
    pub fps: u16,
    /// JPEG quality: `0` = Auto-optimize (default), `30..=100` = manual quality.
    pub quality: u8,
    /// Max width: `-1` = Auto-optimize (default), `0` = Native Original unscaled, `>0` = manual width.
    pub max_width: i32,
    pub fec_group_size: u8,
    pub use_multicast: bool,
    pub multicast_group: Ipv4Addr,
    pub multicast_port: u16,
    /// Optional frame limit (None = run until stop signal).
    pub max_frames: Option<u32>,
}

impl Default for PresentConfig {
    fn default() -> Self {
        Self {
            presenter_name: "教师端".to_string(),
            display_mode: PresentDisplayMode::Windowed,
            sources: vec![CaptureSourceSpec::Screen { index: 0 }],
            fps: 0,        // Auto!
            quality: 0,    // Auto!
            max_width: -1, // Auto!
            fec_group_size: 6,
            use_multicast: false,
            multicast_group: DEFAULT_MCAST_GROUP.parse().unwrap(),
            multicast_port: DEFAULT_MCAST_PORT,
            max_frames: None,
        }
    }
}

#[derive(Debug, Clone, Default)]
pub struct PresentSummary {
    pub session_id: String,
    pub targets_count: usize,
    pub frames_sent: u32,
    pub datagrams_sent: u64,
    pub multicast_used: bool,
}

struct TrafficMeter {
    win_start: Instant,
    win_bytes: u64,
    bytes_per_sec: u64,
    total_bytes: u64,
}

impl TrafficMeter {
    fn new() -> Self {
        Self {
            win_start: Instant::now(),
            win_bytes: 0,
            bytes_per_sec: 0,
            total_bytes: 0,
        }
    }

    fn record(&mut self, bytes: u64) {
        self.win_bytes = self.win_bytes.saturating_add(bytes);
        self.total_bytes = self.total_bytes.saturating_add(bytes);
    }

    fn tick(&mut self) -> (u64, u64) {
        let elapsed = self.win_start.elapsed().as_secs_f64();
        if elapsed >= 0.45 {
            let inst = (self.win_bytes as f64) / elapsed;
            self.bytes_per_sec = if self.bytes_per_sec == 0 || inst == 0.0 {
                inst as u64
            } else {
                ((self.bytes_per_sec as f64) * 0.45 + inst * 0.55) as u64
            };
            self.win_bytes = 0;
            self.win_start = Instant::now();
        }
        (self.bytes_per_sec, self.total_bytes)
    }
}

/// Backward-compatible entry point (runs presentation without external live policy channel).
pub async fn run_presentation(
    targets: Vec<PresentTarget>,
    cfg: PresentConfig,
    preview_server: Option<Arc<LocalViewerServer>>,
    stop_rx: watch::Receiver<bool>,
) -> Result<PresentSummary> {
    run_presentation_live(targets, cfg, preview_server, stop_rx, None, None).await
}

/// Full-featured presentation runner with live policy tuning (`policy_rx`) and real-time telemetry callback.
pub async fn run_presentation_live(
    mut targets: Vec<PresentTarget>,
    cfg: PresentConfig,
    preview_server: Option<Arc<LocalViewerServer>>,
    mut stop_rx: watch::Receiver<bool>,
    policy_rx: Option<mpsc::UnboundedReceiver<LivePolicyUpdate>>,
    telemetry_cb: Option<Arc<dyn Fn(LiveTelemetry) + Send + Sync>>,
) -> Result<PresentSummary> {
    let session_id = uuid::Uuid::new_v4().to_string();

    let (_dummy_policy_tx, mut policy_rx) = match policy_rx {
        Some(rx) => (None, rx),
        None => {
            let (tx, rx) = mpsc::unbounded_channel();
            (Some(tx), rx)
        }
    };

    let (mcast_sender, mcast_addr_str) = if cfg.use_multicast && targets.len() >= 2 {
        match MulticastSender::new(
            cfg.multicast_group,
            cfg.multicast_port,
            1360,
            cfg.fec_group_size,
        )
        .await
        {
            Ok(s) => (
                Some(s),
                Some(format!("{}:{}", cfg.multicast_group, cfg.multicast_port)),
            ),
            Err(e) => {
                tracing::warn!(error = %e, "multicast unavailable, streaming over QUIC");
                (None, None)
            }
        }
    } else {
        (None, None)
    };

    let sess_refs: Vec<&QlinkSession> = targets.iter().map(|t| &t.session).collect();
    let mut abr = AdaptiveController::from_sessions(
        cfg.fps,
        cfg.max_width,
        cfg.quality,
        &sess_refs,
        mcast_sender.is_some(),
    );
    let (init_w, init_fps, init_q, _) = abr.current_params();
    let transport_label = compute_transport_label(&targets, mcast_sender.is_some());

    if abr.is_auto() {
        println!(
            "[自动优化] 初始策略: {} · {} · Q{init_q} · {init_fps}fps",
            abr.strategy_label(),
            if init_w == 0 {
                "原画不缩放".to_string()
            } else {
                format!("{init_w}px")
            }
        );
    }

    // 1. Instruct every selected student agent to open its viewer window in the chosen mode!
    let start_msg = ControlMsg::PresentStart {
        session_id: session_id.clone(),
        presenter_name: cfg.presenter_name.clone(),
        display_mode: cfg.display_mode,
        width: init_w,
        height: 0,
        fps: init_fps.min(255) as u8,
        codec: "jpeg".to_string(),
        multicast_addr: mcast_addr_str.clone(),
    };
    let start_raw = serde_json::to_vec(&start_msg)?;
    for t in &mut targets {
        let _ = write_len_prefixed(&mut t.control_send, &start_raw).await;
    }

    if let Some(ref pv) = preview_server {
        pv.start_presentation(
            session_id.clone(),
            format!("本机预览 · {} ({}台)", cfg.presenter_name, targets.len()),
            cfg.display_mode,
            transport_label.clone(),
        );
        pv.set_allow_policy_control(true);
    }

    // Push initial telemetry right away so HUDs display strategy & RTT immediately!
    let mut last_w = init_w;
    let mut last_h = 0u32;
    let mut last_kb = 0u32;
    let mut frame_id = 0u32;
    let mut datagrams_sent = 0u64;
    let mut fps_win_start = Instant::now();
    let mut fps_win_frames = 0u64;
    let mut measured_fps = 0.0f32;
    let mut traffic = TrafficMeter::new();

    emit_presentation_telemetry(
        &abr,
        &session_id,
        &mut targets,
        preview_server.as_ref(),
        telemetry_cb.as_ref(),
        measured_fps,
        last_w,
        last_h,
        last_kb,
        &transport_label,
        u64::from(frame_id),
        0,
        0,
    )
    .await;

    // 2. Capture & push loop (Native inter-frame H.264/HEVC on macOS / Windows / Linux!).
    let mut used_native_stream = false;
    let mut stats_tick = tokio::time::interval(Duration::from_millis(500));
    stats_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);

    if cfg.sources.len() == 1 {
        let init_br = target_h264_bitrate_kbps(init_w, init_fps, init_q);
        let prefer_interframe = mcast_sender.is_none();
        if let Some(mut native) = spawn_native_capture(
            &cfg.sources[0],
            init_w,
            init_fps,
            init_q,
            prefer_interframe,
            init_br,
        ) {
            let mut gop_senders: Vec<MediaGopSender> = (0..targets.len())
                .map(|_| MediaGopSender::new(STREAM_BROADCAST))
                .collect();
            let stream_started = Instant::now();
            tracing::info!(
                init_fps,
                init_w,
                init_q,
                init_br,
                backend = native.label,
                auto = abr.is_auto(),
                "using native low-latency streaming capturer"
            );
            loop {
                if *stop_rx.borrow() {
                    used_native_stream = true;
                    break;
                }
                if let Some(limit) = cfg.max_frames {
                    if frame_id >= limit {
                        used_native_stream = true;
                        break;
                    }
                }

                tokio::select! {
                    _ = stop_rx.changed() => {
                        used_native_stream = true;
                        break;
                    }
                    Some(upd) = policy_rx.recv() => {
                        if let Some(ref c) = upd.codec {
                            let target = match c.trim().to_lowercase().as_str() {
                                "" | "auto" => "hevc".to_string(),
                                other => other.to_string(),
                            };
                            native.send_cmd(NativeCaptureCmd::Codec(target));
                            if upd.fps.is_none()
                                && upd.max_width.is_none()
                                && upd.quality.is_none()
                                && upd.preset.is_none()
                            {
                                continue;
                            }
                        }
                        if upd.request_keyframe
                            && upd.fps.is_none()
                            && upd.max_width.is_none()
                            && upd.quality.is_none()
                            && upd.preset.is_none()
                        {
                            native.send_cmd(NativeCaptureCmd::Keyframe);
                            continue;
                        }
                        let (nw, nf, nq, reason) = abr.apply_policy(&upd);
                        println!("[策略] {reason}");
                        let br = target_h264_bitrate_kbps(nw, nf, nq);
                        native.send_cmd(NativeCaptureCmd::Set {
                            max_width: nw,
                            fps: nf,
                            quality: nq,
                            bitrate_kbps: br,
                        });
                        let (bps, tot) = traffic.tick();
                        emit_presentation_telemetry(
                            &abr,
                            &session_id,
                            &mut targets,
                            preview_server.as_ref(),
                            telemetry_cb.as_ref(),
                            measured_fps,
                            last_w,
                            last_h,
                            last_kb,
                            &transport_label,
                            u64::from(frame_id),
                            bps,
                            tot,
                        ).await;
                    }
                    _ = stats_tick.tick() => {
                        let elapsed = fps_win_start.elapsed().as_secs_f32();
                        if elapsed >= 0.45 {
                            measured_fps = (fps_win_frames as f32) / elapsed;
                            fps_win_frames = 0;
                            fps_win_start = Instant::now();
                        }
                        let (bps, tot) = traffic.tick();
                        emit_presentation_telemetry(
                            &abr,
                            &session_id,
                            &mut targets,
                            preview_server.as_ref(),
                            telemetry_cb.as_ref(),
                            measured_fps,
                            last_w,
                            last_h,
                            last_kb,
                            &transport_label,
                            u64::from(frame_id),
                            bps,
                            tot,
                        ).await;
                    }
                    maybe_frame = native.frame_rx.recv() => {
                        let Some((w, h, kind, payload)) = maybe_frame else {
                            break;
                        };
                        used_native_stream = true;
                        frame_id += 1;
                        fps_win_frames += 1;
                        last_w = w;
                        last_h = h;

                        let t_send = Instant::now();
                        if kind.is_interframe() {
                            let ts_ms = stream_started.elapsed().as_millis() as u32;
                            let wire = pack_qh26_frame(kind, w, h, ts_ms, &payload);
                            last_kb = (wire.len() / 1024) as u32;
                            traffic.record((wire.len() * targets.len().max(1)) as u64);
                            if let Some(ref pv) = preview_server {
                                pv.push_media_frame(wire.clone(), None, Some((w, h)));
                            }
                            let is_key = kind.is_keyframe();
                            let futs = targets.iter().zip(gop_senders.iter_mut()).map(|(t, gs)| {
                                let w_ref = &wire;
                                async move {
                                    if gs.send_frame(&t.session, frame_id, is_key, w_ref).await.is_ok() {
                                        1u64
                                    } else {
                                        0u64
                                    }
                                }
                            });
                            datagrams_sent += join_all(futs).await.into_iter().sum::<u64>();
                        } else {
                            last_kb = (payload.len() / 1024) as u32;
                            let wire_mult = if mcast_sender.is_some() { 1 } else { targets.len().max(1) };
                            traffic.record((payload.len() * wire_mult) as u64);
                            datagrams_sent += dispatch_frame(
                                frame_id,
                                w,
                                h,
                                payload,
                                &cfg,
                                &targets,
                                mcast_sender.as_ref(),
                                preview_server.as_ref(),
                            )
                            .await;
                        }
                        let send_dur = t_send.elapsed();

                        let max_rtt = max_targets_rtt_ms(&targets);
                        if let Some((nw, nf, nq, reason)) = abr.observe(send_dur, max_rtt) {
                            println!("[自动优化] {reason}");
                            let br = target_h264_bitrate_kbps(nw, nf, nq);
                            native.send_cmd(NativeCaptureCmd::Set {
                                max_width: nw,
                                fps: nf,
                                quality: nq,
                                bitrate_kbps: br,
                            });
                            let (bps, tot) = traffic.tick();
                            emit_presentation_telemetry(
                                &abr,
                                &session_id,
                                &mut targets,
                                preview_server.as_ref(),
                                telemetry_cb.as_ref(),
                                measured_fps,
                                last_w,
                                last_h,
                                last_kb,
                                &transport_label,
                                u64::from(frame_id),
                                bps,
                                tot,
                            ).await;
                        }
                    }
                }
            }
            for gs in &mut gop_senders {
                gs.finish();
            }
            native.stop();
        }
    }

    if !used_native_stream {
        let mut last_hash: Option<blake3::Hash> = None;
        let mut last_send = Instant::now() - Duration::from_secs(5);
        let mut last_stats = Instant::now();

        loop {
            if *stop_rx.borrow() {
                break;
            }
            if let Some(limit) = cfg.max_frames {
                if frame_id >= limit {
                    break;
                }
            }

            // Drain any pending live policy updates before capturing next frame.
            let mut policy_changed = false;
            while let Ok(upd) = policy_rx.try_recv() {
                let (_, _, _, reason) = abr.apply_policy(&upd);
                println!("[策略] {reason}");
                policy_changed = true;
            }
            if policy_changed {
                let (bps, tot) = traffic.tick();
                emit_presentation_telemetry(
                    &abr,
                    &session_id,
                    &mut targets,
                    preview_server.as_ref(),
                    telemetry_cb.as_ref(),
                    measured_fps,
                    last_w,
                    last_h,
                    last_kb,
                    &transport_label,
                    u64::from(frame_id),
                    bps,
                    tot,
                )
                .await;
            }

            let (cur_w, cur_fps, cur_q, _) = abr.current_params();
            let interval = Duration::from_micros(1_000_000 / u64::from(cur_fps.max(1)));
            let tick_start = Instant::now();
            let sources_c = cfg.sources.clone();
            let seq = u64::from(frame_id) + 1;
            let label = cfg.presenter_name.clone();

            let cap = tokio::task::spawn_blocking(move || {
                capture_sources_jpeg(&sources_c, cur_w, cur_q, seq, &label)
            })
            .await;

            match cap {
                Ok(Ok((w, h, jpeg))) => {
                    let h_dig = blake3::hash(&jpeg);
                    let should_send =
                        last_hash != Some(h_dig) || last_send.elapsed() >= Duration::from_secs(2);
                    if should_send {
                        last_hash = Some(h_dig);
                        last_send = Instant::now();
                        frame_id += 1;
                        fps_win_frames += 1;
                        last_w = w;
                        last_h = h;
                        last_kb = (jpeg.len() / 1024) as u32;
                        let wire_mult = if mcast_sender.is_some() { 1 } else { targets.len().max(1) };
                        traffic.record((jpeg.len() * wire_mult) as u64);

                        let t_send = Instant::now();
                        datagrams_sent += dispatch_frame(
                            frame_id,
                            w,
                            h,
                            jpeg,
                            &cfg,
                            &targets,
                            mcast_sender.as_ref(),
                            preview_server.as_ref(),
                        )
                        .await;
                        let max_rtt = max_targets_rtt_ms(&targets);
                        if let Some((_, _, _, reason)) = abr.observe(t_send.elapsed(), max_rtt) {
                            println!("[自动优化] {reason}");
                        }
                    }
                }
                Ok(Err(e)) => {
                    tracing::warn!(error = %e, "screen capture error");
                }
                Err(e) => {
                    tracing::warn!(error = %e, "capture task panicked");
                }
            }

            if last_stats.elapsed() >= Duration::from_millis(500) {
                let elapsed = fps_win_start.elapsed().as_secs_f32();
                if elapsed >= 0.45 {
                    measured_fps = (fps_win_frames as f32) / elapsed;
                    fps_win_frames = 0;
                    fps_win_start = Instant::now();
                }
                last_stats = Instant::now();
                let (bps, tot) = traffic.tick();
                emit_presentation_telemetry(
                    &abr,
                    &session_id,
                    &mut targets,
                    preview_server.as_ref(),
                    telemetry_cb.as_ref(),
                    measured_fps,
                    last_w,
                    last_h,
                    last_kb,
                    &transport_label,
                    u64::from(frame_id),
                    bps,
                    tot,
                )
                .await;
            }

            let sleep_dur = interval.saturating_sub(tick_start.elapsed());
            if !sleep_dur.is_zero() {
                tokio::select! {
                    _ = tokio::time::sleep(sleep_dur) => {}
                    _ = stop_rx.changed() => {}
                    Some(upd) = policy_rx.recv() => {
                        let (_, _, _, reason) = abr.apply_policy(&upd);
                        println!("[策略] {reason}");
                    }
                }
            }
        }
    }

    // 3. Send PresentStop to cleanly close/idle every student's viewer window and flush before drop!
    let stop_msg = ControlMsg::PresentStop {
        session_id: session_id.clone(),
    };
    let stop_raw = serde_json::to_vec(&stop_msg)?;
    for t in &mut targets {
        let _ = write_len_prefixed(&mut t.control_send, &stop_raw).await;
        let _ = t.control_send.finish();
    }
    tokio::time::sleep(Duration::from_millis(80)).await;
    if let Some(ref pv) = preview_server {
        pv.stop_presentation(Some(&session_id));
    }

    Ok(PresentSummary {
        session_id,
        targets_count: targets.len(),
        frames_sent: frame_id,
        datagrams_sent,
        multicast_used: mcast_sender.is_some(),
    })
}

/// Host-side streaming loop for an interactive **Remote Control Window** (`qlink-agent` → Controller).
/// Uses the exact same `AdaptiveController` + native `ScreenCaptureKit` zero-flicker live tuning!
#[allow(clippy::too_many_arguments)]
pub async fn run_remote_desktop_host(
    session: QlinkSession,
    control_send: Arc<Mutex<SendStream>>,
    session_id: String,
    source: CaptureSourceSpec,
    init_fps: u16,
    init_quality: u8,
    init_max_width: i32,
    mut policy_rx: mpsc::UnboundedReceiver<LivePolicyUpdate>,
    mut stop_rx: watch::Receiver<bool>,
) -> Result<()> {
    let sess_ref = [&session];
    let mut abr = AdaptiveController::from_sessions(
        init_fps,
        init_max_width,
        init_quality,
        &sess_ref,
        false,
    );
    let (init_w, init_fps_eff, init_q, _) = abr.current_params();
    let meta = session.meta();
    let transport_label = format!(
        "{} {} · {}",
        if meta.transport_mode.is_encrypted() {
            "🔒"
        } else {
            "⚡"
        },
        meta.transport_mode.label(),
        meta.link_kind.label()
    );

    let mut frame_id = 0u32;
    let mut last_w = init_w;
    let mut last_h = 0u32;
    let mut last_kb = 0u32;
    let mut fps_win_start = Instant::now();
    let mut fps_win_frames = 0u64;
    let mut measured_fps = 0.0f32;
    let mut traffic = TrafficMeter::new();

    // Emit initial telemetry so controller's HUD displays RTT/strategy immediately!
    let _ = send_host_telemetry(
        &abr,
        &session,
        &control_send,
        &session_id,
        measured_fps,
        last_w,
        last_h,
        last_kb,
        &transport_label,
        0,
        0,
        0,
    )
    .await;

    let mut used_native_stream = false;
    let mut native_err: Option<String> = None;
    let mut last_reported_err: Option<(String, Instant)> = None;
    let mut had_active_error = false;
    let mut stats_tick = tokio::time::interval(Duration::from_millis(500));
    stats_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);

    let init_br = target_h264_bitrate_kbps(init_w, init_fps_eff, init_q);
    if let Some(mut native) =
        spawn_native_capture(&source, init_w, init_fps_eff, init_q, true, init_br)
    {
        let mut gop_sender = MediaGopSender::new(STREAM_DESKTOP);
        let stream_started = Instant::now();
        tracing::info!(
            session_id = %session_id,
            init_fps = init_fps_eff,
            init_w,
            init_q,
            init_br,
            backend = native.label,
            "remote desktop host streaming via native inter-frame pipeline"
        );
        loop {
            if *stop_rx.borrow() {
                used_native_stream = true;
                break;
            }
            tokio::select! {
                _ = stop_rx.changed() => {
                    used_native_stream = true;
                    break;
                }
                Some(upd) = policy_rx.recv() => {
                    if let Some(ref c) = upd.codec {
                        let target = match c.trim().to_lowercase().as_str() {
                            "" | "auto" => "hevc".to_string(),
                            other => other.to_string(),
                        };
                        native.send_cmd(NativeCaptureCmd::Codec(target));
                        if upd.fps.is_none()
                            && upd.max_width.is_none()
                            && upd.quality.is_none()
                            && upd.preset.is_none()
                        {
                            continue;
                        }
                    }
                    if upd.request_keyframe
                        && upd.fps.is_none()
                        && upd.max_width.is_none()
                        && upd.quality.is_none()
                        && upd.preset.is_none()
                    {
                        native.send_cmd(NativeCaptureCmd::Keyframe);
                        continue;
                    }
                    let (nw, nf, nq, reason) = abr.apply_policy(&upd);
                    tracing::info!(session_id = %session_id, %reason, "remote desktop live policy applied");
                    let br = target_h264_bitrate_kbps(nw, nf, nq);
                    native.send_cmd(NativeCaptureCmd::Set {
                        max_width: nw,
                        fps: nf,
                        quality: nq,
                        bitrate_kbps: br,
                    });
                    let (bps, tot) = traffic.tick();
                    let _ = send_host_telemetry(
                        &abr,
                        &session,
                        &control_send,
                        &session_id,
                        measured_fps,
                        last_w,
                        last_h,
                        last_kb,
                        &transport_label,
                        u64::from(frame_id),
                        bps,
                        tot,
                    ).await;
                }
                _ = stats_tick.tick() => {
                    let elapsed = fps_win_start.elapsed().as_secs_f32();
                    if elapsed >= 0.45 {
                        measured_fps = (fps_win_frames as f32) / elapsed;
                        fps_win_frames = 0;
                        fps_win_start = Instant::now();
                    }
                    let (bps, tot) = traffic.tick();
                    if send_host_telemetry(
                        &abr,
                        &session,
                        &control_send,
                        &session_id,
                        measured_fps,
                        last_w,
                        last_h,
                        last_kb,
                        &transport_label,
                        u64::from(frame_id),
                        bps,
                        tot,
                    ).await.is_err() {
                        used_native_stream = true;
                        break;
                    }
                }
                maybe_frame = native.frame_rx.recv() => {
                    let Some((w, h, kind, payload)) = maybe_frame else {
                        break;
                    };
                    if !used_native_stream && had_active_error {
                        had_active_error = false;
                        last_reported_err = None;
                        let _ = send_host_capture_status(&control_send, &session_id, "ok", "", "").await;
                    }
                    used_native_stream = true;
                    frame_id += 1;
                    fps_win_frames += 1;
                    last_w = w;
                    last_h = h;
                    set_active_desktop_dims(w, h);

                    let t_send = Instant::now();
                    let send_res = if kind.is_interframe() {
                        let ts_ms = stream_started.elapsed().as_millis() as u32;
                        let wire = pack_qh26_frame(kind, w, h, ts_ms, &payload);
                        last_kb = (wire.len() / 1024) as u32;
                        traffic.record(wire.len() as u64);
                        gop_sender
                            .send_frame(&session, frame_id, kind.is_keyframe(), &wire)
                            .await
                    } else {
                        last_kb = (payload.len() / 1024) as u32;
                        traffic.record(payload.len() as u64);
                        send_single_frame(&session, frame_id, STREAM_DESKTOP, "host", &payload, 6)
                            .await
                            .map(|_| ())
                    };
                    if send_res.is_err() {
                        break;
                    }
                    let rtt_ms = session.rtt().as_millis() as u64;
                    if let Some((nw, nf, nq, reason)) = abr.observe(t_send.elapsed(), rtt_ms) {
                        tracing::info!(session_id = %session_id, %reason, "remote desktop ABR shift");
                        let br = target_h264_bitrate_kbps(nw, nf, nq);
                        native.send_cmd(NativeCaptureCmd::Set {
                            max_width: nw,
                            fps: nf,
                            quality: nq,
                            bitrate_kbps: br,
                        });
                        let (bps, tot) = traffic.tick();
                        let _ = send_host_telemetry(
                            &abr,
                            &session,
                            &control_send,
                            &session_id,
                            measured_fps,
                            last_w,
                            last_h,
                            last_kb,
                            &transport_label,
                            u64::from(frame_id),
                            bps,
                            tot,
                        ).await;
                    }
                }
            }
        }
        gop_sender.finish();
        if !used_native_stream {
            tokio::time::sleep(Duration::from_millis(80)).await;
            native_err = native.last_error();
            if let Some(ref err_raw) = native_err {
                let (code, msg, hint) = classify_capture_error(err_raw);
                had_active_error = true;
                last_reported_err = Some((code.to_string(), Instant::now()));
                let _ = send_host_capture_status(&control_send, &session_id, code, &msg, &hint).await;
            }
        }
        native.stop();
    }

    if !used_native_stream {
        let mut last_hash: Option<blake3::Hash> = None;
        let mut last_send = Instant::now() - Duration::from_secs(5);
        let mut last_stats = Instant::now();
        let sources_vec = vec![source];

        loop {
            if *stop_rx.borrow() {
                break;
            }
            let mut changed = false;
            while let Ok(upd) = policy_rx.try_recv() {
                let (_, _, _, reason) = abr.apply_policy(&upd);
                tracing::info!(session_id = %session_id, %reason, "remote desktop live policy applied");
                changed = true;
            }
            if changed {
                let (bps, tot) = traffic.tick();
                let _ = send_host_telemetry(
                    &abr,
                    &session,
                    &control_send,
                    &session_id,
                    measured_fps,
                    last_w,
                    last_h,
                    last_kb,
                    &transport_label,
                    u64::from(frame_id),
                    bps,
                    tot,
                )
                .await;
            }

            let (cur_w, cur_fps, cur_q, _) = abr.current_params();
            let interval = Duration::from_micros(1_000_000 / u64::from(cur_fps.max(1)));
            let tick_start = Instant::now();
            let srcs = sources_vec.clone();
            let seq = u64::from(frame_id) + 1;

            let cap_res = tokio::task::spawn_blocking(move || {
                capture_sources_jpeg(&srcs, cur_w, cur_q, seq, "RemoteHost")
            })
            .await;

            let mut capture_failed_err: Option<String> = None;
            match cap_res {
                Ok(Ok((w, h, jpeg))) => {
                    if had_active_error {
                        had_active_error = false;
                        last_reported_err = None;
                        let _ = send_host_capture_status(&control_send, &session_id, "ok", "", "")
                            .await;
                    }
                    let h_dig = blake3::hash(&jpeg);
                    if last_hash != Some(h_dig) || last_send.elapsed() >= Duration::from_secs(2) {
                        last_hash = Some(h_dig);
                        last_send = Instant::now();
                        frame_id += 1;
                        fps_win_frames += 1;
                        last_w = w;
                        last_h = h;
                        set_active_desktop_dims(w, h);
                        last_kb = (jpeg.len() / 1024) as u32;
                        traffic.record(jpeg.len() as u64);

                        let t_send = Instant::now();
                        if send_single_frame(&session, frame_id, STREAM_DESKTOP, "host", &jpeg, 6)
                            .await
                            .is_err()
                        {
                            break;
                        }
                        let rtt_ms = session.rtt().as_millis() as u64;
                        let _ = abr.observe(t_send.elapsed(), rtt_ms);
                    }
                }
                Ok(Err(e)) => {
                    capture_failed_err = Some(e.to_string());
                }
                Err(e) => {
                    capture_failed_err = Some(e.to_string());
                }
            }

            if let Some(ref fb_err) = capture_failed_err {
                let combined_raw = match native_err.as_deref() {
                    Some(ne) if !ne.is_empty() => format!("{ne}; {fb_err}"),
                    _ => fb_err.clone(),
                };
                let (code, msg, hint) = classify_capture_error(&combined_raw);
                let should_report = match &last_reported_err {
                    None => true,
                    Some((prev_code, at)) => {
                        prev_code != code || at.elapsed() >= Duration::from_secs(5)
                    }
                };
                if should_report {
                    had_active_error = true;
                    last_reported_err = Some((code.to_string(), Instant::now()));
                    let _ = send_host_capture_status(
                        &control_send,
                        &session_id,
                        code,
                        &msg,
                        &hint,
                    )
                    .await;
                }
            }

            if last_stats.elapsed() >= Duration::from_millis(500) {
                let elapsed = fps_win_start.elapsed().as_secs_f32();
                if elapsed >= 0.45 {
                    measured_fps = (fps_win_frames as f32) / elapsed;
                    fps_win_frames = 0;
                    fps_win_start = Instant::now();
                }
                last_stats = Instant::now();
                let (bps, tot) = traffic.tick();
                if send_host_telemetry(
                    &abr,
                    &session,
                    &control_send,
                    &session_id,
                    measured_fps,
                    last_w,
                    last_h,
                    last_kb,
                    &transport_label,
                    u64::from(frame_id),
                    bps,
                    tot,
                )
                .await
                .is_err()
                {
                    break;
                }
            }

            let wait_dur = if capture_failed_err.is_some() {
                Duration::from_millis(2000)
            } else {
                interval.saturating_sub(tick_start.elapsed())
            };
            if !wait_dur.is_zero() {
                tokio::select! {
                    _ = tokio::time::sleep(wait_dur) => {}
                    _ = stop_rx.changed() => {}
                    Some(upd) = policy_rx.recv() => {
                        let (_, _, _, reason) = abr.apply_policy(&upd);
                        tracing::info!(session_id = %session_id, %reason, "remote desktop live policy applied");
                    }
                }
            }
        }
    }

    Ok(())
}

fn max_targets_rtt_ms(targets: &[PresentTarget]) -> u64 {
    targets
        .iter()
        .map(|t| t.session.rtt().as_millis() as u64)
        .max()
        .unwrap_or(0)
}

fn compute_transport_label(targets: &[PresentTarget], has_multicast: bool) -> String {
    if has_multicast {
        return "📡 UDP 组播 + QUIC".to_string();
    }
    if let Some(first) = targets.first() {
        let m = first.session.meta();
        format!(
            "{} {} · {}",
            if m.transport_mode.is_encrypted() {
                "🔒"
            } else {
                "⚡"
            },
            m.transport_mode.label(),
            m.link_kind.label()
        )
    } else {
        "QUIC".to_string()
    }
}

#[allow(clippy::too_many_arguments)]
async fn emit_presentation_telemetry(
    abr: &AdaptiveController,
    session_id: &str,
    targets: &mut [PresentTarget],
    preview_server: Option<&Arc<LocalViewerServer>>,
    telemetry_cb: Option<&Arc<dyn Fn(LiveTelemetry) + Send + Sync>>,
    actual_fps: f32,
    width: u32,
    height: u32,
    last_frame_kb: u32,
    transport_label: &str,
    frames_sent: u64,
    bytes_per_sec: u64,
    total_bytes: u64,
) {
    let rtt_ms = max_targets_rtt_ms(targets) as u32;
    let tel = abr.snapshot_telemetry(
        session_id,
        rtt_ms,
        actual_fps,
        width,
        height,
        last_frame_kb,
        transport_label,
        targets.len(),
        frames_sent,
        bytes_per_sec,
        total_bytes,
    );
    if let Some(pv) = preview_server {
        pv.update_telemetry(&tel);
    }
    if let Some(cb) = telemetry_cb {
        cb(tel.clone());
    }
    if let Ok(raw) = serde_json::to_vec(&tel.to_control_msg()) {
        for t in targets.iter_mut() {
            let _ = write_len_prefixed(&mut t.control_send, &raw).await;
        }
    }
}

#[allow(clippy::too_many_arguments)]
async fn send_host_telemetry(
    abr: &AdaptiveController,
    session: &QlinkSession,
    control_send: &Arc<Mutex<SendStream>>,
    session_id: &str,
    actual_fps: f32,
    width: u32,
    height: u32,
    last_frame_kb: u32,
    transport_label: &str,
    frames_sent: u64,
    bytes_per_sec: u64,
    total_bytes: u64,
) -> Result<()> {
    let rtt_ms = session.rtt().as_millis() as u32;
    let tel = abr.snapshot_telemetry(
        session_id,
        rtt_ms,
        actual_fps,
        width,
        height,
        last_frame_kb,
        transport_label,
        1,
        frames_sent,
        bytes_per_sec,
        total_bytes,
    );
    let raw = serde_json::to_vec(&tel.to_control_msg())?;
    let mut guard = control_send.lock().await;
    write_len_prefixed(&mut guard, &raw).await
}

/// Classify a host-side screen capture error into structured `(code, message, hint)`.
pub fn classify_capture_error(raw: &str) -> (&'static str, String, String) {
    let lower = raw.to_ascii_lowercase();
    if lower.contains("permission_denied")
        || lower.contains("tcc")
        || lower.contains("userdeclined")
        || lower.contains("-3801")
        || lower.contains("-3802")
        || lower.contains("-3817")
        || lower.contains("screen recording")
        || lower.contains("could not create image from display")
        || raw.contains("拒绝")
    {
        return (
            "permission_denied",
            "被控端 macOS 录屏权限被系统拒绝（TCC）".to_string(),
            "请在被控端打开「系统设置 → 隐私与安全性 → 录屏与系统录音」，删除旧条目后重新勾选授权并重启被控端（开发重编后二进制签名变化，需重新授权）。".to_string(),
        );
    }
    if lower.contains("no_display")
        || lower.contains("no displays")
        || lower.contains("not found")
        || raw.contains("找不到")
    {
        return (
            "no_display",
            "被控端未检测到可用显示器或目标窗口".to_string(),
            "请确认被控端已连接显示器且未处于锁屏休眠状态后重试。".to_string(),
        );
    }
    if lower.contains("wayland_capture_failed") {
        return (
            "wayland_capture_failed",
            "Linux Wayland 会话屏幕采集失败（XWayland 仅返回黑屏）".to_string(),
            "请在 Linux 端允许系统「屏幕共享」授权弹窗，安装 gstreamer1.0-pipewire（GNOME/KDE）或 grim（Sway/Hyprland），或在系统登录界面切换为 Xorg (X11) 会话后重试。".to_string(),
        );
    }
    if lower.contains("grim")
        || lower.contains("x11")
        || lower.contains("wayland")
        || lower.contains("display")
    {
        return (
            "capture_failed",
            "被控端屏幕采集失败（Linux 缺少可用截屏后端或图形会话异常）".to_string(),
            "请确认 X11 环境变量 DISPLAY 正常，或 Wayland 下已安装 grim 后重试。".to_string(),
        );
    }
    let cleaned = raw
        .trim()
        .strip_prefix("QLINK_CAPTURE_ERROR:")
        .unwrap_or(raw.trim());
    let summary: String = cleaned.chars().take(160).collect();
    (
        "capture_failed",
        format!("被控端屏幕采集失败：{summary}"),
        "请检查被控端屏幕录制权限、显示器状态或重启被控端服务后重试。".to_string(),
    )
}

async fn send_host_capture_status(
    control_send: &Arc<Mutex<SendStream>>,
    session_id: &str,
    code: &str,
    message: &str,
    hint: &str,
) -> Result<()> {
    if code == "ok" || message.is_empty() {
        println!("[采集恢复] {session_id}");
    } else {
        println!(
            "[采集告警] {}",
            serde_json::json!({
                "session_id": session_id,
                "code": code,
                "message": message,
                "hint": hint,
            })
        );
    }
    let msg = ControlMsg::RemoteDesktopStatus {
        session_id: session_id.to_string(),
        code: code.to_string(),
        message: message.to_string(),
        hint: hint.to_string(),
    };
    let raw = serde_json::to_vec(&msg)?;
    let mut guard = control_send.lock().await;
    write_len_prefixed(&mut guard, &raw).await
}

async fn send_single_frame(
    session: &QlinkSession,
    frame_id: u32,
    stream_tag: u8,
    source_label: &str,
    jpeg: &Bytes,
    fec_group_size: u8,
) -> Result<u64> {
    if jpeg.len() > UNISTREAM_FRAME_THRESHOLD {
        session
            .send_media_frame_unistream(frame_id, stream_tag, jpeg)
            .await?;
        Ok(1)
    } else {
        let pkts = session.send_media_frame_datagrams(
            frame_id,
            stream_tag,
            source_label,
            jpeg,
            fec_group_size,
        )?;
        Ok(pkts as u64)
    }
}

#[allow(clippy::too_many_arguments)]
async fn dispatch_frame(
    frame_id: u32,
    w: u32,
    h: u32,
    jpeg: Bytes,
    cfg: &PresentConfig,
    targets: &[PresentTarget],
    mcast_sender: Option<&MulticastSender>,
    preview_server: Option<&Arc<LocalViewerServer>>,
) -> u64 {
    if let Some(pv) = preview_server {
        pv.push_jpeg_frame(jpeg.clone(), None, Some((w, h)));
    }
    if let Some(ms) = mcast_sender {
        return ms
            .send_frame(&cfg.presenter_name, &jpeg)
            .await
            .unwrap_or(0) as u64;
    }

    let futs = targets.iter().map(|t| {
        let jpeg = jpeg.clone();
        let name = cfg.presenter_name.as_str();
        let fec = cfg.fec_group_size;
        async move {
            send_single_frame(&t.session, frame_id, STREAM_BROADCAST, name, &jpeg, fec)
                .await
                .unwrap_or(0)
        }
    });
    join_all(futs).await.into_iter().sum()
}

enum NativeCaptureCmd {
    Set {
        max_width: u32,
        fps: u16,
        quality: u8,
        bitrate_kbps: u32,
    },
    Codec(String),
    Keyframe,
    Stop,
}

struct NativeCaptureStream {
    cmd_tx: mpsc::UnboundedSender<NativeCaptureCmd>,
    frame_rx: mpsc::Receiver<(u32, u32, EncodedFrameKind, Bytes)>,
    last_error: Arc<parking_lot::Mutex<Option<String>>>,
    label: &'static str,
}

impl NativeCaptureStream {
    fn send_cmd(&self, cmd: NativeCaptureCmd) {
        let _ = self.cmd_tx.send(cmd);
    }

    fn last_error(&self) -> Option<String> {
        self.last_error.lock().clone()
    }

    fn stop(self) {
        let _ = self.cmd_tx.send(NativeCaptureCmd::Stop);
    }
}

/// Unified cross-platform native inter-frame video capture + encoder spawner:
/// - **macOS**: `ScreenCaptureKit` + `VideoToolbox` zero-copy HEVC (5K) / H.264 (4K)
/// - **Windows**: `DXGI Desktop Duplication` (+ GDI fallback) + built-in SIMD `OpenH264`
/// - **Linux**: `X11 MIT-SHM` (+ RandR / GetImage / Wayland `grim`) + built-in SIMD `OpenH264`
#[allow(unused_variables)]
fn spawn_native_capture(
    source: &CaptureSourceSpec,
    init_w: u32,
    init_fps: u16,
    init_q: u8,
    prefer_interframe: bool,
    init_bitrate_kbps: u32,
) -> Option<NativeCaptureStream> {
    #[cfg(target_os = "macos")]
    {
        let (kind_arg, id_arg) = match source {
            CaptureSourceSpec::Screen { index } => ("screen", index.to_string()),
            CaptureSourceSpec::Window { id } => ("window", id.to_string()),
            CaptureSourceSpec::Synthetic => return None,
        };
        let codec_arg = if prefer_interframe { "hevc" } else { "jpeg" };
        let (mut child, mut stdin, frame_rx, last_error) = spawn_sck_capture(
            kind_arg,
            &id_arg,
            init_w,
            init_fps,
            init_q,
            codec_arg,
            init_bitrate_kbps,
        )?;
        let (cmd_tx, mut cmd_rx) = mpsc::unbounded_channel::<NativeCaptureCmd>();
        tokio::spawn(async move {
            while let Some(cmd) = cmd_rx.recv().await {
                match cmd {
                    NativeCaptureCmd::Set {
                        max_width,
                        fps,
                        quality,
                        bitrate_kbps,
                    } => {
                        let line = format!("SET {max_width} {fps} {quality} {bitrate_kbps}\n");
                        if stdin.write_all(line.as_bytes()).await.is_err() {
                            break;
                        }
                        let _ = stdin.flush().await;
                    }
                    NativeCaptureCmd::Codec(c) => {
                        let line = format!("CODEC {c}\n");
                        if stdin.write_all(line.as_bytes()).await.is_err() {
                            break;
                        }
                        let _ = stdin.flush().await;
                    }
                    NativeCaptureCmd::Keyframe => {
                        if stdin.write_all(b"KEYFRAME\n").await.is_err() {
                            break;
                        }
                        let _ = stdin.flush().await;
                    }
                    NativeCaptureCmd::Stop => break,
                }
            }
            let _ = child.kill().await;
        });
        return Some(NativeCaptureStream {
            cmd_tx,
            frame_rx,
            last_error,
            label: if prefer_interframe {
                "macOS ScreenCaptureKit + VideoToolbox HEVC/H.264"
            } else {
                "macOS ScreenCaptureKit + Metal JPEG"
            },
        });
    }

    #[cfg(all(target_os = "windows", feature = "h264-sw"))]
    {
        if !prefer_interframe {
            return None;
        }
        let display_idx = match source {
            CaptureSourceSpec::Screen { index } => *index,
            CaptureSourceSpec::Window { .. } => 0,
            CaptureSourceSpec::Synthetic => return None,
        };
        return spawn_win_linux_h264_worker(
            display_idx,
            init_w,
            init_fps,
            init_q,
            init_bitrate_kbps,
        );
    }

    #[cfg(all(target_os = "linux", feature = "h264-sw"))]
    {
        if !prefer_interframe {
            return None;
        }
        let display_idx = match source {
            CaptureSourceSpec::Screen { index } => *index,
            CaptureSourceSpec::Window { .. } => 0,
            CaptureSourceSpec::Synthetic => return None,
        };
        return spawn_win_linux_h264_worker(
            display_idx,
            init_w,
            init_fps,
            init_q,
            init_bitrate_kbps,
        );
    }

    #[allow(unreachable_code)]
    None
}

#[cfg(all(any(target_os = "windows", target_os = "linux"), feature = "h264-sw"))]
fn spawn_win_linux_h264_worker(
    display_idx: u32,
    init_w: u32,
    init_fps: u16,
    init_q: u8,
    init_bitrate_kbps: u32,
) -> Option<NativeCaptureStream> {
    use crate::encoder::{
        OpenH264Encoder, VideoEncoder, compute_h264_dims, scale_bgra_bilinear,
    };

    let (cmd_tx, mut cmd_rx) = mpsc::unbounded_channel::<NativeCaptureCmd>();
    let (frame_tx, frame_rx) = mpsc::channel::<(u32, u32, EncodedFrameKind, Bytes)>(8);
    let last_error = Arc::new(parking_lot::Mutex::new(None));
    let err_slot = last_error.clone();
    let (ready_tx, ready_rx) = std::sync::mpsc::sync_channel::<bool>(1);

    std::thread::Builder::new()
        .name("qlink-h264-capture".into())
        .spawn(move || {
            // Create OS capturer (DXGI COM on Windows / X11-SHM or Wayland on Linux) directly inside its owning thread!
            #[cfg(target_os = "linux")]
            let mut capturer = match crate::platform_linux::LinuxScreenCapturer::new(display_idx) {
                Ok(c) => c,
                Err(e) => {
                    *err_slot.lock() = Some(e.to_string());
                    let _ = ready_tx.send(false);
                    return;
                }
            };
            #[cfg(target_os = "windows")]
            let mut capturer = crate::platform_win::WinScreenCapturer::new(display_idx);

            let mut encoder = match OpenH264Encoder::new(init_fps, init_bitrate_kbps, init_q) {
                Ok(e) => e,
                Err(e) => {
                    *err_slot.lock() = Some(e.to_string());
                    let _ = ready_tx.send(false);
                    return;
                }
            };
            let _ = ready_tx.send(true);

            let started = Instant::now();
            let mut cur_max_w = init_w;
            let mut cur_fps = init_fps.clamp(1, 240);
            let mut cur_q = init_q;
            let mut cur_br = init_bitrate_kbps;
            let mut use_jpeg = false;
            let mut raw_bgra: Vec<u8> = Vec::new();
            let mut scaled_bgra: Vec<u8> = Vec::new();
            let mut cached_bgra: Vec<u8> = Vec::new();
            let mut cached_dims: (u32, u32) = (0, 0);
            let mut jpeg_rgb: Vec<u8> = Vec::new();
            let mut jpeg_buf: Vec<u8> = Vec::new();
            let mut pending_key = true;
            let mut emitted_any = false;
            let mut consecutive_cap_errors: u32 = 0;

            loop {
                // Drain live policy / PLI commands before next frame
                let mut stopped = false;
                while let Ok(cmd) = cmd_rx.try_recv() {
                    match cmd {
                        NativeCaptureCmd::Set {
                            max_width,
                            fps,
                            quality,
                            bitrate_kbps,
                        } => {
                            cur_max_w = max_width;
                            cur_fps = fps.clamp(1, 240);
                            cur_q = quality;
                            cur_br = bitrate_kbps;
                            let _ = encoder.set_tuning(cur_fps, cur_br, cur_q);
                            pending_key = true;
                        }
                        NativeCaptureCmd::Keyframe => {
                            encoder.force_keyframe();
                            pending_key = true;
                        }
                        NativeCaptureCmd::Codec(c) => {
                            let next_jpeg = c.trim().eq_ignore_ascii_case("jpeg");
                            if next_jpeg != use_jpeg {
                                use_jpeg = next_jpeg;
                                encoder.force_keyframe();
                                pending_key = true;
                            }
                        }
                        NativeCaptureCmd::Stop => {
                            stopped = true;
                            break;
                        }
                    }
                }
                if stopped || frame_tx.is_closed() {
                    break;
                }

                let frame_interval = Duration::from_micros(1_000_000 / u64::from(cur_fps.max(1)));
                let tick_start = Instant::now();

                #[cfg(target_os = "windows")]
                let cap_res = {
                    let wait_ms = (frame_interval.as_millis() as u32).clamp(4, 33);
                    match capturer.capture_frame(wait_ms, pending_key, &mut raw_bgra) {
                        Ok(crate::platform_win::CaptureTick::Frame { width, height }) => {
                            Ok(Some((width, height)))
                        }
                        Ok(crate::platform_win::CaptureTick::Unchanged) => Ok(None),
                        Err(e) => Err(e),
                    }
                };

                #[cfg(target_os = "linux")]
                let cap_res = match capturer.capture_frame(pending_key, &mut raw_bgra) {
                    Ok(crate::platform_linux::CaptureTick::Frame { width, height }) => {
                        Ok(Some((width, height)))
                    }
                    Ok(crate::platform_linux::CaptureTick::Unchanged) => Ok(None),
                    Err(e) => Err(e),
                };

                let frame_dims = match cap_res {
                    Ok(Some((w, h))) => {
                        consecutive_cap_errors = 0;
                        cached_bgra.resize(raw_bgra.len(), 0);
                        cached_bgra.copy_from_slice(&raw_bgra);
                        cached_dims = (w, h);
                        Some((w, h))
                    }
                    Ok(None) => {
                        consecutive_cap_errors = 0;
                        // Static screen: 0 encoding & 0 traffic, unless PLI keyframe was explicitly requested!
                        if pending_key && cached_dims.0 > 0 && cached_dims.1 > 0 {
                            raw_bgra.resize(cached_bgra.len(), 0);
                            raw_bgra.copy_from_slice(&cached_bgra);
                            Some(cached_dims)
                        } else {
                            None
                        }
                    }
                    Err(e) => {
                        let msg = e.to_string();
                        tracing::debug!(error = %msg, "native capture tick failed");
                        *err_slot.lock() = Some(msg);
                        consecutive_cap_errors = consecutive_cap_errors.saturating_add(1);
                        if (!emitted_any && consecutive_cap_errors >= 5)
                            || consecutive_cap_errors >= 20
                        {
                            break;
                        }
                        std::thread::sleep(Duration::from_millis(120));
                        continue;
                    }
                };

                if let Some((src_w, src_h)) = frame_dims {
                    pending_key = false;
                    let (dst_w, dst_h) = compute_h264_dims(src_w, src_h, cur_max_w);
                    let enc_buf: &[u8] = if dst_w == src_w && dst_h == src_h {
                        &raw_bgra
                    } else {
                        scale_bgra_bilinear(&raw_bgra, src_w, src_h, dst_w, dst_h, &mut scaled_bgra);
                        &scaled_bgra
                    };
                    if use_jpeg {
                        let need = (dst_w as usize) * (dst_h as usize) * 4;
                        if enc_buf.len() >= need {
                            jpeg_rgb.clear();
                            jpeg_rgb.reserve((dst_w as usize) * (dst_h as usize) * 3);
                            for px in enc_buf[..need].chunks_exact(4) {
                                jpeg_rgb.push(px[2]); // R
                                jpeg_rgb.push(px[1]); // G
                                jpeg_rgb.push(px[0]); // B
                            }
                            jpeg_buf.clear();
                            let mut enc = image::codecs::jpeg::JpegEncoder::new_with_quality(
                                &mut jpeg_buf,
                                cur_q.clamp(35, 95),
                            );
                            if enc
                                .encode(&jpeg_rgb, dst_w, dst_h, image::ColorType::Rgb8)
                                .is_ok()
                            {
                                emitted_any = true;
                                if frame_tx
                                    .blocking_send((
                                        dst_w,
                                        dst_h,
                                        EncodedFrameKind::Jpeg,
                                        Bytes::copy_from_slice(&jpeg_buf),
                                    ))
                                    .is_err()
                                {
                                    break;
                                }
                            }
                        }
                    } else {
                        let ts_ms = started.elapsed().as_millis() as u32;
                        if let Ok(Some(frame)) = encoder.encode_bgra(enc_buf, dst_w, dst_h, ts_ms) {
                            emitted_any = true;
                            if frame_tx
                                .blocking_send((frame.width, frame.height, frame.kind, frame.payload))
                                .is_err()
                            {
                                break;
                            }
                        }
                    }
                }

                let sleep_dur = frame_interval.saturating_sub(tick_start.elapsed());
                if !sleep_dur.is_zero() {
                    std::thread::sleep(sleep_dur);
                }
            }
        })
        .ok()?;

    if !ready_rx.recv().unwrap_or(false) {
        return None;
    }

    Some(NativeCaptureStream {
        cmd_tx,
        frame_rx,
        last_error,
        #[cfg(target_os = "windows")]
        label: "Windows DXGI/GDI + OpenH264 SIMD",
        #[cfg(target_os = "linux")]
        label: "Linux X11-SHM/Wayland + OpenH264 SIMD",
    })
}

/// Cancellation-safe macOS `ScreenCaptureKit` + `VideoToolbox` H.264/HEVC GPU helper spawner.
/// Runs stdout 16-byte binary framing on a dedicated task feeding a bounded channel so `tokio::select!`
/// can handle live policy commands, PLI keyframes & telemetry ticks without ever desyncing headers.
#[cfg(target_os = "macos")]
#[allow(clippy::too_many_arguments)]
fn spawn_sck_capture(
    kind_arg: &str,
    id_arg: &str,
    init_w: u32,
    init_fps: u16,
    init_q: u8,
    codec_arg: &str,
    init_bitrate_kbps: u32,
) -> Option<(
    tokio::process::Child,
    tokio::process::ChildStdin,
    mpsc::Receiver<(u32, u32, EncodedFrameKind, Bytes)>,
    Arc<parking_lot::Mutex<Option<String>>>,
)> {
    let helper_bin = resolve_sck_helper()?;
    let mut child = tokio::process::Command::new(&helper_bin)
        .args([
            kind_arg,
            id_arg,
            &init_w.to_string(),
            &init_fps.to_string(),
            &init_q.to_string(),
            codec_arg,
            &init_bitrate_kbps.to_string(),
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .ok()?;
    let stdin = child.stdin.take()?;
    let mut stdout = child.stdout.take()?;
    let stderr = child.stderr.take()?;
    let (frame_tx, frame_rx) = mpsc::channel::<(u32, u32, EncodedFrameKind, Bytes)>(8);
    let last_error = Arc::new(parking_lot::Mutex::new(None::<String>));
    let last_err_c = last_error.clone();

    tokio::spawn(async move {
        let mut lines = BufReader::new(stderr).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            eprintln!("{trimmed}");
            if let Some(payload) = trimmed.strip_prefix("QLINK_CAPTURE_ERROR:") {
                *last_err_c.lock() = Some(payload.to_string());
            } else {
                let mut guard = last_err_c.lock();
                if guard.is_none() {
                    *guard = Some(trimmed.to_string());
                }
            }
        }
    });

    tokio::spawn(async move {
        let mut hdr = [0u8; 16];
        loop {
            if stdout.read_exact(&mut hdr).await.is_err() {
                break;
            }
            let w = u32::from_be_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]);
            let h = u32::from_be_bytes([hdr[4], hdr[5], hdr[6], hdr[7]]);
            let len = u32::from_be_bytes([hdr[8], hdr[9], hdr[10], hdr[11]]) as usize;
            let kind = EncodedFrameKind::from_byte(hdr[12]).unwrap_or(EncodedFrameKind::Jpeg);
            if len == 0 || len > 32 * 1024 * 1024 {
                break;
            }
            let mut buf = vec![0u8; len];
            if stdout.read_exact(&mut buf).await.is_err() {
                break;
            }
            if frame_tx.send((w, h, kind, Bytes::from(buf))).await.is_err() {
                break;
            }
        }
    });

    Some((child, stdin, frame_rx, last_error))
}

#[cfg(target_os = "macos")]
fn resolve_sck_helper() -> Option<PathBuf> {
    if let Ok(exe) = std::env::current_exe() {
        if let Some(dir) = exe.parent() {
            let sibling = dir.join("qlink-sck-capture");
            if sibling.exists() {
                return Some(sibling);
            }
            if let Some(parent) = dir.parent() {
                let p = parent.join("qlink-sck-capture");
                if p.exists() {
                    return Some(p);
                }
            }
        }
    }
    for rel in [
        "target/release/qlink-sck-capture",
        "target/debug/qlink-sck-capture",
    ] {
        let p = PathBuf::from(rel);
        if p.exists() {
            return Some(p);
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn abr_ignores_brief_spikes_and_prevents_ping_pong() {
        let mut abr = AdaptiveController::from_sessions(0, -1, 0, &[], false);
        let t0 = abr.last_adjust;

        // 1. Brief 1.5s congestion spike after 5s cooldown must NOT trigger a tier drop!
        let mut t = t0 + Duration::from_secs(6);
        for _ in 0..10 {
            assert!(
                abr.observe_at(t, Duration::from_millis(60), 180).is_none(),
                "brief <2.5s spike should not drop tier"
            );
            t += Duration::from_millis(150);
        }

        // 2. Sustained congestion over >= 2.5s DOES smoothly step down 1 tier.
        let mut dropped = false;
        for _ in 0..25 {
            if abr.observe_at(t, Duration::from_millis(80), 220).is_some() {
                dropped = true;
                break;
            }
            t += Duration::from_millis(200);
        }
        assert!(dropped, "sustained congestion must eventually step down");

        // 3. Immediately returning to great network for 10s must NOT ping-pong back up (backoff is >= 18s)!
        let after_drop = t;
        for step in 1..=20 {
            let now = after_drop + Duration::from_millis(step * 500);
            assert!(
                abr.observe_at(now, Duration::from_millis(2), 2).is_none(),
                "must stay steady during post-downgrade backoff window"
            );
        }

        // 4. After sustained >20s of rock-solid network, cleanly upgrades 1 tier.
        let mut upgraded = false;
        for step in 21..=60 {
            let now = after_drop + Duration::from_millis(step * 500);
            if abr.observe_at(now, Duration::from_millis(2), 2).is_some() {
                upgraded = true;
                break;
            }
        }
        assert!(upgraded, "sustained clean headroom should smoothly upgrade");
    }

    #[test]
    fn classify_capture_error_maps_tcc_display_and_generic() {
        let (code, msg, hint) =
            classify_capture_error("permission_denied: 用户拒绝了应用程序、窗口、显示器捕捉的TCC");
        assert_eq!(code, "permission_denied");
        assert!(msg.contains("TCC"));
        assert!(hint.contains("录屏"));

        let (code2, msg2, _) = classify_capture_error("no_display: No displays available");
        assert_eq!(code2, "no_display");
        assert!(msg2.contains("显示器"));

        let (code3, msg3, _) = classify_capture_error("unexpected compositor failure");
        assert_eq!(code3, "capture_failed");
        assert!(msg3.contains("unexpected compositor failure"));

        let (code4, msg4, hint4) =
            classify_capture_error("wayland_capture_failed: XWayland all black");
        assert_eq!(code4, "wayland_capture_failed");
        assert!(msg4.contains("Wayland"));
        assert!(hint4.contains("Xorg"));
    }
}
