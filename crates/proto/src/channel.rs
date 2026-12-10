use serde::{Deserialize, Serialize};

/// Transport encryption selection.
/// Both modes run on QUIC (`quinn`): encrypted uses TLS 1.3 (`rustls` + `ring`),
/// plaintext uses `PlaintextCrypto` (zero AEAD/header-protection CPU cost) while
/// retaining QUIC streams, RFC 9221 datagrams, BBR/Cubic CC, and migration.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum TransportMode {
    /// Prefer Encrypted QUIC; allow fallback/selection per policy.
    #[default]
    QuicEncrypted,
    /// Unencrypted QUIC (`PlaintextCrypto`) for zero crypto CPU overhead on trusted LAN/weak CPUs.
    QuicPlaintext,
}

impl TransportMode {
    pub fn is_encrypted(self) -> bool {
        matches!(self, Self::QuicEncrypted)
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::QuicEncrypted => "QUIC-TLS",
            Self::QuicPlaintext => "QUIC-Plain",
        }
    }
}

/// Physical network path selected by the smart connector.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LinkKind {
    /// Direct LAN / IP connection without hole punching.
    LanDirect,
    /// Cross-NAT direct UDP hole-punched P2P path.
    P2pPunch,
    /// Relayed through user-configured public Rendezvous server.
    Relay,
}

impl LinkKind {
    pub fn label(self) -> &'static str {
        match self {
            Self::LanDirect => "LAN直连",
            Self::P2pPunch => "P2P打洞",
            Self::Relay => "公网中继",
        }
    }
}

/// First byte on every QUIC bidirectional/unidirectional stream identifying its service & QoS tier.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[repr(u8)]
pub enum ChannelKind {
    /// Control signaling, auth handshake, heartbeat, classroom management (P1).
    Control = 0x01,
    /// Reliable keyboard/mouse-button/clipboard input events (P0 highest priority).
    InputReliable = 0x02,
    /// Interactive PTY terminal / SSH stream (P1 low latency).
    Terminal = 0x03,
    /// Generic TCP port forwarding / SSH ProxyCommand tunnel (P2).
    Tunnel = 0x04,
    /// Resumable BLAKE3 + Zstd file transfer stream (P3 background, yields to P0/P1).
    File = 0x05,
    /// MoQ-lite per-frame unidirectional video stream (P1 WAN high-loss fallback).
    MediaUniStream = 0x06,
    /// Diagnostics ping/echo/benchmark stream.
    Benchmark = 0x07,
}

impl ChannelKind {
    pub fn from_byte(b: u8) -> Option<Self> {
        match b {
            0x01 => Some(Self::Control),
            0x02 => Some(Self::InputReliable),
            0x03 => Some(Self::Terminal),
            0x04 => Some(Self::Tunnel),
            0x05 => Some(Self::File),
            0x06 => Some(Self::MediaUniStream),
            0x07 => Some(Self::Benchmark),
            _ => None,
        }
    }

    /// Quinn stream send priority (higher value = higher priority).
    pub fn quic_priority(self) -> i32 {
        match self {
            Self::InputReliable => 100,
            Self::Control => 80,
            Self::Terminal => 70,
            Self::MediaUniStream => 60,
            Self::Tunnel => 40,
            Self::Benchmark => 20,
            Self::File => -10,
        }
    }
}

/// First byte of every QUIC RFC 9221 Unreliable Datagram.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u8)]
pub enum DatagramKind {
    /// High-frequency relative/absolute mouse movement (latest wins).
    MouseMove = 0x01,
    /// Fragmented video/screen frame chunk (with optional XOR FEC parity).
    MediaChunk = 0x02,
    /// 20ms Opus audio frame (fits in a single datagram).
    AudioOpus = 0x03,
    /// Low-overhead RTT probe.
    Ping = 0x04,
    /// RTT probe reply.
    Pong = 0x05,
}

impl DatagramKind {
    pub fn from_byte(b: u8) -> Option<Self> {
        match b {
            0x01 => Some(Self::MouseMove),
            0x02 => Some(Self::MediaChunk),
            0x03 => Some(Self::AudioOpus),
            0x04 => Some(Self::Ping),
            0x05 => Some(Self::Pong),
            _ => None,
        }
    }
}

/// Stream tags for video/screen frames.
pub const STREAM_BROADCAST: u8 = 0x01;
pub const STREAM_MONITOR: u8 = 0x02;
pub const STREAM_DEMO: u8 = 0x03;
pub const STREAM_DESKTOP: u8 = 0x04;

/// Fine-grained session permissions negotiated during handshake.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct Permissions {
    pub desktop_view: bool,
    pub desktop_input: bool,
    pub clipboard: bool,
    pub file_transfer: bool,
    pub terminal: bool,
    pub tunnel: bool,
    pub classroom: bool,
}

impl Default for Permissions {
    fn default() -> Self {
        Self {
            desktop_view: true,
            desktop_input: true,
            clipboard: true,
            file_transfer: true,
            terminal: true,
            tunnel: true,
            classroom: true,
        }
    }
}

impl Permissions {
    pub fn view_only() -> Self {
        Self {
            desktop_view: true,
            desktop_input: false,
            clipboard: false,
            file_transfer: false,
            terminal: false,
            tunnel: false,
            classroom: true,
        }
    }

    pub fn intersect(self, other: Self) -> Self {
        Self {
            desktop_view: self.desktop_view && other.desktop_view,
            desktop_input: self.desktop_input && other.desktop_input,
            clipboard: self.clipboard && other.clipboard,
            file_transfer: self.file_transfer && other.file_transfer,
            terminal: self.terminal && other.terminal,
            tunnel: self.tunnel && other.tunnel,
            classroom: self.classroom && other.classroom,
        }
    }
}
