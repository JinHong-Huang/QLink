pub mod channel;
pub mod framepkt;
pub mod signaling;
pub mod stun;

pub const PROTOCOL_VERSION: &str = "0.1.0";
pub const ALPN_QLINK: &[u8] = b"qlink/1";

/// Single-UDP-socket first-byte demultiplexing tags (non-colliding with STUN 0x00..0x03
/// and QUIC with fixed bit=1: 0x40..0x7F, 0xC0..0xFF).
pub const DEMUX_PLAINTEXT_QUIC: u8 = 0x10;
pub const DEMUX_RAW_MEDIA: u8 = 0x11;
pub const DEMUX_P2P_SIGNAL: u8 = 0x12;
pub const DEMUX_RELAY_DATA: u8 = 0x13;

/// Default ports for self-hosted deployment.
pub const DEFAULT_AGENT_UDP_PORT: u16 = 21116;
pub const DEFAULT_RENDEZVOUS_UDP_PORT: u16 = 21115;
pub const DEFAULT_LAN_DISCOVER_PORT: u16 = 21117;
pub const DEFAULT_MCAST_GROUP: &str = "239.255.42.99";
pub const DEFAULT_MCAST_PORT: u16 = 45454;

#[derive(Debug, thiserror::Error)]
pub enum ProtoError {
    #[error("packet too short")]
    TooShort,
    #[error("invalid magic or header")]
    InvalidHeader,
    #[error("frame too large to fragment")]
    FrameTooLarge,
    #[error("serialization error: {0}")]
    Serde(#[from] serde_json::Error),
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
}
