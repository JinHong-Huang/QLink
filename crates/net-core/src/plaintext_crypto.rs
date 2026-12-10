//! Zero-encryption QUIC crypto provider (`PlaintextCrypto`) plugged into `quinn-proto`.
//!
//! Keeps 100% of QUIC's transport benefits:
//! - RFC 9221 Unreliable Datagrams (UDP Extension)
//! - Native multiplexed BiStreams & UniStreams (zero head-of-line blocking)
//! - BBR / Cubic congestion control, pacing, PMTU discovery, and connection migration
//! while eliminating ALL AEAD payload encryption and header-protection CPU overhead.

use std::any::Any;
use std::io::Cursor;
use std::sync::Arc;

use bytes::BytesMut;
use quinn::{ClientConfig, ServerConfig};
use quinn_proto::crypto::{
    self, CryptoError, ExportKeyingMaterialError, HeaderKey, KeyPair, Keys, PacketKey, Session,
    UnsupportedVersion,
};
use quinn_proto::transport_parameters::TransportParameters;
use quinn_proto::{ConnectError, ConnectionId, Side, TransportError, TransportErrorCode};

use crate::tls_crypto::build_transport_config;

const QUIC_V1: u32 = 1;

const KIND_CLIENT_HELLO: u8 = 0x01;
const KIND_SERVER_HELLO: u8 = 0x02;
const KIND_SERVER_FINISHED: u8 = 0x03;
const KIND_CLIENT_FINISHED: u8 = 0x04;

pub fn build_plaintext_server_config() -> ServerConfig {
    let mut cfg = ServerConfig::with_crypto(Arc::new(PlaintextServerConfig));
    cfg.transport_config(build_transport_config());
    cfg
}

pub fn build_plaintext_client_config() -> ClientConfig {
    let mut cfg = ClientConfig::new(Arc::new(PlaintextClientConfig));
    cfg.transport_config(build_transport_config());
    cfg
}

#[derive(Debug, Default)]
pub struct PlaintextClientConfig;

#[derive(Debug, Default)]
pub struct PlaintextServerConfig;

#[derive(Debug)]
struct NoOpPacketKey;

impl PacketKey for NoOpPacketKey {
    fn encrypt(&self, _packet: u64, _buf: &mut [u8], _header_len: usize) {}

    fn decrypt(
        &self,
        _packet: u64,
        _header: &[u8],
        _payload: &mut BytesMut,
    ) -> Result<(), CryptoError> {
        Ok(())
    }

    fn tag_len(&self) -> usize {
        0
    }

    fn confidentiality_limit(&self) -> u64 {
        u64::MAX
    }

    fn integrity_limit(&self) -> u64 {
        u64::MAX
    }
}

#[derive(Debug)]
struct NoOpHeaderKey;

impl HeaderKey for NoOpHeaderKey {
    fn decrypt(&self, _pn_offset: usize, _packet: &mut [u8]) {}

    fn encrypt(&self, _pn_offset: usize, _packet: &mut [u8]) {}

    fn sample_size(&self) -> usize {
        0
    }
}

fn noop_keys() -> Keys {
    Keys {
        header: KeyPair {
            local: Box::new(NoOpHeaderKey),
            remote: Box::new(NoOpHeaderKey),
        },
        packet: KeyPair {
            local: Box::new(NoOpPacketKey),
            remote: Box::new(NoOpPacketKey),
        },
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum HandshakePhase {
    // Client states
    ClientSendHello,
    ClientWaitServerHello,
    ClientUpgradeHandshake,
    ClientWaitServerFinished,
    ClientSendFinished,
    // Server states
    ServerWaitClientHello,
    ServerSendHello,
    ServerSendFinished,
    ServerWaitClientFinished,
    // Terminal
    Established,
}

#[derive(Debug)]
pub struct PlaintextHandshakeData {
    pub protocol: Vec<u8>,
}

struct PlaintextSession {
    side: Side,
    phase: HandshakePhase,
    local_tp: Vec<u8>,
    peer_params: Option<TransportParameters>,
    got_handshake_data: bool,
    rx_buf: Vec<u8>,
}

impl PlaintextSession {
    fn new(side: Side, params: &TransportParameters) -> Self {
        let mut local_tp = Vec::with_capacity(128);
        params.write(&mut local_tp);
        let phase = match side {
            Side::Client => HandshakePhase::ClientSendHello,
            Side::Server => HandshakePhase::ServerWaitClientHello,
        };
        Self {
            side,
            phase,
            local_tp,
            peer_params: None,
            got_handshake_data: false,
            rx_buf: Vec::new(),
        }
    }

    fn push_frame(out: &mut Vec<u8>, kind: u8, payload: &[u8]) {
        out.push(kind);
        out.extend_from_slice(&(payload.len() as u32).to_be_bytes());
        out.extend_from_slice(payload);
    }

    fn pop_frame(&mut self) -> Result<Option<(u8, Vec<u8>)>, TransportError> {
        if self.rx_buf.len() < 5 {
            return Ok(None);
        }
        let kind = self.rx_buf[0];
        let len = u32::from_be_bytes([
            self.rx_buf[1],
            self.rx_buf[2],
            self.rx_buf[3],
            self.rx_buf[4],
        ]) as usize;
        if len > 64 * 1024 {
            return Err(TransportError {
                code: TransportErrorCode::PROTOCOL_VIOLATION,
                frame: None,
                reason: "plaintext handshake frame too large".into(),
            });
        }
        if self.rx_buf.len() < 5 + len {
            return Ok(None);
        }
        let payload = self.rx_buf[5..5 + len].to_vec();
        self.rx_buf.drain(..5 + len);
        Ok(Some((kind, payload)))
    }
}

impl Session for PlaintextSession {
    fn initial_keys(&self, _dst_cid: &ConnectionId, _side: Side) -> Keys {
        noop_keys()
    }

    fn handshake_data(&self) -> Option<Box<dyn Any>> {
        if !self.got_handshake_data {
            return None;
        }
        Some(Box::new(PlaintextHandshakeData {
            protocol: qlink_proto::ALPN_QLINK.to_vec(),
        }))
    }

    fn peer_identity(&self) -> Option<Box<dyn Any>> {
        None
    }

    fn early_crypto(&self) -> Option<(Box<dyn HeaderKey>, Box<dyn PacketKey>)> {
        None
    }

    fn early_data_accepted(&self) -> Option<bool> {
        None
    }

    fn is_handshaking(&self) -> bool {
        self.phase != HandshakePhase::Established
    }

    fn read_handshake(&mut self, buf: &[u8]) -> Result<bool, TransportError> {
        self.rx_buf.extend_from_slice(buf);
        let mut newly_ready = false;

        while let Some((kind, payload)) = self.pop_frame()? {
            match (self.side, self.phase, kind) {
                (Side::Server, HandshakePhase::ServerWaitClientHello, KIND_CLIENT_HELLO) => {
                    let tp = TransportParameters::read(Side::Server, &mut Cursor::new(&payload))
                        .map_err(TransportError::from)?;
                    self.peer_params = Some(tp);
                    self.phase = HandshakePhase::ServerSendHello;
                    if !self.got_handshake_data {
                        self.got_handshake_data = true;
                        newly_ready = true;
                    }
                }
                (Side::Client, HandshakePhase::ClientWaitServerHello, KIND_SERVER_HELLO) => {
                    let tp = TransportParameters::read(Side::Client, &mut Cursor::new(&payload))
                        .map_err(TransportError::from)?;
                    self.peer_params = Some(tp);
                    self.phase = HandshakePhase::ClientUpgradeHandshake;
                    if !self.got_handshake_data {
                        self.got_handshake_data = true;
                        newly_ready = true;
                    }
                }
                (Side::Client, HandshakePhase::ClientWaitServerFinished, KIND_SERVER_FINISHED) => {
                    self.phase = HandshakePhase::ClientSendFinished;
                }
                (Side::Server, HandshakePhase::ServerWaitClientFinished, KIND_CLIENT_FINISHED) => {
                    self.phase = HandshakePhase::Established;
                }
                _ => {
                    return Err(TransportError {
                        code: TransportErrorCode::PROTOCOL_VIOLATION,
                        frame: None,
                        reason: "unexpected plaintext handshake message".into(),
                    });
                }
            }
        }

        Ok(newly_ready)
    }

    fn transport_parameters(&self) -> Result<Option<TransportParameters>, TransportError> {
        Ok(self.peer_params)
    }

    fn write_handshake(&mut self, buf: &mut Vec<u8>) -> Option<Keys> {
        match self.phase {
            HandshakePhase::ClientSendHello => {
                Self::push_frame(buf, KIND_CLIENT_HELLO, &self.local_tp);
                self.phase = HandshakePhase::ClientWaitServerHello;
                None
            }
            HandshakePhase::ClientUpgradeHandshake => {
                self.phase = HandshakePhase::ClientWaitServerFinished;
                Some(noop_keys())
            }
            HandshakePhase::ClientSendFinished => {
                Self::push_frame(buf, KIND_CLIENT_FINISHED, &[]);
                self.phase = HandshakePhase::Established;
                Some(noop_keys())
            }
            HandshakePhase::ServerSendHello => {
                Self::push_frame(buf, KIND_SERVER_HELLO, &self.local_tp);
                self.phase = HandshakePhase::ServerSendFinished;
                Some(noop_keys())
            }
            HandshakePhase::ServerSendFinished => {
                Self::push_frame(buf, KIND_SERVER_FINISHED, &[]);
                self.phase = HandshakePhase::ServerWaitClientFinished;
                Some(noop_keys())
            }
            _ => None,
        }
    }

    fn next_1rtt_keys(&mut self) -> Option<KeyPair<Box<dyn PacketKey>>> {
        Some(KeyPair {
            local: Box::new(NoOpPacketKey),
            remote: Box::new(NoOpPacketKey),
        })
    }

    fn is_valid_retry(&self, _orig_dst_cid: &ConnectionId, _header: &[u8], _payload: &[u8]) -> bool {
        true
    }

    fn export_keying_material(
        &self,
        output: &mut [u8],
        _label: &[u8],
        _context: &[u8],
    ) -> Result<(), ExportKeyingMaterialError> {
        output.fill(0);
        Ok(())
    }
}

impl crypto::ClientConfig for PlaintextClientConfig {
    fn start_session(
        self: Arc<Self>,
        version: u32,
        _server_name: &str,
        params: &TransportParameters,
    ) -> Result<Box<dyn Session>, ConnectError> {
        if version != QUIC_V1 {
            return Err(ConnectError::UnsupportedVersion);
        }
        Ok(Box::new(PlaintextSession::new(Side::Client, params)))
    }
}

impl crypto::ServerConfig for PlaintextServerConfig {
    fn initial_keys(
        &self,
        version: u32,
        _dst_cid: &ConnectionId,
    ) -> Result<Keys, UnsupportedVersion> {
        if version != QUIC_V1 {
            return Err(UnsupportedVersion);
        }
        Ok(noop_keys())
    }

    fn retry_tag(&self, _version: u32, _orig_dst_cid: &ConnectionId, _packet: &[u8]) -> [u8; 16] {
        [0u8; 16]
    }

    fn start_session(
        self: Arc<Self>,
        _version: u32,
        params: &TransportParameters,
    ) -> Box<dyn Session> {
        Box::new(PlaintextSession::new(Side::Server, params))
    }
}
