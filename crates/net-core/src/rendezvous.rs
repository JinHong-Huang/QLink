//! Self-hosted Rendezvous Server combining in ONE single UDP port:
//! 1. RFC 5389 STUN Binding Responder (discover public NAT reflexive IP:port)
//! 2. Device Registry & Signaling (lookup by DeviceID OR unique LAN IP, simultaneous PunchTrigger)
//! 3. Blind UDP Relay (forwards opaque `[0x13][token: 16B][payload]` between paired endpoints;
//!    in Encrypted QUIC mode, the relay CANNOT decrypt traffic!)

use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::Result;
use parking_lot::RwLock;
use qlink_proto::signaling::SignalMsg;
use qlink_proto::stun::{build_binding_response, is_stun_packet, parse_binding_request};
use qlink_proto::{DEMUX_P2P_SIGNAL, DEMUX_RELAY_DATA};
use rand::RngCore;
use tokio::net::UdpSocket;

#[derive(Debug, Clone)]
struct RegisteredDevice {
    device_id: String,
    name: String,
    cert_fingerprint: String,
    lan_addrs: Vec<SocketAddr>,
    public_addr: SocketAddr,
    supports_plaintext: bool,
    last_seen: Instant,
}

#[derive(Debug, Default)]
struct RelaySlot {
    peer_a: Option<SocketAddr>,
    peer_b: Option<SocketAddr>,
    last_active: Option<Instant>,
}

#[derive(Default)]
struct State {
    devices: HashMap<String, RegisteredDevice>,
    relays: HashMap<[u8; 16], RelaySlot>,
}

pub struct RendezvousServer {
    socket: Arc<UdpSocket>,
    local_addr: SocketAddr,
    server_key: String,
    allow_relay: bool,
    state: Arc<RwLock<State>>,
}

impl RendezvousServer {
    pub async fn bind(
        bind_addr: SocketAddr,
        server_key: String,
        allow_relay: bool,
    ) -> Result<Arc<Self>> {
        let std_sock = socket2::Socket::new(
            socket2::Domain::IPV4,
            socket2::Type::DGRAM,
            Some(socket2::Protocol::UDP),
        )?;
        let _ = std_sock.set_recv_buffer_size(4 * 1024 * 1024);
        let _ = std_sock.set_send_buffer_size(4 * 1024 * 1024);
        std_sock.set_nonblocking(true)?;
        std_sock.bind(&bind_addr.into())?;

        let socket = Arc::new(UdpSocket::from_std(std_sock.into())?);
        let local_addr = socket.local_addr()?;

        let srv = Arc::new(Self {
            socket,
            local_addr,
            server_key,
            allow_relay,
            state: Arc::new(RwLock::new(State::default())),
        });

        srv.spawn_cleanup_loop();
        Ok(srv)
    }

    pub fn local_addr(&self) -> SocketAddr {
        self.local_addr
    }

    pub fn online_count(&self) -> usize {
        self.state.read().devices.len()
    }

    fn spawn_cleanup_loop(self: &Arc<Self>) {
        let state = self.state.clone();
        tokio::spawn(async move {
            let mut interval = tokio::time::interval(Duration::from_secs(30));
            loop {
                interval.tick().await;
                let now = Instant::now();
                let mut st = state.write();
                st.devices
                    .retain(|_, d| now.saturating_duration_since(d.last_seen) < Duration::from_secs(90));
                st.relays.retain(|_, slot| {
                    slot.last_active
                        .map(|t| now.saturating_duration_since(t) < Duration::from_secs(120))
                        .unwrap_or(false)
                });
            }
        });
    }

    /// Run the single-UDP-port packet processing loop (STUN + Signaling + Blind UDP Relay).
    pub async fn run(self: Arc<Self>) -> Result<()> {
        let mut buf = vec![0u8; 65_536];
        loop {
            let (n, src) = match self.socket.recv_from(&mut buf).await {
                Ok(v) => v,
                Err(e) => {
                    if e.kind() == std::io::ErrorKind::ConnectionReset {
                        continue;
                    }
                    tracing::warn!(error = %e, "rendezvous recv error");
                    continue;
                }
            };
            if n == 0 {
                continue;
            }
            let pkt = &buf[..n];

            // 1. Standard RFC 5389 STUN Binding Request
            if is_stun_packet(pkt) {
                if let Ok(tx_id) = parse_binding_request(pkt) {
                    let resp = build_binding_response(tx_id, src);
                    let _ = self.socket.send_to(&resp, src).await;
                }
                continue;
            }

            match pkt[0] {
                // 2. Blind UDP Relay forwarding: `[0x13][token: 16B][opaque QUIC payload...]`
                DEMUX_RELAY_DATA if self.allow_relay && pkt.len() > 17 => {
                    let mut token = [0u8; 16];
                    token.copy_from_slice(&pkt[1..17]);
                    let dst = {
                        let mut st = self.state.write();
                        if let Some(slot) = st.relays.get_mut(&token) {
                            slot.last_active = Some(Instant::now());
                            if slot.peer_a == Some(src) {
                                slot.peer_b
                            } else if slot.peer_b == Some(src) {
                                slot.peer_a
                            } else if slot.peer_a.is_none() {
                                slot.peer_a = Some(src);
                                slot.peer_b
                            } else if slot.peer_b.is_none() {
                                slot.peer_b = Some(src);
                                slot.peer_a
                            } else {
                                None
                            }
                        } else {
                            None
                        }
                    };
                    if let Some(dst_addr) = dst {
                        let _ = self.socket.send_to(pkt, dst_addr).await;
                    }
                }
                // 3. P2P Signaling & Coordination
                DEMUX_P2P_SIGNAL => {
                    if let Ok(msg) = SignalMsg::decode(pkt) {
                        self.handle_signal(src, msg).await;
                    }
                }
                _ => {}
            }
        }
    }

    fn key_ok(&self, provided: &str) -> bool {
        self.server_key.is_empty() || self.server_key == provided
    }

    async fn handle_signal(&self, src: SocketAddr, msg: SignalMsg) {
        match msg {
            SignalMsg::Register {
                device_id,
                name,
                server_key,
                cert_fingerprint,
                lan_addrs,
                supports_plaintext,
            } => {
                if !self.key_ok(&server_key) {
                    let ack = SignalMsg::RegisterAck {
                        ok: false,
                        observed_addr: None,
                        error: Some("服务器接入 Key 错误".to_string()),
                    };
                    if let Ok(raw) = ack.encode() {
                        let _ = self.socket.send_to(&raw, src).await;
                    }
                    return;
                }
                tracing::debug!(device_id = %device_id, public = %src, "device registered");
                self.state.write().devices.insert(
                    device_id.clone(),
                    RegisteredDevice {
                        device_id,
                        name,
                        cert_fingerprint,
                        lan_addrs,
                        public_addr: src,
                        supports_plaintext,
                        last_seen: Instant::now(),
                    },
                );
                let ack = SignalMsg::RegisterAck {
                    ok: true,
                    observed_addr: Some(src),
                    error: None,
                };
                if let Ok(raw) = ack.encode() {
                    let _ = self.socket.send_to(&raw, src).await;
                }
            }

            SignalMsg::Lookup {
                req_id,
                from_device_id,
                server_key,
                target_device_id,
                target_lan_ip,
                from_lan_addrs,
                mode,
                ..
            } => {
                if !self.key_ok(&server_key) {
                    let resp = SignalMsg::LookupResp {
                        req_id,
                        ok: false,
                        target_device_id: None,
                        target_name: None,
                        target_cert_fingerprint: None,
                        target_lan_addrs: vec![],
                        target_public_addr: None,
                        supports_plaintext: false,
                        punch_nonce: 0,
                        error: Some("服务器接入 Key 错误".to_string()),
                    };
                    if let Ok(raw) = resp.encode() {
                        let _ = self.socket.send_to(&raw, src).await;
                    }
                    return;
                }

                let found = {
                    let st = self.state.read();
                    if let Some(ref tid) = target_device_id {
                        st.devices.get(tid).cloned().ok_or_else(|| {
                            format!("目标设备 {tid} 未在线或未注册到此服务器")
                        })
                    } else if let Some(ref lan_ip) = target_lan_ip {
                        let matches: Vec<&RegisteredDevice> = st
                            .devices
                            .values()
                            .filter(|d| {
                                d.lan_addrs
                                    .iter()
                                    .any(|a| a.ip().to_string() == *lan_ip)
                                    || d.public_addr.ip().to_string() == *lan_ip
                            })
                            .collect();
                        match matches.len() {
                            1 => Ok(matches[0].clone()),
                            0 => Err(format!(
                                "未找到内网 IP 为 {lan_ip} 的在线设备，请改用设备 ID 连接"
                            )),
                            n => Err(format!(
                                "有 {n} 台在线设备具有相同内网 IP ({lan_ip})，请改用设备 ID 精确连接"
                            )),
                        }
                    } else {
                        Err("缺少目标设备 ID 或 IP".to_string())
                    }
                };

                match found {
                    Ok(target) => {
                        let mut nb = [0u8; 8];
                        rand::rng().fill_bytes(&mut nb);
                        let punch_nonce = u64::from_be_bytes(nb);

                        // Push PunchTrigger to target agent so BOTH sides punch simultaneously!
                        let trigger = SignalMsg::PunchTrigger {
                            punch_nonce,
                            peer_device_id: from_device_id,
                            peer_lan_addrs: from_lan_addrs,
                            peer_public_addr: src,
                            mode,
                        };
                        if let Ok(raw) = trigger.encode() {
                            let _ = self.socket.send_to(&raw, target.public_addr).await;
                        }

                        let resp = SignalMsg::LookupResp {
                            req_id,
                            ok: true,
                            target_device_id: Some(target.device_id),
                            target_name: Some(target.name),
                            target_cert_fingerprint: Some(target.cert_fingerprint),
                            target_lan_addrs: target.lan_addrs,
                            target_public_addr: Some(target.public_addr),
                            supports_plaintext: target.supports_plaintext,
                            punch_nonce,
                            error: None,
                        };
                        if let Ok(raw) = resp.encode() {
                            let _ = self.socket.send_to(&raw, src).await;
                        }
                    }
                    Err(err_msg) => {
                        let resp = SignalMsg::LookupResp {
                            req_id,
                            ok: false,
                            target_device_id: None,
                            target_name: None,
                            target_cert_fingerprint: None,
                            target_lan_addrs: vec![],
                            target_public_addr: None,
                            supports_plaintext: false,
                            punch_nonce: 0,
                            error: Some(err_msg),
                        };
                        if let Ok(raw) = resp.encode() {
                            let _ = self.socket.send_to(&raw, src).await;
                        }
                    }
                }
            }

            SignalMsg::RelayRequest {
                req_id,
                server_key,
                from_device_id,
                target_device_id,
            } => {
                if !self.allow_relay {
                    let resp = SignalMsg::RelayReady {
                        req_id,
                        ok: false,
                        token_hex: String::new(),
                        error: Some("此服务器已禁用中继转发".into()),
                    };
                    if let Ok(raw) = resp.encode() {
                        let _ = self.socket.send_to(&raw, src).await;
                    }
                    return;
                }
                if !self.key_ok(&server_key) {
                    let resp = SignalMsg::RelayReady {
                        req_id,
                        ok: false,
                        token_hex: String::new(),
                        error: Some("服务器接入 Key 错误".into()),
                    };
                    if let Ok(raw) = resp.encode() {
                        let _ = self.socket.send_to(&raw, src).await;
                    }
                    return;
                }

                let target_pub = {
                    self.state
                        .read()
                        .devices
                        .get(&target_device_id)
                        .map(|d| d.public_addr)
                };
                let Some(target_addr) = target_pub else {
                    let resp = SignalMsg::RelayReady {
                        req_id,
                        ok: false,
                        token_hex: String::new(),
                        error: Some(format!("目标设备 {target_device_id} 不在线")),
                    };
                    if let Ok(raw) = resp.encode() {
                        let _ = self.socket.send_to(&raw, src).await;
                    }
                    return;
                };

                let mut token = [0u8; 16];
                rand::rng().fill_bytes(&mut token);
                let token_hex = hex::encode(token);

                self.state.write().relays.insert(
                    token,
                    RelaySlot {
                        peer_a: Some(src),
                        peer_b: Some(target_addr),
                        last_active: Some(Instant::now()),
                    },
                );

                // Invite target agent to bind this relay slot.
                let invite = SignalMsg::RelayInvite {
                    token_hex: token_hex.clone(),
                    peer_device_id: from_device_id,
                };
                if let Ok(raw) = invite.encode() {
                    let _ = self.socket.send_to(&raw, target_addr).await;
                }

                let ready = SignalMsg::RelayReady {
                    req_id,
                    ok: true,
                    token_hex,
                    error: None,
                };
                if let Ok(raw) = ready.encode() {
                    let _ = self.socket.send_to(&raw, src).await;
                }
            }

            SignalMsg::RelayBind { token_hex, .. } => {
                let mut ok = false;
                if let Ok(tb) = hex::decode(&token_hex) {
                    if tb.len() == 16 {
                        let mut token = [0u8; 16];
                        token.copy_from_slice(&tb);
                        let mut st = self.state.write();
                        if let Some(slot) = st.relays.get_mut(&token) {
                            slot.last_active = Some(Instant::now());
                            if slot.peer_a != Some(src) && slot.peer_b != Some(src) {
                                if slot.peer_a.is_none() {
                                    slot.peer_a = Some(src);
                                } else {
                                    slot.peer_b = Some(src);
                                }
                            }
                            ok = true;
                        }
                    }
                }
                let ack = SignalMsg::RelayBindAck { token_hex, ok };
                if let Ok(raw) = ack.encode() {
                    let _ = self.socket.send_to(&raw, src).await;
                }
            }

            _ => {}
        }
    }
}
