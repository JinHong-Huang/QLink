//! Unified high-level `QlinkSession` wrapping `quinn::Connection`.
//!
//! Works identically for BOTH `TransportMode::QuicEncrypted` (TLS 1.3) and
//! `TransportMode::QuicPlaintext` (zero-encryption `PlaintextCrypto`), exposing:
//! - Authenticated session metadata & permissions
//! - QoS-prioritized typed QUIC streams (`ChannelKind`)
//! - RFC 9221 Unreliable Datagrams (`DatagramKind`)
//! - Unified chunked + XOR FEC media frame transport over RFC 9221 Datagrams

use std::net::SocketAddr;
use std::sync::Arc;
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::Duration;

use anyhow::{Context, Result, anyhow, bail};
use bytes::{BufMut, Bytes, BytesMut};
use qlink_proto::channel::{ChannelKind, DatagramKind, LinkKind, Permissions, TransportMode};
use qlink_proto::framepkt::packetize_frame;
use qlink_proto::signaling::{AuthChallenge, AuthHello, AuthProof, SessionAuthResp};
use quinn::{Connection, RecvStream, SendStream};
use rand::RngCore;
use rustls_pki_types::CertificateDer;

use crate::identity::{
    AccessSecretManager, NodeIdentity, cert_sha256_hex, compute_auth_hmac, validate_access_secret,
    validate_cert_fingerprint_256, verify_cert_ed25519_signature,
};

const MAX_AUTH_MSG: usize = 64 * 1024;

/// Sentinel length inside a `MediaUniStream` 10-byte header indicating a **MoQ GOP Stream**
/// carrying strictly-ordered `[frame_id:4][len:4][payload]` frames until FIN (zero per-frame
/// stream overhead & guaranteed P-frame ordering within each GOP!).
pub const MEDIA_GOP_STREAM_SENTINEL: u32 = u32::MAX;

/// Sender-side helper maintaining one ordered QUIC UniStream per H.264/HEVC GOP.
/// Opening a fresh UniStream on every Keyframe eliminates inter-GOP head-of-line blocking!
pub struct MediaGopSender {
    stream_tag: u8,
    gop_id: u32,
    active_stream: Option<SendStream>,
}

impl MediaGopSender {
    pub fn new(stream_tag: u8) -> Self {
        Self {
            stream_tag,
            gop_id: 0,
            active_stream: None,
        }
    }

    pub async fn send_frame(
        &mut self,
        session: &QlinkSession,
        frame_id: u32,
        is_keyframe: bool,
        payload: &[u8],
    ) -> Result<()> {
        if is_keyframe || self.active_stream.is_none() {
            if let Some(mut old) = self.active_stream.take() {
                let _ = old.reset(0u32.into());
            }
            self.gop_id = self.gop_id.wrapping_add(1).max(1);
            let mut s = session
                .open_media_gop_stream(self.stream_tag, self.gop_id)
                .await?;
            let mut fhdr = [0u8; 8];
            fhdr[0..4].copy_from_slice(&frame_id.to_be_bytes());
            fhdr[4..8].copy_from_slice(&(payload.len() as u32).to_be_bytes());
            s.write_all(&fhdr).await?;
            s.write_all(payload).await?;
            self.active_stream = Some(s);
            return Ok(());
        }

        if let Some(ref mut s) = self.active_stream {
            let mut fhdr = [0u8; 8];
            fhdr[0..4].copy_from_slice(&frame_id.to_be_bytes());
            fhdr[4..8].copy_from_slice(&(payload.len() as u32).to_be_bytes());
            if let Err(e) = s.write_all(&fhdr).await {
                self.active_stream = None;
                return Err(e.into());
            }
            if let Err(e) = s.write_all(payload).await {
                self.active_stream = None;
                return Err(e.into());
            }
        }
        Ok(())
    }

    pub fn finish(&mut self) {
        if let Some(mut s) = self.active_stream.take() {
            let _ = s.finish();
        }
    }
}

#[derive(Debug, Clone)]
pub struct SessionMeta {
    pub peer_device_id: String,
    pub peer_name: String,
    pub peer_os: String,
    pub peer_arch: String,
    pub peer_cert_fingerprint: String,
    pub transport_mode: TransportMode,
    pub link_kind: LinkKind,
    pub permissions: Permissions,
    pub remote_addr: SocketAddr,
}

#[derive(Clone)]
pub struct QlinkSession {
    conn: Connection,
    meta: SessionMeta,
}

pub struct IncomingSession {
    pub session: QlinkSession,
    pub control_send: SendStream,
    pub control_recv: RecvStream,
}

impl QlinkSession {
    pub fn new(conn: Connection, meta: SessionMeta) -> Self {
        Self { conn, meta }
    }

    pub fn connection(&self) -> &Connection {
        &self.conn
    }

    pub fn meta(&self) -> &SessionMeta {
        &self.meta
    }

    pub fn rtt(&self) -> Duration {
        self.conn.rtt()
    }

    pub fn max_datagram_size(&self) -> Option<usize> {
        self.conn.max_datagram_size()
    }

    pub fn close(&self, reason: &str) {
        self.conn.close(0u32.into(), reason.as_bytes());
    }

    /// Open a QoS-prioritized bidirectional QUIC stream tagged with `ChannelKind`.
    pub async fn open_channel(&self, kind: ChannelKind) -> Result<(SendStream, RecvStream)> {
        let (mut send, recv) = self.conn.open_bi().await?;
        let _ = send.set_priority(kind.quic_priority());
        send.write_all(&[kind as u8]).await?;
        Ok((send, recv))
    }

    /// Accept the next peer-initiated bidirectional stream and decode its `ChannelKind`.
    pub async fn accept_channel(&self) -> Result<(ChannelKind, SendStream, RecvStream)> {
        let (send, mut recv) = self.conn.accept_bi().await?;
        let mut tag = [0u8; 1];
        recv.read_exact(&mut tag).await?;
        let kind = ChannelKind::from_byte(tag[0])
            .ok_or_else(|| anyhow!("unknown channel kind: 0x{:02x}", tag[0]))?;
        let _ = send.set_priority(kind.quic_priority());
        Ok((kind, send, recv))
    }

    /// Send an RFC 9221 Unreliable Datagram prefixed with its 1-byte `DatagramKind`.
    pub fn send_datagram_typed(&self, kind: DatagramKind, payload: &[u8]) -> Result<()> {
        let mut buf = BytesMut::with_capacity(1 + payload.len());
        buf.put_u8(kind as u8);
        buf.put_slice(payload);
        self.conn.send_datagram(buf.freeze())?;
        Ok(())
    }

    /// Receive the next RFC 9221 Unreliable Datagram and split off its 1-byte `DatagramKind`.
    pub async fn recv_datagram_typed(&self) -> Result<(DatagramKind, Bytes)> {
        loop {
            let raw = self.conn.read_datagram().await?;
            if raw.is_empty() {
                continue;
            }
            if let Some(kind) = DatagramKind::from_byte(raw[0]) {
                return Ok((kind, raw.slice(1..)));
            }
        }
    }

    /// Fragment a media/video frame into MTU-aware QUIC RFC 9221 Datagrams with optional XOR FEC.
    pub fn send_media_frame_datagrams(
        &self,
        frame_id: u32,
        stream_tag: u8,
        source_id: &str,
        payload: &[u8],
        fec_group_size: u8,
    ) -> Result<usize> {
        let max_dgram = self.conn.max_datagram_size().unwrap_or(1180);
        let max_pkt = max_dgram.saturating_sub(1).max(256);
        let packets = packetize_frame(
            frame_id,
            stream_tag,
            source_id,
            payload,
            max_pkt,
            fec_group_size,
        )?;
        let count = packets.len();
        for pkt in packets {
            self.send_datagram_typed(DatagramKind::MediaChunk, &pkt)?;
        }
        Ok(count)
    }

    /// MoQ-lite per-frame QUIC Unidirectional Stream (`ChannelKind::MediaUniStream`).
    /// Waits for the stream's bytes to be acknowledged (or stopped by the receiver) with a bounded
    /// timeout so the sender cannot dump dozens of full JPEG frames into the 32 MB QUIC send window
    /// and cause 500ms+ LAN bufferbloat.
    pub async fn send_media_frame_unistream(
        &self,
        frame_id: u32,
        stream_tag: u8,
        payload: &[u8],
    ) -> Result<()> {
        let mut send = self.conn.open_uni().await?;
        let _ = send.set_priority(ChannelKind::MediaUniStream.quic_priority());
        let mut hdr = [0u8; 10];
        hdr[0] = ChannelKind::MediaUniStream as u8;
        hdr[1] = stream_tag;
        hdr[2..6].copy_from_slice(&frame_id.to_be_bytes());
        hdr[6..10].copy_from_slice(&(payload.len() as u32).to_be_bytes());
        send.write_all(&hdr).await?;
        send.write_all(payload).await?;
        send.finish()?;
        // Backpressure: wait for receiver ACK / STOP_SENDING (typically 1-3ms on LAN) so
        // send_single_frame naturally paces to link throughput without bufferbloat.
        let _ = tokio::time::timeout(std::time::Duration::from_millis(250), send.stopped()).await;
        Ok(())
    }

    /// Open a MoQ GOP-ordered QUIC Unidirectional Stream (1 stream per H.264/HEVC GOP).
    pub async fn open_media_gop_stream(&self, stream_tag: u8, gop_id: u32) -> Result<SendStream> {
        let mut send = self.conn.open_uni().await?;
        let _ = send.set_priority(ChannelKind::MediaUniStream.quic_priority());
        let mut hdr = [0u8; 10];
        hdr[0] = ChannelKind::MediaUniStream as u8;
        hdr[1] = stream_tag;
        hdr[2..6].copy_from_slice(&gop_id.to_be_bytes());
        hdr[6..10].copy_from_slice(&MEDIA_GOP_STREAM_SENTINEL.to_be_bytes());
        send.write_all(&hdr).await?;
        Ok(send)
    }

    /// Unified receiver loop handling BOTH single-frame HD JPEG UniStreams AND strictly-ordered
    /// MoQ GOP Streams (H.264 / HEVC). Drops stale GOP streams immediately when a newer GOP arrives!
    pub async fn run_media_unistream_loop<F>(&self, on_frame: F) -> Result<()>
    where
        F: Fn(u32, u8, Bytes) + Send + Sync + 'static,
    {
        let on_frame = Arc::new(on_frame);
        let latest_gop = Arc::new(AtomicU32::new(0));
        let last_delivered = Arc::new(AtomicU32::new(0));
        loop {
            let mut recv = self.conn.accept_uni().await?;
            let mut hdr = [0u8; 10];
            if recv.read_exact(&mut hdr).await.is_err() {
                continue;
            }
            if ChannelKind::from_byte(hdr[0]) != Some(ChannelKind::MediaUniStream) {
                continue;
            }
            let stream_tag = hdr[1];
            let id = u32::from_be_bytes([hdr[2], hdr[3], hdr[4], hdr[5]]);
            let len_or_sentinel = u32::from_be_bytes([hdr[6], hdr[7], hdr[8], hdr[9]]);

            if len_or_sentinel == MEDIA_GOP_STREAM_SENTINEL {
                let gop_id = id;
                latest_gop.fetch_max(gop_id, Ordering::SeqCst);
                let cb = on_frame.clone();
                let lg = latest_gop.clone();
                tokio::spawn(async move {
                    let mut fhdr = [0u8; 8];
                    loop {
                        if lg.load(Ordering::Relaxed) > gop_id {
                            let _ = recv.stop(0u32.into());
                            break;
                        }
                        if recv.read_exact(&mut fhdr).await.is_err() {
                            break;
                        }
                        let frame_id = u32::from_be_bytes([fhdr[0], fhdr[1], fhdr[2], fhdr[3]]);
                        let len = u32::from_be_bytes([fhdr[4], fhdr[5], fhdr[6], fhdr[7]]) as usize;
                        if len == 0 || len > 16 * 1024 * 1024 {
                            break;
                        }
                        let mut buf = vec![0u8; len];
                        if recv.read_exact(&mut buf).await.is_err() {
                            break;
                        }
                        if lg.load(Ordering::Relaxed) > gop_id {
                            let _ = recv.stop(0u32.into());
                            break;
                        }
                        cb(frame_id, stream_tag, Bytes::from(buf));
                    }
                });
            } else {
                let len = len_or_sentinel as usize;
                if len == 0 || len > 16 * 1024 * 1024 {
                    let _ = recv.stop(0u32.into());
                    continue;
                }
                // Only reject frames strictly older than what has ALREADY been delivered,
                // never reject against an in-flight header (which causes a livelock when
                // frame transfer time > frame interval).
                if id <= last_delivered.load(Ordering::Acquire) {
                    let _ = recv.stop(0u32.into());
                    continue;
                }
                let cb = on_frame.clone();
                let ld = last_delivered.clone();
                tokio::spawn(async move {
                    let mut buf = vec![0u8; len];
                    if recv.read_exact(&mut buf).await.is_ok() {
                        let prev = ld.fetch_max(id, Ordering::AcqRel);
                        if id > prev {
                            cb(id, stream_tag, Bytes::from(buf));
                        }
                    } else {
                        let _ = recv.stop(0u32.into());
                    }
                });
            }
        }
    }

    /// Accept the next per-frame QUIC Unidirectional Media Stream.
    pub async fn accept_media_frame_unistream(&self) -> Result<(u32, u8, Bytes)> {
        loop {
            let mut recv = self.conn.accept_uni().await?;
            let mut hdr = [0u8; 10];
            if recv.read_exact(&mut hdr).await.is_err() {
                continue;
            }
            if ChannelKind::from_byte(hdr[0]) != Some(ChannelKind::MediaUniStream) {
                continue;
            }
            let stream_tag = hdr[1];
            let frame_id = u32::from_be_bytes([hdr[2], hdr[3], hdr[4], hdr[5]]);
            let len = u32::from_be_bytes([hdr[6], hdr[7], hdr[8], hdr[9]]) as usize;
            if len == 0 || len > 16 * 1024 * 1024 {
                continue;
            }
            let mut buf = vec![0u8; len];
            if recv.read_exact(&mut buf).await.is_ok() {
                return Ok((frame_id, stream_tag, Bytes::from(buf)));
            }
        }
    }
}

pub fn peer_cert_fingerprint(conn: &Connection) -> Option<String> {
    let any = conn.peer_identity()?;
    let certs = any.downcast_ref::<Vec<CertificateDer<'static>>>()?;
    let first = certs.first()?;
    Some(cert_sha256_hex(first.as_ref()))
}

pub async fn write_len_prefixed(send: &mut SendStream, data: &[u8]) -> Result<()> {
    let len = u32::try_from(data.len()).context("frame length exceeds u32")?;
    send.write_all(&len.to_be_bytes()).await?;
    send.write_all(data).await?;
    Ok(())
}

pub async fn read_len_prefixed(recv: &mut RecvStream, max_len: usize) -> Result<Vec<u8>> {
    let mut len_buf = [0u8; 4];
    recv.read_exact(&mut len_buf).await?;
    let len = u32::from_be_bytes(len_buf) as usize;
    if len > max_len {
        bail!("message too large: {len} > {max_len}");
    }
    let mut buf = vec![0u8; len];
    recv.read_exact(&mut buf).await?;
    Ok(buf)
}

fn build_server_sig_payload(
    client_nonce: &[u8; 32],
    server_nonce: &[u8; 32],
    client_cert_fp: &str,
) -> Vec<u8> {
    let mut msg = Vec::with_capacity(160);
    msg.extend_from_slice(b"qlink-auth-v2-srv|");
    msg.extend_from_slice(client_nonce);
    msg.push(b'|');
    msg.extend_from_slice(server_nonce);
    msg.push(b'|');
    msg.extend_from_slice(client_cert_fp.to_ascii_lowercase().as_bytes());
    msg
}

fn build_client_sig_payload(
    server_nonce: &[u8; 32],
    client_nonce: &[u8; 32],
    server_cert_fp: &str,
) -> Vec<u8> {
    let mut msg = Vec::with_capacity(160);
    msg.extend_from_slice(b"qlink-auth-v2-cli|");
    msg.extend_from_slice(server_nonce);
    msg.push(b'|');
    msg.extend_from_slice(client_nonce);
    msg.push(b'|');
    msg.extend_from_slice(server_cert_fp.to_ascii_lowercase().as_bytes());
    msg
}

fn decode_nonce_32(hex_str: &str, label: &str) -> Result<[u8; 32]> {
    let bytes = hex::decode(hex_str).with_context(|| format!("decode {label} hex"))?;
    if bytes.len() != 32 {
        bail!("{label} must be 32 bytes (got {})", bytes.len());
    }
    let mut out = [0u8; 32];
    out.copy_from_slice(&bytes);
    Ok(out)
}

/// Client-side zero-plaintext mutual-certificate + HMAC-SHA256 challenge-response authentication
/// immediately after QUIC handshake completes.
pub async fn client_authenticate(
    conn: Connection,
    link_kind: LinkKind,
    transport_mode: TransportMode,
    local_identity: &NodeIdentity,
    expected_server_fp: &str,
    access_secret: &str,
    requested: Permissions,
) -> Result<IncomingSession> {
    let expected_fp = validate_cert_fingerprint_256(expected_server_fp)?;
    let secret = validate_access_secret(access_secret)?;

    if transport_mode == TransportMode::QuicEncrypted {
        let Some(tls_fp) = peer_cert_fingerprint(&conn) else {
            conn.close(1u32.into(), b"missing tls server cert");
            bail!("安全告警：TLS 1.3 未提供服务端证书");
        };
        if tls_fp != expected_fp {
            conn.close(1u32.into(), b"tls cert fingerprint mismatch");
            bail!("安全告警：服务端 256-bit 证书指纹不匹配（期望 {expected_fp}，实际 {tls_fp}）");
        }
    }

    let (mut send, mut recv) = conn.open_bi().await?;
    let _ = send.set_priority(ChannelKind::Control.quic_priority());
    send.write_all(&[ChannelKind::Control as u8]).await?;

    let mut client_nonce = [0u8; 32];
    rand::rng().fill_bytes(&mut client_nonce);

    // Step 1: AuthHello
    let hello = AuthHello {
        client_device_id: local_identity.device_id.clone(),
        client_name: local_identity.name.clone(),
        client_cert_der_hex: hex::encode(local_identity.cert_der.as_ref()),
        client_nonce_hex: hex::encode(client_nonce),
        requested,
        transport_mode,
    };
    write_len_prefixed(&mut send, &serde_json::to_vec(&hello)?).await?;

    // Step 2: AuthChallenge (verify server's 256-bit cert hash & Ed25519 signature over fresh nonces)
    let chal_raw = read_len_prefixed(&mut recv, MAX_AUTH_MSG).await?;
    let chal: AuthChallenge = serde_json::from_slice(&chal_raw)?;

    let server_cert_der = hex::decode(&chal.server_cert_der_hex)
        .context("invalid server certificate DER hex")?;
    let server_nonce = decode_nonce_32(&chal.server_nonce_hex, "server_nonce")?;
    let server_sig = hex::decode(&chal.server_sig_hex).context("invalid server signature hex")?;

    let actual_srv_fp = cert_sha256_hex(&server_cert_der);
    if actual_srv_fp != expected_fp {
        conn.close(1u32.into(), b"cert fingerprint mismatch");
        bail!(
            "安全告警：服务端 256-bit 证书指纹不匹配（期望 {expected_fp}，实际 {actual_srv_fp}），已中断连接"
        );
    }
    if transport_mode == TransportMode::QuicEncrypted
        && peer_cert_fingerprint(&conn).as_deref() != Some(actual_srv_fp.as_str())
    {
        conn.close(1u32.into(), b"tls control cert mismatch");
        bail!("安全告警：控制通道证书与 TLS 握手证书不一致");
    }

    let srv_msg =
        build_server_sig_payload(&client_nonce, &server_nonce, &local_identity.cert_fingerprint);
    if let Err(e) = verify_cert_ed25519_signature(&server_cert_der, &srv_msg, &server_sig) {
        conn.close(1u32.into(), b"invalid server cert signature");
        bail!("安全告警：服务端证书私钥签名校验失败（{e}）");
    }

    // Step 3: AuthProof (sign server challenge with client Ed25519 key + one-time HMAC-SHA256)
    let cli_msg = build_client_sig_payload(&server_nonce, &client_nonce, &actual_srv_fp);
    let client_sig = local_identity.sign_ed25519(&cli_msg)?;
    let hmac_proof = compute_auth_hmac(
        &secret,
        &actual_srv_fp,
        &local_identity.cert_fingerprint,
        &server_nonce,
        &client_nonce,
    );
    let proof = AuthProof {
        client_sig_hex: hex::encode(client_sig),
        hmac_proof_hex: hex::encode(hmac_proof),
    };
    write_len_prefixed(&mut send, &serde_json::to_vec(&proof)?).await?;

    // Step 4: SessionAuthResp
    let resp_raw = read_len_prefixed(&mut recv, MAX_AUTH_MSG).await?;
    let resp: SessionAuthResp = serde_json::from_slice(&resp_raw)?;
    if !resp.ok {
        let msg = resp
            .error
            .unwrap_or_else(|| "authentication rejected".to_string());
        conn.close(1u32.into(), msg.as_bytes());
        bail!("认证失败: {msg}");
    }
    if !resp.cert_fingerprint.eq_ignore_ascii_case(&actual_srv_fp) {
        conn.close(1u32.into(), b"resp cert mismatch");
        bail!("安全告警：服务端响应证书指纹不一致");
    }

    let remote_addr = conn.remote_address();
    let meta = SessionMeta {
        peer_device_id: resp.agent_device_id,
        peer_name: resp.agent_name,
        peer_os: resp.agent_os,
        peer_arch: resp.agent_arch,
        peer_cert_fingerprint: actual_srv_fp,
        transport_mode,
        link_kind,
        permissions: resp.granted,
        remote_addr,
    };

    Ok(IncomingSession {
        session: QlinkSession::new(conn, meta),
        control_send: send,
        control_recv: recv,
    })
}

async fn reject_auth(
    conn: &Connection,
    send: &mut SendStream,
    local_identity: &NodeIdentity,
    reason_zh: &str,
    close_tag: &[u8],
) {
    let deny = SessionAuthResp {
        ok: false,
        agent_device_id: local_identity.device_id.clone(),
        agent_name: local_identity.name.clone(),
        agent_os: std::env::consts::OS.to_string(),
        agent_arch: std::env::consts::ARCH.to_string(),
        cert_fingerprint: local_identity.cert_fingerprint.clone(),
        granted: Permissions::view_only(),
        error: Some(reason_zh.to_string()),
    };
    if let Ok(raw) = serde_json::to_vec(&deny) {
        let _ = write_len_prefixed(send, &raw).await;
    }
    let _ = send.finish();
    tokio::time::sleep(Duration::from_millis(50)).await;
    conn.close(1u32.into(), close_tag);
}

/// Agent/server-side mutual-certificate + mandatory zero-plaintext HMAC authentication.
/// Zero whitelist bypass: EVERY incoming connection must prove both Ed25519 cert possession
/// and knowledge of the currently active rotating/permanent access secret.
pub async fn server_authenticate(
    conn: Connection,
    link_kind: LinkKind,
    transport_mode: TransportMode,
    secret_mgr: &AccessSecretManager,
    local_identity: &NodeIdentity,
    policy_permissions: Permissions,
) -> Result<IncomingSession> {
    let (mut send, mut recv) = conn.accept_bi().await?;
    let mut tag = [0u8; 1];
    recv.read_exact(&mut tag).await?;
    if ChannelKind::from_byte(tag[0]) != Some(ChannelKind::Control) {
        bail!("first stream must be Control channel");
    }
    let _ = send.set_priority(ChannelKind::Control.quic_priority());

    // Step 1: Read client's AuthHello
    let hello_raw = read_len_prefixed(&mut recv, MAX_AUTH_MSG).await?;
    let hello: AuthHello = serde_json::from_slice(&hello_raw)?;

    let client_cert_der = hex::decode(&hello.client_cert_der_hex)
        .context("invalid client certificate DER hex")?;
    let client_nonce = decode_nonce_32(&hello.client_nonce_hex, "client_nonce")?;
    let client_fp = cert_sha256_hex(&client_cert_der);

    // Cross-check mTLS peer certificate in Encrypted QUIC mode!
    if transport_mode == TransportMode::QuicEncrypted {
        let Some(tls_cli_fp) = peer_cert_fingerprint(&conn) else {
            reject_auth(
                &conn,
                &mut send,
                local_identity,
                "主控端未提供有效的 mTLS 客户端证书",
                b"missing client cert",
            )
            .await;
            bail!("rejected client {} due to missing mTLS cert", hello.client_device_id);
        };
        if tls_cli_fp != client_fp {
            reject_auth(
                &conn,
                &mut send,
                local_identity,
                "安全告警：主控端控制通道证书与 mTLS 握手证书不一致",
                b"client cert mismatch",
            )
            .await;
            bail!(
                "rejected client {} due to mTLS/control cert mismatch",
                hello.client_device_id
            );
        }
    }

    // Step 2: Send AuthChallenge signed by server's Ed25519 certificate private key
    let mut server_nonce = [0u8; 32];
    rand::rng().fill_bytes(&mut server_nonce);
    let srv_msg = build_server_sig_payload(&client_nonce, &server_nonce, &client_fp);
    let server_sig = local_identity.sign_ed25519(&srv_msg)?;
    let chal = AuthChallenge {
        agent_device_id: local_identity.device_id.clone(),
        agent_name: local_identity.name.clone(),
        server_cert_der_hex: hex::encode(local_identity.cert_der.as_ref()),
        server_nonce_hex: hex::encode(server_nonce),
        server_sig_hex: hex::encode(server_sig),
    };
    write_len_prefixed(&mut send, &serde_json::to_vec(&chal)?).await?;

    // Step 3: Read client's AuthProof and verify BOTH Ed25519 signature AND one-time HMAC-SHA256!
    let proof_raw = read_len_prefixed(&mut recv, MAX_AUTH_MSG).await?;
    let proof: AuthProof = serde_json::from_slice(&proof_raw)?;
    let client_sig = hex::decode(&proof.client_sig_hex).context("invalid client sig hex")?;
    let hmac_proof = hex::decode(&proof.hmac_proof_hex).context("invalid hmac proof hex")?;

    let cli_msg =
        build_client_sig_payload(&server_nonce, &client_nonce, &local_identity.cert_fingerprint);
    if let Err(e) = verify_cert_ed25519_signature(&client_cert_der, &cli_msg, &client_sig) {
        reject_auth(
            &conn,
            &mut send,
            local_identity,
            "主控端证书私钥签名验证失败",
            b"bad client cert sig",
        )
        .await;
        bail!(
            "rejected client {} due to invalid Ed25519 signature: {e}",
            hello.client_device_id
        );
    }

    // Mandatory zero-whitelist HMAC check against current active (or 60s rollover-grace) secret
    if !secret_mgr.verify_hmac_proof(&client_fp, &server_nonce, &client_nonce, &hmac_proof) {
        reject_auth(
            &conn,
            &mut send,
            local_identity,
            "准入密码错误或已轮换过期，请使用被控端最新连接 PIN",
            b"bad access secret",
        )
        .await;
        bail!(
            "rejected client {} (cert {}..) due to invalid/expired access secret",
            hello.client_device_id,
            &client_fp[..12]
        );
    }

    // Step 4: Grant session
    let granted = policy_permissions.intersect(hello.requested);
    let ok_resp = SessionAuthResp {
        ok: true,
        agent_device_id: local_identity.device_id.clone(),
        agent_name: local_identity.name.clone(),
        agent_os: std::env::consts::OS.to_string(),
        agent_arch: std::env::consts::ARCH.to_string(),
        cert_fingerprint: local_identity.cert_fingerprint.clone(),
        granted,
        error: None,
    };
    write_len_prefixed(&mut send, &serde_json::to_vec(&ok_resp)?).await?;

    let remote_addr = conn.remote_address();
    let meta = SessionMeta {
        peer_device_id: hello.client_device_id,
        peer_name: hello.client_name,
        peer_os: String::new(),
        peer_arch: String::new(),
        peer_cert_fingerprint: client_fp,
        transport_mode,
        link_kind,
        permissions: granted,
        remote_addr,
    };

    Ok(IncomingSession {
        session: QlinkSession::new(conn, meta),
        control_send: send,
        control_recv: recv,
    })
}
