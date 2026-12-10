//! Native Windows (x86_64/ARM64) backend:
//! - High-FPS event-driven **DXGI Desktop Duplication** (`IDXGIOutputDuplication`) with automatic
//!   **Win32 GDI `BitBlt`** fallback (RDP / UAC / headless VMs).
//! - Per-Monitor DPI Awareness v2 (captures true native 4K/2K HiDPI pixels!).
//! - Native Win32 **`SendInput`** mouse/keyboard/unicode injection.
//! - Native Win32 **`CF_UNICODETEXT`** instant UTF-16 clipboard (zero PowerShell flicker).

#![cfg(target_os = "windows")]

use std::ffi::c_void;
use std::mem::{size_of, zeroed};
use std::sync::{LazyLock, Once};

use anyhow::{Context, Result, anyhow, bail};
use parking_lot::Mutex;
use windows::Win32::Foundation::{HANDLE, HGLOBAL, HMODULE};
use windows::Win32::Graphics::Direct3D::{
    D3D_DRIVER_TYPE_UNKNOWN, D3D_FEATURE_LEVEL_11_0,
};
use windows::Win32::Graphics::Direct3D11::{
    D3D11_CPU_ACCESS_READ, D3D11_CREATE_DEVICE_BGRA_SUPPORT, D3D11_MAP_READ,
    D3D11_MAPPED_SUBRESOURCE, D3D11_SDK_VERSION, D3D11_TEXTURE2D_DESC, D3D11_USAGE_STAGING,
    D3D11CreateDevice, ID3D11Device, ID3D11DeviceContext, ID3D11Texture2D,
};
use windows::Win32::Graphics::Dxgi::Common::{DXGI_FORMAT_B8G8R8A8_UNORM, DXGI_SAMPLE_DESC};
use windows::Win32::Graphics::Dxgi::{
    CreateDXGIFactory1, DXGI_ERROR_ACCESS_LOST, DXGI_ERROR_WAIT_TIMEOUT,
    DXGI_OUTDUPL_FRAME_INFO, IDXGIAdapter, IDXGIFactory1, IDXGIOutput1, IDXGIOutputDuplication,
    IDXGIResource,
};
use windows::Win32::Graphics::Gdi::{
    BI_RGB, BITMAPINFO, BITMAPINFOHEADER, BitBlt, CreateCompatibleBitmap, CreateCompatibleDC,
    DIB_RGB_COLORS, DeleteDC, DeleteObject, GetDC, GetDIBits, ReleaseDC, SRCCOPY, SelectObject,
};
use windows::Win32::System::DataExchange::{
    CloseClipboard, EmptyClipboard, GetClipboardData, OpenClipboard, SetClipboardData,
};
use windows::Win32::System::Memory::{GMEM_MOVEABLE, GlobalAlloc, GlobalLock, GlobalUnlock};
use windows::Win32::UI::HiDpi::{
    DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetProcessDpiAwarenessContext,
};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    INPUT, INPUT_0, INPUT_KEYBOARD, INPUT_MOUSE, KEYBDINPUT, KEYEVENTF_KEYUP, KEYEVENTF_UNICODE,
    MOUSEEVENTF_ABSOLUTE, MOUSEEVENTF_HWHEEL, MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP,
    MOUSEEVENTF_MIDDLEDOWN, MOUSEEVENTF_MIDDLEUP, MOUSEEVENTF_MOVE, MOUSEEVENTF_RIGHTDOWN,
    MOUSEEVENTF_RIGHTUP, MOUSEEVENTF_VIRTUALDESK, MOUSEEVENTF_WHEEL, MOUSEINPUT, SendInput,
    VIRTUAL_KEY,
};
use windows::Win32::UI::WindowsAndMessaging::{
    GetSystemMetrics, SM_CXSCREEN, SM_CXVIRTUALSCREEN, SM_CYSCREEN, SM_CYVIRTUALSCREEN,
};
use windows::core::Interface;

use crate::InputEvent;

const CF_UNICODETEXT_FMT: u32 = 13;

static DPI_INIT: Once = Once::new();

pub fn ensure_dpi_aware() {
    DPI_INIT.call_once(|| unsafe {
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    });
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CaptureTick {
    Frame { width: u32, height: u32 },
    Unchanged,
}

struct DxgiState {
    device: ID3D11Device,
    context: ID3D11DeviceContext,
    duplication: IDXGIOutputDuplication,
    staging: Option<ID3D11Texture2D>,
    staging_dims: (u32, u32),
    width: u32,
    height: u32,
}

impl DxgiState {
    fn open(display_idx: u32) -> Result<Self> {
        ensure_dpi_aware();
        unsafe {
            let factory: IDXGIFactory1 =
                CreateDXGIFactory1().context("CreateDXGIFactory1 failed")?;
            let mut global_idx = 0u32;
            let mut adapter_i = 0u32;

            while let Ok(adapter1) = factory.EnumAdapters1(adapter_i) {
                adapter_i += 1;
                let mut output_i = 0u32;
                while let Ok(output) = adapter1.EnumOutputs(output_i) {
                    output_i += 1;
                    if global_idx == display_idx {
                        let desc = output.GetDesc().context("IDXGIOutput::GetDesc")?;
                        let width = (desc.DesktopCoordinates.right - desc.DesktopCoordinates.left)
                            .max(1) as u32;
                        let height = (desc.DesktopCoordinates.bottom - desc.DesktopCoordinates.top)
                            .max(1) as u32;

                        let adapter: IDXGIAdapter = adapter1.cast()?;
                        let levels = [D3D_FEATURE_LEVEL_11_0];
                        let mut device: Option<ID3D11Device> = None;
                        let mut context: Option<ID3D11DeviceContext> = None;
                        D3D11CreateDevice(
                            &adapter,
                            D3D_DRIVER_TYPE_UNKNOWN,
                            HMODULE::default(),
                            D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                            Some(&levels),
                            D3D11_SDK_VERSION,
                            Some(&mut device),
                            None,
                            Some(&mut context),
                        )
                        .context("D3D11CreateDevice failed")?;
                        let device = device.ok_or_else(|| anyhow!("D3D11 device missing"))?;
                        let context = context.ok_or_else(|| anyhow!("D3D11 context missing"))?;

                        let output1: IDXGIOutput1 = output.cast()?;
                        let duplication = output1
                            .DuplicateOutput(&device)
                            .context("IDXGIOutput1::DuplicateOutput failed")?;

                        return Ok(Self {
                            device,
                            context,
                            duplication,
                            staging: None,
                            staging_dims: (0, 0),
                            width,
                            height,
                        });
                    }
                    global_idx += 1;
                }
            }
            bail!("DXGI display index {display_idx} not found (total {global_idx})");
        }
    }

    fn ensure_staging(&mut self, w: u32, h: u32) -> Result<&ID3D11Texture2D> {
        if self.staging.is_none() || self.staging_dims != (w, h) {
            let desc = D3D11_TEXTURE2D_DESC {
                Width: w,
                Height: h,
                MipLevels: 1,
                ArraySize: 1,
                Format: DXGI_FORMAT_B8G8R8A8_UNORM,
                SampleDesc: DXGI_SAMPLE_DESC {
                    Count: 1,
                    Quality: 0,
                },
                Usage: D3D11_USAGE_STAGING,
                BindFlags: 0,
                CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32,
                MiscFlags: 0,
            };
            let mut tex: Option<ID3D11Texture2D> = None;
            unsafe {
                self.device
                    .CreateTexture2D(&desc, None, Some(&mut tex))
                    .context("CreateTexture2D staging failed")?;
            }
            self.staging = tex;
            self.staging_dims = (w, h);
        }
        self.staging
            .as_ref()
            .ok_or_else(|| anyhow!("staging texture unavailable"))
    }

    fn grab(&mut self, timeout_ms: u32, bgra_out: &mut Vec<u8>) -> Result<CaptureTick> {
        unsafe {
            let mut frame_info: DXGI_OUTDUPL_FRAME_INFO = zeroed();
            let mut resource: Option<IDXGIResource> = None;
            let res = self
                .duplication
                .AcquireNextFrame(timeout_ms, &mut frame_info, &mut resource);
            if let Err(e) = res {
                if e.code() == DXGI_ERROR_WAIT_TIMEOUT {
                    return Ok(CaptureTick::Unchanged);
                }
                return Err(e.into());
            }

            let copy_result = (|| -> Result<(u32, u32)> {
                let res_obj = resource.ok_or_else(|| anyhow!("DXGI resource null"))?;
                let gpu_tex: ID3D11Texture2D = res_obj.cast()?;
                let mut tdesc: D3D11_TEXTURE2D_DESC = zeroed();
                gpu_tex.GetDesc(&mut tdesc);
                let w = tdesc.Width.max(1);
                let h = tdesc.Height.max(1);
                self.width = w;
                self.height = h;

                let staging = self.ensure_staging(w, h)?.clone();
                self.context.CopyResource(&staging, &gpu_tex);

                let mut mapped: D3D11_MAPPED_SUBRESOURCE = zeroed();
                self.context
                    .Map(&staging, 0, D3D11_MAP_READ, 0, Some(&mut mapped))
                    .context("ID3D11DeviceContext::Map failed")?;

                let row_bytes = (w as usize) * 4;
                let pitch = mapped.RowPitch as usize;
                bgra_out.resize(row_bytes * (h as usize), 0);
                let src_base = mapped.pData as *const u8;
                for y in 0..(h as usize) {
                    let src_row = std::slice::from_raw_parts(src_base.add(y * pitch), row_bytes);
                    let dst_off = y * row_bytes;
                    bgra_out[dst_off..dst_off + row_bytes].copy_from_slice(src_row);
                }
                self.context.Unmap(&staging, 0);
                Ok((w, h))
            })();

            let _ = self.duplication.ReleaseFrame();
            let (w, h) = copy_result?;
            Ok(CaptureTick::Frame {
                width: w,
                height: h,
            })
        }
    }
}

/// High-FPS Windows screen capturer: DXGI Desktop Duplication first, automatic GDI `BitBlt` fallback!
pub struct WinScreenCapturer {
    display_idx: u32,
    dxgi: Option<DxgiState>,
    dxgi_failures: u32,
    last_gdi_hash: Option<[u8; 32]>,
    has_emitted_first: bool,
}

impl WinScreenCapturer {
    pub fn new(display_idx: u32) -> Self {
        ensure_dpi_aware();
        let dxgi = match DxgiState::open(display_idx) {
            Ok(s) => {
                tracing::info!(
                    display_idx,
                    width = s.width,
                    height = s.height,
                    "Windows DXGI Desktop Duplication initialized"
                );
                Some(s)
            }
            Err(e) => {
                tracing::warn!(error = %e, "DXGI unavailable, using Win32 GDI BitBlt fallback");
                None
            }
        };
        Self {
            display_idx,
            dxgi,
            dxgi_failures: 0,
            last_gdi_hash: None,
            has_emitted_first: false,
        }
    }

    pub fn capture_frame(
        &mut self,
        timeout_ms: u32,
        force_emit: bool,
        bgra_out: &mut Vec<u8>,
    ) -> Result<CaptureTick> {
        if let Some(ref mut dx) = self.dxgi {
            match dx.grab(timeout_ms, bgra_out) {
                Ok(CaptureTick::Frame { width, height }) => {
                    self.dxgi_failures = 0;
                    self.has_emitted_first = true;
                    return Ok(CaptureTick::Frame { width, height });
                }
                Ok(CaptureTick::Unchanged) => {
                    if self.has_emitted_first && !force_emit {
                        return Ok(CaptureTick::Unchanged);
                    }
                    // First frame or forced PLI on completely static screen: grab once via GDI so
                    // viewer opens instantaneously without waiting for mouse movement!
                    let (w, h) = gdi_capture_bgra(bgra_out)?;
                    self.has_emitted_first = true;
                    return Ok(CaptureTick::Frame {
                        width: w,
                        height: h,
                    });
                }
                Err(e) => {
                    tracing::debug!(error = %e, "DXGI capture error, attempting reinit/fallback");
                    let is_access_lost = e
                        .downcast_ref::<windows::core::Error>()
                        .map(|we| we.code() == DXGI_ERROR_ACCESS_LOST)
                        .unwrap_or(false);
                    self.dxgi = None;
                    self.dxgi_failures += 1;
                    if is_access_lost || self.dxgi_failures <= 3 {
                        if let Ok(rebuilt) = DxgiState::open(self.display_idx) {
                            self.dxgi = Some(rebuilt);
                        }
                    }
                }
            }
        }

        // GDI BitBlt fallback with fast BLAKE3 dirty-frame check (0-traffic on static screen!)
        let (w, h) = gdi_capture_bgra(bgra_out)?;
        let digest = *blake3::hash(bgra_out).as_bytes();
        if !force_emit && self.has_emitted_first && self.last_gdi_hash == Some(digest) {
            return Ok(CaptureTick::Unchanged);
        }
        self.last_gdi_hash = Some(digest);
        self.has_emitted_first = true;
        Ok(CaptureTick::Frame {
            width: w,
            height: h,
        })
    }
}

/// Fast native Win32 GDI BitBlt screen capture returning top-down 32bpp BGRA bytes.
pub fn gdi_capture_bgra(bgra_out: &mut Vec<u8>) -> Result<(u32, u32)> {
    ensure_dpi_aware();
    unsafe {
        let w = GetSystemMetrics(SM_CXSCREEN).max(1);
        let h = GetSystemMetrics(SM_CYSCREEN).max(1);
        let hdc_screen = GetDC(None);
        if hdc_screen.is_invalid() {
            bail!("GetDC(NULL) failed");
        }
        let hdc_mem = CreateCompatibleDC(Some(hdc_screen));
        if hdc_mem.is_invalid() {
            let _ = ReleaseDC(None, hdc_screen);
            bail!("CreateCompatibleDC failed");
        }
        let hbm = CreateCompatibleBitmap(hdc_screen, w, h);
        if hbm.is_invalid() {
            let _ = DeleteDC(hdc_mem);
            let _ = ReleaseDC(None, hdc_screen);
            bail!("CreateCompatibleBitmap failed");
        }
        let old = SelectObject(hdc_mem, hbm.into());
        let blit_res = BitBlt(hdc_mem, 0, 0, w, h, Some(hdc_screen), 0, 0, SRCCOPY);

        let mut bmi = BITMAPINFO {
            bmiHeader: BITMAPINFOHEADER {
                biSize: size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: w,
                biHeight: -h, // negative = top-down BGRA rows!
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB.0,
                ..Default::default()
            },
            ..Default::default()
        };

        bgra_out.resize((w as usize) * (h as usize) * 4, 0);
        let lines = if blit_res.is_ok() {
            GetDIBits(
                hdc_mem,
                hbm,
                0,
                h as u32,
                Some(bgra_out.as_mut_ptr() as *mut c_void),
                &mut bmi,
                DIB_RGB_COLORS,
            )
        } else {
            0
        };

        let _ = SelectObject(hdc_mem, old);
        let _ = DeleteObject(hbm.into());
        let _ = DeleteDC(hdc_mem);
        let _ = ReleaseDC(None, hdc_screen);

        if lines == 0 {
            bail!("Win32 BitBlt/GetDIBits failed");
        }
        Ok((w as u32, h as u32))
    }
}

/// Single-frame BGRA capture for multi-source stitching / JPEG fallback.
pub fn capture_screen_bgra_once(_display_idx: u32) -> Result<(u32, u32, Vec<u8>)> {
    let mut buf = Vec::new();
    let (w, h) = gdi_capture_bgra(&mut buf)?;
    Ok((w, h, buf))
}

/// Native Win32 Unicode clipboard read (`CF_UNICODETEXT`).
pub fn read_clipboard_win() -> Result<String> {
    unsafe {
        OpenClipboard(None).context("OpenClipboard failed")?;
        let res = (|| -> Result<String> {
            let handle = GetClipboardData(CF_UNICODETEXT_FMT)
                .context("GetClipboardData(CF_UNICODETEXT) failed")?;
            let hglobal = HGLOBAL(handle.0);
            let ptr = GlobalLock(hglobal) as *const u16;
            if ptr.is_null() {
                return Ok(String::new());
            }
            let mut len = 0usize;
            while *ptr.add(len) != 0 && len < 1_048_576 {
                len += 1;
            }
            let slice = std::slice::from_raw_parts(ptr, len);
            let text = String::from_utf16_lossy(slice);
            let _ = GlobalUnlock(hglobal);
            Ok(text)
        })();
        let _ = CloseClipboard();
        res
    }
}

/// Native Win32 Unicode clipboard write (`CF_UNICODETEXT`).
pub fn write_clipboard_win(text: &str) -> Result<()> {
    let wide: Vec<u16> = text.encode_utf16().chain(std::iter::once(0)).collect();
    let byte_len = wide.len() * 2;
    unsafe {
        OpenClipboard(None).context("OpenClipboard failed")?;
        let res = (|| -> Result<()> {
            EmptyClipboard().context("EmptyClipboard failed")?;
            let hglobal = GlobalAlloc(GMEM_MOVEABLE, byte_len).context("GlobalAlloc failed")?;
            let ptr = GlobalLock(hglobal) as *mut u16;
            if ptr.is_null() {
                bail!("GlobalLock returned null");
            }
            std::ptr::copy_nonoverlapping(wide.as_ptr(), ptr, wide.len());
            let _ = GlobalUnlock(hglobal);
            let _ = SetClipboardData(CF_UNICODETEXT_FMT, Some(HANDLE(hglobal.0)))
                .context("SetClipboardData failed")?;
            Ok(())
        })();
        let _ = CloseClipboard();
        res
    }
}

/// Native Win32 `SendInput` remote mouse & keyboard injection.
static PRESSED_VKS_WIN: LazyLock<Mutex<Vec<u16>>> = LazyLock::new(|| Mutex::new(Vec::new()));

pub fn inject_input_win(ev: &InputEvent, frame_w: u32, frame_h: u32) {
    ensure_dpi_aware();
    unsafe {
        let mut inputs: Vec<INPUT> = Vec::with_capacity(2);
        match *ev {
            InputEvent::MouseMove { x, y, relative } => {
                if relative {
                    inputs.push(INPUT {
                        r#type: INPUT_MOUSE,
                        Anonymous: INPUT_0 {
                            mi: MOUSEINPUT {
                                dx: x,
                                dy: y,
                                dwFlags: MOUSEEVENTF_MOVE,
                                ..Default::default()
                            },
                        },
                    });
                } else {
                    let ref_w = if frame_w > 0 {
                        frame_w as f64
                    } else {
                        GetSystemMetrics(SM_CXVIRTUALSCREEN).max(1) as f64
                    };
                    let ref_h = if frame_h > 0 {
                        frame_h as f64
                    } else {
                        GetSystemMetrics(SM_CYVIRTUALSCREEN).max(1) as f64
                    };
                    let nx = ((f64::from(x) / ref_w.max(1.0)).clamp(0.0, 1.0) * 65535.0).round()
                        as i32;
                    let ny = ((f64::from(y) / ref_h.max(1.0)).clamp(0.0, 1.0) * 65535.0).round()
                        as i32;
                    inputs.push(INPUT {
                        r#type: INPUT_MOUSE,
                        Anonymous: INPUT_0 {
                            mi: MOUSEINPUT {
                                dx: nx,
                                dy: ny,
                                dwFlags: MOUSEEVENTF_MOVE
                                    | MOUSEEVENTF_ABSOLUTE
                                    | MOUSEEVENTF_VIRTUALDESK,
                                ..Default::default()
                            },
                        },
                    });
                }
            }
            InputEvent::MouseButton { button, pressed } => {
                let flag = match (button, pressed) {
                    (0, true) => MOUSEEVENTF_LEFTDOWN,
                    (0, false) => MOUSEEVENTF_LEFTUP,
                    (1, true) => MOUSEEVENTF_MIDDLEDOWN,
                    (1, false) => MOUSEEVENTF_MIDDLEUP,
                    (2, true) => MOUSEEVENTF_RIGHTDOWN,
                    (2, false) => MOUSEEVENTF_RIGHTUP,
                    _ => return,
                };
                inputs.push(INPUT {
                    r#type: INPUT_MOUSE,
                    Anonymous: INPUT_0 {
                        mi: MOUSEINPUT {
                            dwFlags: flag,
                            ..Default::default()
                        },
                    },
                });
            }
            InputEvent::MouseWheel { dx, dy } => {
                if dy != 0 {
                    inputs.push(INPUT {
                        r#type: INPUT_MOUSE,
                        Anonymous: INPUT_0 {
                            mi: MOUSEINPUT {
                                mouseData: (-i32::from(dy) * 2) as u32,
                                dwFlags: MOUSEEVENTF_WHEEL,
                                ..Default::default()
                            },
                        },
                    });
                }
                if dx != 0 {
                    inputs.push(INPUT {
                        r#type: INPUT_MOUSE,
                        Anonymous: INPUT_0 {
                            mi: MOUSEINPUT {
                                mouseData: (i32::from(dx) * 2) as u32,
                                dwFlags: MOUSEEVENTF_HWHEEL,
                                ..Default::default()
                            },
                        },
                    });
                }
            }
            InputEvent::Key { scancode, pressed } => {
                // Browser JS `event.keyCode` matches Windows Win32 Virtual-Key (`VK_*`) codes 1:1!
                if scancode == 0 || scancode > 254 {
                    return;
                }
                let vk = scancode as u16;
                {
                    let mut held = PRESSED_VKS_WIN.lock();
                    if pressed {
                        if !held.contains(&vk) {
                            held.push(vk);
                        }
                    } else {
                        held.retain(|&k| k != vk);
                    }
                }
                inputs.push(INPUT {
                    r#type: INPUT_KEYBOARD,
                    Anonymous: INPUT_0 {
                        ki: KEYBDINPUT {
                            wVk: VIRTUAL_KEY(vk),
                            dwFlags: if pressed {
                                Default::default()
                            } else {
                                KEYEVENTF_KEYUP
                            },
                            ..Default::default()
                        },
                    },
                });
            }
            InputEvent::Text { ref text } => {
                for unit in text.encode_utf16() {
                    inputs.push(INPUT {
                        r#type: INPUT_KEYBOARD,
                        Anonymous: INPUT_0 {
                            ki: KEYBDINPUT {
                                wScan: unit,
                                dwFlags: KEYEVENTF_UNICODE,
                                ..Default::default()
                            },
                        },
                    });
                    inputs.push(INPUT {
                        r#type: INPUT_KEYBOARD,
                        Anonymous: INPUT_0 {
                            ki: KEYBDINPUT {
                                wScan: unit,
                                dwFlags: KEYEVENTF_UNICODE | KEYEVENTF_KEYUP,
                                ..Default::default()
                            },
                        },
                    });
                }
            }
            InputEvent::ReleaseAllKeys => {
                let held: Vec<u16> = PRESSED_VKS_WIN.lock().drain(..).collect();
                for vk in held {
                    inputs.push(INPUT {
                        r#type: INPUT_KEYBOARD,
                        Anonymous: INPUT_0 {
                            ki: KEYBDINPUT {
                                wVk: VIRTUAL_KEY(vk),
                                dwFlags: KEYEVENTF_KEYUP,
                                ..Default::default()
                            },
                        },
                    });
                }
            }
        }
        if !inputs.is_empty() {
            let _ = SendInput(&inputs, size_of::<INPUT>() as i32);
        }
    }
}
