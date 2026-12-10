//! Interactive remote PTY terminal (no sshd required!) AND generic TCP Port Forwarding /
//! SSH `ProxyCommand` tunnel over QUIC (`ChannelKind::Terminal` & `ChannelKind::Tunnel`).

use std::net::SocketAddr;

use anyhow::{Context, Result, bail};
use qlink_net::{QlinkSession, read_len_prefixed, write_len_prefixed};
use qlink_proto::channel::ChannelKind;
use quinn::{RecvStream, SendStream};
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

const FRAME_DATA: u8 = 0x01;
const FRAME_RESIZE: u8 = 0x02;
const FRAME_EXIT: u8 = 0x03;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TerminalStart {
    pub cols: u16,
    pub rows: u16,
    #[serde(default)]
    pub shell: Option<String>,
    #[serde(default)]
    pub command: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TunnelReq {
    pub target_host: String,
    pub target_port: u16,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TunnelResp {
    pub ok: bool,
    #[serde(default)]
    pub error: Option<String>,
}

// ---------------------------------------------------------------------------
// Terminal framed I/O helpers
// ---------------------------------------------------------------------------

pub async fn write_term_data(send: &mut SendStream, data: &[u8]) -> Result<()> {
    let mut hdr = [0u8; 5];
    hdr[0] = FRAME_DATA;
    hdr[1..5].copy_from_slice(&(data.len() as u32).to_be_bytes());
    send.write_all(&hdr).await?;
    send.write_all(data).await?;
    Ok(())
}

pub async fn write_term_resize(send: &mut SendStream, cols: u16, rows: u16) -> Result<()> {
    let mut pkt = [0u8; 5];
    pkt[0] = FRAME_RESIZE;
    pkt[1..3].copy_from_slice(&cols.to_be_bytes());
    pkt[3..5].copy_from_slice(&rows.to_be_bytes());
    send.write_all(&pkt).await?;
    Ok(())
}

pub async fn write_term_exit(send: &mut SendStream, code: i32) -> Result<()> {
    let mut pkt = [0u8; 5];
    pkt[0] = FRAME_EXIT;
    pkt[1..5].copy_from_slice(&code.to_be_bytes());
    send.write_all(&pkt).await?;
    Ok(())
}

pub enum TermFrame {
    Data(Vec<u8>),
    Resize { cols: u16, rows: u16 },
    Exit(i32),
}

pub async fn read_term_frame(recv: &mut RecvStream) -> Result<Option<TermFrame>> {
    let mut kind = [0u8; 1];
    match recv.read_exact(&mut kind).await {
        Ok(()) => {}
        Err(quinn::ReadExactError::FinishedEarly(0)) => return Ok(None),
        Err(e) => return Err(e.into()),
    }
    match kind[0] {
        FRAME_DATA => {
            let mut len_buf = [0u8; 4];
            recv.read_exact(&mut len_buf).await?;
            let len = u32::from_be_bytes(len_buf) as usize;
            if len > 4 * 1024 * 1024 {
                bail!("terminal frame too large: {len}");
            }
            let mut data = vec![0u8; len];
            recv.read_exact(&mut data).await?;
            Ok(Some(TermFrame::Data(data)))
        }
        FRAME_RESIZE => {
            let mut b = [0u8; 4];
            recv.read_exact(&mut b).await?;
            Ok(Some(TermFrame::Resize {
                cols: u16::from_be_bytes([b[0], b[1]]),
                rows: u16::from_be_bytes([b[2], b[3]]),
            }))
        }
        FRAME_EXIT => {
            let mut b = [0u8; 4];
            recv.read_exact(&mut b).await?;
            Ok(Some(TermFrame::Exit(i32::from_be_bytes(b))))
        }
        other => bail!("unknown terminal frame tag: 0x{other:02x}"),
    }
}

// ---------------------------------------------------------------------------
// Agent-side PTY terminal handler
// ---------------------------------------------------------------------------

pub async fn handle_terminal_channel(send: SendStream, mut recv: RecvStream) -> Result<()> {
    let start_raw = read_len_prefixed(&mut recv, 64 * 1024).await?;
    let start: TerminalStart = serde_json::from_slice(&start_raw)?;

    #[cfg(unix)]
    {
        handle_terminal_unix(start, send, recv).await
    }

    #[cfg(not(unix))]
    {
        handle_terminal_piped(start, send, recv).await
    }
}

#[cfg(unix)]
async fn handle_terminal_unix(
    start: TerminalStart,
    mut send: SendStream,
    mut recv: RecvStream,
) -> Result<()> {
    use std::ffi::CStr;
    use std::io::{Read, Write};
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
    use std::os::unix::process::CommandExt;

    let (master_fd, slave_fd) = unsafe {
        let mfd = libc::posix_openpt(libc::O_RDWR | libc::O_NOCTTY);
        if mfd < 0 {
            bail!("posix_openpt failed: {}", std::io::Error::last_os_error());
        }
        if libc::grantpt(mfd) != 0 || libc::unlockpt(mfd) != 0 {
            libc::close(mfd);
            bail!("grantpt/unlockpt failed: {}", std::io::Error::last_os_error());
        }
        let name_ptr = libc::ptsname(mfd);
        if name_ptr.is_null() {
            libc::close(mfd);
            bail!("ptsname failed");
        }
        let sfd = libc::open(name_ptr, libc::O_RDWR | libc::O_NOCTTY);
        if sfd < 0 {
            libc::close(mfd);
            bail!(
                "open slave pty {:?} failed: {}",
                CStr::from_ptr(name_ptr),
                std::io::Error::last_os_error()
            );
        }
        let ws = libc::winsize {
            ws_row: start.rows.max(1),
            ws_col: start.cols.max(1),
            ws_xpixel: 0,
            ws_ypixel: 0,
        };
        let _ = libc::ioctl(mfd, libc::TIOCSWINSZ as _, &ws);
        (OwnedFd::from_raw_fd(mfd), OwnedFd::from_raw_fd(sfd))
    };

    let shell = start
        .shell
        .filter(|s| !s.is_empty())
        .or_else(|| std::env::var("SHELL").ok())
        .unwrap_or_else(|| "/bin/sh".to_string());

    let mut cmd = std::process::Command::new(&shell);
    if let Some(ref c) = start.command {
        cmd.arg("-c").arg(c);
    }
    cmd.env("TERM", "xterm-256color");

    let s_raw = slave_fd.as_raw_fd();
    let m_raw = master_fd.as_raw_fd();
    unsafe {
        cmd.pre_exec(move || {
            if libc::setsid() < 0 {
                return Err(std::io::Error::last_os_error());
            }
            let _ = libc::ioctl(s_raw, libc::TIOCSCTTY as _, 0);
            libc::dup2(s_raw, 0);
            libc::dup2(s_raw, 1);
            libc::dup2(s_raw, 2);
            if s_raw > 2 {
                libc::close(s_raw);
            }
            if m_raw > 2 {
                libc::close(m_raw);
            }
            Ok(())
        });
    }

    let mut child = cmd.spawn().with_context(|| format!("spawn shell {shell}"))?;
    drop(slave_fd);

    let master_file = std::fs::File::from(master_fd);
    let mut reader_file = master_file.try_clone()?;
    let mut writer_file = master_file;
    let resize_raw_fd = writer_file.as_raw_fd();

    let (out_tx, mut out_rx) = tokio::sync::mpsc::channel::<Vec<u8>>(64);
    let read_task = tokio::task::spawn_blocking(move || {
        let mut buf = [0u8; 4096];
        loop {
            match reader_file.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => {
                    if out_tx.blocking_send(buf[..n].to_vec()).is_err() {
                        break;
                    }
                }
                Err(_) => break,
            }
        }
    });

    let (in_tx, mut in_rx) = tokio::sync::mpsc::channel::<Vec<u8>>(64);
    let write_task = tokio::task::spawn_blocking(move || {
        while let Some(chunk) = in_rx.blocking_recv() {
            if writer_file.write_all(&chunk).is_err() {
                break;
            }
        }
    });

    let send_task = tokio::spawn(async move {
        while let Some(chunk) = out_rx.recv().await {
            if write_term_data(&mut send, &chunk).await.is_err() {
                break;
            }
        }
        send
    });

    let recv_task = tokio::spawn(async move {
        while let Ok(Some(frame)) = read_term_frame(&mut recv).await {
            match frame {
                TermFrame::Data(d) => {
                    if in_tx.send(d).await.is_err() {
                        break;
                    }
                }
                TermFrame::Resize { cols, rows } => unsafe {
                    let ws = libc::winsize {
                        ws_row: rows.max(1),
                        ws_col: cols.max(1),
                        ws_xpixel: 0,
                        ws_ypixel: 0,
                    };
                    let _ = libc::ioctl(resize_raw_fd, libc::TIOCSWINSZ as _, &ws);
                },
                TermFrame::Exit(_) => break,
            }
        }
    });

    let exit_code = tokio::task::spawn_blocking(move || {
        child
            .wait()
            .ok()
            .and_then(|s| s.code())
            .unwrap_or(0)
    })
    .await
    .unwrap_or(0);

    let _ = read_task.await;
    recv_task.abort();
    drop(write_task);

    if let Ok(mut send) = send_task.await {
        let _ = write_term_exit(&mut send, exit_code).await;
        let _ = send.finish();
    }
    Ok(())
}

#[cfg(not(unix))]
async fn handle_terminal_piped(
    start: TerminalStart,
    mut send: SendStream,
    mut recv: RecvStream,
) -> Result<()> {
    let shell = start
        .shell
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "cmd.exe".to_string());
    let mut cmd = tokio::process::Command::new(&shell);
    if let Some(ref c) = start.command {
        cmd.arg("/C").arg(c);
    }
    cmd.stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped());

    let mut child = cmd.spawn()?;
    let mut stdin = child.stdin.take().unwrap();
    let mut stdout = child.stdout.take().unwrap();
    let mut stderr = child.stderr.take().unwrap();

    let (out_tx, mut out_rx) = tokio::sync::mpsc::channel::<Vec<u8>>(64);
    let tx1 = out_tx.clone();
    let stdout_task = tokio::spawn(async move {
        let mut buf = [0u8; 4096];
        loop {
            match stdout.read(&mut buf).await {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    if tx1.send(buf[..n].to_vec()).await.is_err() {
                        break;
                    }
                }
            }
        }
    });
    let stderr_task = tokio::spawn(async move {
        let mut buf = [0u8; 4096];
        loop {
            match stderr.read(&mut buf).await {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    if out_tx.send(buf[..n].to_vec()).await.is_err() {
                        break;
                    }
                }
            }
        }
    });

    let send_task = tokio::spawn(async move {
        while let Some(chunk) = out_rx.recv().await {
            if write_term_data(&mut send, &chunk).await.is_err() {
                break;
            }
        }
        send
    });

    let recv_task = tokio::spawn(async move {
        while let Ok(Some(frame)) = read_term_frame(&mut recv).await {
            if let TermFrame::Data(d) = frame {
                if stdin.write_all(&d).await.is_err() {
                    break;
                }
                let _ = stdin.flush().await;
            }
        }
    });

    let exit_code = child.wait().await.ok().and_then(|s| s.code()).unwrap_or(0);
    let _ = stdout_task.await;
    let _ = stderr_task.await;
    recv_task.abort();
    if let Ok(mut send) = send_task.await {
        let _ = write_term_exit(&mut send, exit_code).await;
        let _ = send.finish();
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Client-side command execution & interactive shell helper
// ---------------------------------------------------------------------------

/// Execute a single remote command over PTY and collect its output + exit code.
pub async fn run_remote_command(
    session: &QlinkSession,
    command: &str,
) -> Result<(i32, Vec<u8>)> {
    let (mut send, mut recv) = session.open_channel(ChannelKind::Terminal).await?;
    let start = TerminalStart {
        cols: 120,
        rows: 40,
        shell: None,
        command: Some(command.to_string()),
    };
    write_len_prefixed(&mut send, &serde_json::to_vec(&start)?).await?;

    let mut out = Vec::new();
    let mut exit_code = 0;
    while let Some(frame) = read_term_frame(&mut recv).await? {
        match frame {
            TermFrame::Data(d) => out.extend_from_slice(&d),
            TermFrame::Exit(code) => {
                exit_code = code;
                break;
            }
            TermFrame::Resize { .. } => {}
        }
    }
    let _ = send.finish();
    Ok((exit_code, out))
}

// ---------------------------------------------------------------------------
// Generic TCP Port Forwarding & SSH `ProxyCommand` Tunnel (`ChannelKind::Tunnel`)
// ---------------------------------------------------------------------------

/// Agent-side handler: connect to requested local TCP target and bridge bidirectionally.
pub async fn handle_tunnel_channel(mut send: SendStream, mut recv: RecvStream) -> Result<()> {
    let req_raw = read_len_prefixed(&mut recv, 16 * 1024).await?;
    let req: TunnelReq = serde_json::from_slice(&req_raw)?;

    let target = format!("{}:{}", req.target_host, req.target_port);
    let mut tcp = match TcpStream::connect(&target).await {
        Ok(s) => {
            let _ = s.set_nodelay(true);
            let ok = TunnelResp {
                ok: true,
                error: None,
            };
            write_len_prefixed(&mut send, &serde_json::to_vec(&ok)?).await?;
            s
        }
        Err(e) => {
            let fail = TunnelResp {
                ok: false,
                error: Some(format!("connect {target} failed: {e}")),
            };
            let _ = write_len_prefixed(&mut send, &serde_json::to_vec(&fail)?).await;
            let _ = send.finish();
            return Ok(());
        }
    };

    let (mut tcp_r, mut tcp_w) = tcp.split();
    let q_to_t = tokio::io::copy(&mut recv, &mut tcp_w);
    let t_to_q = tokio::io::copy(&mut tcp_r, &mut send);
    let _ = tokio::join!(q_to_t, t_to_q);
    let _ = send.finish();
    Ok(())
}

/// Client-side: open a single tunneled QUIC stream to `remote_host:remote_port`.
pub async fn open_tcp_tunnel(
    session: &QlinkSession,
    remote_host: &str,
    remote_port: u16,
) -> Result<(SendStream, RecvStream)> {
    let (mut send, mut recv) = session.open_channel(ChannelKind::Tunnel).await?;
    let req = TunnelReq {
        target_host: remote_host.to_string(),
        target_port: remote_port,
    };
    write_len_prefixed(&mut send, &serde_json::to_vec(&req)?).await?;

    let resp_raw = read_len_prefixed(&mut recv, 16 * 1024).await?;
    let resp: TunnelResp = serde_json::from_slice(&resp_raw)?;
    if !resp.ok {
        bail!(
            "tunnel rejected: {}",
            resp.error.unwrap_or_else(|| "unknown".into())
        );
    }
    Ok((send, recv))
}

/// Client-side: local TCP listener forwarding every incoming TCP connection over a dedicated QUIC stream.
pub async fn run_local_port_forward(
    session: QlinkSession,
    listen_addr: SocketAddr,
    remote_host: String,
    remote_port: u16,
) -> Result<()> {
    let listener = TcpListener::bind(listen_addr).await?;
    tracing::info!(
        listen = %listener.local_addr()?,
        target = %format!("{remote_host}:{remote_port}"),
        "TCP port forward active over QUIC"
    );

    loop {
        let (mut tcp, peer) = listener.accept().await?;
        let _ = tcp.set_nodelay(true);
        let sess = session.clone();
        let host = remote_host.clone();
        tokio::spawn(async move {
            match open_tcp_tunnel(&sess, &host, remote_port).await {
                Ok((mut q_send, mut q_recv)) => {
                    let (mut t_r, mut t_w) = tcp.split();
                    let a = tokio::io::copy(&mut q_recv, &mut t_w);
                    let b = tokio::io::copy(&mut t_r, &mut q_send);
                    let _ = tokio::join!(a, b);
                    let _ = q_send.finish();
                }
                Err(e) => {
                    tracing::warn!(peer = %peer, error = %e, "tunnel open failed");
                }
            }
        });
    }
}

/// Client-side stdio bridge for `ssh -o ProxyCommand="qlink-cli proxy ..." user@host`
/// and VS Code Remote-SSH!
pub async fn run_stdio_proxy(
    session: &QlinkSession,
    remote_host: &str,
    remote_port: u16,
) -> Result<()> {
    let (mut q_send, mut q_recv) = open_tcp_tunnel(session, remote_host, remote_port).await?;
    let mut stdin = tokio::io::stdin();
    let mut stdout = tokio::io::stdout();

    let a = async {
        let mut buf = [0u8; 16 * 1024];
        loop {
            let n = stdin.read(&mut buf).await?;
            if n == 0 {
                break;
            }
            q_send.write_all(&buf[..n]).await?;
        }
        let _ = q_send.finish();
        Ok::<(), anyhow::Error>(())
    };
    let b = async {
        let mut buf = [0u8; 16 * 1024];
        loop {
            match q_recv.read(&mut buf).await? {
                Some(n) => {
                    stdout.write_all(&buf[..n]).await?;
                    stdout.flush().await?;
                }
                None => break,
            }
        }
        Ok::<(), anyhow::Error>(())
    };
    let _ = tokio::try_join!(a, b);
    Ok(())
}
