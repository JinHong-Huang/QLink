//! Cross-platform inter-frame video packet format (`QH26` H.264/HEVC + JPEG fallback)
//! and pluggable `VideoEncoder` trait.
//!
//! Wire format for H.264 / HEVC frames over QUIC (18-byte header, zero ambiguity vs JPEG `0xFF 0xD8`):
//! - `[0..4]`  : magic `b"QH26"`
//! - `[4]`     : `kind` (`1` = H.264 Key, `2` = H.264 Delta, `3` = HEVC Key, `4` = HEVC Delta)
//! - `[5]`     : reserved (`0`)
//! - `[6..8]`  : `width` (`u16` BE)
//! - `[8..10]` : `height` (`u16` BE)
//! - `[10..14]`: `timestamp_ms` (`u32` BE)
//! - `[14..18]`: `payload_len` (`u32` BE)
//! - `[18..]`  : raw Annex-B NAL units (`00 00 00 01 ...`)

use anyhow::Result;
use bytes::{BufMut, Bytes, BytesMut};

pub const QH26_MAGIC: &[u8; 4] = b"QH26";
pub const QH26_HEADER_LEN: usize = 18;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum EncodedFrameKind {
    Jpeg = 0,
    H264Key = 1,
    H264Delta = 2,
    HevcKey = 3,
    HevcDelta = 4,
}

impl EncodedFrameKind {
    pub fn from_byte(b: u8) -> Option<Self> {
        match b {
            0 => Some(Self::Jpeg),
            1 => Some(Self::H264Key),
            2 => Some(Self::H264Delta),
            3 => Some(Self::HevcKey),
            4 => Some(Self::HevcDelta),
            _ => None,
        }
    }

    pub fn is_h264(self) -> bool {
        matches!(self, Self::H264Key | Self::H264Delta)
    }

    pub fn is_hevc(self) -> bool {
        matches!(self, Self::HevcKey | Self::HevcDelta)
    }

    pub fn is_interframe(self) -> bool {
        self.is_h264() || self.is_hevc()
    }

    pub fn is_keyframe(self) -> bool {
        matches!(self, Self::Jpeg | Self::H264Key | Self::HevcKey)
    }
}

#[derive(Debug, Clone)]
pub struct DecodedWireFrame {
    pub kind: EncodedFrameKind,
    pub width: u32,
    pub height: u32,
    pub timestamp_ms: u32,
    pub payload: Bytes,
}

/// Pack an Annex-B H.264 frame into our 18-byte `QH26` QUIC wire envelope.
pub fn pack_qh26_frame(
    kind: EncodedFrameKind,
    width: u32,
    height: u32,
    timestamp_ms: u32,
    annexb_payload: &[u8],
) -> Bytes {
    let mut out = BytesMut::with_capacity(QH26_HEADER_LEN + annexb_payload.len());
    out.put_slice(QH26_MAGIC);
    out.put_u8(kind as u8);
    out.put_u8(0);
    out.put_u16(width.min(u16::MAX as u32) as u16);
    out.put_u16(height.min(u16::MAX as u32) as u16);
    out.put_u32(timestamp_ms);
    out.put_u32(annexb_payload.len() as u32);
    out.put_slice(annexb_payload);
    out.freeze()
}

/// Inspect a raw media payload received from QUIC:
/// - If it begins with `QH26`, unpack its H.264 metadata & Annex-B payload.
/// - Otherwise treat it as a backward-compatible JPEG frame!
pub fn unpack_media_payload(raw: Bytes) -> DecodedWireFrame {
    if raw.len() >= QH26_HEADER_LEN && &raw[0..4] == QH26_MAGIC {
        if let Some(kind) = EncodedFrameKind::from_byte(raw[4]) {
            let width = u32::from(u16::from_be_bytes([raw[6], raw[7]]));
            let height = u32::from(u16::from_be_bytes([raw[8], raw[9]]));
            let timestamp_ms = u32::from_be_bytes([raw[10], raw[11], raw[12], raw[13]]);
            let payload_len = u32::from_be_bytes([raw[14], raw[15], raw[16], raw[17]]) as usize;
            if QH26_HEADER_LEN + payload_len <= raw.len() {
                return DecodedWireFrame {
                    kind,
                    width,
                    height,
                    timestamp_ms,
                    payload: raw.slice(QH26_HEADER_LEN..QH26_HEADER_LEN + payload_len),
                };
            }
        }
    }
    DecodedWireFrame {
        kind: EncodedFrameKind::Jpeg,
        width: 0,
        height: 0,
        timestamp_ms: 0,
        payload: raw,
    }
}

/// Compute target H.264/HEVC VBR bitrate ceiling (in Kbps) for a given resolution, FPS, and quality tier.
/// Generous VBR headroom keeps high-DPI desktop text razor-sharp while static/idle P-frames stay tiny (~2–15 KB).
pub fn target_h264_bitrate_kbps(max_width: u32, fps: u16, quality: u8) -> u32 {
    let base_kbps: f64 = match max_width {
        0 => 32_000.0,         // Native Original (4K/5K/6K Retina crisp text)
        1..=720 => 900.0,      // 360p 极省流
        721..=1024 => 1_800.0, // 480p 标清
        1025..=1500 => 3_800.0, // 720p 准清
        1501..=2100 => 8_500.0, // 1080p 高清
        2101..=2800 => 16_000.0, // 2K 超清
        _ => 26_000.0,         // 4K 极清
    };
    let fps_scale = (f64::from(fps.clamp(5, 120)) / 60.0).powf(0.45);
    let q_scale = (f64::from(quality.clamp(40, 100)) / 88.0).clamp(0.60, 1.45);
    ((base_kbps * fps_scale * q_scale).round() as u32).clamp(250, 50_000)
}

/// Cross-platform pluggable inter-frame video encoder interface (macOS VideoToolbox,
/// Windows/Linux built-in OpenH264 SIMD, and optional GPU MFT/VA-API).
pub trait VideoEncoder: Send {
    fn codec_name(&self) -> &'static str;
    fn reconfigure(&mut self, width: u32, height: u32, fps: u16, bitrate_kbps: u32) -> Result<()>;
    fn force_keyframe(&mut self);
    fn encode_bgra(&mut self, bgra: &[u8], width: u32, height: u32, timestamp_ms: u32)
        -> Result<Option<DecodedWireFrame>>;
}

/// Compute target even dimensions clamped to `max_width` (when > 0) and H.264 Level 5.2 (`3840x2160`).
pub fn compute_h264_dims(src_w: u32, src_h: u32, max_width: u32) -> (u32, u32) {
    let mut out_w = src_w.max(16);
    let mut out_h = src_h.max(16);
    if max_width > 0 && out_w > max_width {
        out_w = max_width;
        out_h = ((u64::from(src_h) * u64::from(max_width)) / u64::from(src_w.max(1))) as u32;
    }
    if out_w > 3840 || out_h > 2160 {
        let sx = 3840.0 / f64::from(out_w.max(1));
        let sy = 2160.0 / f64::from(out_h.max(1));
        let s = sx.min(sy);
        out_w = ((f64::from(out_w) * s).round() as u32).max(16);
        out_h = ((f64::from(out_h) * s).round() as u32).max(16);
    }
    ((out_w & !1).max(16), (out_h & !1).max(16))
}

/// Fast bilinear BGRA downscaler (used when Windows/Linux screen resolution exceeds requested `max_width`
/// or H.264 4K Level 5.2 ceiling).
pub fn scale_bgra_bilinear(
    src: &[u8],
    src_w: u32,
    src_h: u32,
    dst_w: u32,
    dst_h: u32,
    dst: &mut Vec<u8>,
) {
    let sw = src_w as usize;
    let sh = src_h as usize;
    let dw = dst_w as usize;
    let dh = dst_h as usize;
    dst.resize(dw * dh * 4, 0);
    if sw == dw && sh == dh && src.len() >= dw * dh * 4 {
        dst.copy_from_slice(&src[..dw * dh * 4]);
        return;
    }
    let x_scale = (sw as f64) / (dw as f64);
    let y_scale = (sh as f64) / (dh as f64);
    for dy in 0..dh {
        let sy_f = (dy as f64 + 0.5) * y_scale - 0.5;
        let sy0 = (sy_f.floor().max(0.0) as usize).min(sh.saturating_sub(1));
        let sy1 = (sy0 + 1).min(sh.saturating_sub(1));
        let fy = ((sy_f - sy0 as f64).clamp(0.0, 1.0) * 256.0) as u32;
        let iy = 256 - fy;
        let row0 = sy0 * sw * 4;
        let row1 = sy1 * sw * 4;
        let drow = dy * dw * 4;
        for dx in 0..dw {
            let sx_f = (dx as f64 + 0.5) * x_scale - 0.5;
            let sx0 = (sx_f.floor().max(0.0) as usize).min(sw.saturating_sub(1));
            let sx1 = (sx0 + 1).min(sw.saturating_sub(1));
            let fx = ((sx_f - sx0 as f64).clamp(0.0, 1.0) * 256.0) as u32;
            let ix = 256 - fx;

            let p00 = row0 + sx0 * 4;
            let p10 = row0 + sx1 * 4;
            let p01 = row1 + sx0 * 4;
            let p11 = row1 + sx1 * 4;
            let dp = drow + dx * 4;

            for c in 0..3 {
                let top = u32::from(src[p00 + c]) * ix + u32::from(src[p10 + c]) * fx;
                let bot = u32::from(src[p01 + c]) * ix + u32::from(src[p11 + c]) * fx;
                dst[dp + c] = (((top * iy + bot * fy) + 32768) >> 16) as u8;
            }
            dst[dp + 3] = 255;
        }
    }
}

/// Returns `true` if a BGRA8888 frame buffer is empty or consists exclusively
/// of pure-black pixels (e.g. XWayland root capture on a Wayland session).
pub fn is_frame_all_black(bgra: &[u8]) -> bool {
    let pixel_count = bgra.len() / 4;
    if pixel_count == 0 {
        return true;
    }
    let step = (pixel_count / 4096).max(1);
    let mut i = 0usize;
    while i < pixel_count {
        let off = i * 4;
        if bgra[off] != 0 || bgra[off + 1] != 0 || bgra[off + 2] != 0 {
            return false;
        }
        i += step;
    }
    true
}

/// Built-in cross-platform H.264 inter-frame encoder powered by Cisco OpenH264 (BSD-2-Clause,
/// compiled statically with AVX2/SSE SIMD on Windows & Linux AMD64 — zero external binaries!).
#[cfg(feature = "h264-sw")]
pub struct OpenH264Encoder {
    encoder: openh264::encoder::Encoder,
    yuv: Option<openh264::formats::YUVBuffer>,
    cur_dims: (u32, u32),
    fps: u16,
    bitrate_kbps: u32,
    quality: u8,
    force_key: bool,
    annexb_scratch: Vec<u8>,
}

#[cfg(feature = "h264-sw")]
impl OpenH264Encoder {
    pub fn new(fps: u16, bitrate_kbps: u32, quality: u8) -> Result<Self> {
        let encoder = Self::build_encoder(fps, bitrate_kbps, quality)?;
        Ok(Self {
            encoder,
            yuv: None,
            cur_dims: (0, 0),
            fps: fps.clamp(1, 240),
            bitrate_kbps: bitrate_kbps.clamp(250, 50_000),
            quality: quality.clamp(30, 100),
            force_key: true,
            annexb_scratch: Vec::with_capacity(256 * 1024),
        })
    }

    fn build_encoder(fps: u16, bitrate_kbps: u32, quality: u8) -> Result<openh264::encoder::Encoder> {
        use openh264::OpenH264API;
        use openh264::encoder::{
            BitRate, Complexity, Encoder, EncoderConfig, FrameRate, IntraFramePeriod, QpRange,
            RateControlMode, SpsPpsStrategy, UsageType, VuiConfig,
        };

        let fps_clamped = fps.clamp(1, 120);
        let q = quality.clamp(30, 100);
        // Higher UI quality -> tighter low QP range for crisp desktop text!
        let (min_qp, max_qp) = match q {
            92..=100 => (12, 26),
            84..=91 => (16, 32),
            74..=83 => (20, 36),
            _ => (24, 42),
        };
        let cfg = EncoderConfig::new()
            .usage_type(UsageType::ScreenContentRealTime)
            .rate_control_mode(RateControlMode::Quality)
            .bitrate(BitRate::from_bps(bitrate_kbps.clamp(250, 50_000) * 1000))
            .max_frame_rate(FrameRate::from_hz(f32::from(fps_clamped)))
            .complexity(Complexity::Low)
            .skip_frames(true)
            .adaptive_quantization(false)
            .background_detection(false)
            .qp(QpRange::new(min_qp, max_qp))
            .sps_pps_strategy(SpsPpsStrategy::ConstantId)
            .intra_frame_period(IntraFramePeriod::from_num_frames(
                (u32::from(fps_clamped) * 8).max(40),
            ))
            .vui(VuiConfig::srgb())
            .debug(false);

        Encoder::with_api_config(OpenH264API::from_source(), cfg)
            .map_err(|e| anyhow::anyhow!("init OpenH264 encoder: {e}"))
    }

    pub fn set_tuning(&mut self, fps: u16, bitrate_kbps: u32, quality: u8) -> Result<()> {
        let nf = fps.clamp(1, 240);
        let nb = bitrate_kbps.clamp(250, 50_000);
        let nq = quality.clamp(30, 100);
        if nf != self.fps || nb != self.bitrate_kbps || nq != self.quality {
            self.fps = nf;
            self.bitrate_kbps = nb;
            self.quality = nq;
            self.encoder = Self::build_encoder(nf, nb, nq)?;
            self.force_key = true;
        }
        Ok(())
    }
}

#[cfg(feature = "h264-sw")]
impl VideoEncoder for OpenH264Encoder {
    fn codec_name(&self) -> &'static str {
        "H.264 帧间软编"
    }

    fn reconfigure(&mut self, _width: u32, _height: u32, fps: u16, bitrate_kbps: u32) -> Result<()> {
        self.set_tuning(fps, bitrate_kbps, self.quality)
    }

    fn force_keyframe(&mut self) {
        self.force_key = true;
    }

    fn encode_bgra(
        &mut self,
        bgra: &[u8],
        width: u32,
        height: u32,
        timestamp_ms: u32,
    ) -> Result<Option<DecodedWireFrame>> {
        use openh264::Timestamp;
        use openh264::encoder::FrameType;
        use openh264::formats::{BgraSliceU8, YUVBuffer};

        let w = (width & !1).clamp(16, 3840);
        let h = (height & !1).clamp(16, 2160);
        let need = (w as usize) * (h as usize) * 4;
        if bgra.len() < need {
            anyhow::bail!("BGRA buffer too small: {} < {need}", bgra.len());
        }

        let dims = (w, h);
        if self.cur_dims != dims || self.yuv.is_none() {
            self.yuv = Some(YUVBuffer::new(w as usize, h as usize));
            self.cur_dims = dims;
            self.force_key = true;
        }

        let yuv = self.yuv.as_mut().unwrap();
        let slice = BgraSliceU8::new(&bgra[..need], (w as usize, h as usize));
        yuv.read_bgra8(slice);

        if self.force_key {
            self.encoder.force_intra_frame();
            self.force_key = false;
        }

        let bs = self
            .encoder
            .encode_at(yuv, Timestamp::from_millis(u64::from(timestamp_ms)))
            .map_err(|e| anyhow::anyhow!("OpenH264 encode_at failed: {e}"))?;

        let kind = match bs.frame_type() {
            FrameType::IDR | FrameType::I => EncodedFrameKind::H264Key,
            FrameType::P => EncodedFrameKind::H264Delta,
            FrameType::Skip | FrameType::Invalid | FrameType::IPMixed => return Ok(None),
        };

        self.annexb_scratch.clear();
        bs.write_vec(&mut self.annexb_scratch);
        if self.annexb_scratch.is_empty() {
            return Ok(None);
        }

        Ok(Some(DecodedWireFrame {
            kind,
            width: w,
            height: h,
            timestamp_ms,
            payload: Bytes::copy_from_slice(&self.annexb_scratch),
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn qh26_pack_unpack_roundtrip_and_jpeg_compat() {
        let annexb = [0x00, 0x00, 0x00, 0x01, 0x67, 0x64, 0x00, 0x33];
        let wire = pack_qh26_frame(EncodedFrameKind::H264Key, 2560, 1440, 12345, &annexb);
        let dec = unpack_media_payload(wire);
        assert_eq!(dec.kind, EncodedFrameKind::H264Key);
        assert_eq!(dec.width, 2560);
        assert_eq!(dec.height, 1440);
        assert_eq!(dec.timestamp_ms, 12345);
        assert_eq!(dec.payload.as_ref(), &annexb);

        let fake_jpeg = Bytes::from_static(&[0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]);
        let dec_jpg = unpack_media_payload(fake_jpeg.clone());
        assert_eq!(dec_jpg.kind, EncodedFrameKind::Jpeg);
        assert_eq!(dec_jpg.payload, fake_jpeg);

        let hevc_wire = pack_qh26_frame(EncodedFrameKind::HevcKey, 5120, 2880, 999, &annexb);
        let dec_hevc = unpack_media_payload(hevc_wire);
        assert_eq!(dec_hevc.kind, EncodedFrameKind::HevcKey);
        assert!(dec_hevc.kind.is_hevc() && dec_hevc.kind.is_interframe() && dec_hevc.kind.is_keyframe());
        assert_eq!((dec_hevc.width, dec_hevc.height), (5120, 2880));
    }

    #[test]
    fn bitrate_ladder_scales_cleanly() {
        let b360_5 = target_h264_bitrate_kbps(640, 5, 62);
        let b360_15 = target_h264_bitrate_kbps(640, 15, 62);
        let b1080 = target_h264_bitrate_kbps(1920, 60, 84);
        let borig = target_h264_bitrate_kbps(0, 60, 96);
        assert!(b360_5 < b360_15 && b360_15 < b1080 && b1080 < borig);
    }

    #[cfg(feature = "h264-sw")]
    #[test]
    fn openh264_encodes_keyframe_delta_and_pli() {
        let (w, h) = (640u32, 360u32);
        let mut frame1 = vec![0u8; (w * h * 4) as usize];
        for y in 0..h {
            for x in 0..w {
                let off = ((y * w + x) * 4) as usize;
                let bar = ((x / 32) + (y / 24)) % 2 == 0;
                frame1[off] = if bar { 220 } else { 30 };
                frame1[off + 1] = if bar { 230 } else { 40 };
                frame1[off + 2] = if bar { 245 } else { 55 };
                frame1[off + 3] = 255;
            }
        }
        let mut enc = OpenH264Encoder::new(30, 2000, 88).unwrap();
        let f1 = enc.encode_bgra(&frame1, w, h, 100).unwrap().expect("keyframe");
        assert_eq!(f1.kind, EncodedFrameKind::H264Key);
        // Verify Annex-B start code + SPS(7) + PPS(8) + IDR(5)
        let nals: Vec<u8> = f1
            .payload
            .windows(5)
            .filter(|win| win[0..4] == [0, 0, 0, 1])
            .map(|win| win[4] & 0x1f)
            .collect();
        assert!(nals.contains(&7) && nals.contains(&8) && nals.contains(&5), "nals={nals:?}");

        // Identical frame -> tiny inter-frame P-frame!
        let f2 = enc.encode_bgra(&frame1, w, h, 133).unwrap().expect("delta frame");
        assert_eq!(f2.kind, EncodedFrameKind::H264Delta);
        assert!(
            f2.payload.len() < f1.payload.len() / 2,
            "delta ({}) should be much smaller than keyframe ({})",
            f2.payload.len(),
            f1.payload.len()
        );

        // PLI force keyframe!
        enc.force_keyframe();
        let f3 = enc.encode_bgra(&frame1, w, h, 166).unwrap().expect("pli keyframe");
        assert_eq!(f3.kind, EncodedFrameKind::H264Key);
    }

    #[test]
    fn all_black_frame_detector_flags_xwayland_black_and_passes_real_content() {
        let mut buf = vec![0u8; 640 * 360 * 4];
        for px in buf.chunks_exact_mut(4) {
            px[3] = 255;
        }
        assert!(is_frame_all_black(&buf));
        assert!(is_frame_all_black(&[]));

        for y in 150..214usize {
            for x in 280..344usize {
                let off = (y * 640 + x) * 4;
                buf[off + 2] = 18;
            }
        }
        assert!(!is_frame_all_black(&buf));
    }
}
