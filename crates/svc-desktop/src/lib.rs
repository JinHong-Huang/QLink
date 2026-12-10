//! Remote Desktop Control & Screen Presentation engine (`MediaPipeline`, capture, presenter, viewer).
//!
//! Designed with Cargo feature flags:
//! - `--features hw-media`: DXGI / ScreenCaptureKit / PipeWire + H.264/HEVC/AV1 HW codecs + Opus
//! - `--features lite-media` (default): zero C heavy dependencies for LoongArch64 / headless / CI

pub mod capture;
pub mod clipboard;
pub mod encoder;
pub mod input;
#[cfg(target_os = "linux")]
pub mod platform_linux;
#[cfg(target_os = "windows")]
pub mod platform_win;
pub mod present;
pub mod viewer;

pub use capture::{CaptureSourceInfo, CaptureSourceSpec, capture_sources_jpeg, list_available_sources};
pub use clipboard::{ClipboardTracker, MAX_CLIPBOARD_BYTES, read_os_clipboard, write_os_clipboard};
#[cfg(feature = "h264-sw")]
pub use encoder::OpenH264Encoder;
pub use encoder::{
    DecodedWireFrame, EncodedFrameKind, VideoEncoder, compute_h264_dims, pack_qh26_frame,
    scale_bgra_bilinear, target_h264_bitrate_kbps, unpack_media_payload,
};
pub use input::{active_desktop_dims, inject_input_event, set_active_desktop_dims};
pub use present::{
    AdaptiveController, LivePolicyUpdate, LiveTelemetry, PresentConfig, PresentSummary,
    PresentTarget, run_presentation, run_presentation_live, run_remote_desktop_host,
};
pub use viewer::{LocalViewerServer, ViewerStatus, launch_viewer_window};

use anyhow::Result;
use bytes::Bytes;
use qlink_net::{QlinkSession, read_len_prefixed, write_len_prefixed};
use qlink_proto::channel::{ChannelKind, DatagramKind, STREAM_DESKTOP};
use quinn::{RecvStream, SendStream};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FrameCodec {
    H264,
    Hevc,
    Av1,
    Jpeg,
    SyntheticRgba,
}

#[derive(Debug, Clone)]
pub struct CapturedFrame {
    pub width: u32,
    pub height: u32,
    pub codec: FrameCodec,
    pub keyframe: bool,
    pub timestamp_us: u64,
    pub payload: Bytes,
}

/// Pluggable screen capture + encoder trait so hardware pipelines (DXGI/ScreenCaptureKit/PipeWire)
/// and pure-Rust lite pipelines share the exact same QUIC RFC 9221 transport path.
pub trait MediaPipeline: Send + Sync {
    fn name(&self) -> &'static str;
    fn codec(&self) -> FrameCodec;
    fn capture_encoded(&mut self) -> Result<CapturedFrame>;
}

/// P0 input events:
/// - `MouseMove` goes over QUIC RFC 9221 Unreliable Datagram (drop old, latest wins).
/// - `Key` / `MouseButton` / `MouseWheel` go over reliable P0 `ChannelKind::InputReliable`
///   so key-up events can NEVER be dropped (eliminating stuck keys!).
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum InputEvent {
    MouseMove { x: i32, y: i32, relative: bool },
    MouseButton { button: u8, pressed: bool },
    MouseWheel { dx: i16, dy: i16 },
    Key { scancode: u32, pressed: bool },
    Text { text: String },
    ReleaseAllKeys,
}

/// Compact 10-byte wire encoding for high-frequency mouse moves over RFC 9221 Datagrams.
pub fn encode_mouse_move_datagram(x: i32, y: i32, relative: bool) -> [u8; 9] {
    let mut b = [0u8; 9];
    b[0..4].copy_from_slice(&x.to_be_bytes());
    b[4..8].copy_from_slice(&y.to_be_bytes());
    b[8] = u8::from(relative);
    b
}

pub fn decode_mouse_move_datagram(b: &[u8]) -> Option<(i32, i32, bool)> {
    if b.len() < 9 {
        return None;
    }
    let x = i32::from_be_bytes([b[0], b[1], b[2], b[3]]);
    let y = i32::from_be_bytes([b[4], b[5], b[6], b[7]]);
    Some((x, y, b[8] != 0))
}

/// Zero-dependency test pipeline for verifying RFC 9221 Datagram streaming + FEC end-to-end.
pub struct SyntheticPipeline {
    width: u32,
    height: u32,
    frame_size: usize,
    seq: u64,
}

impl SyntheticPipeline {
    pub fn new(width: u32, height: u32, frame_size: usize) -> Self {
        Self {
            width,
            height,
            frame_size: frame_size.max(256),
            seq: 0,
        }
    }
}

impl MediaPipeline for SyntheticPipeline {
    fn name(&self) -> &'static str {
        "synthetic-lite"
    }

    fn codec(&self) -> FrameCodec {
        FrameCodec::SyntheticRgba
    }

    fn capture_encoded(&mut self) -> Result<CapturedFrame> {
        self.seq += 1;
        let mut buf = vec![0u8; self.frame_size];
        let seed = (self.seq & 0xff) as u8;
        for (i, byte) in buf.iter_mut().enumerate() {
            *byte = seed.wrapping_add((i % 251) as u8);
        }
        Ok(CapturedFrame {
            width: self.width,
            height: self.height,
            codec: FrameCodec::SyntheticRgba,
            keyframe: true,
            timestamp_us: self.seq * 16_666,
            payload: Bytes::from(buf),
        })
    }
}

/// Stream a captured frame over QUIC RFC 9221 Unreliable Datagrams with XOR FEC.
pub fn send_desktop_frame(
    session: &QlinkSession,
    frame_id: u32,
    source_id: &str,
    frame: &CapturedFrame,
    fec_group_size: u8,
) -> Result<usize> {
    session.send_media_frame_datagrams(
        frame_id,
        STREAM_DESKTOP,
        source_id,
        &frame.payload,
        fec_group_size,
    )
}

/// Send P0 unreliable mouse move over RFC 9221 Datagram.
pub fn send_mouse_move(session: &QlinkSession, x: i32, y: i32, relative: bool) -> Result<()> {
    let encoded = encode_mouse_move_datagram(x, y, relative);
    session.send_datagram_typed(DatagramKind::MouseMove, &encoded)
}

/// Agent-side handler for P0 reliable input stream (`ChannelKind::InputReliable`).
pub async fn handle_input_channel(
    mut send: SendStream,
    mut recv: RecvStream,
    mut on_event: impl FnMut(InputEvent),
) -> Result<()> {
    loop {
        let raw = match read_len_prefixed(&mut recv, 64 * 1024).await {
            Ok(b) => b,
            Err(_) => break,
        };
        if let Ok(ev) = serde_json::from_slice::<InputEvent>(&raw) {
            on_event(ev);
        }
    }
    on_event(InputEvent::ReleaseAllKeys);
    let _ = send.finish();
    Ok(())
}

/// Client-side helper to send a reliable P0 input event (e.g. keydown/keyup).
pub async fn send_reliable_input(send: &mut SendStream, ev: &InputEvent) -> Result<()> {
    let raw = serde_json::to_vec(ev)?;
    write_len_prefixed(send, &raw).await
}

/// Client-side helper to open the P0 reliable input channel.
pub async fn open_input_channel(session: &QlinkSession) -> Result<(SendStream, RecvStream)> {
    session.open_channel(ChannelKind::InputReliable).await
}
