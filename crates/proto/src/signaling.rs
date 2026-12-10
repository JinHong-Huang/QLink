//! Signaling, LAN Discovery, NAT Hole-Punching, Relay, and Session Auth wire messages.

use std::net::SocketAddr;

use serde::{Deserialize, Serialize};

use crate::channel::{Permissions, TransportMode};
use crate::{DEMUX_P2P_SIGNAL, ProtoError};

/// UDP LAN broadcast auto-discovery probe.
pub const LAN_DISCOVER_MAGIC: &[u8] = b"QLINK_DISCOVER_V1";

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LanAnnounce {
    pub device_id: String,
    pub name: String,
    pub udp_port: u16,
    pub cert_fingerprint: String,
    pub supports_plaintext: bool,
    pub version: String,
    #[serde(default)]
    pub host_ip: String,
    #[serde(default)]
    pub os: String,
    #[serde(default)]
    pub arch: String,
}

/// All P2P / Rendezvous UDP signaling messages carried with first byte `DEMUX_P2P_SIGNAL` (0x12).
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum SignalMsg {
    /// Agent/client registers itself with the user's self-hosted Rendezvous server.
    Register {
        device_id: String,
        name: String,
        #[serde(default)]
        server_key: String,
        cert_fingerprint: String,
        lan_addrs: Vec<SocketAddr>,
        supports_plaintext: bool,
    },
    RegisterAck {
        ok: bool,
        #[serde(default)]
        observed_addr: Option<SocketAddr>,
        #[serde(default)]
        error: Option<String>,
    },
    /// Client looks up a peer by `device_id` OR by `lan_ip` (for IP-first -> cross-NAT fallback).
    Lookup {
        req_id: u64,
        from_device_id: String,
        #[serde(default)]
        server_key: String,
        #[serde(default)]
        target_device_id: Option<String>,
        #[serde(default)]
        target_lan_ip: Option<String>,
        from_lan_addrs: Vec<SocketAddr>,
        from_cert_fingerprint: String,
        mode: TransportMode,
    },
    LookupResp {
        req_id: u64,
        ok: bool,
        #[serde(default)]
        target_device_id: Option<String>,
        #[serde(default)]
        target_name: Option<String>,
        #[serde(default)]
        target_cert_fingerprint: Option<String>,
        #[serde(default)]
        target_lan_addrs: Vec<SocketAddr>,
        #[serde(default)]
        target_public_addr: Option<SocketAddr>,
        #[serde(default)]
        supports_plaintext: bool,
        #[serde(default)]
        punch_nonce: u64,
        #[serde(default)]
        error: Option<String>,
    },
    /// Rendezvous pushes this to the target agent so BOTH sides punch simultaneously!
    PunchTrigger {
        punch_nonce: u64,
        peer_device_id: String,
        peer_lan_addrs: Vec<SocketAddr>,
        peer_public_addr: SocketAddr,
        mode: TransportMode,
    },
    /// Direct UDP hole-punching probe between peers (both LAN-first and cross-NAT).
    PunchPing {
        punch_nonce: u64,
        from_device_id: String,
        is_lan: bool,
    },
    PunchPong {
        punch_nonce: u64,
        from_device_id: String,
        is_lan: bool,
        cert_fingerprint: String,
        supports_plaintext: bool,
    },
    /// Fallback when direct + NAT hole punch fails (symmetric + symmetric NAT).
    RelayRequest {
        req_id: u64,
        #[serde(default)]
        server_key: String,
        from_device_id: String,
        target_device_id: String,
    },
    RelayReady {
        req_id: u64,
        ok: bool,
        #[serde(default)]
        token_hex: String,
        #[serde(default)]
        error: Option<String>,
    },
    /// Pushed by Rendezvous to target agent so agent joins the blind UDP relay slot.
    RelayInvite {
        token_hex: String,
        peer_device_id: String,
    },
    /// Sent by peer to Rendezvous to bind its UDP address to a relay slot.
    RelayBind {
        token_hex: String,
        device_id: String,
    },
    RelayBindAck {
        token_hex: String,
        ok: bool,
    },
}

impl SignalMsg {
    pub fn encode(&self) -> Result<Vec<u8>, ProtoError> {
        let mut out = Vec::with_capacity(128);
        out.push(DEMUX_P2P_SIGNAL);
        serde_json::to_writer(&mut out, self)?;
        Ok(out)
    }

    pub fn decode(packet: &[u8]) -> Result<Self, ProtoError> {
        if packet.len() < 2 || packet[0] != DEMUX_P2P_SIGNAL {
            return Err(ProtoError::InvalidHeader);
        }
        Ok(serde_json::from_slice(&packet[1..])?)
    }
}

/// Exact hex length of a full 256-bit SHA-256 certificate fingerprint (zero truncation allowed).
pub const CERT_FINGERPRINT_HEX_LEN: usize = 64;

/// Minimum required character length for the access secret (password) component of a connection PIN.
pub const MIN_ACCESS_SECRET_LEN: usize = 14;

/// Automatic rotation cadence for the host agent's access secret.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum PinRotationPolicy {
    /// Rotate to a fresh cryptographically random 16-char secret every 1 hour (with 60s rollover grace).
    #[default]
    Hourly,
    /// Rotate to a fresh cryptographically random 16-char secret every 30 days (with 60s rollover grace).
    Monthly,
    /// Keep the access secret fixed until manually refreshed or changed (supports custom >=14-char secrets).
    Permanent,
}

impl PinRotationPolicy {
    pub fn label(self) -> &'static str {
        match self {
            Self::Hourly => "每1小时自动变",
            Self::Monthly => "每1个月自动变",
            Self::Permanent => "永久不变",
        }
    }

    pub fn slug(self) -> &'static str {
        match self {
            Self::Hourly => "hourly",
            Self::Monthly => "monthly",
            Self::Permanent => "permanent",
        }
    }

    pub fn ttl_secs(self) -> Option<u64> {
        match self {
            Self::Hourly => Some(3600),
            Self::Monthly => Some(30 * 86_400),
            Self::Permanent => None,
        }
    }

    pub fn parse(s: &str) -> Option<Self> {
        match s.trim().to_ascii_lowercase().as_str() {
            "hourly" | "hour" | "1h" => Some(Self::Hourly),
            "monthly" | "month" | "30d" | "1m" => Some(Self::Monthly),
            "permanent" | "fixed" | "static" | "never" => Some(Self::Permanent),
            _ => None,
        }
    }
}

/// Step 1 of zero-plaintext mutual certificate + HMAC challenge-response authentication
/// (sent by Client over `ChannelKind::Control` right after QUIC connects).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AuthHello {
    pub client_device_id: String,
    pub client_name: String,
    /// Client's Ed25519 X.509 certificate in DER hex (cross-checked against TLS mTLS peer cert).
    pub client_cert_der_hex: String,
    /// 32-byte random per-session client nonce (64 hex chars).
    pub client_nonce_hex: String,
    pub requested: Permissions,
    pub transport_mode: TransportMode,
}

/// Step 2 sent by Agent: proves possession of server certificate private key via Ed25519 signature
/// and issues a fresh 32-byte one-time challenge nonce for the client's HMAC password proof.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AuthChallenge {
    pub agent_device_id: String,
    pub agent_name: String,
    /// Server's Ed25519 X.509 certificate in DER hex (must match full 256-bit pinned SHA-256).
    pub server_cert_der_hex: String,
    /// 32-byte random per-session server nonce (64 hex chars).
    pub server_nonce_hex: String,
    /// Ed25519 signature by server's private key over
    /// `b"qlink-auth-v2-srv" || client_nonce || server_nonce || client_cert_sha256`.
    pub server_sig_hex: String,
}

/// Step 3 sent by Client: proves possession of client certificate private key AND knowledge of the
/// current access secret without ever transmitting the secret or any static hash over the wire.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AuthProof {
    /// Ed25519 signature by client's private key over
    /// `b"qlink-auth-v2-cli" || server_nonce || client_nonce || server_cert_sha256`.
    pub client_sig_hex: String,
    /// `HMAC-SHA256(access_secret, b"qlink-auth-v2-hmac" || server_cert_sha256 || client_cert_sha256 || server_nonce || client_nonce)`.
    pub hmac_proof_hex: String,
}

/// Step 4 sent by Agent: final authentication decision.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SessionAuthResp {
    pub ok: bool,
    pub agent_device_id: String,
    pub agent_name: String,
    #[serde(default)]
    pub agent_os: String,
    #[serde(default)]
    pub agent_arch: String,
    pub cert_fingerprint: String,
    pub granted: Permissions,
    #[serde(default)]
    pub error: Option<String>,
}

/// Student-side display mode chosen by the presenter when starting a screen presentation.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum PresentDisplayMode {
    /// Resizable, movable always-on-top window so students can follow along alongside their own apps.
    #[default]
    Windowed,
    /// Fullscreen locked kiosk overlay (classroom broadcast style).
    FullscreenLocked,
}

impl PresentDisplayMode {
    pub fn label(self) -> &'static str {
        match self {
            Self::Windowed => "窗口模式",
            Self::FullscreenLocked => "全屏强制模式",
        }
    }
}

/// Control-channel JSON envelope after auth completes.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ControlMsg {
    Heartbeat { ts_ms: u64 },
    HeartbeatAck { ts_ms: u64 },
    /// Push text to peer's clipboard (bidirectional, with BLAKE3 loop-suppression on both ends).
    ClipboardSync {
        text: String,
        #[serde(default)]
        seq: u64,
    },
    /// Request peer's current clipboard content (peer replies with `ClipboardSync`).
    ClipboardGet,
    /// Explicit acknowledgement when a clipboard push is applied or denied.
    ClipboardAck {
        ok: bool,
        #[serde(default)]
        seq: u64,
        #[serde(default)]
        error: Option<String>,
    },
    ClassroomNotice { level: String, message: String },
    /// Teacher/presenter instructs student agent to open presentation viewer window.
    PresentStart {
        session_id: String,
        presenter_name: String,
        display_mode: PresentDisplayMode,
        width: u32,
        height: u32,
        fps: u8,
        codec: String,
        #[serde(default)]
        multicast_addr: Option<String>,
    },
    /// Teacher/presenter stops presentation; student agent closes/idles viewer window.
    PresentStop {
        session_id: String,
    },
    /// Student agent acknowledges presentation start & reports multicast/viewer status.
    PresentAck {
        session_id: String,
        ok: bool,
        joined_multicast: bool,
        #[serde(default)]
        viewer_url: Option<String>,
        #[serde(default)]
        error: Option<String>,
    },
    /// Student raises or lowers hand from the presentation viewer HUD.
    HandRaise {
        raised: bool,
    },
    /// Periodic & on-change live telemetry pushed from video sender to viewer(s).
    PresentStats {
        session_id: String,
        rtt_ms: u32,
        actual_fps: f32,
        target_fps: u16,
        width: u32,
        height: u32,
        quality: u8,
        last_frame_kb: u32,
        strategy_label: String,
        auto_fps: bool,
        auto_clarity: bool,
        #[serde(default)]
        auto_quality: bool,
        #[serde(default)]
        policy_fps: u16,
        #[serde(default = "default_auto_width")]
        policy_width: i32,
        #[serde(default)]
        policy_quality: u8,
        #[serde(default)]
        transport_label: String,
        #[serde(default)]
        bytes_per_sec: u64,
        #[serde(default)]
        total_bytes: u64,
    },
    /// Live strategy / FPS / clarity / quality adjustment sent from viewer/controller to sender.
    PresentPolicyUpdate {
        session_id: String,
        /// `Some(0)` = Auto FPS, `Some(1..=1000)` = manual FPS, `None` = unchanged
        #[serde(default)]
        fps: Option<u16>,
        /// `Some(-1)` = Auto Clarity, `Some(0)` = Native Original unscaled, `Some(>0)` = manual width
        #[serde(default)]
        max_width: Option<i32>,
        /// `Some(0)` = Auto Quality, `Some(30..=100)` = manual JPEG quality
        #[serde(default)]
        quality: Option<u8>,
        /// Optional quick preset: `"auto"`, `"original"`, `"high_fps"`, `"balanced"`, `"eco"`
        #[serde(default)]
        preset: Option<String>,
        /// Optional codec override: `"hevc"`, `"h264"`, or `"jpeg"` (used for automatic browser fallback)
        #[serde(default)]
        codec: Option<String>,
    },
    /// Controller requests remote desktop video stream from agent (interactive control window).
    RemoteDesktopStart {
        session_id: String,
        #[serde(default = "default_screen_source")]
        source: String,
        /// `0` = Auto FPS
        #[serde(default)]
        fps: u16,
        /// `0` = Auto Quality
        #[serde(default)]
        quality: u8,
        /// `-1` = Auto Clarity, `0` = Native Original
        #[serde(default = "default_auto_width")]
        max_width: i32,
    },
    /// Controller stops remote desktop stream on agent.
    RemoteDesktopStop {
        session_id: String,
    },
    /// Picture Loss Indication (PLI): viewer requests an immediate H.264/HEVC IDR keyframe.
    RequestKeyframe {
        session_id: String,
    },
    /// Non-fatal / recoverable host capture status or error (e.g. macOS Screen Recording TCC denied).
    /// Keeps the session alive so the controller shows the exact reason & recovers once granted.
    RemoteDesktopStatus {
        session_id: String,
        /// `"ok"`, `"permission_denied"`, `"no_display"`, or `"capture_failed"`.
        code: String,
        message: String,
        #[serde(default)]
        hint: String,
    },
    Error { message: String },
}

fn default_auto_width() -> i32 {
    -1
}

fn default_screen_source() -> String {
    "screen:0".to_string()
}

/// One-click shareable configuration for a user's self-hosted Rendezvous server.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SelfHostedConfig {
    pub rendezvous: String,
    #[serde(default)]
    pub server_key: String,
    #[serde(default)]
    pub default_mode: TransportMode,
    #[serde(default = "default_true")]
    pub allow_relay: bool,
}

fn default_true() -> bool {
    true
}

impl SelfHostedConfig {
    pub fn to_share_code(&self) -> Result<String, ProtoError> {
        let json = serde_json::to_vec(self)?;
        Ok(format!("qlink://{}", hex::encode(json)))
    }

    pub fn from_share_code(code: &str) -> Result<Self, ProtoError> {
        let trimmed = code.trim();
        let hex_part = trimmed
            .strip_prefix("qlink://")
            .ok_or(ProtoError::InvalidHeader)?;
        let bytes = hex::decode(hex_part).map_err(|_| ProtoError::InvalidHeader)?;
        Ok(serde_json::from_slice(&bytes)?)
    }
}
