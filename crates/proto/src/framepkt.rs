//! Unified media frame packetization + optional XOR Group FEC.
//!
//! Shared identically across:
//! - QUIC RFC 9221 Unreliable Datagrams (both Encrypted and Plaintext QUIC)
//! - LAN UDP Multicast (`qlink-classroom`)

use std::collections::HashMap;
use std::time::{Duration, Instant};

use bytes::{BufMut, Bytes, BytesMut};

use crate::ProtoError;

pub const FRAME_PKT_VERSION: u8 = 1;
pub const FRAME_HEADER_LEN: usize = 16;
const FLAG_PARITY: u8 = 0x01;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FramePacket {
    pub stream_tag: u8,
    pub is_parity: bool,
    pub fec_group_size: u8,
    pub frame_id: u32,
    /// For data packets: `0..total_data`. For parity packets: group index `0..num_groups`.
    pub shard_idx: u16,
    pub total_data: u16,
    /// Original unpadded payload length (for parity shards: XOR of original lengths in the group).
    pub orig_len: u16,
    pub source_id: String,
    pub payload: Bytes,
}

impl FramePacket {
    pub fn encode(&self) -> Bytes {
        let src = self.source_id.as_bytes();
        let src_len = src.len().min(u16::MAX as usize);
        let mut buf = BytesMut::with_capacity(FRAME_HEADER_LEN + src_len + self.payload.len());
        buf.put_u8(FRAME_PKT_VERSION);
        buf.put_u8(self.stream_tag);
        buf.put_u8(if self.is_parity { FLAG_PARITY } else { 0 });
        buf.put_u8(self.fec_group_size);
        buf.put_u32(self.frame_id);
        buf.put_u16(self.shard_idx);
        buf.put_u16(self.total_data);
        buf.put_u16(self.orig_len);
        buf.put_u16(src_len as u16);
        buf.put_slice(&src[..src_len]);
        buf.put_slice(&self.payload);
        buf.freeze()
    }

    pub fn decode(data: &[u8]) -> Result<Self, ProtoError> {
        if data.len() < FRAME_HEADER_LEN {
            return Err(ProtoError::TooShort);
        }
        if data[0] != FRAME_PKT_VERSION {
            return Err(ProtoError::InvalidHeader);
        }
        let stream_tag = data[1];
        let is_parity = (data[2] & FLAG_PARITY) != 0;
        let fec_group_size = data[3];
        let frame_id = u32::from_be_bytes([data[4], data[5], data[6], data[7]]);
        let shard_idx = u16::from_be_bytes([data[8], data[9]]);
        let total_data = u16::from_be_bytes([data[10], data[11]]);
        let orig_len = u16::from_be_bytes([data[12], data[13]]);
        let src_len = u16::from_be_bytes([data[14], data[15]]) as usize;
        if data.len() < FRAME_HEADER_LEN + src_len {
            return Err(ProtoError::TooShort);
        }
        let source_id =
            String::from_utf8_lossy(&data[FRAME_HEADER_LEN..FRAME_HEADER_LEN + src_len])
                .into_owned();
        let payload = Bytes::copy_from_slice(&data[FRAME_HEADER_LEN + src_len..]);
        Ok(Self {
            stream_tag,
            is_parity,
            fec_group_size,
            frame_id,
            shard_idx,
            total_data,
            orig_len,
            source_id,
            payload,
        })
    }
}

/// Split a complete media frame into MTU-bounded packets, optionally appending 1 XOR parity shard
/// per `fec_group_size` data shards (set `fec_group_size = 0` to disable FEC).
pub fn packetize_frame(
    frame_id: u32,
    stream_tag: u8,
    source_id: &str,
    payload: &[u8],
    max_packet_bytes: usize,
    fec_group_size: u8,
) -> Result<Vec<Bytes>, ProtoError> {
    if payload.is_empty() {
        return Ok(Vec::new());
    }
    let src_len = source_id.len().min(255);
    let max_chunk = max_packet_bytes
        .saturating_sub(FRAME_HEADER_LEN + src_len)
        .max(64);
    let total_data = payload.len().div_ceil(max_chunk);
    if total_data > u16::MAX as usize {
        return Err(ProtoError::FrameTooLarge);
    }
    let total_u16 = total_data as u16;
    let group_sz = fec_group_size as usize;
    let extra = if group_sz >= 2 {
        total_data.div_ceil(group_sz)
    } else {
        0
    };
    let mut out = Vec::with_capacity(total_data + extra);

    let mut slices: Vec<&[u8]> = Vec::with_capacity(total_data);
    for i in 0..total_data {
        let start = i * max_chunk;
        let end = (start + max_chunk).min(payload.len());
        let chunk = &payload[start..end];
        slices.push(chunk);
        let pkt = FramePacket {
            stream_tag,
            is_parity: false,
            fec_group_size,
            frame_id,
            shard_idx: i as u16,
            total_data: total_u16,
            orig_len: chunk.len() as u16,
            source_id: source_id[..src_len].to_string(),
            payload: Bytes::copy_from_slice(chunk),
        };
        out.push(pkt.encode());
    }

    if group_sz >= 2 {
        for (g_idx, group) in slices.chunks(group_sz).enumerate() {
            if group.len() < 2 {
                continue;
            }
            let max_len = group.iter().map(|s| s.len()).max().unwrap_or(0);
            let mut parity = vec![0u8; max_len];
            let mut xor_len: u16 = 0;
            for shard in group {
                xor_len ^= shard.len() as u16;
                for (dst, &src) in parity.iter_mut().zip(shard.iter()) {
                    *dst ^= src;
                }
            }
            let pkt = FramePacket {
                stream_tag,
                is_parity: true,
                fec_group_size,
                frame_id,
                shard_idx: g_idx as u16,
                total_data: total_u16,
                orig_len: xor_len,
                source_id: source_id[..src_len].to_string(),
                payload: Bytes::from(parity),
            };
            out.push(pkt.encode());
        }
    }

    Ok(out)
}

#[derive(Debug, Clone)]
pub struct ReassembledFrame {
    pub frame_id: u32,
    pub stream_tag: u8,
    pub source_id: String,
    pub payload: Bytes,
    pub fec_recovered: usize,
}

#[derive(Debug, Default, Clone, Copy)]
pub struct ReassemblerStats {
    pub packets: u64,
    pub frames: u64,
    pub fec_recovered_shards: u64,
    pub incomplete: u64,
}

struct ParityShard {
    xor_len: u16,
    data: Vec<u8>,
}

struct FrameAssembly {
    stream_tag: u8,
    source_id: String,
    total_data: usize,
    fec_group_size: usize,
    data_shards: Vec<Option<Vec<u8>>>,
    got_data: usize,
    parity_shards: HashMap<usize, ParityShard>,
    fec_recovered: usize,
    updated: Instant,
}

impl FrameAssembly {
    fn try_recover_group(&mut self, group_idx: usize) {
        if self.fec_group_size < 2 {
            return;
        }
        let Some(parity) = self.parity_shards.get(&group_idx) else {
            return;
        };
        let start = group_idx * self.fec_group_size;
        let end = (start + self.fec_group_size).min(self.total_data);
        if end <= start + 1 {
            return;
        }

        let mut missing_idx = None;
        for i in start..end {
            if self.data_shards[i].is_none() {
                if missing_idx.is_some() {
                    return; // 2+ missing in this group, cannot recover with single XOR parity
                }
                missing_idx = Some(i);
            }
        }
        let Some(missing) = missing_idx else {
            return;
        };

        let mut recovered = parity.data.clone();
        let mut recovered_len = parity.xor_len;
        for i in start..end {
            if i == missing {
                continue;
            }
            if let Some(ref present) = self.data_shards[i] {
                recovered_len ^= present.len() as u16;
                if recovered.len() < present.len() {
                    recovered.resize(present.len(), 0);
                }
                for (dst, &src) in recovered.iter_mut().zip(present.iter()) {
                    *dst ^= src;
                }
            }
        }

        let final_len = recovered_len as usize;
        if final_len > recovered.len() {
            return;
        }
        recovered.truncate(final_len);
        self.data_shards[missing] = Some(recovered);
        self.got_data += 1;
        self.fec_recovered += 1;
    }

    fn is_complete(&self) -> bool {
        self.got_data == self.total_data
    }

    fn finish(self, frame_id: u32) -> ReassembledFrame {
        let total_bytes: usize = self
            .data_shards
            .iter()
            .filter_map(|s| s.as_ref().map(|v| v.len()))
            .sum();
        let mut out = BytesMut::with_capacity(total_bytes);
        for shard in self.data_shards.into_iter().flatten() {
            out.put_slice(&shard);
        }
        ReassembledFrame {
            frame_id,
            stream_tag: self.stream_tag,
            source_id: self.source_id,
            payload: out.freeze(),
            fec_recovered: self.fec_recovered,
        }
    }
}

/// Stateful out-of-order frame reassembler with automatic 0-RTT XOR FEC recovery.
pub struct FrameReassembler {
    assemblies: HashMap<u32, FrameAssembly>,
    max_assemblies: usize,
    ttl: Duration,
    stats: ReassemblerStats,
}

impl FrameReassembler {
    pub fn new(max_assemblies: usize, ttl: Duration) -> Self {
        Self {
            assemblies: HashMap::new(),
            max_assemblies: max_assemblies.max(4),
            ttl,
            stats: ReassemblerStats::default(),
        }
    }

    pub fn stats(&self) -> ReassemblerStats {
        self.stats
    }

    pub fn evict_expired(&mut self) {
        let now = Instant::now();
        let before = self.assemblies.len();
        self.assemblies
            .retain(|_, asm| now.saturating_duration_since(asm.updated) <= self.ttl);
        let dropped = before.saturating_sub(self.assemblies.len());
        self.stats.incomplete += dropped as u64;
    }

    pub fn push(&mut self, raw: &[u8]) -> Option<ReassembledFrame> {
        let pkt = FramePacket::decode(raw).ok()?;
        let total = pkt.total_data as usize;
        if total == 0 {
            return None;
        }
        self.stats.packets += 1;

        if !self.assemblies.contains_key(&pkt.frame_id) && self.assemblies.len() >= self.max_assemblies {
            if let Some((&oldest_id, _)) = self.assemblies.iter().min_by_key(|(_, a)| a.updated) {
                self.assemblies.remove(&oldest_id);
                self.stats.incomplete += 1;
            }
        }

        let asm = self
            .assemblies
            .entry(pkt.frame_id)
            .or_insert_with(|| FrameAssembly {
                stream_tag: pkt.stream_tag,
                source_id: pkt.source_id.clone(),
                total_data: total,
                fec_group_size: pkt.fec_group_size as usize,
                data_shards: vec![None; total],
                got_data: 0,
                parity_shards: HashMap::new(),
                fec_recovered: 0,
                updated: Instant::now(),
            });

        if asm.total_data != total {
            return None;
        }
        asm.updated = Instant::now();

        let idx = pkt.shard_idx as usize;
        if pkt.is_parity {
            asm.parity_shards.entry(idx).or_insert(ParityShard {
                xor_len: pkt.orig_len,
                data: pkt.payload.to_vec(),
            });
            asm.try_recover_group(idx);
        } else {
            if idx >= total {
                return None;
            }
            if asm.data_shards[idx].is_none() {
                asm.data_shards[idx] = Some(pkt.payload.to_vec());
                asm.got_data += 1;
                if asm.fec_group_size >= 2 {
                    asm.try_recover_group(idx / asm.fec_group_size);
                }
            }
        }

        if asm.is_complete() {
            let finished = self.assemblies.remove(&pkt.frame_id)?;
            self.stats.frames += 1;
            self.stats.fec_recovered_shards += finished.fec_recovered as u64;
            return Some(finished.finish(pkt.frame_id));
        }
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::channel::STREAM_DESKTOP;

    #[test]
    fn roundtrip_with_xor_fec_loss_recovery() {
        // 15 KB pseudo frame -> ~14 shards at 1150B MTU; FEC group size 4 -> 4 parity shards.
        let payload: Vec<u8> = (0..15_321).map(|i| ((i * 37 + 11) & 0xff) as u8).collect();
        let packets = packetize_frame(42, STREAM_DESKTOP, "dev-01", &payload, 1150, 4).unwrap();
        assert!(packets.len() > 14);

        let mut rx = FrameReassembler::new(8, Duration::from_secs(2));
        // Drop one data shard in group 0 (shard 1), one in group 1 (shard 6), and the LAST short shard!
        let last_data_idx = (payload.len().div_ceil(1150 - FRAME_HEADER_LEN - 6)) - 1;
        let dropped = [1usize, 6usize, last_data_idx];

        let mut recovered = None;
        for (i, pkt) in packets.iter().enumerate() {
            if dropped.contains(&i) {
                continue;
            }
            if let Some(frame) = rx.push(pkt) {
                recovered = Some(frame);
                break;
            }
        }

        let frame = recovered.expect("FEC should recover 1 lost shard per group including short tail shard");
        assert_eq!(frame.frame_id, 42);
        assert_eq!(frame.source_id, "dev-01");
        assert_eq!(frame.payload.as_ref(), payload.as_slice());
        assert_eq!(frame.fec_recovered, 3);
    }
}
