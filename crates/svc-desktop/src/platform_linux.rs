//! Native Linux (x86_64/ARM64/LoongArch64) backend:
//! - Pure-Rust **X11 MIT-SHM** (`x11rb`) zero-C-header 60+ FPS screen capture with **RandR**
//!   multi-monitor selection and automatic X11 `GetImage` fallback.
//! - Multi-backend **Wayland** capture (`xdg-desktop-portal` ScreenCast + PipeWire GStreamer stream,
//!   `grim` PPM pipe for wlroots, and `spectacle`/`gnome-screenshot`/`gdbus` fallbacks) with
//!   XWayland all-black root detection.
//! - Fast BLAKE3 dirty-frame detection (0 CPU encode / 0 KB/s traffic when screen is static!).
//! - Pure-Rust **X11 `XTEST`** native mouse/keyboard injection with `ydotool` Wayland fallback.

#![cfg(target_os = "linux")]

use std::io::{BufRead, BufReader, Read};
use std::process::{Child, Command, Stdio};
use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex as StdMutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use anyhow::{Context, Result, anyhow, bail};
use parking_lot::Mutex;
use x11rb::connection::Connection;
use x11rb::protocol::randr;
use x11rb::protocol::shm::{self, ConnectionExt as ShmExt};
use x11rb::protocol::xproto::{
    self, BUTTON_PRESS_EVENT, BUTTON_RELEASE_EVENT, ConnectionExt as XprotoExt, ImageFormat,
    KEY_PRESS_EVENT, KEY_RELEASE_EVENT, MOTION_NOTIFY_EVENT,
};
use x11rb::protocol::xtest;
use x11rb::rust_connection::RustConnection;

use crate::InputEvent;
pub use crate::encoder::is_frame_all_black;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CaptureTick {
    Frame { width: u32, height: u32 },
    Unchanged,
}

fn is_wayland_session() -> bool {
    if std::env::var_os("WAYLAND_DISPLAY").is_some_and(|v| !v.is_empty()) {
        return true;
    }
    std::env::var("XDG_SESSION_TYPE")
        .map(|v| v.trim().eq_ignore_ascii_case("wayland"))
        .unwrap_or(false)
}

fn command_exists(bin: &str) -> bool {
    let Some(path_var) = std::env::var_os("PATH") else {
        return false;
    };
    std::env::split_paths(&path_var).any(|dir| dir.join(bin).is_file())
}

struct ShmBuffer {
    seg: shm::Seg,
    shmid: i32,
    ptr: *mut u8,
    len: usize,
    width: u16,
    height: u16,
}

// SAFETY: `ShmBuffer` owns a dedicated SysV shared memory mapping only accessed by its owning capturer thread.
unsafe impl Send for ShmBuffer {}

impl ShmBuffer {
    fn try_create_with_mode(conn: &RustConnection, width: u16, height: u16, mode: i32) -> Result<Self> {
        let len = (width as usize) * (height as usize) * 4;
        if len == 0 {
            bail!("zero-size SHM buffer");
        }
        unsafe {
            let shmid = libc::shmget(libc::IPC_PRIVATE, len, libc::IPC_CREAT | mode);
            if shmid < 0 {
                bail!("shmget({len}) failed: {}", std::io::Error::last_os_error());
            }
            let ptr = libc::shmat(shmid, ptr::null(), 0);
            if ptr == (-1isize as *mut libc::c_void) {
                let err = std::io::Error::last_os_error();
                libc::shmctl(shmid, libc::IPC_RMID, ptr::null_mut());
                bail!("shmat failed: {err}");
            }
            let seg = match conn.generate_id() {
                Ok(id) => id,
                Err(e) => {
                    libc::shmdt(ptr);
                    libc::shmctl(shmid, libc::IPC_RMID, ptr::null_mut());
                    return Err(e.into());
                }
            };
            if let Err(e) = conn
                .shm_attach(seg, shmid as u32, false)
                .and_then(|c| c.check().map_err(|_| x11rb::errors::ConnectionError::UnknownError))
            {
                libc::shmdt(ptr);
                libc::shmctl(shmid, libc::IPC_RMID, ptr::null_mut());
                bail!("X11 shm_attach failed: {e}");
            }
            // Mark for immediate kernel auto-cleanup ONLY after X server has attached `shmid`.
            libc::shmctl(shmid, libc::IPC_RMID, ptr::null_mut());
            Ok(Self {
                seg,
                shmid,
                ptr: ptr as *mut u8,
                len,
                width,
                height,
            })
        }
    }

    fn create(conn: &RustConnection, width: u16, height: u16) -> Result<Self> {
        match Self::try_create_with_mode(conn, width, height, 0o600) {
            Ok(s) => Ok(s),
            Err(_) => Self::try_create_with_mode(conn, width, height, 0o666),
        }
    }

    fn detach(self, conn: &RustConnection) {
        let _ = conn.shm_detach(self.seg);
        let _ = conn.flush();
        unsafe {
            libc::shmdt(self.ptr as *const libc::c_void);
        }
        let _ = self.shmid;
    }
}

struct X11State {
    conn: RustConnection,
    root: xproto::Window,
    rect_x: i16,
    rect_y: i16,
    width: u16,
    height: u16,
    shm: Option<ShmBuffer>,
}

impl X11State {
    fn open(display_idx: u32) -> Result<Self> {
        let (conn, screen_num) = RustConnection::connect(None)
            .map_err(|e| anyhow!("X11 connect failed (DISPLAY not set?): {e}"))?;
        let screen = &conn.setup().roots[screen_num];
        let root = screen.root;
        let mut rect_x = 0i16;
        let mut rect_y = 0i16;
        let mut width = screen.width_in_pixels.max(1);
        let mut height = screen.height_in_pixels.max(1);

        // Discover active monitors via RandR so `screen:0`, `screen:1`, ... map cleanly!
        if let Ok(cookie) = randr::get_screen_resources_current(&conn, root) {
            if let Ok(res) = cookie.reply() {
                let mut monitors: Vec<(i16, i16, u16, u16)> = Vec::new();
                for crtc in res.crtcs {
                    if let Ok(c) = randr::get_crtc_info(&conn, crtc, res.config_timestamp) {
                        if let Ok(info) = c.reply() {
                            if info.width > 0 && info.height > 0 && !info.outputs.is_empty() {
                                monitors.push((info.x, info.y, info.width, info.height));
                            }
                        }
                    }
                }
                if !monitors.is_empty() {
                    let chosen = monitors
                        .get(display_idx as usize)
                        .copied()
                        .unwrap_or(monitors[0]);
                    rect_x = chosen.0;
                    rect_y = chosen.1;
                    width = chosen.2;
                    height = chosen.3;
                }
            }
        }

        let shm = match ShmBuffer::create(&conn, width, height) {
            Ok(s) => {
                tracing::info!(
                    display_idx,
                    width,
                    height,
                    "Linux X11 MIT-SHM 60fps capturer initialized"
                );
                Some(s)
            }
            Err(e) => {
                tracing::debug!(error = %e, "X11 MIT-SHM unavailable, falling back to X11 GetImage");
                None
            }
        };

        Ok(Self {
            conn,
            root,
            rect_x,
            rect_y,
            width,
            height,
            shm,
        })
    }

    fn grab(&mut self, bgra_out: &mut Vec<u8>) -> Result<(u32, u32)> {
        if let Some(ref shm) = self.shm {
            if shm.width == self.width && shm.height == self.height {
                let reply = shm::get_image(
                    &self.conn,
                    self.root,
                    self.rect_x,
                    self.rect_y,
                    self.width,
                    self.height,
                    !0u32,
                    ImageFormat::Z_PIXMAP.into(),
                    shm.seg,
                    0,
                )?
                .reply()
                .context("X11 shm::get_image reply failed")?;

                if reply.depth >= 24 {
                    bgra_out.resize(shm.len, 0);
                    unsafe {
                        let slice = std::slice::from_raw_parts(shm.ptr, shm.len);
                        bgra_out.copy_from_slice(slice);
                    }
                    for px in bgra_out.chunks_exact_mut(4) {
                        px[3] = 255;
                    }
                    return Ok((u32::from(self.width), u32::from(self.height)));
                }
            }
        }

        // Fallback: standard X11 GetImage (works over Xvfb/SSH without SHM)
        let reply = xproto::get_image(
            &self.conn,
            ImageFormat::Z_PIXMAP,
            self.root,
            self.rect_x,
            self.rect_y,
            self.width,
            self.height,
            !0u32,
        )?
        .reply()
        .context("X11 xproto::get_image reply failed")?;

        let expected = (self.width as usize) * (self.height as usize) * 4;
        if reply.data.len() >= expected {
            bgra_out.resize(expected, 0);
            bgra_out.copy_from_slice(&reply.data[..expected]);
            for px in bgra_out.chunks_exact_mut(4) {
                px[3] = 255;
            }
            return Ok((u32::from(self.width), u32::from(self.height)));
        }
        bail!("unexpected X11 GetImage data size: {}", reply.data.len());
    }
}

impl Drop for X11State {
    fn drop(&mut self) {
        if let Some(shm) = self.shm.take() {
            shm.detach(&self.conn);
        }
    }
}

const WAYLAND_PORTAL_PIPEWIRE_SCRIPT: &str = r#"
import os, sys, struct, signal
signal.signal(signal.SIGPIPE, signal.SIG_DFL)

def fail(msg):
    sys.stderr.write("QLINK_PW_ERR:" + msg + "\n")
    sys.stderr.flush()
    sys.exit(2)

try:
    import gi
    gi.require_version("GLib", "2.0")
    gi.require_version("Gio", "2.0")
    gi.require_version("Gst", "1.0")
    from gi.repository import GLib, Gio, Gst
except Exception as e:
    fail(f"PyGObject/GStreamer unavailable: {e}")

Gst.init(None)
if not Gst.ElementFactory.find("pipewiresrc"):
    fail("GStreamer pipewiresrc plugin not installed (install gstreamer1.0-pipewire)")

bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
portal = Gio.DBusProxy.new_sync(
    bus, Gio.DBusProxyFlags.NONE, None,
    "org.freedesktop.portal.Desktop",
    "/org/freedesktop/portal/desktop",
    "org.freedesktop.portal.ScreenCast", None
)
sender = bus.get_unique_name().lstrip(":").replace(".", "_")
loop = GLib.MainLoop()
seq = [0]

def call_portal(method, args_variant, extra_opts=None):
    seq[0] += 1
    token = f"qlink_{os.getpid()}_{seq[0]}"
    req_path = f"/org/freedesktop/portal/desktop/request/{sender}/{token}"
    res_box = {}
    def on_resp(conn, _s, _p, _i, _sig, params, _ud):
        code, results = params.unpack()
        res_box["code"] = code
        res_box["results"] = results
        loop.quit()
    sub = bus.signal_subscribe(
        "org.freedesktop.portal.Desktop",
        "org.freedesktop.portal.Request",
        "Response", req_path, None, Gio.DBusSignalFlags.NONE, on_resp, None
    )
    tid = GLib.timeout_add_seconds(25, lambda: loop.quit())
    if extra_opts is not None:
        extra_opts["handle_token"] = GLib.Variant("s", token)
    try:
        ret = portal.call_sync(method, args_variant(token), Gio.DBusCallFlags.NONE, -1, None)
        returned_path = ret.unpack()[0]
        if returned_path != req_path:
            bus.signal_unsubscribe(sub)
            sub = bus.signal_subscribe(
                "org.freedesktop.portal.Desktop",
                "org.freedesktop.portal.Request",
                "Response", returned_path, None, Gio.DBusSignalFlags.NONE, on_resp, None
            )
        loop.run()
    finally:
        GLib.source_remove(tid)
        bus.signal_unsubscribe(sub)
    if "code" not in res_box:
        fail(f"ScreenCast {method} timed out waiting for permission")
    if res_box["code"] != 0:
        fail(f"ScreenCast {method} denied/failed (code={res_box['code']})")
    return res_box["results"]

r1 = call_portal(
    "CreateSession",
    lambda t: GLib.Variant("(a{sv})", ({
        "handle_token": GLib.Variant("s", t),
        "session_handle_token": GLib.Variant("s", f"qsess_{os.getpid()}"),
    },)),
)
session_handle = r1["session_handle"]

token_file = os.path.join(os.path.expanduser("~"), ".qlink", "wayland_screencast_token")
restore_token = ""
try:
    if os.path.exists(token_file):
        with open(token_file, "r", encoding="utf-8") as f:
            restore_token = f.read().strip()
except Exception:
    restore_token = ""

sel_opts = lambda t: GLib.Variant("(oa{sv})", (session_handle, {
    "handle_token": GLib.Variant("s", t),
    "types": GLib.Variant("u", 1),  # Monitor
    "multiple": GLib.Variant("b", False),
    "cursor_mode": GLib.Variant("u", 2),  # Embedded cursor
    "persist_mode": GLib.Variant("u", 2),
    **({"restore_token": GLib.Variant("s", restore_token)} if restore_token else {}),
}))
call_portal("SelectSources", sel_opts)

r3 = call_portal(
    "Start",
    lambda t: GLib.Variant("(osa{sv})", (session_handle, "", {"handle_token": GLib.Variant("s", t)})),
)
streams = r3.get("streams", [])
if not streams:
    fail("ScreenCast Start returned zero streams")
node_id = streams[0][0]
new_tok = r3.get("restore_token", "")
if new_tok:
    try:
        os.makedirs(os.path.dirname(token_file), exist_ok=True)
        with open(token_file, "w", encoding="utf-8") as f:
            f.write(new_tok)
    except Exception:
        pass

res_fd, fd_list = portal.call_with_unix_fd_list_sync(
    "OpenPipeWireRemote",
    GLib.Variant("(oa{sv})", (session_handle, {})),
    Gio.DBusCallFlags.NONE, -1, None, None
)
pw_fd = fd_list.get(res_fd.unpack()[0])
os.set_inheritable(pw_fd, True)

pipeline = Gst.parse_launch(
    f"pipewiresrc fd={pw_fd} path={node_id} do-timestamp=true keepalive-time=1000 "
    "! videoconvert ! video/x-raw,format=BGRA ! appsink name=sink emit-signals=true max-buffers=2 drop=true"
)
sink = pipeline.get_by_name("sink")
out = sys.stdout.buffer

def on_sample(appsink):
    sample = appsink.emit("pull-sample")
    if sample is None:
        return Gst.FlowReturn.OK
    caps = sample.get_caps()
    s = caps.get_structure(0)
    w = int(s.get_value("width"))
    h = int(s.get_value("height"))
    buf = sample.get_buffer()
    ok, mapinfo = buf.map(Gst.MapFlags.READ)
    if not ok:
        return Gst.FlowReturn.OK
    try:
        data = bytes(mapinfo.data)
        need = w * h * 4
        if len(data) >= need and w > 0 and h > 0:
            out.write(struct.pack(">II", w, h))
            out.write(data[:need])
            out.flush()
    except Exception:
        loop.quit()
    finally:
        buf.unmap(mapinfo)
    return Gst.FlowReturn.OK

sink.connect("new-sample", on_sample)
gst_bus = pipeline.get_bus()
gst_bus.add_signal_watch()
def on_bus_msg(_b, msg):
    if msg.type in (Gst.MessageType.ERROR, Gst.MessageType.EOS):
        loop.quit()
gst_bus.connect("message", on_bus_msg)
pipeline.set_state(Gst.State.PLAYING)
try:
    loop.run()
finally:
    pipeline.set_state(Gst.State.NULL)
"#;

struct PortalSharedFrame {
    frame: StdMutex<Option<(u32, u32, Vec<u8>)>>,
    cond: Condvar,
    seq: StdMutex<u64>,
    last_error: StdMutex<Option<String>>,
    exited: AtomicBool,
}

struct PortalPipeWireCapturer {
    child: Child,
    shared: Arc<PortalSharedFrame>,
    last_seq: u64,
    _stdout_thread: Option<JoinHandle<()>>,
    _stderr_thread: Option<JoinHandle<()>>,
}

impl PortalPipeWireCapturer {
    fn spawn() -> Result<Self> {
        if !command_exists("python3") {
            bail!("python3 not available for Portal ScreenCast");
        }
        let mut child = Command::new("python3")
            .args(["-u", "-c", WAYLAND_PORTAL_PIPEWIRE_SCRIPT])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .context("spawn Wayland Portal PipeWire capturer")?;

        let mut stdout = child
            .stdout
            .take()
            .ok_or_else(|| anyhow!("missing stdout on Portal capturer"))?;
        let stderr = child
            .stderr
            .take()
            .ok_or_else(|| anyhow!("missing stderr on Portal capturer"))?;

        let shared = Arc::new(PortalSharedFrame {
            frame: StdMutex::new(None),
            cond: Condvar::new(),
            seq: StdMutex::new(0),
            last_error: StdMutex::new(None),
            exited: AtomicBool::new(false),
        });

        let sh_err = shared.clone();
        let err_th = std::thread::Builder::new()
            .name("qlink-pw-err".into())
            .spawn(move || {
                let mut reader = BufReader::new(stderr);
                let mut line = String::new();
                while let Ok(n) = reader.read_line(&mut line) {
                    if n == 0 {
                        break;
                    }
                    let trimmed = line.trim();
                    if let Some(msg) = trimmed.strip_prefix("QLINK_PW_ERR:") {
                        if let Ok(mut g) = sh_err.last_error.lock() {
                            *g = Some(msg.to_string());
                        }
                    } else if !trimmed.is_empty() {
                        if let Ok(mut g) = sh_err.last_error.lock() {
                            if g.is_none() {
                                *g = Some(trimmed.to_string());
                            }
                        }
                    }
                    line.clear();
                }
            })
            .ok();

        let sh_out = shared.clone();
        let out_th = std::thread::Builder::new()
            .name("qlink-pw-out".into())
            .spawn(move || {
                let mut hdr = [0u8; 8];
                while stdout.read_exact(&mut hdr).is_ok() {
                    let w = u32::from_be_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]);
                    let h = u32::from_be_bytes([hdr[4], hdr[5], hdr[6], hdr[7]]);
                    let need = (w as usize).saturating_mul(h as usize).saturating_mul(4);
                    if w == 0 || h == 0 || need == 0 || need > 64 * 1024 * 1024 {
                        break;
                    }
                    let mut buf = vec![0u8; need];
                    if stdout.read_exact(&mut buf).is_err() {
                        break;
                    }
                    if let Ok(mut fg) = sh_out.frame.lock() {
                        *fg = Some((w, h, buf));
                    }
                    if let Ok(mut sg) = sh_out.seq.lock() {
                        *sg += 1;
                    }
                    sh_out.cond.notify_all();
                }
                sh_out.exited.store(true, Ordering::Release);
                sh_out.cond.notify_all();
            })
            .ok();

        let cap = Self {
            child,
            shared,
            last_seq: 0,
            _stdout_thread: out_th,
            _stderr_thread: err_th,
        };
        Ok(cap)
    }

    fn wait_initial_frame(&mut self, timeout: Duration, bgra_out: &mut Vec<u8>) -> Result<(u32, u32)> {
        let deadline = Instant::now() + timeout;
        let mut guard = self
            .shared
            .frame
            .lock()
            .map_err(|_| anyhow!("portal mutex poisoned"))?;
        loop {
            if let Some((w, h, ref buf)) = *guard {
                bgra_out.resize(buf.len(), 0);
                bgra_out.copy_from_slice(buf);
                self.last_seq = self.shared.seq.lock().map(|v| *v).unwrap_or(0);
                return Ok((w, h));
            }
            if self.shared.exited.load(Ordering::Acquire) {
                let err = self
                    .shared
                    .last_error
                    .lock()
                    .ok()
                    .and_then(|g| g.clone())
                    .unwrap_or_else(|| "Portal ScreenCast exited before delivering frames".into());
                bail!("{err}");
            }
            let rem = deadline.saturating_duration_since(Instant::now());
            if rem.is_zero() {
                bail!("Portal ScreenCast timed out waiting for first frame");
            }
            let (next_g, _) = self
                .shared
                .cond
                .wait_timeout(guard, rem.min(Duration::from_millis(200)))
                .map_err(|_| anyhow!("portal cond wait poisoned"))?;
            guard = next_g;
        }
    }

    fn grab_latest(&mut self, bgra_out: &mut Vec<u8>) -> Result<Option<(u32, u32)>> {
        if self.shared.exited.load(Ordering::Acquire) {
            let err = self
                .shared
                .last_error
                .lock()
                .ok()
                .and_then(|g| g.clone())
                .unwrap_or_else(|| "Portal ScreenCast stream stopped".into());
            bail!("{err}");
        }
        let cur_seq = self.shared.seq.lock().map(|v| *v).unwrap_or(0);
        if cur_seq == self.last_seq {
            return Ok(None);
        }
        let guard = self
            .shared
            .frame
            .lock()
            .map_err(|_| anyhow!("portal mutex poisoned"))?;
        if let Some((w, h, ref buf)) = *guard {
            bgra_out.resize(buf.len(), 0);
            bgra_out.copy_from_slice(buf);
            self.last_seq = cur_seq;
            return Ok(Some((w, h)));
        }
        Ok(None)
    }
}

impl Drop for PortalPipeWireCapturer {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum WaylandBackend {
    Unknown,
    PortalPipeWire,
    Grim,
    Spectacle,
    GnomeScreenshot,
    GdbusGnome,
    X11Fallback,
}

/// High-FPS Linux screen capturer:
/// - X11 sessions: X11 MIT-SHM -> X11 GetImage
/// - Wayland sessions: XDG Portal PipeWire -> `grim` -> `spectacle` / `gnome-screenshot` / `gdbus`
///   -> non-black X11/XWayland fallback
pub struct LinuxScreenCapturer {
    wayland_session: bool,
    x11: Option<X11State>,
    portal: Option<PortalPipeWireCapturer>,
    wayland_backend: WaylandBackend,
    portal_failed: bool,
    grim_failed: bool,
    last_hash: Option<[u8; 32]>,
    has_emitted_first: bool,
}

impl LinuxScreenCapturer {
    pub fn new(display_idx: u32) -> Result<Self> {
        let wayland_session = is_wayland_session();
        let x11 = X11State::open(display_idx).ok();
        if x11.is_none() && !wayland_session {
            bail!("neither X11 (DISPLAY) nor Wayland (WAYLAND_DISPLAY) is available");
        }
        Ok(Self {
            wayland_session,
            x11,
            portal: None,
            wayland_backend: WaylandBackend::Unknown,
            portal_failed: false,
            grim_failed: !command_exists("grim"),
            last_hash: None,
            has_emitted_first: false,
        })
    }

    pub fn capture_frame(&mut self, force_emit: bool, bgra_out: &mut Vec<u8>) -> Result<CaptureTick> {
        if !self.wayland_session {
            let x11 = self
                .x11
                .as_mut()
                .ok_or_else(|| anyhow!("X11 state unavailable"))?;
            let (w, h) = x11.grab(bgra_out)?;
            return self.finish_frame(w, h, force_emit, bgra_out);
        }

        if let Some((w, h)) = self.capture_wayland_step(bgra_out)? {
            return self.finish_frame(w, h, force_emit, bgra_out);
        }
        Ok(CaptureTick::Unchanged)
    }

    fn finish_frame(
        &mut self,
        w: u32,
        h: u32,
        force_emit: bool,
        bgra_out: &[u8],
    ) -> Result<CaptureTick> {
        let digest = *blake3::hash(bgra_out).as_bytes();
        if !force_emit && self.has_emitted_first && self.last_hash == Some(digest) {
            return Ok(CaptureTick::Unchanged);
        }
        self.last_hash = Some(digest);
        self.has_emitted_first = true;
        Ok(CaptureTick::Frame {
            width: w,
            height: h,
        })
    }

    fn capture_wayland_step(&mut self, bgra_out: &mut Vec<u8>) -> Result<Option<(u32, u32)>> {
        if self.wayland_backend == WaylandBackend::PortalPipeWire {
            if let Some(ref mut pw) = self.portal {
                match pw.grab_latest(bgra_out) {
                    Ok(Some(dims)) => return Ok(Some(dims)),
                    Ok(None) => return Ok(None),
                    Err(e) => {
                        tracing::warn!(error = %e, "Wayland Portal PipeWire stream ended");
                        self.portal = None;
                        self.portal_failed = true;
                        self.wayland_backend = WaylandBackend::Unknown;
                    }
                }
            } else {
                self.wayland_backend = WaylandBackend::Unknown;
            }
        }

        if self.wayland_backend == WaylandBackend::Grim {
            if let Ok(dims) = capture_wayland_grim_bgra(bgra_out) {
                return Ok(Some(dims));
            }
            self.grim_failed = true;
            self.wayland_backend = WaylandBackend::Unknown;
        }

        if self.wayland_backend == WaylandBackend::Spectacle {
            if let Ok(dims) = capture_via_png_tool("spectacle", &["-b", "-n", "-f", "-o"], bgra_out)
            {
                return Ok(Some(dims));
            }
            self.wayland_backend = WaylandBackend::Unknown;
        }

        if self.wayland_backend == WaylandBackend::GnomeScreenshot {
            if let Ok(dims) = capture_via_png_tool("gnome-screenshot", &["-f"], bgra_out) {
                return Ok(Some(dims));
            }
            self.wayland_backend = WaylandBackend::Unknown;
        }

        if self.wayland_backend == WaylandBackend::GdbusGnome {
            if let Ok(dims) = capture_via_gnome_gdbus(bgra_out) {
                return Ok(Some(dims));
            }
            self.wayland_backend = WaylandBackend::Unknown;
        }

        if self.wayland_backend == WaylandBackend::X11Fallback {
            if let Some(ref mut x11) = self.x11 {
                if let Ok(dims) = x11.grab(bgra_out) {
                    if !is_frame_all_black(bgra_out) {
                        return Ok(Some(dims));
                    }
                }
            }
            self.wayland_backend = WaylandBackend::Unknown;
        }

        // Probe Wayland backends in priority order
        let mut last_err = String::new();
        if !self.grim_failed {
            match capture_wayland_grim_bgra(bgra_out) {
                Ok(dims) => {
                    self.wayland_backend = WaylandBackend::Grim;
                    return Ok(Some(dims));
                }
                Err(e) => {
                    self.grim_failed = true;
                    last_err = e.to_string();
                }
            }
        }

        if !self.portal_failed {
            match PortalPipeWireCapturer::spawn() {
                Ok(mut pw) => match pw.wait_initial_frame(Duration::from_secs(16), bgra_out) {
                    Ok(dims) => {
                        self.portal = Some(pw);
                        self.wayland_backend = WaylandBackend::PortalPipeWire;
                        return Ok(Some(dims));
                    }
                    Err(e) => {
                        self.portal_failed = true;
                        last_err = e.to_string();
                    }
                },
                Err(e) => {
                    self.portal_failed = true;
                    last_err = e.to_string();
                }
            }
        }

        if command_exists("spectacle") {
            match capture_via_png_tool("spectacle", &["-b", "-n", "-f", "-o"], bgra_out) {
                Ok(dims) => {
                    self.wayland_backend = WaylandBackend::Spectacle;
                    return Ok(Some(dims));
                }
                Err(e) => last_err = e.to_string(),
            }
        }

        if command_exists("gnome-screenshot") {
            match capture_via_png_tool("gnome-screenshot", &["-f"], bgra_out) {
                Ok(dims) => {
                    self.wayland_backend = WaylandBackend::GnomeScreenshot;
                    return Ok(Some(dims));
                }
                Err(e) => last_err = e.to_string(),
            }
        }

        if command_exists("gdbus") {
            match capture_via_gnome_gdbus(bgra_out) {
                Ok(dims) => {
                    self.wayland_backend = WaylandBackend::GdbusGnome;
                    return Ok(Some(dims));
                }
                Err(e) => last_err = e.to_string(),
            }
        }

        if let Some(ref mut x11) = self.x11 {
            if let Ok(dims) = x11.grab(bgra_out) {
                if !is_frame_all_black(bgra_out) {
                    self.wayland_backend = WaylandBackend::X11Fallback;
                    return Ok(Some(dims));
                }
                last_err = if last_err.is_empty() {
                    "XWayland captured an all-black root framebuffer".to_string()
                } else {
                    format!("{last_err}; XWayland captured an all-black framebuffer")
                };
            }
        }

        bail!(
            "wayland_capture_failed: Linux Wayland 会话无法采集桌面画面（{last_err}）。请允许系统屏幕共享授权弹窗、安装 gstreamer1.0-pipewire / grim，或切换为 Xorg (X11) 会话。"
        )
    }
}

fn capture_via_png_tool(bin: &str, prefix_args: &[&str], bgra_out: &mut Vec<u8>) -> Result<(u32, u32)> {
    let tmp = std::env::temp_dir().join(format!("qlink-wl-{}-{bin}.png", std::process::id()));
    let status = Command::new(bin)
        .args(prefix_args)
        .arg(&tmp)
        .status()
        .with_context(|| format!("run {bin}"))?;
    if !status.success() {
        let _ = std::fs::remove_file(&tmp);
        bail!("{bin} exited with {status}");
    }
    let raw = std::fs::read(&tmp);
    let _ = std::fs::remove_file(&tmp);
    let bytes = raw.context("read PNG screenshot")?;
    decode_png_to_bgra(&bytes, bgra_out)
}

fn capture_via_gnome_gdbus(bgra_out: &mut Vec<u8>) -> Result<(u32, u32)> {
    let tmp = std::env::temp_dir().join(format!("qlink-wl-{}-gnome.png", std::process::id()));
    let tmp_str = tmp.to_string_lossy().to_string();
    let status = Command::new("gdbus")
        .args([
            "call",
            "--session",
            "--dest",
            "org.gnome.Shell.Screenshot",
            "--object-path",
            "/org/gnome/Shell/Screenshot",
            "--method",
            "org.gnome.Shell.Screenshot.Screenshot",
            "false",
            "false",
            &tmp_str,
        ])
        .status()
        .context("run gdbus GNOME screenshot")?;
    if !status.success() {
        let _ = std::fs::remove_file(&tmp);
        bail!("gdbus Screenshot exited with {status}");
    }
    let raw = std::fs::read(&tmp);
    let _ = std::fs::remove_file(&tmp);
    let bytes = raw.context("read GNOME screenshot")?;
    decode_png_to_bgra(&bytes, bgra_out)
}

fn decode_png_to_bgra(raw_png: &[u8], bgra_out: &mut Vec<u8>) -> Result<(u32, u32)> {
    let img = image::load_from_memory(raw_png).context("decode Wayland PNG")?;
    let rgba = img.to_rgba8();
    let w = rgba.width().max(1);
    let h = rgba.height().max(1);
    let src = rgba.as_raw();
    bgra_out.resize((w as usize) * (h as usize) * 4, 255);
    for (s, d) in src.chunks_exact(4).zip(bgra_out.chunks_exact_mut(4)) {
        d[0] = s[2]; // B
        d[1] = s[1]; // G
        d[2] = s[0]; // R
        d[3] = 255;
    }
    Ok((w, h))
}

/// Fast zero-temp-file Wayland capture using `grim -t ppm -` (raw binary P6 PPM -> BGRA).
fn capture_wayland_grim_bgra(bgra_out: &mut Vec<u8>) -> Result<(u32, u32)> {
    let out = Command::new("grim")
        .args(["-t", "ppm", "-"])
        .output()
        .context("run Wayland grim -t ppm -")?;
    if !out.status.success() {
        bail!("grim failed with {}", out.status);
    }
    parse_ppm_to_bgra(&out.stdout, bgra_out)
}

fn parse_ppm_to_bgra(data: &[u8], bgra_out: &mut Vec<u8>) -> Result<(u32, u32)> {
    // Parse P6 header: `P6\n<width> <height>\n<maxval>\n<RGB bytes>`
    if data.len() < 12 || &data[0..2] != b"P6" {
        bail!("invalid PPM header from grim");
    }
    let mut idx = 2usize;
    let mut nums = [0u32; 3];
    for slot in &mut nums {
        while idx < data.len() && (data[idx].is_ascii_whitespace() || data[idx] == b'#') {
            if data[idx] == b'#' {
                while idx < data.len() && data[idx] != b'\n' {
                    idx += 1;
                }
            } else {
                idx += 1;
            }
        }
        let start = idx;
        while idx < data.len() && data[idx].is_ascii_digit() {
            idx += 1;
        }
        let s = std::str::from_utf8(&data[start..idx]).context("PPM header utf8")?;
        *slot = s.parse::<u32>().context("PPM header integer")?;
    }
    if idx < data.len() && data[idx].is_ascii_whitespace() {
        idx += 1;
    }
    let (w, h) = (nums[0].max(1), nums[1].max(1));
    let rgb_need = (w as usize) * (h as usize) * 3;
    if data.len() < idx + rgb_need {
        bail!("truncated PPM payload");
    }
    bgra_out.resize((w as usize) * (h as usize) * 4, 255);
    let rgb = &data[idx..idx + rgb_need];
    for (src, dst) in rgb.chunks_exact(3).zip(bgra_out.chunks_exact_mut(4)) {
        dst[0] = src[2]; // B
        dst[1] = src[1]; // G
        dst[2] = src[0]; // R
        dst[3] = 255;
    }
    Ok((w, h))
}

/// Single-frame BGRA capture for multi-source stitching / JPEG fallback.
pub fn capture_screen_bgra_once(display_idx: u32) -> Result<(u32, u32, Vec<u8>)> {
    let mut cap = LinuxScreenCapturer::new(display_idx)?;
    let mut buf = Vec::new();
    match cap.capture_frame(true, &mut buf)? {
        CaptureTick::Frame { width, height } => Ok((width, height, buf)),
        CaptureTick::Unchanged => bail!("empty capture"),
    }
}

// ---------------------------------------------------------------------------
// Native X11 XTEST input injection (with Wayland `ydotool` fallback)
// ---------------------------------------------------------------------------

struct X11InputState {
    conn: RustConnection,
    root: xproto::Window,
    root_w: u16,
    root_h: u16,
    min_keycode: u8,
    keysyms_per_keycode: usize,
    keysyms: Vec<u32>,
    pressed_keycodes: Vec<u8>,
}

impl X11InputState {
    fn open() -> Result<Self> {
        let (conn, screen_num) = RustConnection::connect(None)?;
        let (root, root_w, root_h) = {
            let screen = &conn.setup().roots[screen_num];
            (
                screen.root,
                screen.width_in_pixels.max(1),
                screen.height_in_pixels.max(1),
            )
        };
        let min_kc = conn.setup().min_keycode;
        let max_kc = conn.setup().max_keycode;
        let count = max_kc.saturating_sub(min_kc).saturating_add(1);
        let map = conn.get_keyboard_mapping(min_kc, count)?.reply()?;
        Ok(Self {
            conn,
            root,
            root_w,
            root_h,
            min_keycode: min_kc,
            keysyms_per_keycode: map.keysyms_per_keycode.max(1) as usize,
            keysyms: map.keysyms,
            pressed_keycodes: Vec::new(),
        })
    }

    fn keysym_to_keycode(&self, sym: u32) -> Option<u8> {
        let stride = self.keysyms_per_keycode;
        for (idx, chunk) in self.keysyms.chunks(stride).enumerate() {
            if chunk.first().copied() == Some(sym) || chunk.get(1).copied() == Some(sym) {
                return Some(self.min_keycode.saturating_add(idx as u8));
            }
        }
        None
    }
}

static X11_INPUT: Mutex<Option<X11InputState>> = Mutex::new(None);

pub fn inject_input_linux(ev: &InputEvent, frame_w: u32, frame_h: u32) {
    let mut guard = X11_INPUT.lock();
    if guard.is_none() {
        *guard = X11InputState::open().ok();
    }
    if let Some(ref mut st) = *guard {
        let ok = inject_xtest(st, ev, frame_w, frame_h).is_ok();
        if ok {
            return;
        }
        *guard = None;
    }
    drop(guard);

    // Best-effort Wayland fallback via `ydotool` if present.
    inject_wayland_ydotool(ev);
}

fn inject_xtest(st: &mut X11InputState, ev: &InputEvent, frame_w: u32, frame_h: u32) -> Result<()> {
    match *ev {
        InputEvent::MouseMove { x, y, relative } => {
            if relative {
                xtest::fake_input(
                    &st.conn,
                    MOTION_NOTIFY_EVENT,
                    1,
                    0,
                    x11rb::NONE,
                    x.clamp(i16::MIN as i32, i16::MAX as i32) as i16,
                    y.clamp(i16::MIN as i32, i16::MAX as i32) as i16,
                    0,
                )?;
            } else {
                let rx = if frame_w > 0 {
                    ((f64::from(x) / f64::from(frame_w)) * f64::from(st.root_w)).round() as i32
                } else {
                    x
                };
                let ry = if frame_h > 0 {
                    ((f64::from(y) / f64::from(frame_h)) * f64::from(st.root_h)).round() as i32
                } else {
                    y
                };
                xtest::fake_input(
                    &st.conn,
                    MOTION_NOTIFY_EVENT,
                    0,
                    0,
                    st.root,
                    rx.clamp(0, i16::MAX as i32) as i16,
                    ry.clamp(0, i16::MAX as i32) as i16,
                    0,
                )?;
            }
        }
        InputEvent::MouseButton { button, pressed } => {
            // JS mouse button: 0=left->X11 1, 1=middle->X11 2, 2=right->X11 3
            let xbtn = match button {
                0 => 1u8,
                1 => 2u8,
                2 => 3u8,
                _ => return Ok(()),
            };
            let etype = if pressed {
                BUTTON_PRESS_EVENT
            } else {
                BUTTON_RELEASE_EVENT
            };
            xtest::fake_input(&st.conn, etype, xbtn, 0, x11rb::NONE, 0, 0, 0)?;
        }
        InputEvent::MouseWheel { dx, dy } => {
            if dy != 0 {
                let btn = if dy < 0 { 4u8 } else { 5u8 }; // X11 button 4 = scroll up, 5 = scroll down
                xtest::fake_input(&st.conn, BUTTON_PRESS_EVENT, btn, 0, x11rb::NONE, 0, 0, 0)?;
                xtest::fake_input(&st.conn, BUTTON_RELEASE_EVENT, btn, 0, x11rb::NONE, 0, 0, 0)?;
            }
            if dx != 0 {
                let btn = if dx < 0 { 6u8 } else { 7u8 };
                xtest::fake_input(&st.conn, BUTTON_PRESS_EVENT, btn, 0, x11rb::NONE, 0, 0, 0)?;
                xtest::fake_input(&st.conn, BUTTON_RELEASE_EVENT, btn, 0, x11rb::NONE, 0, 0, 0)?;
            }
        }
        InputEvent::Key { scancode, pressed } => {
            if let Some(sym) = js_keycode_to_x11_keysym(scancode) {
                if let Some(kc) = st.keysym_to_keycode(sym) {
                    if pressed {
                        if !st.pressed_keycodes.contains(&kc) {
                            st.pressed_keycodes.push(kc);
                        }
                    } else {
                        st.pressed_keycodes.retain(|&k| k != kc);
                    }
                    let etype = if pressed {
                        KEY_PRESS_EVENT
                    } else {
                        KEY_RELEASE_EVENT
                    };
                    xtest::fake_input(&st.conn, etype, kc, 0, x11rb::NONE, 0, 0, 0)?;
                }
            }
        }
        InputEvent::Text { ref text } => {
            let shift_kc = st.keysym_to_keycode(0xFFE1);
            let mut non_ascii = String::new();
            let flush_non_ascii = |buf: &mut String, st: &X11InputState| -> Result<()> {
                if buf.is_empty() {
                    return Ok(());
                }
                if crate::clipboard::write_os_clipboard(buf).is_ok() {
                    if let (Some(ctrl), Some(vk)) =
                        (st.keysym_to_keycode(0xFFE3), st.keysym_to_keycode(b'v' as u32))
                    {
                        xtest::fake_input(&st.conn, KEY_PRESS_EVENT, ctrl, 0, x11rb::NONE, 0, 0, 0)?;
                        xtest::fake_input(&st.conn, KEY_PRESS_EVENT, vk, 0, x11rb::NONE, 0, 0, 0)?;
                        xtest::fake_input(&st.conn, KEY_RELEASE_EVENT, vk, 0, x11rb::NONE, 0, 0, 0)?;
                        xtest::fake_input(&st.conn, KEY_RELEASE_EVENT, ctrl, 0, x11rb::NONE, 0, 0, 0)?;
                    }
                }
                buf.clear();
                Ok(())
            };

            for ch in text.chars() {
                if let Some((sym, needs_shift)) = char_to_x11_keysym(ch) {
                    if let Some(kc) = st.keysym_to_keycode(sym) {
                        flush_non_ascii(&mut non_ascii, st)?;
                        if needs_shift {
                            if let Some(sk) = shift_kc {
                                xtest::fake_input(&st.conn, KEY_PRESS_EVENT, sk, 0, x11rb::NONE, 0, 0, 0)?;
                            }
                        }
                        xtest::fake_input(&st.conn, KEY_PRESS_EVENT, kc, 0, x11rb::NONE, 0, 0, 0)?;
                        xtest::fake_input(&st.conn, KEY_RELEASE_EVENT, kc, 0, x11rb::NONE, 0, 0, 0)?;
                        if needs_shift {
                            if let Some(sk) = shift_kc {
                                xtest::fake_input(&st.conn, KEY_RELEASE_EVENT, sk, 0, x11rb::NONE, 0, 0, 0)?;
                            }
                        }
                        continue;
                    }
                }
                non_ascii.push(ch);
            }
            flush_non_ascii(&mut non_ascii, st)?;
        }
        InputEvent::ReleaseAllKeys => {
            for kc in st.pressed_keycodes.drain(..) {
                xtest::fake_input(&st.conn, KEY_RELEASE_EVENT, kc, 0, x11rb::NONE, 0, 0, 0)?;
            }
        }
    }
    st.conn.flush()?;
    Ok(())
}

fn char_to_x11_keysym(ch: char) -> Option<(u32, bool)> {
    Some(match ch {
        '\n' | '\r' => (0xFF0D, false),
        '\t' => (0xFF09, false),
        'a'..='z' => (ch as u32, false),
        'A'..='Z' => ((ch as u32) + 32, true),
        '0'..='9' | ' ' | '-' | '=' | '[' | ']' | '\\' | ';' | '\'' | ',' | '.' | '/' | '`' => {
            (ch as u32, false)
        }
        '!' => (b'1' as u32, true),
        '@' => (b'2' as u32, true),
        '#' => (b'3' as u32, true),
        '$' => (b'4' as u32, true),
        '%' => (b'5' as u32, true),
        '^' => (b'6' as u32, true),
        '&' => (b'7' as u32, true),
        '*' => (b'8' as u32, true),
        '(' => (b'9' as u32, true),
        ')' => (b'0' as u32, true),
        '_' => (b'-' as u32, true),
        '+' => (b'=' as u32, true),
        '{' => (b'[' as u32, true),
        '}' => (b']' as u32, true),
        '|' => (b'\\' as u32, true),
        ':' => (b';' as u32, true),
        '"' => (b'\'' as u32, true),
        '<' => (b',' as u32, true),
        '>' => (b'.' as u32, true),
        '?' => (b'/' as u32, true),
        '~' => (b'`' as u32, true),
        _ => return None,
    })
}

fn js_keycode_to_x11_keysym(code: u32) -> Option<u32> {
    match code {
        8 => Some(0xFF08),  // BackSpace
        9 => Some(0xFF09),  // Tab
        13 => Some(0xFF0D), // Return
        16 => Some(0xFFE1), // Shift_L
        17 => Some(0xFFE3), // Control_L
        18 => Some(0xFFE9), // Alt_L
        20 => Some(0xFFE5), // Caps_Lock
        27 => Some(0xFF1B), // Escape
        32 => Some(0x0020), // space
        33 => Some(0xFF55), // Page_Up
        34 => Some(0xFF56), // Page_Down
        35 => Some(0xFF57), // End
        36 => Some(0xFF50), // Home
        37 => Some(0xFF51), // Left
        38 => Some(0xFF52), // Up
        39 => Some(0xFF53), // Right
        40 => Some(0xFF54), // Down
        45 => Some(0xFF63), // Insert
        46 => Some(0xFFFF), // Delete
        48..=57 => Some(code),          // '0'..'9'
        65..=90 => Some(code + 32),     // 'a'..'z'
        91 | 93 => Some(0xFFEB),        // Super_L
        112..=123 => Some(0xFFBE + (code - 112)), // F1..F12
        186 => Some(b';' as u32),
        187 => Some(b'=' as u32),
        188 => Some(b',' as u32),
        189 => Some(b'-' as u32),
        190 => Some(b'.' as u32),
        191 => Some(b'/' as u32),
        192 => Some(b'`' as u32),
        219 => Some(b'[' as u32),
        220 => Some(b'\\' as u32),
        221 => Some(b']' as u32),
        222 => Some(b'\'' as u32),
        _ => None,
    }
}

fn inject_wayland_ydotool(ev: &InputEvent) {
    match *ev {
        InputEvent::MouseMove { x, y, relative } => {
            let mut cmd = Command::new("ydotool");
            cmd.arg("mousemove");
            if !relative {
                cmd.arg("-a");
            }
            let _ = cmd.args(["-x", &x.to_string(), "-y", &y.to_string()]).status();
        }
        InputEvent::MouseButton { button, pressed } => {
            let code = match (button, pressed) {
                (0, true) => "0x40",
                (0, false) => "0x80",
                (1, true) => "0x42",
                (1, false) => "0x82",
                (2, true) => "0x41",
                (2, false) => "0x81",
                _ => return,
            };
            let _ = Command::new("ydotool").args(["click", code]).status();
        }
        InputEvent::Text { ref text } => {
            if text.is_ascii() {
                let _ = Command::new("ydotool").args(["type", "--", text]).status();
            } else if crate::clipboard::write_os_clipboard(text).is_ok() {
                let _ = Command::new("ydotool")
                    .args(["key", "29:1", "47:1", "47:0", "29:0"])
                    .status();
            }
        }
        InputEvent::ReleaseAllKeys => {}
        _ => {}
    }
}
