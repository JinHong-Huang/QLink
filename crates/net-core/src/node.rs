//! `QlinkNode` — Unified single-UDP-port node running:
//! - Encrypted QUIC (`quinn` + TLS 1.3 `ring`) + RFC 9221 Datagram Extension
//! - Plaintext QUIC (`quinn` + `PlaintextCrypto`) + RFC 9221 Datagram Extension
//! - LAN Broadcast Auto-Discovery
//! - Smart Connection Orchestrator:
//!     IP/DeviceID -> LAN Direct (no punching) -> Self-hosted Rendezvous LAN-First race
//!     -> Simultaneous NAT UDP Hole Punching -> Blind UDP Relay fallback (E2EE preserved!)

use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, SocketAddr, SocketAddrV4};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, anyhow, bail};
use parking_lot::Mutex;
use qlink_proto::channel::{LinkKind, Permissions, TransportMode};
use qlink_proto::signaling::{LAN_DISCOVER_MAGIC, LanAnnounce, SignalMsg};
use qlink_proto::stun::{build_binding_request, parse_binding_response};
use qlink_proto::{DEFAULT_AGENT_UDP_PORT, PROTOCOL_VERSION};
use quinn::{Connection, Endpoint};
use rand::RngCore;
use tokio::net::UdpSocket;
use tokio::sync::{mpsc, oneshot};

use crate::demux::DemuxUdpHub;
use crate::identity::{
    AccessSecretManager, KnownPeersBook, NodeIdentity, local_lan_ipv4s, parse_connection_pin,
    validate_access_secret, validate_cert_fingerprint_256,
};
use crate::plaintext_crypto::{build_plaintext_client_config, build_plaintext_server_config};
use crate::session::{IncomingSession, client_authenticate, server_authenticate};
use crate::tls_crypto::{
    build_encrypted_client_config, build_encrypted_server_config, build_endpoint_config,
};

#[derive(Debug, Clone)]
pub enum ConnectPhase {
    TryingLanDirect(SocketAddr),
    QueryingRendezvous(SocketAddr),
    TryingLanCandidates(Vec<SocketAddr>),
    PunchingNat(SocketAddr),
    FallbackRelay(SocketAddr),
    Handshaking {
        addr: SocketAddr,
        link: LinkKind,
        mode: TransportMode,
    },
    Connected {
        device_id: String,
        link: LinkKind,
        mode: TransportMode,
        rtt_ms: u64,
    },
}

#[derive(Debug, Clone)]
pub struct ConnectOptions {
    /// Mandatory full 256-bit (64-hex) SHA-256 certificate fingerprint of the target agent.
    pub cert_fingerprint: String,
    /// Mandatory access secret (>= 14 chars), verified via one-time zero-plaintext HMAC-SHA256.
    pub access_secret: String,
    /// Optional LAN direct address hint (`ip:port`) tried first before DeviceID Rendezvous/P2P lookup.
    pub lan_hint: Option<SocketAddr>,
    pub mode: TransportMode,
    pub rendezvous: Option<SocketAddr>,
    pub server_key: String,
    pub allow_relay: bool,
    pub force_relay: bool,
    pub default_port: u16,
    pub lan_timeout: Duration,
    pub punch_timeout: Duration,
    pub permissions: Permissions,
}

impl Default for ConnectOptions {
    fn default() -> Self {
        Self {
            cert_fingerprint: String::new(),
            access_secret: String::new(),
            lan_hint: None,
            mode: TransportMode::QuicEncrypted,
            rendezvous: None,
            server_key: String::new(),
            allow_relay: true,
            force_relay: false,
            default_port: DEFAULT_AGENT_UDP_PORT,
            lan_timeout: Duration::from_millis(800),
            punch_timeout: Duration::from_millis(2500),
            permissions: Permissions::default(),
        }
    }
}

impl ConnectOptions {
    /// Build `ConnectOptions` from a connection PIN (`<64-hex SHA-256>-<secret >=14 chars>`),
    /// optionally paired with a saved device's pinned 64-hex certificate fingerprint.
    pub fn with_pin(pin: &str, pinned_cert_fp: Option<&str>) -> Result<Self> {
        let parsed = parse_connection_pin(pin, pinned_cert_fp)?;
        Ok(Self {
            cert_fingerprint: parsed.cert_fingerprint,
            access_secret: parsed.access_secret,
            ..Self::default()
        })
    }
}

struct PendingWaiters {
    stun: HashMap<[u8; 12], oneshot::Sender<SocketAddr>>,
    lookup: HashMap<u64, oneshot::Sender<SignalMsg>>,
    relay_req: HashMap<u64, oneshot::Sender<SignalMsg>>,
    relay_bind: HashMap<String, oneshot::Sender<bool>>,
    register_ack: Option<oneshot::Sender<(bool, Option<SocketAddr>, Option<String>)>>,
    punch_pong: HashMap<u64, mpsc::Sender<(SocketAddr, SignalMsg)>>,
}

impl Default for PendingWaiters {
    fn default() -> Self {
        Self {
            stun: HashMap::new(),
            lookup: HashMap::new(),
            relay_req: HashMap::new(),
            relay_bind: HashMap::new(),
            register_ack: None,
            punch_pong: HashMap::new(),
        }
    }
}

pub struct QlinkNode {
    identity: Arc<NodeIdentity>,
    hub: Arc<DemuxUdpHub>,
    enc_endpoint: Endpoint,
    plain_endpoint: Endpoint,
    allow_plaintext_server: bool,
    waiters: Arc<Mutex<PendingWaiters>>,
    req_seq: AtomicU64,
    observed_public: Arc<Mutex<Option<SocketAddr>>>,
    rendezvous_addr: Arc<Mutex<Option<SocketAddr>>>,
}

impl QlinkNode {
    /// Start a node bound to a single UDP port (`bind_addr`, e.g. `0.0.0.0:21116` or `0.0.0.0:0`).
    /// When `accept_incoming` is true, BOTH Encrypted QUIC and (if `allow_plaintext`) Plaintext QUIC
    /// listen on that same UDP port.
    pub async fn bind(
        bind_addr: SocketAddr,
        identity: Arc<NodeIdentity>,
        accept_incoming: bool,
        allow_plaintext: bool,
    ) -> Result<Arc<Self>> {
        let hub = DemuxUdpHub::bind(bind_addr).await?;
        let runtime =
            quinn::default_runtime().ok_or_else(|| anyhow!("no tokio runtime available"))?;

        let enc_server_cfg = if accept_incoming {
            Some(build_encrypted_server_config(&identity)?)
        } else {
            None
        };
        let mut enc_endpoint = Endpoint::new_with_abstract_socket(
            build_endpoint_config(),
            enc_server_cfg,
            hub.encrypted_quic_socket(),
            runtime.clone(),
        )?;
        enc_endpoint.set_default_client_config(build_encrypted_client_config(&identity, None)?);

        let plain_server_cfg = if accept_incoming && allow_plaintext {
            Some(build_plaintext_server_config())
        } else {
            None
        };
        let mut plain_endpoint = Endpoint::new_with_abstract_socket(
            build_endpoint_config(),
            plain_server_cfg,
            hub.plaintext_quic_socket(),
            runtime,
        )?;
        plain_endpoint.set_default_client_config(build_plaintext_client_config());

        let waiters = Arc::new(Mutex::new(PendingWaiters::default()));
        let observed_public = Arc::new(Mutex::new(None));
        let rendezvous_addr = Arc::new(Mutex::new(None));

        let node = Arc::new(Self {
            identity,
            hub,
            enc_endpoint,
            plain_endpoint,
            allow_plaintext_server: allow_plaintext,
            waiters,
            req_seq: AtomicU64::new(1),
            observed_public,
            rendezvous_addr,
        });

        node.spawn_stun_reader();
        node.spawn_signal_reader();

        Ok(node)
    }

    pub fn identity(&self) -> &Arc<NodeIdentity> {
        &self.identity
    }

    pub fn local_addr(&self) -> SocketAddr {
        self.hub.local_addr()
    }

    pub fn observed_public_addr(&self) -> Option<SocketAddr> {
        *self.observed_public.lock()
    }

    pub fn lan_addrs(&self) -> Vec<SocketAddr> {
        let port = self.local_addr().port();
        let mut list: Vec<SocketAddr> = local_lan_ipv4s()
            .into_iter()
            .map(|ip| SocketAddr::new(IpAddr::V4(ip), port))
            .collect();
        if list.is_empty() {
            list.push(SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), port));
        }
        list
    }

    fn next_req_id(&self) -> u64 {
        self.req_seq.fetch_add(1, Ordering::Relaxed)
    }

    fn spawn_stun_reader(self: &Arc<Self>) {
        let node = self.clone();
        tokio::spawn(async move {
            while let Some((_src, pkt)) = node.hub.recv_stun().await {
                if let Ok((tx_id, mapped)) = parse_binding_response(&pkt) {
                    *node.observed_public.lock() = Some(mapped);
                    let tx = node.waiters.lock().stun.remove(&tx_id);
                    if let Some(tx) = tx {
                        let _ = tx.send(mapped);
                    }
                }
            }
        });
    }

    fn spawn_signal_reader(self: &Arc<Self>) {
        let node = self.clone();
        tokio::spawn(async move {
            while let Some((src, pkt)) = node.hub.recv_signal().await {
                let Ok(msg) = SignalMsg::decode(&pkt) else {
                    continue;
                };
                match msg {
                    SignalMsg::RegisterAck {
                        ok,
                        observed_addr,
                        error,
                    } => {
                        if let Some(obs) = observed_addr {
                            *node.observed_public.lock() = Some(obs);
                        }
                        if let Some(tx) = node.waiters.lock().register_ack.take() {
                            let _ = tx.send((ok, observed_addr, error));
                        }
                    }
                    SignalMsg::LookupResp { req_id, .. } => {
                        if let Some(tx) = node.waiters.lock().lookup.remove(&req_id) {
                            let _ = tx.send(msg);
                        }
                    }
                    SignalMsg::RelayReady { req_id, .. } => {
                        if let Some(tx) = node.waiters.lock().relay_req.remove(&req_id) {
                            let _ = tx.send(msg);
                        }
                    }
                    SignalMsg::RelayBindAck { token_hex, ok } => {
                        if let Some(tx) = node.waiters.lock().relay_bind.remove(&token_hex) {
                            let _ = tx.send(ok);
                        }
                    }
                    SignalMsg::PunchPing {
                        punch_nonce,
                        is_lan,
                        ..
                    } => {
                        // Immediately reply PunchPong over the SAME UDP socket to confirm NAT pinhole!
                        let pong = SignalMsg::PunchPong {
                            punch_nonce,
                            from_device_id: node.identity.device_id.clone(),
                            is_lan,
                            cert_fingerprint: String::new(),
                            supports_plaintext: node.allow_plaintext_server,
                        };
                        if let Ok(raw) = pong.encode() {
                            let _ = node.hub.send_raw(&raw, src).await;
                        }
                    }
                    SignalMsg::PunchPong { punch_nonce, .. } => {
                        let tx = node.waiters.lock().punch_pong.get(&punch_nonce).cloned();
                        if let Some(tx) = tx {
                            let _ = tx.try_send((src, msg));
                        }
                    }
                    SignalMsg::PunchTrigger {
                        punch_nonce,
                        peer_device_id,
                        peer_lan_addrs,
                        peer_public_addr,
                        ..
                    } => {
                        tracing::info!(
                            peer = %peer_device_id,
                            public = %peer_public_addr,
                            lan_count = peer_lan_addrs.len(),
                            "received PunchTrigger, starting simultaneous hole punch"
                        );
                        let n2 = node.clone();
                        tokio::spawn(async move {
                            n2.run_responder_punch(punch_nonce, peer_lan_addrs, peer_public_addr)
                                .await;
                        });
                    }
                    SignalMsg::RelayInvite {
                        token_hex,
                        peer_device_id,
                    } => {
                        tracing::info!(peer = %peer_device_id, "received RelayInvite, binding blind UDP relay slot");
                        if let Ok(token_vec) = hex::decode(&token_hex) {
                            if token_vec.len() == 16 {
                                let mut token = [0u8; 16];
                                token.copy_from_slice(&token_vec);
                                let relay_srv = node.rendezvous_addr.lock().unwrap_or(src);
                                node.hub.register_relay_route(relay_srv, token);
                                let bind_msg = SignalMsg::RelayBind {
                                    token_hex,
                                    device_id: node.identity.device_id.clone(),
                                };
                                if let Ok(raw) = bind_msg.encode() {
                                    let _ = node.hub.send_raw(&raw, relay_srv).await;
                                }
                            }
                        }
                    }
                    _ => {}
                }
            }
        });
    }

    async fn run_responder_punch(
        &self,
        punch_nonce: u64,
        peer_lan_addrs: Vec<SocketAddr>,
        peer_public_addr: SocketAddr,
    ) {
        let lan_ping = SignalMsg::PunchPing {
            punch_nonce,
            from_device_id: self.identity.device_id.clone(),
            is_lan: true,
        }
        .encode()
        .unwrap_or_default();
        let wan_ping = SignalMsg::PunchPing {
            punch_nonce,
            from_device_id: self.identity.device_id.clone(),
            is_lan: false,
        }
        .encode()
        .unwrap_or_default();

        // Phase 1: LAN-first burst (0..250ms)
        for _ in 0..4 {
            for &a in &peer_lan_addrs {
                let _ = self.hub.send_raw(&lan_ping, a).await;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        // Phase 2: Public NAT hole-punching burst (250ms..2.2s)
        for _ in 0..25 {
            let _ = self.hub.send_raw(&wan_ping, peer_public_addr).await;
            for &a in &peer_lan_addrs {
                let _ = self.hub.send_raw(&lan_ping, a).await;
            }
            tokio::time::sleep(Duration::from_millis(80)).await;
        }
    }

    /// Perform an RFC 5389 STUN Binding query over our shared UDP socket.
    pub async fn stun_probe(&self, stun_server: SocketAddr, timeout: Duration) -> Result<SocketAddr> {
        let mut tx_id = [0u8; 12];
        rand::rng().fill_bytes(&mut tx_id);
        let (tx, rx) = oneshot::channel();
        self.waiters.lock().stun.insert(tx_id, tx);

        let pkt = build_binding_request(tx_id);
        for _ in 0..3 {
            let _ = self.hub.send_raw(&pkt, stun_server).await;
            if let Ok(Ok(mapped)) = tokio::time::timeout(timeout / 3, async {
                // Can't await rx multiple times, so break cleanly below.
                Err::<SocketAddr, ()>(())
            })
            .await
            {
                return Ok(mapped);
            }
            break;
        }

        // Resend once after 250ms if still pending.
        let hub = self.hub.clone();
        let resend = tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(250)).await;
            let _ = hub.send_raw(&pkt, stun_server).await;
            tokio::time::sleep(Duration::from_millis(500)).await;
            let _ = hub.send_raw(&pkt, stun_server).await;
        });

        let res = tokio::time::timeout(timeout, rx).await;
        resend.abort();
        self.waiters.lock().stun.remove(&tx_id);

        match res {
            Ok(Ok(addr)) => Ok(addr),
            _ => bail!("STUN probe to {stun_server} timed out"),
        }
    }

    /// Register this agent with the user's self-hosted Rendezvous server (and keep alive in background).
    pub async fn register_with_rendezvous(
        self: &Arc<Self>,
        rendezvous: SocketAddr,
        server_key: String,
    ) -> Result<Option<SocketAddr>> {
        *self.rendezvous_addr.lock() = Some(rendezvous);
        let obs = self.send_register_once(rendezvous, &server_key).await?;

        // Background keepalive & re-registration loop (keeps NAT binding & registry fresh).
        let node = self.clone();
        tokio::spawn(async move {
            let mut interval = tokio::time::interval(Duration::from_secs(15));
            interval.tick().await;
            loop {
                interval.tick().await;
                if let Err(e) = node.send_register_once(rendezvous, &server_key).await {
                    tracing::warn!(error = %e, "rendezvous keepalive register failed");
                }
            }
        });
        Ok(obs)
    }

    async fn send_register_once(
        &self,
        rendezvous: SocketAddr,
        server_key: &str,
    ) -> Result<Option<SocketAddr>> {
        let (tx, rx) = oneshot::channel();
        self.waiters.lock().register_ack = Some(tx);

        let msg = SignalMsg::Register {
            device_id: self.identity.device_id.clone(),
            name: self.identity.name.clone(),
            server_key: server_key.to_string(),
            cert_fingerprint: String::new(),
            lan_addrs: self.lan_addrs(),
            supports_plaintext: self.allow_plaintext_server,
        };
        let raw = msg.encode()?;
        self.hub.send_raw(&raw, rendezvous).await?;

        match tokio::time::timeout(Duration::from_secs(3), rx).await {
            Ok(Ok((true, obs, _))) => Ok(obs),
            Ok(Ok((false, _, err))) => {
                bail!(
                    "rendezvous rejected registration: {}",
                    err.unwrap_or_else(|| "unknown error".into())
                )
            }
            _ => {
                self.waiters.lock().register_ack = None;
                bail!("rendezvous registration to {rendezvous} timed out");
            }
        }
    }

    /// Start UDP LAN broadcast responder so LAN peers can discover this agent with zero config.
    pub async fn start_lan_discovery_responder(self: &Arc<Self>, discover_port: u16) -> Result<()> {
        let std_sock = socket2::Socket::new(
            socket2::Domain::IPV4,
            socket2::Type::DGRAM,
            Some(socket2::Protocol::UDP),
        )?;
        let _ = std_sock.set_reuse_address(true);
        std_sock.set_nonblocking(true)?;
        std_sock.bind(&SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::UNSPECIFIED, discover_port)).into())?;
        let sock = UdpSocket::from_std(std_sock.into())?;

        let node = self.clone();
        tokio::spawn(async move {
            let mut buf = [0u8; 1024];
            loop {
                let Ok((n, src)) = sock.recv_from(&mut buf).await else {
                    continue;
                };
                if &buf[..n] != LAN_DISCOVER_MAGIC {
                    continue;
                }
                let announce = LanAnnounce {
                    device_id: node.identity.device_id.clone(),
                    name: node.identity.name.clone(),
                    udp_port: node.local_addr().port(),
                    // Never leak 256-bit cert fingerprint over unauthenticated LAN broadcast!
                    cert_fingerprint: String::new(),
                    supports_plaintext: node.allow_plaintext_server,
                    version: PROTOCOL_VERSION.to_string(),
                    host_ip: String::new(),
                    os: std::env::consts::OS.to_string(),
                    arch: std::env::consts::ARCH.to_string(),
                };
                if let Ok(raw) = serde_json::to_vec(&announce) {
                    let _ = sock.send_to(&raw, src).await;
                }
            }
        });
        Ok(())
    }

    /// Accept incoming authenticated sessions across BOTH Encrypted QUIC (mTLS) and
    /// Plaintext QUIC (Ed25519 challenge-response) on the exact same UDP port!
    pub fn start_accept_loop(
        self: &Arc<Self>,
        secret_mgr: Arc<AccessSecretManager>,
        policy_permissions: Permissions,
    ) -> mpsc::Receiver<IncomingSession> {
        let (tx, rx) = mpsc::channel(64);

        // Encrypted QUIC listener
        {
            let ep = self.enc_endpoint.clone();
            let mgr = secret_mgr.clone();
            let id = self.identity.clone();
            let tx = tx.clone();
            tokio::spawn(async move {
                while let Some(incoming) = ep.accept().await {
                    let mgr = mgr.clone();
                    let id = id.clone();
                    let tx = tx.clone();
                    tokio::spawn(async move {
                        match incoming.await {
                            Ok(conn) => {
                                let link = classify_incoming_link(conn.remote_address());
                                match server_authenticate(
                                    conn,
                                    link,
                                    TransportMode::QuicEncrypted,
                                    &mgr,
                                    &id,
                                    policy_permissions,
                                )
                                .await
                                {
                                    Ok(sess) => {
                                        let _ = tx.send(sess).await;
                                    }
                                    Err(e) => tracing::warn!(error = %e, "encrypted session auth failed"),
                                }
                            }
                            Err(e) => tracing::debug!(error = %e, "encrypted quic accept error"),
                        }
                    });
                }
            });
        }

        // Plaintext QUIC listener (if enabled)
        if self.allow_plaintext_server {
            let ep = self.plain_endpoint.clone();
            let mgr = secret_mgr;
            let id = self.identity.clone();
            tokio::spawn(async move {
                while let Some(incoming) = ep.accept().await {
                    let mgr = mgr.clone();
                    let id = id.clone();
                    let tx = tx.clone();
                    tokio::spawn(async move {
                        match incoming.await {
                            Ok(conn) => {
                                let link = classify_incoming_link(conn.remote_address());
                                match server_authenticate(
                                    conn,
                                    link,
                                    TransportMode::QuicPlaintext,
                                    &mgr,
                                    &id,
                                    policy_permissions,
                                )
                                .await
                                {
                                    Ok(sess) => {
                                        let _ = tx.send(sess).await;
                                    }
                                    Err(e) => tracing::warn!(error = %e, "plaintext session auth failed"),
                                }
                            }
                            Err(e) => tracing::debug!(error = %e, "plaintext quic accept error"),
                        }
                    });
                }
            });
        }

        rx
    }

    /// Lightweight unauthenticated UDP reachability check (`PunchPing` -> `PunchPong`).
    /// Used ONLY to distinguish "host is online but missing/invalid PIN" vs "host is offline";
    /// leaks zero certificate fingerprints and grants zero access.
    pub async fn probe_udp_alive(
        &self,
        addr: SocketAddr,
        timeout: Duration,
    ) -> Option<(String, bool)> {
        let mut nb = [0u8; 8];
        rand::rng().fill_bytes(&mut nb);
        let punch_nonce = u64::from_be_bytes(nb);
        let (tx, mut rx) = mpsc::channel(4);
        self.waiters.lock().punch_pong.insert(punch_nonce, tx);

        let ping = SignalMsg::PunchPing {
            punch_nonce,
            from_device_id: self.identity.device_id.clone(),
            is_lan: true,
        }
        .encode()
        .ok()?;

        let deadline = Instant::now() + timeout;
        let mut result = None;
        for round in 0..3 {
            let _ = self.hub.send_raw(&ping, addr).await;
            let step = if round < 2 {
                Duration::from_millis(180).min(deadline.saturating_duration_since(Instant::now()))
            } else {
                deadline.saturating_duration_since(Instant::now())
            };
            if step.is_zero() {
                break;
            }
            if let Ok(Some((_src, SignalMsg::PunchPong {
                from_device_id,
                supports_plaintext,
                ..
            }))) = tokio::time::timeout(step, rx.recv()).await
            {
                result = Some((from_device_id, supports_plaintext));
                break;
            }
        }
        self.waiters.lock().punch_pong.remove(&punch_nonce);
        result
    }

    /// Low-level QUIC dial (supports both `QuicEncrypted` with mandatory 256-bit cert pinning +
    /// client mTLS cert and `QuicPlaintext` over the shared Demux UDP socket).
    async fn dial_quic(
        &self,
        addr: SocketAddr,
        mode: TransportMode,
        expected_fingerprint: &str,
        timeout: Duration,
    ) -> Result<Connection> {
        let connecting = match mode {
            TransportMode::QuicEncrypted => {
                let cfg = build_encrypted_client_config(
                    &self.identity,
                    Some(expected_fingerprint.to_string()),
                )?;
                self.enc_endpoint.connect_with(cfg, addr, "qlink.local")?
            }
            TransportMode::QuicPlaintext => {
                let cfg = build_plaintext_client_config();
                self.plain_endpoint.connect_with(cfg, addr, "qlink.local")?
            }
        };

        tokio::time::timeout(timeout, connecting)
            .await
            .map_err(|_| anyhow!("QUIC handshake to {addr} timed out ({}ms)", timeout.as_millis()))?
            .map_err(|e| anyhow!("QUIC connect to {addr} failed: {e}"))
    }

    /// Smart connector implementing:
    /// 1. IP/IP:Port -> Immediate LAN/Direct connect (zero Rendezvous dependency)
    /// 2. If IP direct fails (or target is a DeviceID) -> Self-hosted Rendezvous:
    ///    - 0..300ms LAN-First candidate race (avoids Hairpin NAT & skips punching on same LAN!)
    ///    - 300ms..2.5s Simultaneous NAT UDP Hole Punching on the shared UDP socket
    ///    - Fallback to Blind UDP Relay (still TLS 1.3 mTLS E2EE in Encrypted QUIC mode!)
    pub async fn connect_smart<F>(
        &self,
        target: &str,
        mut opts: ConnectOptions,
        peers_book: Option<&mut KnownPeersBook>,
        mut on_phase: F,
    ) -> Result<IncomingSession>
    where
        F: FnMut(ConnectPhase),
    {
        // Strict upfront validation of 256-bit cert fingerprint & >=14-char access secret!
        opts.cert_fingerprint = validate_cert_fingerprint_256(&opts.cert_fingerprint)?;
        opts.access_secret = validate_access_secret(&opts.access_secret)?;

        let target = target.trim();
        let parsed_direct = parse_direct_target(target, opts.default_port);

        // Step 1: Direct IP/Host connection attempt first (no Rendezvous needed!).
        let mut fallback_device_id: Option<String> = None;
        let mut fallback_lan_ip: Option<String> = None;

        if let Some(direct_addr) = parsed_direct {
            if let Some(book) = peers_book.as_deref() {
                if let Some(known) = book.find_by_ip(direct_addr.ip()) {
                    fallback_device_id = Some(known.device_id.clone());
                }
            }
            fallback_lan_ip = Some(direct_addr.ip().to_string());

            on_phase(ConnectPhase::TryingLanDirect(direct_addr));
            match self
                .dial_and_auth(direct_addr, LinkKind::LanDirect, &opts, opts.lan_timeout)
                .await
            {
                Ok(inc) => {
                    if let Some(book) = peers_book {
                        book.upsert(
                            inc.session.meta().peer_device_id.clone(),
                            inc.session.meta().peer_name.clone(),
                            inc.session.meta().peer_cert_fingerprint.clone(),
                            Some(direct_addr),
                        );
                        let _ = book.save();
                    }
                    on_phase(ConnectPhase::Connected {
                        device_id: inc.session.meta().peer_device_id.clone(),
                        link: LinkKind::LanDirect,
                        mode: opts.mode,
                        rtt_ms: inc.session.rtt().as_millis() as u64,
                    });
                    return Ok(inc);
                }
                Err(direct_err) => {
                    // Never fall back to Rendezvous/Relay on certificate mismatch or auth rejection!
                    if is_security_or_auth_error(&direct_err) {
                        return Err(direct_err);
                    }
                    if opts.rendezvous.is_none() {
                        return Err(anyhow!(
                            "直连 {direct_addr} 失败（{direct_err}）。若双方不在同一局域网，请配置自建公网 Rendezvous 服务器以启用 NAT 打洞。"
                        ));
                    }
                    tracing::info!(
                        addr = %direct_addr,
                        error = %direct_err,
                        "direct IP connect failed, falling back to Rendezvous P2P hole punching"
                    );
                }
            }
        } else {
            // Target is a DeviceID — try explicit `opts.lan_hint` (`ip:port`) first,
            // then cached LAN addresses from KnownPeersBook (350ms fast path)!
            fallback_device_id = Some(target.to_string());
            let mut lan_candidates: Vec<(SocketAddr, Duration)> = Vec::new();
            if let Some(hint) = opts.lan_hint {
                lan_candidates.push((hint, opts.lan_timeout));
            }
            if let Some(book) = peers_book.as_deref() {
                if let Some(known) = book.find_by_id(target) {
                    for &cached_lan in &known.last_lan_addrs {
                        if !lan_candidates.iter().any(|(a, _)| *a == cached_lan) {
                            lan_candidates.push((cached_lan, Duration::from_millis(350)));
                        }
                    }
                }
            }
            for (cand_addr, cand_timeout) in lan_candidates {
                on_phase(ConnectPhase::TryingLanDirect(cand_addr));
                match self
                    .dial_and_auth(cand_addr, LinkKind::LanDirect, &opts, cand_timeout)
                    .await
                {
                    Ok(inc) => {
                        if let Some(book) = peers_book {
                            book.upsert(
                                inc.session.meta().peer_device_id.clone(),
                                inc.session.meta().peer_name.clone(),
                                inc.session.meta().peer_cert_fingerprint.clone(),
                                Some(cand_addr),
                            );
                            let _ = book.save();
                        }
                        on_phase(ConnectPhase::Connected {
                            device_id: inc.session.meta().peer_device_id.clone(),
                            link: LinkKind::LanDirect,
                            mode: opts.mode,
                            rtt_ms: inc.session.rtt().as_millis() as u64,
                        });
                        return Ok(inc);
                    }
                    Err(err) if is_security_or_auth_error(&err) => {
                        return Err(err);
                    }
                    Err(_) => {}
                }
            }
        }

        // Step 2: Query user-configured self-hosted Rendezvous server for NAT traversal!
        let rendezvous = opts.rendezvous.ok_or_else(|| {
            anyhow!("连接设备 ID `{target}` 需要配置公网 Rendezvous 服务器（--rendezvous），或直接输入局域网 IP 地址。")
        })?;
        *self.rendezvous_addr.lock() = Some(rendezvous);

        on_phase(ConnectPhase::QueryingRendezvous(rendezvous));
        let req_id = self.next_req_id();
        let (lookup_tx, lookup_rx) = oneshot::channel();
        self.waiters.lock().lookup.insert(req_id, lookup_tx);

        let lookup_msg = SignalMsg::Lookup {
            req_id,
            from_device_id: self.identity.device_id.clone(),
            server_key: opts.server_key.clone(),
            target_device_id: fallback_device_id.clone(),
            target_lan_ip: fallback_lan_ip.clone(),
            from_lan_addrs: self.lan_addrs(),
            from_cert_fingerprint: String::new(),
            mode: opts.mode,
        };
        self.hub.send_raw(&lookup_msg.encode()?, rendezvous).await?;

        let lookup_resp = match tokio::time::timeout(Duration::from_secs(3), lookup_rx).await {
            Ok(Ok(msg)) => msg,
            _ => {
                self.waiters.lock().lookup.remove(&req_id);
                bail!("公网 Rendezvous 服务器 {rendezvous} 查询超时");
            }
        };

        let (resolved_id, target_lan_addrs, target_public_addr, punch_nonce) = match lookup_resp {
            SignalMsg::LookupResp {
                ok: true,
                target_device_id,
                target_lan_addrs,
                target_public_addr,
                punch_nonce,
                ..
            } => (
                target_device_id.unwrap_or_else(|| target.to_string()),
                target_lan_addrs,
                target_public_addr,
                punch_nonce,
            ),
            SignalMsg::LookupResp {
                ok: false, error, ..
            } => {
                bail!(
                    "无法定位目标设备：{}",
                    error.unwrap_or_else(|| "设备离线或未注册".into())
                );
            }
            _ => bail!("invalid LookupResp"),
        };

        // Register PunchPong listener for this punch_nonce.
        let (pong_tx, mut pong_rx) = mpsc::channel(16);
        self.waiters.lock().punch_pong.insert(punch_nonce, pong_tx);

        let mut winning: Option<(SocketAddr, LinkKind)> = None;

        // Stage 2A (0..280ms): LAN-First candidate race — skips public NAT punching if on same LAN!
        if !opts.force_relay && !target_lan_addrs.is_empty() {
            on_phase(ConnectPhase::TryingLanCandidates(target_lan_addrs.clone()));
            let lan_ping = SignalMsg::PunchPing {
                punch_nonce,
                from_device_id: self.identity.device_id.clone(),
                is_lan: true,
            }
            .encode()?;

            let deadline = Instant::now() + Duration::from_millis(280);
            for round in 0..3 {
                for &a in &target_lan_addrs {
                    let _ = self.hub.send_raw(&lan_ping, a).await;
                }
                let wait = if round < 2 {
                    Duration::from_millis(80)
                } else {
                    deadline.saturating_duration_since(Instant::now())
                };
                if let Ok(Some((src, _))) = tokio::time::timeout(wait, pong_rx.recv()).await {
                    winning = Some((src, LinkKind::LanDirect));
                    break;
                }
            }
        }

        // Stage 2B: Simultaneous Cross-NAT UDP Hole Punching on the shared UDP socket!
        if !opts.force_relay && winning.is_none() {
            if let Some(pub_addr) = target_public_addr {
                on_phase(ConnectPhase::PunchingNat(pub_addr));
                let wan_ping = SignalMsg::PunchPing {
                    punch_nonce,
                    from_device_id: self.identity.device_id.clone(),
                    is_lan: false,
                }
                .encode()?;

                let deadline = Instant::now() + opts.punch_timeout;
                while Instant::now() < deadline {
                    let _ = self.hub.send_raw(&wan_ping, pub_addr).await;
                    let step = Duration::from_millis(75)
                        .min(deadline.saturating_duration_since(Instant::now()));
                    if let Ok(Some((src, msg))) = tokio::time::timeout(step, pong_rx.recv()).await {
                        let is_lan = matches!(msg, SignalMsg::PunchPong { is_lan: true, .. });
                        winning = Some((
                            src,
                            if is_lan {
                                LinkKind::LanDirect
                            } else {
                                LinkKind::P2pPunch
                            },
                        ));
                        break;
                    }
                }
            }
        }

        self.waiters.lock().punch_pong.remove(&punch_nonce);

        // If LAN race or NAT punch won, dial QUIC right through that verified pinhole!
        if let Some((peer_addr, link_kind)) = winning {
            on_phase(ConnectPhase::Handshaking {
                addr: peer_addr,
                link: link_kind,
                mode: opts.mode,
            });
            match self
                .dial_and_auth(peer_addr, link_kind, &opts, Duration::from_secs(4))
                .await
            {
                Ok(inc) => {
                    if let Some(book) = peers_book {
                        let lan_hint = if link_kind == LinkKind::LanDirect {
                            Some(peer_addr)
                        } else {
                            target_lan_addrs.first().copied()
                        };
                        book.upsert(
                            inc.session.meta().peer_device_id.clone(),
                            inc.session.meta().peer_name.clone(),
                            inc.session.meta().peer_cert_fingerprint.clone(),
                            lan_hint,
                        );
                        let _ = book.save();
                    }
                    on_phase(ConnectPhase::Connected {
                        device_id: inc.session.meta().peer_device_id.clone(),
                        link: link_kind,
                        mode: opts.mode,
                        rtt_ms: inc.session.rtt().as_millis() as u64,
                    });
                    return Ok(inc);
                }
                Err(e) => {
                    if is_security_or_auth_error(&e) {
                        return Err(e);
                    }
                    tracing::warn!(error = %e, addr = %peer_addr, "QUIC dial over punched path failed");
                    if !opts.allow_relay {
                        return Err(e);
                    }
                }
            }
        }

        // Step 3: Transparent Blind UDP Relay fallback (QUIC TLS 1.3 remains full E2EE!).
        if !opts.allow_relay {
            bail!("NAT 打洞失败且已禁用公网中继回退");
        }

        on_phase(ConnectPhase::FallbackRelay(rendezvous));
        let relay_req_id = self.next_req_id();
        let (rtx, rrx) = oneshot::channel();
        self.waiters.lock().relay_req.insert(relay_req_id, rtx);

        let relay_req = SignalMsg::RelayRequest {
            req_id: relay_req_id,
            server_key: opts.server_key.clone(),
            from_device_id: self.identity.device_id.clone(),
            target_device_id: resolved_id.clone(),
        };
        self.hub.send_raw(&relay_req.encode()?, rendezvous).await?;

        let relay_resp = match tokio::time::timeout(Duration::from_secs(3), rrx).await {
            Ok(Ok(msg)) => msg,
            _ => {
                self.waiters.lock().relay_req.remove(&relay_req_id);
                bail!("公网中继分配超时");
            }
        };

        let token_hex = match relay_resp {
            SignalMsg::RelayReady {
                ok: true,
                token_hex,
                ..
            } => token_hex,
            SignalMsg::RelayReady {
                ok: false, error, ..
            } => bail!(
                "公网中继分配失败：{}",
                error.unwrap_or_else(|| "unknown".into())
            ),
            _ => bail!("invalid RelayReady"),
        };

        let token_bytes = hex::decode(&token_hex).context("decode relay token")?;
        if token_bytes.len() != 16 {
            bail!("invalid relay token length");
        }
        let mut token = [0u8; 16];
        token.copy_from_slice(&token_bytes);

        let virtual_peer = self.hub.register_relay_route(rendezvous, token);

        // Bind our side on Rendezvous and give target agent ~100ms to bind its RelayInvite.
        let (btx, brx) = oneshot::channel();
        self.waiters
            .lock()
            .relay_bind
            .insert(token_hex.clone(), btx);
        let bind_msg = SignalMsg::RelayBind {
            token_hex: token_hex.clone(),
            device_id: self.identity.device_id.clone(),
        };
        self.hub.send_raw(&bind_msg.encode()?, rendezvous).await?;
        let _ = tokio::time::timeout(Duration::from_secs(2), brx).await;
        tokio::time::sleep(Duration::from_millis(80)).await;

        on_phase(ConnectPhase::Handshaking {
            addr: rendezvous,
            link: LinkKind::Relay,
            mode: opts.mode,
        });
        let inc = self
            .dial_and_auth(virtual_peer, LinkKind::Relay, &opts, Duration::from_secs(5))
            .await?;

        if let Some(book) = peers_book {
            book.upsert(
                inc.session.meta().peer_device_id.clone(),
                inc.session.meta().peer_name.clone(),
                inc.session.meta().peer_cert_fingerprint.clone(),
                target_lan_addrs.first().copied(),
            );
            let _ = book.save();
        }
        on_phase(ConnectPhase::Connected {
            device_id: inc.session.meta().peer_device_id.clone(),
            link: LinkKind::Relay,
            mode: opts.mode,
            rtt_ms: inc.session.rtt().as_millis() as u64,
        });
        Ok(inc)
    }

    async fn dial_and_auth(
        &self,
        addr: SocketAddr,
        link_kind: LinkKind,
        opts: &ConnectOptions,
        timeout: Duration,
    ) -> Result<IncomingSession> {
        let conn = self
            .dial_quic(addr, opts.mode, &opts.cert_fingerprint, timeout)
            .await?;
        client_authenticate(
            conn,
            link_kind,
            opts.mode,
            &self.identity,
            &opts.cert_fingerprint,
            &opts.access_secret,
            opts.permissions,
        )
        .await
    }
}

fn is_security_or_auth_error(err: &anyhow::Error) -> bool {
    let s = format!("{err:#}");
    let lower = s.to_ascii_lowercase();
    lower.contains("certificate fingerprint mismatch")
        || lower.contains("bad certificate")
        || lower.contains("invalid peer certificate")
        || lower.contains("bad access secret")
        || lower.contains("authentication rejected")
        || s.contains("安全告警")
        || s.contains("认证失败")
        || s.contains("准入密码")
        || s.contains("签名")
        || s.contains("证书指纹")
}

fn classify_incoming_link(remote: SocketAddr) -> LinkKind {
    match remote.ip() {
        IpAddr::V4(v4) if v4.octets()[0] == 240 => LinkKind::Relay,
        IpAddr::V4(v4) if v4.is_private() || v4.is_loopback() || v4.is_link_local() => {
            LinkKind::LanDirect
        }
        IpAddr::V6(v6) if v6.is_loopback() => LinkKind::LanDirect,
        _ => LinkKind::P2pPunch,
    }
}

pub fn parse_direct_target(target: &str, default_port: u16) -> Option<SocketAddr> {
    if let Ok(sa) = target.parse::<SocketAddr>() {
        return Some(sa);
    }
    if let Ok(ip) = target.parse::<IpAddr>() {
        return Some(SocketAddr::new(ip, default_port));
    }
    if target.eq_ignore_ascii_case("localhost") {
        return Some(SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), default_port));
    }
    if let Some(rest) = target.strip_prefix("localhost:") {
        if let Ok(port) = rest.parse::<u16>() {
            return Some(SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), port));
        }
    }
    None
}

/// Zero-config LAN UDP broadcast scanner (finds all agents on the same LAN).
pub async fn discover_lan(discover_port: u16, timeout: Duration) -> Result<Vec<LanAnnounce>> {
    let sock = UdpSocket::bind("0.0.0.0:0").await?;
    sock.set_broadcast(true)?;

    let mut targets = vec![SocketAddr::V4(SocketAddrV4::new(
        Ipv4Addr::BROADCAST,
        discover_port,
    ))];
    targets.push(SocketAddr::V4(SocketAddrV4::new(
        Ipv4Addr::LOCALHOST,
        discover_port,
    )));
    for ip in local_lan_ipv4s() {
        let oct = ip.octets();
        let bcast = Ipv4Addr::new(oct[0], oct[1], oct[2], 255);
        let addr = SocketAddr::V4(SocketAddrV4::new(bcast, discover_port));
        if !targets.contains(&addr) {
            targets.push(addr);
        }
    }

    for t in &targets {
        let _ = sock.send_to(LAN_DISCOVER_MAGIC, *t).await;
    }

    let deadline = Instant::now() + timeout;
    let mut seen: HashMap<String, LanAnnounce> = HashMap::new();
    let mut buf = [0u8; 2048];
    loop {
        let rem = deadline.saturating_duration_since(Instant::now());
        if rem.is_zero() {
            break;
        }
        match tokio::time::timeout(rem, sock.recv_from(&mut buf)).await {
            Ok(Ok((n, src))) => {
                if let Ok(mut ann) = serde_json::from_slice::<LanAnnounce>(&buf[..n]) {
                    ann.host_ip = src.ip().to_string();
                    seen.insert(ann.device_id.clone(), ann);
                }
            }
            _ => break,
        }
    }

    Ok(seen.into_values().collect())
}
