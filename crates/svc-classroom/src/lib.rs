//! Electronic Classroom (1-to-N) scenario module on top of the unified QLink core.
//!
//! Includes:
//! - Upgraded LAN UDP Multicast broadcaster/receiver using `qlink_proto::framepkt` (with XOR FEC!)
//! - Classroom roster, student registration, sign-in password check, and hand-raise state

use std::collections::HashMap;
use std::net::{Ipv4Addr, SocketAddr, SocketAddrV4};
use std::sync::Arc;
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::{Duration, Instant};

use anyhow::{Result, bail};
use bytes::Bytes;
use parking_lot::RwLock;
use qlink_proto::channel::STREAM_BROADCAST;
use qlink_proto::framepkt::{FrameReassembler, ReassembledFrame, packetize_frame};
use serde::{Deserialize, Serialize};
use tokio::net::UdpSocket;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StudentRecord {
    pub device_id: String,
    pub name: String,
    pub student_no: String,
    pub location: String,
    pub online: bool,
    pub hand_raised: bool,
    pub multicast_active: bool,
}

#[derive(Default)]
pub struct ClassroomRoster {
    students: RwLock<HashMap<String, StudentRecord>>,
    sign_password: RwLock<String>,
}

impl ClassroomRoster {
    pub fn new(sign_password: String) -> Self {
        Self {
            students: RwLock::new(HashMap::new()),
            sign_password: RwLock::new(sign_password),
        }
    }

    pub fn verify_sign_password(&self, provided: &str) -> bool {
        let want = self.sign_password.read();
        want.is_empty() || *want == provided
    }

    pub fn upsert(&self, rec: StudentRecord) {
        self.students.write().insert(rec.device_id.clone(), rec);
    }

    pub fn set_hand(&self, device_id: &str, raised: bool) {
        if let Some(st) = self.students.write().get_mut(device_id) {
            st.hand_raised = raised;
        }
    }

    pub fn list(&self) -> Vec<StudentRecord> {
        let mut out: Vec<_> = self.students.read().values().cloned().collect();
        out.sort_by(|a, b| a.location.cmp(&b.location).then_with(|| a.name.cmp(&b.name)));
        out
    }
}

/// LAN UDP Multicast sender using unified `framepkt` fragmentation + optional XOR FEC.
/// Teacher sends 1 copy -> switch replicates to 50+ student machines!
pub struct MulticastSender {
    socket: UdpSocket,
    target: SocketAddr,
    mtu: usize,
    fec_group_size: u8,
    seq: AtomicU32,
}

impl MulticastSender {
    pub async fn new(group: Ipv4Addr, port: u16, mtu: usize, fec_group_size: u8) -> Result<Self> {
        if !group.is_multicast() {
            bail!("{group} is not an IPv4 multicast address");
        }
        let std_sock = socket2::Socket::new(
            socket2::Domain::IPV4,
            socket2::Type::DGRAM,
            Some(socket2::Protocol::UDP),
        )?;
        let _ = std_sock.set_send_buffer_size(4 * 1024 * 1024);
        let _ = std_sock.set_multicast_ttl_v4(1);
        let _ = std_sock.set_multicast_loop_v4(true);
        std_sock.set_nonblocking(true)?;
        std_sock.bind(&SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::UNSPECIFIED, 0)).into())?;

        Ok(Self {
            socket: UdpSocket::from_std(std_sock.into())?,
            target: SocketAddr::V4(SocketAddrV4::new(group, port)),
            mtu: mtu.clamp(512, 1400),
            fec_group_size,
            seq: AtomicU32::new(1),
        })
    }

    pub async fn send_frame(&self, source_id: &str, payload: &[u8]) -> Result<usize> {
        let frame_id = self.seq.fetch_add(1, Ordering::Relaxed);
        let packets = packetize_frame(
            frame_id,
            STREAM_BROADCAST,
            source_id,
            payload,
            self.mtu,
            self.fec_group_size,
        )?;
        let count = packets.len();
        for pkt in packets {
            self.socket.send_to(&pkt, self.target).await?;
        }
        Ok(count)
    }
}

/// LAN UDP Multicast receiver with automatic XOR FEC frame reassembly.
pub struct MulticastReceiver {
    rx: tokio::sync::mpsc::Receiver<ReassembledFrame>,
    last_frame: Arc<RwLock<Option<Instant>>>,
}

impl MulticastReceiver {
    pub async fn join(group: Ipv4Addr, port: u16) -> Result<Self> {
        if !group.is_multicast() {
            bail!("{group} is not an IPv4 multicast address");
        }
        let std_sock = socket2::Socket::new(
            socket2::Domain::IPV4,
            socket2::Type::DGRAM,
            Some(socket2::Protocol::UDP),
        )?;
        let _ = std_sock.set_reuse_address(true);
        let _ = std_sock.set_recv_buffer_size(8 * 1024 * 1024);
        std_sock.set_nonblocking(true)?;
        std_sock.bind(&SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::UNSPECIFIED, port)).into())?;
        std_sock.join_multicast_v4(&group, &Ipv4Addr::UNSPECIFIED)?;

        let socket = UdpSocket::from_std(std_sock.into())?;
        let (tx, rx) = tokio::sync::mpsc::channel(16);
        let last_frame = Arc::new(RwLock::new(None));
        let lf = last_frame.clone();

        tokio::spawn(async move {
            let mut reassembler = FrameReassembler::new(16, Duration::from_secs(2));
            let mut buf = vec![0u8; 65_536];
            let mut last_evict = Instant::now();
            loop {
                let Ok((n, _)) = socket.recv_from(&mut buf).await else {
                    continue;
                };
                if let Some(frame) = reassembler.push(&buf[..n]) {
                    *lf.write() = Some(Instant::now());
                    let _ = tx.try_send(frame);
                }
                if last_evict.elapsed() >= Duration::from_millis(500) {
                    reassembler.evict_expired();
                    last_evict = Instant::now();
                }
            }
        });

        Ok(Self { rx, last_frame })
    }

    pub async fn recv_frame(&mut self) -> Option<ReassembledFrame> {
        self.rx.recv().await
    }

    pub fn last_frame_time(&self) -> Option<Instant> {
        *self.last_frame.read()
    }
}

/// Helper to wrap a raw frame payload into `Bytes` for broadcasting.
pub fn frame_bytes(data: impl Into<Bytes>) -> Bytes {
    data.into()
}
