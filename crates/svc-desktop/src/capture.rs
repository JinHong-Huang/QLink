//! Cross-platform screen & window capture + multi-source side-by-side stitching + JPEG encoding.
//!
//! Pure Rust `image` crate (zero C dependencies, builds cleanly on macOS, Windows, Linux, and LoongArch64).

use std::io::Cursor;

#[cfg(not(target_os = "macos"))]
use anyhow::anyhow;
use anyhow::{Context, Result, bail};
use bytes::Bytes;
use image::codecs::jpeg::JpegEncoder;
use image::imageops::FilterType;
use image::{DynamicImage, GenericImage, Rgb, RgbImage};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum CaptureSourceSpec {
    /// Display index (0 = primary monitor, 1 = secondary monitor, ...).
    Screen { index: u32 },
    /// OS window ID (macOS CGWindowID / X11 Window ID).
    Window { id: u64 },
    /// Built-in animated synthetic presentation frame (works headless / without screen permission).
    Synthetic,
}

impl CaptureSourceSpec {
    pub fn parse(s: &str) -> Result<Self> {
        let t = s.trim().to_ascii_lowercase();
        if t == "synthetic" || t == "test" {
            return Ok(Self::Synthetic);
        }
        if let Some(rest) = t.strip_prefix("screen:") {
            let idx: u32 = rest.parse().context("invalid screen index")?;
            return Ok(Self::Screen { index: idx });
        }
        if let Some(rest) = t.strip_prefix("window:") {
            let id: u64 = rest.parse().context("invalid window id")?;
            return Ok(Self::Window { id });
        }
        if t == "screen" || t.is_empty() {
            return Ok(Self::Screen { index: 0 });
        }
        bail!("unknown capture source '{s}' (use screen:0, screen:1, window:<id>, or synthetic)")
    }

    pub fn to_spec_string(&self) -> String {
        match self {
            Self::Screen { index } => format!("screen:{index}"),
            Self::Window { id } => format!("window:{id}"),
            Self::Synthetic => "synthetic".to_string(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CaptureSourceInfo {
    pub spec: String,
    pub label: String,
    pub kind: String,
}

/// Enumerate available presentation sources (displays + test card; extendable to window lists).
pub fn list_available_sources() -> Vec<CaptureSourceInfo> {
    vec![
        CaptureSourceInfo {
            spec: "screen:0".into(),
            label: "主屏幕 (Screen 0)".into(),
            kind: "screen".into(),
        },
        CaptureSourceInfo {
            spec: "screen:1".into(),
            label: "副屏幕 (Screen 1)".into(),
            kind: "screen".into(),
        },
        CaptureSourceInfo {
            spec: "synthetic".into(),
            label: "内置演示测试画面 (免录屏权限)".into(),
            kind: "synthetic".into(),
        },
    ]
}

/// Capture one or more selected sources.
/// If multiple sources are selected, they are stitched side-by-side into a single presentation frame!
pub fn capture_sources_jpeg(
    sources: &[CaptureSourceSpec],
    max_width: u32,
    quality: u8,
    seq: u64,
    banner_label: &str,
) -> Result<(u32, u32, Bytes)> {
    let active: &[CaptureSourceSpec] = if sources.is_empty() {
        &[CaptureSourceSpec::Screen { index: 0 }]
    } else {
        sources
    };

    let mut imgs = Vec::with_capacity(active.len());
    for (slot, src) in active.iter().enumerate() {
        let img = capture_single_image(src, seq, slot as u32, banner_label)?;
        imgs.push(img);
    }

    let combined = if imgs.len() == 1 {
        imgs.pop().unwrap()
    } else {
        stitch_horizontal(imgs)
    };

    let final_img = if max_width > 0 && combined.width() > max_width {
        let new_h = ((combined.height() as u64) * (max_width as u64) / (combined.width() as u64))
            .max(1) as u32;
        // Sharp bicubic (`CatmullRom`) preserves crisp UI text & code edges far better than bilinear.
        combined.resize_exact(max_width, new_h, FilterType::CatmullRom)
    } else {
        combined
    };

    let w = final_img.width();
    let h = final_img.height();
    let rgb = final_img.to_rgb8();
    let mut out = Cursor::new(Vec::with_capacity(128 * 1024));
    let mut enc = JpegEncoder::new_with_quality(&mut out, quality.clamp(30, 96));
    enc.encode_image(&rgb)?;
    Ok((w, h, Bytes::from(out.into_inner())))
}

fn stitch_horizontal(imgs: Vec<DynamicImage>) -> DynamicImage {
    let target_h = imgs.iter().map(|i| i.height()).min().unwrap_or(540).max(120);
    let mut scaled = Vec::with_capacity(imgs.len());
    let mut total_w = 0u32;
    let gap = 4u32;

    for img in imgs {
        let w = ((img.width() as u64) * (target_h as u64) / (img.height().max(1) as u64)).max(1)
            as u32;
        let resized = img.resize_exact(w, target_h, FilterType::CatmullRom).to_rgb8();
        total_w += w;
        scaled.push(resized);
    }
    total_w += gap * (scaled.len().saturating_sub(1) as u32);

    let mut canvas = RgbImage::from_pixel(total_w, target_h, Rgb([15, 23, 42]));
    let mut x_off = 0u32;
    for part in scaled {
        let _ = canvas.copy_from(&part, x_off, 0);
        x_off += part.width() + gap;
    }
    DynamicImage::ImageRgb8(canvas)
}

fn capture_single_image(
    src: &CaptureSourceSpec,
    seq: u64,
    slot: u32,
    banner_label: &str,
) -> Result<DynamicImage> {
    match src {
        CaptureSourceSpec::Synthetic => Ok(render_synthetic_frame(960, 540, seq, slot, banner_label)),
        CaptureSourceSpec::Screen { index } => capture_os_screen(*index),
        CaptureSourceSpec::Window { id } => capture_os_window(*id),
    }
}

fn render_synthetic_frame(w: u32, h: u32, seq: u64, slot: u32, _label: &str) -> DynamicImage {
    let mut img = RgbImage::new(w, h);
    let sweep = ((seq * 18 + (slot as u64) * 140) % (w as u64)) as u32;
    let accent_r = if slot % 2 == 0 { 56u8 } else { 16u8 };
    let accent_g = if slot % 2 == 0 { 189u8 } else { 185u8 };
    let accent_b = if slot % 2 == 0 { 248u8 } else { 129u8 };

    for y in 0..h {
        let bg_r = (11 + (y * 12 / h)) as u8;
        let bg_g = (17 + (y * 18 / h)) as u8;
        let bg_b = (32 + (y * 30 / h)) as u8;
        for x in 0..w {
            let on_grid = (x % 80 == 0) || (y % 80 == 0);
            let on_bar = x >= sweep && x < (sweep + 28).min(w) && y > 70 && y < h - 70;
            let on_frame = x < 6 || x >= w - 6 || y < 6 || y >= h - 6;
            let pixel = if on_frame {
                Rgb([accent_r, accent_g, accent_b])
            } else if on_bar {
                Rgb([accent_r, accent_g, accent_b])
            } else if on_grid {
                Rgb([30, 41, 59])
            } else {
                Rgb([bg_r, bg_g, bg_b])
            };
            img.put_pixel(x, y, pixel);
        }
    }

    // Draw moving pulse indicator box in center so frame delta is obvious at a glance.
    let box_x = 120 + ((seq * 11) % (w - 300) as u64) as u32;
    let box_y = 140 + ((slot * 60 + ((seq * 7) % 180) as u32) % (h - 240));
    for y in box_y..(box_y + 72).min(h) {
        for x in box_x..(box_x + 140).min(w) {
            img.put_pixel(x, y, Rgb([248, 250, 252]));
        }
    }
    DynamicImage::ImageRgb8(img)
}

#[cfg(target_os = "macos")]
fn capture_os_screen(display_idx: u32) -> Result<DynamicImage> {
    // Capture lossless uncompressed BMP (fast, zero double-JPEG smearing on Retina text!),
    // falling back to PNG if BMP fails.
    let display_arg = (display_idx + 1).to_string(); // macOS screencapture -D is 1-based
    let mut last_stderr = String::new();
    for fmt in ["bmp", "png"] {
        let tmp = std::env::temp_dir().join(format!(
            "qlink-cap-{}-d{}.{fmt}",
            std::process::id(),
            display_idx
        ));
        let output = std::process::Command::new("screencapture")
            .args(["-x", "-t", fmt, "-D", &display_arg])
            .arg(&tmp)
            .output()
            .context("run macOS screencapture")?;
        if output.status.success() {
            if let Ok(raw) = std::fs::read(&tmp) {
                let _ = std::fs::remove_file(&tmp);
                if let Ok(img) = image::load_from_memory(&raw) {
                    return Ok(img);
                }
            }
        } else {
            let err_txt = String::from_utf8_lossy(&output.stderr).trim().to_string();
            if !err_txt.is_empty() {
                last_stderr = err_txt;
            }
        }
        let _ = std::fs::remove_file(&tmp);
    }
    if last_stderr.is_empty() {
        bail!("screencapture failed (check macOS Screen Recording permission)")
    } else {
        bail!("screencapture failed: {last_stderr} (check macOS Screen Recording permission)")
    }
}

#[cfg(target_os = "macos")]
fn capture_os_window(window_id: u64) -> Result<DynamicImage> {
    let wid_arg = window_id.to_string();
    let mut last_stderr = String::new();
    for fmt in ["bmp", "png"] {
        let tmp = std::env::temp_dir().join(format!(
            "qlink-cap-{}-w{}.{fmt}",
            std::process::id(),
            window_id
        ));
        let output = std::process::Command::new("screencapture")
            .args(["-x", "-t", fmt, "-l", &wid_arg])
            .arg(&tmp)
            .output()
            .context("run macOS screencapture -l")?;
        if output.status.success() {
            if let Ok(raw) = std::fs::read(&tmp) {
                let _ = std::fs::remove_file(&tmp);
                if let Ok(img) = image::load_from_memory(&raw) {
                    return Ok(img);
                }
            }
        } else {
            let err_txt = String::from_utf8_lossy(&output.stderr).trim().to_string();
            if !err_txt.is_empty() {
                last_stderr = err_txt;
            }
        }
        let _ = std::fs::remove_file(&tmp);
    }
    if last_stderr.is_empty() {
        bail!("screencapture window {window_id} failed")
    } else {
        bail!("screencapture window {window_id} failed: {last_stderr}")
    }
}

#[cfg(target_os = "linux")]
fn capture_os_screen(display_idx: u32) -> Result<DynamicImage> {
    if let Ok((w, h, bgra)) = crate::platform_linux::capture_screen_bgra_once(display_idx) {
        return Ok(bgra_to_dynamic_rgb(w, h, &bgra));
    }
    let tmp = std::env::temp_dir().join(format!("qlink-cap-{}.png", std::process::id()));
    let ok = std::process::Command::new("grim")
        .arg(&tmp)
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
        || std::process::Command::new("import")
            .args(["-window", "root"])
            .arg(&tmp)
            .status()
            .map(|s| s.success())
            .unwrap_or(false)
        || std::process::Command::new("scrot")
            .args(["-o"])
            .arg(&tmp)
            .status()
            .map(|s| s.success())
            .unwrap_or(false);
    if !ok {
        let _ = std::fs::remove_file(&tmp);
        bail!("Linux capture requires X11, grim (Wayland), import (ImageMagick), or scrot; or use --source synthetic");
    }
    let raw = std::fs::read(&tmp)?;
    let _ = std::fs::remove_file(&tmp);
    image::load_from_memory(&raw).map_err(|e| anyhow!("decode Linux capture: {e}"))
}

#[cfg(target_os = "linux")]
fn capture_os_window(window_id: u64) -> Result<DynamicImage> {
    let tmp = std::env::temp_dir().join(format!("qlink-cap-w{}.png", window_id));
    let wid = format!("0x{window_id:x}");
    let status = std::process::Command::new("import")
        .args(["-window", &wid])
        .arg(&tmp)
        .status()
        .context("run ImageMagick import -window")?;
    if !status.success() {
        let _ = std::fs::remove_file(&tmp);
        bail!("window capture failed for {wid}");
    }
    let raw = std::fs::read(&tmp)?;
    let _ = std::fs::remove_file(&tmp);
    image::load_from_memory(&raw).map_err(|e| anyhow!("decode window capture: {e}"))
}

#[cfg(target_os = "windows")]
fn capture_os_screen(display_idx: u32) -> Result<DynamicImage> {
    if let Ok((w, h, bgra)) = crate::platform_win::capture_screen_bgra_once(display_idx) {
        return Ok(bgra_to_dynamic_rgb(w, h, &bgra));
    }
    let tmp = std::env::temp_dir().join(format!("qlink-cap-{}.jpg", std::process::id()));
    let script = format!(
        "Add-Type -AssemblyName System.Windows.Forms,System.Drawing; \
         $b=[System.Windows.Forms.Screen]::PrimaryScreen.Bounds; \
         $bmp=New-Object System.Drawing.Bitmap $b.Width,$b.Height; \
         $g=[System.Drawing.Graphics]::FromImage($bmp); \
         $g.CopyFromScreen($b.Location,[System.Drawing.Point]::Empty,$b.Size); \
         $bmp.Save('{}',[System.Drawing.Imaging.ImageFormat]::Jpeg); \
         $g.Dispose(); $bmp.Dispose()",
        tmp.display()
    );
    let status = std::process::Command::new("powershell")
        .args(["-NoProfile", "-Command", &script])
        .status()
        .context("run PowerShell screen capture")?;
    if !status.success() {
        let _ = std::fs::remove_file(&tmp);
        bail!("Windows capture failed with {status}");
    }
    let raw = std::fs::read(&tmp)?;
    let _ = std::fs::remove_file(&tmp);
    image::load_from_memory(&raw).map_err(|e| anyhow!("decode Windows JPEG: {e}"))
}

#[cfg(any(target_os = "windows", target_os = "linux"))]
fn bgra_to_dynamic_rgb(w: u32, h: u32, bgra: &[u8]) -> DynamicImage {
    let mut rgb = Vec::with_capacity((w as usize) * (h as usize) * 3);
    for px in bgra.chunks_exact(4) {
        rgb.push(px[2]); // R
        rgb.push(px[1]); // G
        rgb.push(px[0]); // B
    }
    let img = RgbImage::from_raw(w, h, rgb).unwrap_or_else(|| RgbImage::new(w.max(1), h.max(1)));
    DynamicImage::ImageRgb8(img)
}

#[cfg(target_os = "windows")]
fn capture_os_window(_window_id: u64) -> Result<DynamicImage> {
    capture_os_screen(0)
}

#[cfg(not(any(target_os = "macos", target_os = "linux", target_os = "windows")))]
fn capture_os_screen(_display_idx: u32) -> Result<DynamicImage> {
    bail!("screen capture is unsupported on this OS")
}

#[cfg(not(any(target_os = "macos", target_os = "linux", target_os = "windows")))]
fn capture_os_window(_window_id: u64) -> Result<DynamicImage> {
    bail!("window capture is unsupported on this OS")
}
