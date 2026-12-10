//! Single-UDP-socket first-byte demultiplexer (`DemuxUdpHub`) implementing `quinn::AsyncUdpSocket`.
//!
//! One physical `UdpSocket` (one local port = one NAT mapping) simultaneously serves:
//! - STUN Binding / NAT discovery (`0x00..0x03` + magic cookie)
//! - P2P Signaling & Simultaneous Hole Punching (`0x12`)
//! - Blind UDP Relay encapsulation (`0x13` + 16-byte token -> re-dispatched into QUIC!)
//! - Standard Encrypted QUIC (`0x40..0x7F` / `0xC0..0xFF`, fixed bit = 1)
//! - Plaintext Unencrypted QUIC (`0x10` prefix stripped before `quinn::Endpoint`)

use std::collections::HashMap;
use std::fmt::{self, Debug};
use std::future::Future;
use std::io::{self, IoSliceMut};
use std::net::{Ipv4Addr, SocketAddr, SocketAddrV4};
use std::pin::Pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicU16, Ordering};
use std::task::{Context, Poll};

use bytes::Bytes;
use parking_lot::RwLock;
use qlink_proto::stun::is_stun_packet;
use qlink_proto::{DEMUX_P2P_SIGNAL, DEMUX_PLAINTEXT_QUIC, DEMUX_RELAY_DATA};
use quinn::{AsyncUdpSocket, UdpPoller};
use quinn_udp::{RecvMeta, Transmit};
use tokio::net::UdpSocket;
use tokio::sync::mpsc;

const CHANNEL_CAP: usize = 2048;

#[derive(Default)]
struct RelayTable {
    /// Virtual peer addr (`240.0.x.y:port`) -> `(real_rendezvous_addr, token_bytes)`
    by_virtual: HashMap<SocketAddr, (SocketAddr, [u8; 16])>,
    /// `token_bytes` -> virtual peer addr
    by_token: HashMap<[u8; 16], SocketAddr>,
}

pub struct DemuxUdpHub {
    socket: Arc<UdpSocket>,
    local_addr: SocketAddr,
    relay_table: Arc<RwLock<RelayTable>>,
    next_virtual_slot: AtomicU16,
    enc_socket: Arc<DemuxAsyncUdpSocket>,
    plain_socket: Arc<DemuxAsyncUdpSocket>,
    stun_rx: tokio::sync::Mutex<mpsc::Receiver<(SocketAddr, Bytes)>>,
    signal_rx: tokio::sync::Mutex<mpsc::Receiver<(SocketAddr, Bytes)>>,
}

impl DemuxUdpHub {
    pub async fn bind(bind_addr: SocketAddr) -> io::Result<Arc<Self>> {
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

        let (enc_tx, enc_rx) = mpsc::channel(CHANNEL_CAP);
        let (plain_tx, plain_rx) = mpsc::channel(CHANNEL_CAP);
        let (stun_tx, stun_rx) = mpsc::channel(256);
        let (signal_tx, signal_rx) = mpsc::channel(512);

        let relay_table = Arc::new(RwLock::new(RelayTable::default()));

        let enc_socket = Arc::new(DemuxAsyncUdpSocket {
            socket: socket.clone(),
            local_addr,
            prefix: None,
            relay_table: relay_table.clone(),
            rx: parking_lot::Mutex::new(enc_rx),
        });
        let plain_socket = Arc::new(DemuxAsyncUdpSocket {
            socket: socket.clone(),
            local_addr,
            prefix: Some(DEMUX_PLAINTEXT_QUIC),
            relay_table: relay_table.clone(),
            rx: parking_lot::Mutex::new(plain_rx),
        });

        // Single background demultiplexing reader loop.
        let r_sock = socket.clone();
        let r_relay = relay_table.clone();
        tokio::spawn(async move {
            let mut buf = vec![0u8; 65_536];
            loop {
                let (n, src) = match r_sock.recv_from(&mut buf).await {
                    Ok(v) => v,
                    Err(e) => {
                        if e.kind() == io::ErrorKind::ConnectionReset {
                            // Windows WSAECONNRESET on ICMP port unreachable; ignore and keep reading.
                            continue;
                        }
                        tracing::debug!(error = %e, "demux udp recv error");
                        tokio::time::sleep(std::time::Duration::from_millis(5)).await;
                        continue;
                    }
                };
                if n == 0 {
                    continue;
                }
                let pkt = &buf[..n];
                dispatch_packet(
                    pkt,
                    src,
                    &r_relay,
                    &stun_tx,
                    &signal_tx,
                    &enc_tx,
                    &plain_tx,
                    false,
                );
            }
        });

        Ok(Arc::new(Self {
            socket,
            local_addr,
            relay_table,
            next_virtual_slot: AtomicU16::new(1),
            enc_socket,
            plain_socket,
            stun_rx: tokio::sync::Mutex::new(stun_rx),
            signal_rx: tokio::sync::Mutex::new(signal_rx),
        }))
    }

    pub fn local_addr(&self) -> SocketAddr {
        self.local_addr
    }

    pub fn encrypted_quic_socket(&self) -> Arc<dyn AsyncUdpSocket> {
        self.enc_socket.clone()
    }

    pub fn plaintext_quic_socket(&self) -> Arc<dyn AsyncUdpSocket> {
        self.plain_socket.clone()
    }

    pub async fn send_raw(&self, data: &[u8], to: SocketAddr) -> io::Result<usize> {
        self.socket.send_to(data, to).await
    }

    pub async fn recv_stun(&self) -> Option<(SocketAddr, Bytes)> {
        self.stun_rx.lock().await.recv().await
    }

    pub async fn recv_signal(&self) -> Option<(SocketAddr, Bytes)> {
        self.signal_rx.lock().await.recv().await
    }

    /// Register a blind UDP relay route and return a synthetic virtual `SocketAddr`
    /// that `quinn` can dial/accept transparently over the relay!
    pub fn register_relay_route(&self, relay_server: SocketAddr, token: [u8; 16]) -> SocketAddr {
        let mut table = self.relay_table.write();
        if let Some(&existing) = table.by_token.get(&token) {
            return existing;
        }
        let slot = self.next_virtual_slot.fetch_add(1, Ordering::Relaxed);
        let hi = (slot >> 8) as u8;
        let lo = (slot & 0xff) as u8;
        let virtual_addr = SocketAddr::V4(SocketAddrV4::new(
            Ipv4Addr::new(240, 0, hi, lo.max(1)),
            30_000u16.wrapping_add(slot),
        ));
        table
            .by_virtual
            .insert(virtual_addr, (relay_server, token));
        table.by_token.insert(token, virtual_addr);
        virtual_addr
    }
}

#[allow(clippy::too_many_arguments)]
fn dispatch_packet(
    pkt: &[u8],
    src: SocketAddr,
    relay_table: &RwLock<RelayTable>,
    stun_tx: &mpsc::Sender<(SocketAddr, Bytes)>,
    signal_tx: &mpsc::Sender<(SocketAddr, Bytes)>,
    enc_tx: &mpsc::Sender<(SocketAddr, Bytes)>,
    plain_tx: &mpsc::Sender<(SocketAddr, Bytes)>,
    from_relay: bool,
) {
    if pkt.is_empty() {
        return;
    }
    if !from_relay && is_stun_packet(pkt) {
        let _ = stun_tx.try_send((src, Bytes::copy_from_slice(pkt)));
        return;
    }
    match pkt[0] {
        DEMUX_P2P_SIGNAL if !from_relay => {
            let _ = signal_tx.try_send((src, Bytes::copy_from_slice(pkt)));
        }
        DEMUX_RELAY_DATA if !from_relay && pkt.len() > 17 => {
            let mut token = [0u8; 16];
            token.copy_from_slice(&pkt[1..17]);
            let inner = &pkt[17..];
            let virtual_src = {
                let table = relay_table.read();
                table.by_token.get(&token).copied()
            };
            if let Some(vsrc) = virtual_src {
                dispatch_packet(
                    inner,
                    vsrc,
                    relay_table,
                    stun_tx,
                    signal_tx,
                    enc_tx,
                    plain_tx,
                    true,
                );
            }
        }
        DEMUX_PLAINTEXT_QUIC if pkt.len() > 1 => {
            let _ = plain_tx.try_send((src, Bytes::copy_from_slice(&pkt[1..])));
        }
        first if (first & 0x40) != 0 => {
            // Standard QUIC packet (fixed bit = 1): 0x40..0x7F (1-RTT) or 0xC0..0xFF (Long header).
            let _ = enc_tx.try_send((src, Bytes::copy_from_slice(pkt)));
        }
        _ => {}
    }
}

struct DemuxAsyncUdpSocket {
    socket: Arc<UdpSocket>,
    local_addr: SocketAddr,
    prefix: Option<u8>,
    relay_table: Arc<RwLock<RelayTable>>,
    rx: parking_lot::Mutex<mpsc::Receiver<(SocketAddr, Bytes)>>,
}

impl Debug for DemuxAsyncUdpSocket {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("DemuxAsyncUdpSocket")
            .field("local_addr", &self.local_addr)
            .field("prefix", &self.prefix)
            .finish()
    }
}

struct DemuxPoller {
    socket: Arc<UdpSocket>,
    fut: Option<Pin<Box<dyn Future<Output = io::Result<()>> + Send + Sync>>>,
}

impl Debug for DemuxPoller {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("DemuxPoller").finish()
    }
}

impl UdpPoller for DemuxPoller {
    fn poll_writable(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        if self.fut.is_none() {
            let sock = self.socket.clone();
            self.fut = Some(Box::pin(async move { sock.writable().await }));
        }
        let res = self.fut.as_mut().unwrap().as_mut().poll(cx);
        if res.is_ready() {
            self.fut = None;
        }
        res
    }
}

impl AsyncUdpSocket for DemuxAsyncUdpSocket {
    fn create_io_poller(self: Arc<Self>) -> Pin<Box<dyn UdpPoller>> {
        Box::pin(DemuxPoller {
            socket: self.socket.clone(),
            fut: None,
        })
    }

    fn try_send(&self, transmit: &Transmit) -> io::Result<()> {
        let relay_info = {
            let table = self.relay_table.read();
            table.by_virtual.get(&transmit.destination).copied()
        };

        if let Some((relay_addr, token)) = relay_info {
            let extra = 17 + usize::from(self.prefix.is_some());
            let mut framed = Vec::with_capacity(extra + transmit.contents.len());
            framed.push(DEMUX_RELAY_DATA);
            framed.extend_from_slice(&token);
            if let Some(p) = self.prefix {
                framed.push(p);
            }
            framed.extend_from_slice(transmit.contents);
            self.socket.try_send_to(&framed, relay_addr).map(|_| ())
        } else if let Some(p) = self.prefix {
            let mut framed = Vec::with_capacity(1 + transmit.contents.len());
            framed.push(p);
            framed.extend_from_slice(transmit.contents);
            self.socket
                .try_send_to(&framed, transmit.destination)
                .map(|_| ())
        } else {
            self.socket
                .try_send_to(transmit.contents, transmit.destination)
                .map(|_| ())
        }
    }

    fn poll_recv(
        &self,
        cx: &mut Context<'_>,
        bufs: &mut [IoSliceMut<'_>],
        meta: &mut [RecvMeta],
    ) -> Poll<io::Result<usize>> {
        if bufs.is_empty() || meta.is_empty() {
            return Poll::Ready(Ok(0));
        }
        let mut rx = self.rx.lock();
        let mut count = 0;
        while count < bufs.len().min(meta.len()) {
            match rx.poll_recv(cx) {
                Poll::Ready(Some((addr, data))) => {
                    let n = data.len().min(bufs[count].len());
                    bufs[count][..n].copy_from_slice(&data[..n]);
                    meta[count] = RecvMeta {
                        addr,
                        len: n,
                        stride: n,
                        ecn: None,
                        dst_ip: None,
                    };
                    count += 1;
                    // After receiving the first packet, drain opportunistically without re-blocking.
                    if count == 1 {
                        while count < bufs.len().min(meta.len()) {
                            match rx.try_recv() {
                                Ok((a2, d2)) => {
                                    let n2 = d2.len().min(bufs[count].len());
                                    bufs[count][..n2].copy_from_slice(&d2[..n2]);
                                    meta[count] = RecvMeta {
                                        addr: a2,
                                        len: n2,
                                        stride: n2,
                                        ecn: None,
                                        dst_ip: None,
                                    };
                                    count += 1;
                                }
                                Err(_) => break,
                            }
                        }
                        break;
                    }
                }
                Poll::Ready(None) => {
                    return Poll::Ready(Err(io::Error::new(
                        io::ErrorKind::BrokenPipe,
                        "demux channel closed",
                    )));
                }
                Poll::Pending => {
                    return Poll::Pending;
                }
            }
        }
        Poll::Ready(Ok(count))
    }

    fn local_addr(&self) -> io::Result<SocketAddr> {
        Ok(self.local_addr)
    }

    fn max_transmit_segments(&self) -> usize {
        1
    }

    fn max_receive_segments(&self) -> usize {
        1
    }

    fn may_fragment(&self) -> bool {
        false
    }
}
