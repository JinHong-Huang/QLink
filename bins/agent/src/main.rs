use std::io::Write;
use std::net::{Ipv4Addr, SocketAddr};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use anyhow::Result;
use clap::Parser;
use qlink_classroom::MulticastReceiver;
use qlink_desktop::{
    CaptureSourceSpec, ClipboardTracker, InputEvent, LivePolicyUpdate, LiveTelemetry,
    LocalViewerServer, MAX_CLIPBOARD_BYTES, MediaPipeline, SyntheticPipeline,
    decode_mouse_move_datagram, handle_input_channel, inject_input_event, read_os_clipboard,
    run_remote_desktop_host, send_desktop_frame, write_os_clipboard,
};
use qlink_file::handle_file_channel;
use qlink_net::{
    AccessGrantDuration, AccessPinSnapshot, AccessSecretManager, IncomingSession, NodeIdentity,
    QlinkNode, local_ipv4_partition, read_len_prefixed, write_len_prefixed,
};
use qlink_proto::channel::{ChannelKind, DatagramKind, Permissions};
use qlink_proto::framepkt::FrameReassembler;
use qlink_proto::signaling::{ControlMsg, PinRotationPolicy, SelfHostedConfig};
use qlink_proto::{DEFAULT_AGENT_UDP_PORT, DEFAULT_LAN_DISCOVER_PORT};
use qlink_terminal::{handle_terminal_channel, handle_tunnel_channel};
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::net::lookup_host;

#[derive(Parser, Debug)]
#[command(
    name = "qlink-agent",
    about = "QLink remote control, screen presentation viewer, file transfer, SSH/PTY & classroom daemon (pure Rust)"
)]
struct Args {
    /// Local UDP bind address (single port serves Encrypted QUIC + Plaintext QUIC + P2P Punch)
    #[arg(long, default_value_t = format!("0.0.0.0:{DEFAULT_AGENT_UDP_PORT}"))]
    bind: String,

    /// Access secret rotation policy: `hourly` (1h), `monthly` (30d), or `permanent`
    #[arg(long, env = "QLINK_PIN_ROTATION")]
    pin_rotation: Option<String>,

    /// Optional custom access secret (>= 14 characters); defaults policy to `permanent` unless --pin-rotation is set
    #[arg(long, env = "QLINK_PIN_SECRET")]
    pin_secret: Option<String>,

    /// Regenerate this agent's Ed25519 certificate & keypair (invalidates all old 256-bit cert PINs)
    #[arg(long, default_value_t = false)]
    reset_cert: bool,

    /// Print the current full 256-bit Connection PIN (`<64-hex SHA-256>-<secret>`) and exit
    #[arg(long, default_value_t = false)]
    print_pin: bool,

    /// Print structured local identity, LAN/public addresses & PIN JSON snapshot without binding any UDP port, then exit
    #[arg(long, default_value_t = false)]
    info_json: bool,

    /// Force rotate to a fresh random 16-char secret immediately (invalidating previous secret)
    #[arg(long, default_value_t = false)]
    refresh_pin: bool,

    /// Issue a time-limited access grant (`1h`, `1d`, `7d`, `30d`, `permanent`) and emit structured JSON without binding any UDP port, then exit
    #[arg(long)]
    issue_code: Option<String>,

    /// Revoke all previously issued quick-connect links without binding any UDP port, then exit
    #[arg(long, default_value_t = false)]
    revoke_codes: bool,

    /// Optional explicit device ID (otherwise persisted in data-dir)
    #[arg(long)]
    device_id: Option<String>,

    /// Friendly node display name
    #[arg(long)]
    name: Option<String>,

    /// Directory for persisted identity & keys
    #[arg(long, default_value = "./qlink-agent-data")]
    data_dir: PathBuf,

    /// Optional self-hosted public Rendezvous server address (host:port); omit for pure LAN mode
    #[arg(long, env = "QLINK_RENDEZVOUS")]
    rendezvous: Option<String>,

    /// Optional one-click `qlink://...` share code (overrides --rendezvous & --server-key)
    #[arg(long)]
    share_code: Option<String>,

    /// Optional access key for self-hosted Rendezvous server
    #[arg(long, env = "QLINK_SERVER_KEY", default_value = "")]
    server_key: String,

    /// UDP LAN broadcast discovery port (0 to disable)
    #[arg(long, default_value_t = DEFAULT_LAN_DISCOVER_PORT)]
    discover_port: u16,

    /// Local port for student presentation viewer window (0 = random available port)
    #[arg(long, default_value_t = 0)]
    viewer_port: u16,

    /// Do not automatically pop open the viewer window when presentation starts (headless/test mode)
    #[arg(long, default_value_t = false)]
    no_open: bool,

    /// Viewer window theme: `light`, `dark`, or `system`
    #[arg(long, env = "QLINK_THEME", default_value = "system")]
    theme: String,

    /// Disable unencrypted Plaintext QUIC listener (encrypted QUIC TLS 1.3 only)
    #[arg(long, default_value_t = false)]
    no_plaintext: bool,

    /// Optional root directory for relative file transfer paths
    #[arg(long)]
    file_root: Option<PathBuf>,

    /// View-only mode (disables input, clipboard, file, terminal, and tunnel)
    #[arg(long, default_value_t = false)]
    view_only: bool,

    /// Disable remote keyboard/mouse input
    #[arg(long, default_value_t = false)]
    no_input: bool,

    /// Disable bidirectional clipboard sync
    #[arg(long, default_value_t = false)]
    no_clipboard: bool,

    /// Disable file transfer
    #[arg(long, default_value_t = false)]
    no_file: bool,

    /// Disable interactive PTY terminal & TCP tunnel
    #[arg(long, default_value_t = false)]
    no_terminal: bool,
}

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "info".into()),
        )
        .init();

    let args = Args::parse();
    let bind_addr: SocketAddr = args.bind.parse()?;

    let identity = Arc::new(if args.reset_cert {
        NodeIdentity::reset(&args.data_dir, args.device_id, args.name)?
    } else {
        NodeIdentity::load_or_create(&args.data_dir, args.device_id, args.name)?
    });

    let policy_override = match args.pin_rotation {
        Some(ref s) if !s.trim().is_empty() => Some(
            PinRotationPolicy::parse(s).ok_or_else(|| {
                anyhow::anyhow!(
                    "无效的密码轮换策略 `{s}`，仅支持: hourly（每1小时）/ monthly（每1个月）/ permanent（永久不变）"
                )
            })?,
        ),
        _ => None,
    };
    let secret_override = args.pin_secret.filter(|s| !s.is_empty());
    let secret_mgr = AccessSecretManager::load_or_create(
        &args.data_dir,
        identity.cert_fingerprint.clone(),
        policy_override,
        secret_override,
    )?;

    if args.reset_cert {
        let _ = secret_mgr.revoke_all_grants();
    }

    if args.revoke_codes {
        let _ = secret_mgr.revoke_all_grants();
        if !args.info_json {
            let out = serde_json::json!({
                "revoked": true,
                "active_grants": 0,
            });
            println!("{out}");
            let _ = std::io::stdout().flush();
            return Ok(());
        }
    }

    if args.refresh_pin {
        let _ = secret_mgr.force_rotate();
    }

    if let Some(ref dur_str) = args.issue_code {
        let dur = AccessGrantDuration::parse(dur_str).ok_or_else(|| {
            anyhow::anyhow!(
                "无效的连接码有效期 `{dur_str}`，仅支持: 1h / 1d / 7d / 30d / permanent"
            )
        })?;
        let (_, _, direct_hint) = compute_host_addrs(bind_addr.port(), None);
        let grant = secret_mgr.issue_grant(dur);
        let payload = serde_json::json!({
            "device_id": identity.device_id,
            "cert_fingerprint": identity.cert_fingerprint,
            "secret": grant.secret,
            "direct_hint": direct_hint.unwrap_or_default(),
            "ttl_slug": dur.slug(),
            "created_at_unix": grant.created_at_unix,
            "expires_at_unix": grant.expires_at_unix,
            "active_grants": secret_mgr.active_grants_count(),
        });
        println!("{payload}");
        let _ = std::io::stdout().flush();
        return Ok(());
    }

    if args.print_pin {
        let snap = secret_mgr.snapshot();
        println!("{}", snap.pin);
        return Ok(());
    }

    if args.info_json {
        let snap = secret_mgr.snapshot();
        let port = bind_addr.port();
        let (lan_list, public_addr, direct_hint) = compute_host_addrs(port, None);
        let primary_lan = lan_list.first().cloned();
        let info = serde_json::json!({
            "device_id": identity.device_id,
            "name": identity.name,
            "os": std::env::consts::OS,
            "arch": std::env::consts::ARCH,
            "port": port,
            "public_addr": public_addr,
            "lan_addrs": lan_list.join(", "),
            "primary_lan": primary_lan.unwrap_or_default(),
            "direct_hint": direct_hint.unwrap_or_default(),
            "cert_fingerprint": snap.cert_fingerprint,
            "secret": snap.secret,
            "pin": snap.pin,
            "policy": snap.policy,
            "policy_label": snap.policy_label,
            "created_at_unix": snap.created_at_unix,
            "expires_at_unix": snap.expires_at_unix,
            "active_grants": secret_mgr.active_grants_count(),
        });
        println!("{info}");
        let _ = std::io::stdout().flush();
        return Ok(());
    }

    let (rendezvous_str, server_key) = if let Some(ref code) = args.share_code {
        let cfg = SelfHostedConfig::from_share_code(code)?;
        (Some(cfg.rendezvous), cfg.server_key)
    } else {
        (args.rendezvous, args.server_key)
    };

    let _pid_guard = {
        let pid_path = args.data_dir.join("agent.pid");
        terminate_previous_agent_if_running(&pid_path);
        PidFileGuard::create(pid_path)
    };

    let allow_plaintext = !args.no_plaintext;
    let node = QlinkNode::bind(bind_addr, identity.clone(), true, allow_plaintext).await?;
    let viewer = LocalViewerServer::start(args.viewer_port, !args.no_open).await?;
    viewer.set_theme(&args.theme);

    if args.discover_port > 0 {
        if let Err(e) = node.start_lan_discovery_responder(args.discover_port).await {
            tracing::warn!(error = %e, "LAN discovery responder failed to bind");
        }
    }

    let mut observed_public = None;
    if let Some(ref rv_str) = rendezvous_str {
        let rv_addr = resolve_socket_addr(rv_str).await?;
        match node
            .register_with_rendezvous(rv_addr, server_key.clone())
            .await
        {
            Ok(obs) => {
                observed_public = obs;
                tracing::info!(rendezvous = %rv_addr, public = ?obs, "registered with self-hosted Rendezvous server");
            }
            Err(e) => {
                tracing::warn!(rendezvous = %rv_addr, error = %e, "initial Rendezvous registration failed (LAN direct still active)");
            }
        }
    }

    let pin_snap = secret_mgr.snapshot();
    let (lan_list, public_addr, direct_hint) =
        compute_host_addrs(node.local_addr().port(), observed_public);
    println!("============================================================");
    println!(" QLink Agent (Pure Rust · mTLS 256-bit Cert PIN + HMAC-SHA256)");
    println!("------------------------------------------------------------");
    println!(" 设备 ID   : {}", identity.device_id);
    println!(" 设备名称  : {} ({}/{})", identity.name, std::env::consts::OS, std::env::consts::ARCH);
    println!(
        " 公网地址  : {}",
        if public_addr.is_empty() { "无" } else { &public_addr }
    );
    if !lan_list.is_empty() {
        println!(" 局域网地址: {}", lan_list.join(", "));
    }
    println!(" 监听端口  : {} (单端口复用 QUIC-TLS / QUIC-Plain / P2P)", node.local_addr());
    println!(" 传输模式  : QUIC-TLS mTLS (RFC 9221){}", if allow_plaintext { " + QUIC-Plain (双向Ed25519签名)" } else { "" });
    println!(" 演示播放页: {} (自动弹窗: {})", viewer.url(), if args.no_open { "关闭" } else { "开启" });
    println!(" 证书指纹  : {}", identity.cert_fingerprint);
    println!(" 轮换策略  : {}", pin_snap.policy_label);
    println!(" 准入密码  : {}", pin_snap.secret);
    println!(" 完整 PIN  : {}", pin_snap.pin);
    if let Some(ref rv) = rendezvous_str {
        println!(
            " 公网服务  : {} (公网反射地址: {})",
            rv,
            observed_public
                .map(|a| a.to_string())
                .unwrap_or_else(|| "待连接".into())
        );
    } else {
        println!(" 公网服务  : 未配置（纯局域网直连模式）");
    }
    println!("============================================================");
    emit_pin_snapshot(
        &identity.device_id,
        &public_addr,
        &lan_list.join(", "),
        direct_hint.as_deref(),
        secret_mgr.active_grants_count(),
        &pin_snap,
    );

    // Background 15s ticker: automatically rotates Hourly / Monthly access secrets (60s rollover grace)
    {
        let mgr = secret_mgr.clone();
        let dev_id = identity.device_id.clone();
        let pub_c = public_addr.clone();
        let lan_str_c = lan_list.join(", ");
        let hint_c = direct_hint.clone();
        tokio::spawn(async move {
            let mut interval = tokio::time::interval(Duration::from_secs(15));
            interval.tick().await;
            loop {
                interval.tick().await;
                if let Some(new_snap) = mgr.maybe_rotate() {
                    tracing::info!(
                        policy = new_snap.policy.slug(),
                        "access secret automatically rotated (60s grace window active)"
                    );
                    emit_pin_snapshot(
                        &dev_id,
                        &pub_c,
                        &lan_str_c,
                        hint_c.as_deref(),
                        mgr.active_grants_count(),
                        &new_snap,
                    );
                }
            }
        });
    }

    // Live stdin control reader so Flutter UI can issue timed quick codes, revoke grants,
    // rotate secrets, or hot-switch viewer Day/Night theme with zero downtime!
    spawn_stdin_pin_controller(
        secret_mgr.clone(),
        viewer.clone(),
        identity.device_id.clone(),
        identity.cert_fingerprint.clone(),
        public_addr,
        lan_list.join(", "),
        direct_hint,
    );

    let perms = if args.view_only {
        Permissions::view_only()
    } else {
        Permissions {
            desktop_view: true,
            desktop_input: !args.no_input,
            clipboard: !args.no_clipboard,
            file_transfer: !args.no_file,
            terminal: !args.no_terminal,
            tunnel: !args.no_terminal,
            classroom: true,
        }
    };

    let mut incoming = node.start_accept_loop(secret_mgr.clone(), perms);
    let file_root = Arc::new(args.file_root);

    while let Some(inc) = incoming.recv().await {
        let root = file_root.clone();
        let vw = viewer.clone();
        tokio::spawn(async move {
            handle_session(inc, root, vw).await;
        });
    }

    Ok(())
}

async fn handle_session(
    inc: IncomingSession,
    file_root: Arc<Option<PathBuf>>,
    viewer: Arc<LocalViewerServer>,
) {
    let meta = inc.session.meta().clone();
    let transport_badge = format!(
        "{} {} · {}",
        if meta.transport_mode.is_encrypted() {
            "🔒"
        } else {
            "⚡"
        },
        meta.transport_mode.label(),
        meta.link_kind.label()
    );
    tracing::info!(
        peer_id = %meta.peer_device_id,
        peer_name = %meta.peer_name,
        peer_cert = %&meta.peer_cert_fingerprint[..meta.peer_cert_fingerprint.len().min(12)],
        mode = meta.transport_mode.label(),
        link = meta.link_kind.label(),
        remote = %meta.remote_addr,
        "session connected"
    );

    let session = inc.session;
    let ctrl_send = Arc::new(tokio::sync::Mutex::new(inc.control_send));
    let mut ctrl_recv = inc.control_recv;
    let clip_tracker = Arc::new(ClipboardTracker::new());

    // Seed tracker with current OS clipboard so connecting doesn't blast stale text immediately.
    if meta.permissions.clipboard {
        if let Ok(cur) = read_os_clipboard() {
            clip_tracker.mark_remote_applied(&cur);
        }
    }

    // 1a. Live bidirectional clipboard watcher (Agent OS clipboard -> Client over QUIC Control).
    let clip_watch_task = if meta.permissions.clipboard {
        let send_c = ctrl_send.clone();
        let tracker_c = clip_tracker.clone();
        Some(tokio::spawn(async move {
            let mut seq = 1u64;
            let mut interval = tokio::time::interval(Duration::from_millis(700));
            interval.tick().await;
            loop {
                interval.tick().await;
                let res = tokio::task::spawn_blocking(read_os_clipboard).await;
                let Ok(Ok(text)) = res else {
                    continue;
                };
                if tracker_c.poll_changed(&text) {
                    seq += 1;
                    let msg = ControlMsg::ClipboardSync { text, seq };
                    if let Ok(out) = serde_json::to_vec(&msg) {
                        let mut guard = send_c.lock().await;
                        if write_len_prefixed(&mut guard, &out).await.is_err() {
                            break;
                        }
                    }
                }
            }
        }))
    } else {
        None
    };

    // 1b. Viewer -> Presenter live policy & PLI keyframe forwarding.
    let active_present_sid: Arc<parking_lot::Mutex<Option<String>>> =
        Arc::new(parking_lot::Mutex::new(None));
    let (viewer_policy_tx, mut viewer_policy_rx) =
        tokio::sync::mpsc::unbounded_channel::<LivePolicyUpdate>();
    let (viewer_kf_tx, mut viewer_kf_rx) = tokio::sync::mpsc::unbounded_channel::<()>();
    let vp_send = ctrl_send.clone();
    let vp_sid = active_present_sid.clone();
    let viewer_policy_task = tokio::spawn(async move {
        loop {
            tokio::select! {
                Some(upd) = viewer_policy_rx.recv() => {
                    let sid = vp_sid.lock().clone().unwrap_or_default();
                    if sid.is_empty() {
                        continue;
                    }
                    let msg = ControlMsg::PresentPolicyUpdate {
                        session_id: sid,
                        fps: upd.fps,
                        max_width: upd.max_width,
                        quality: upd.quality,
                        preset: upd.preset,
                        codec: upd.codec,
                    };
                    if let Ok(out) = serde_json::to_vec(&msg) {
                        let mut guard = vp_send.lock().await;
                        let _ = write_len_prefixed(&mut guard, &out).await;
                    }
                }
                Some(()) = viewer_kf_rx.recv() => {
                    let sid = vp_sid.lock().clone().unwrap_or_default();
                    if sid.is_empty() {
                        continue;
                    }
                    let msg = ControlMsg::RequestKeyframe { session_id: sid };
                    if let Ok(out) = serde_json::to_vec(&msg) {
                        let mut guard = vp_send.lock().await;
                        let _ = write_len_prefixed(&mut guard, &out).await;
                    }
                }
                else => break,
            }
        }
    });

    // 1c. Control stream loop (Heartbeat, Bidirectional Clipboard, PresentStart/Stop/Stats, RemoteDesktop).
    let ctrl_viewer = viewer.clone();
    let ctrl_badge = transport_badge.clone();
    let ctrl_send_rx = ctrl_send.clone();
    let ctrl_tracker = clip_tracker.clone();
    let ctrl_perms = meta.permissions;
    let ctrl_sess = session.clone();
    let ctrl_present_sid = active_present_sid.clone();
    let ctrl_task = tokio::spawn(async move {
        let mut mcast_task: Option<tokio::task::JoinHandle<()>> = None;
        let mut rd_stop_tx: Option<tokio::sync::watch::Sender<bool>> = None;
        let mut rd_policy_tx: Option<tokio::sync::mpsc::UnboundedSender<LivePolicyUpdate>> = None;
        loop {
            let Ok(raw) = read_len_prefixed(&mut ctrl_recv, MAX_CLIPBOARD_BYTES + 64 * 1024).await
            else {
                break;
            };
            let Ok(msg) = serde_json::from_slice::<ControlMsg>(&raw) else {
                continue;
            };
            match msg {
                ControlMsg::Heartbeat { ts_ms } => {
                    let ack = ControlMsg::HeartbeatAck { ts_ms };
                    if let Ok(out) = serde_json::to_vec(&ack) {
                        let mut guard = ctrl_send_rx.lock().await;
                        if write_len_prefixed(&mut guard, &out).await.is_err() {
                            break;
                        }
                    }
                }
                ControlMsg::ClipboardSync { text, seq } => {
                    let ack = if !ctrl_perms.clipboard {
                        ControlMsg::ClipboardAck {
                            ok: false,
                            seq,
                            error: Some("被控端已禁用剪切板同步".into()),
                        }
                    } else if ctrl_tracker.mark_remote_applied(&text) {
                        let t_clone = text.clone();
                        let wr = tokio::task::spawn_blocking(move || write_os_clipboard(&t_clone))
                            .await;
                        match wr {
                            Ok(Ok(())) => ControlMsg::ClipboardAck {
                                ok: true,
                                seq,
                                error: None,
                            },
                            Ok(Err(e)) => ControlMsg::ClipboardAck {
                                ok: false,
                                seq,
                                error: Some(e.to_string()),
                            },
                            Err(e) => ControlMsg::ClipboardAck {
                                ok: false,
                                seq,
                                error: Some(e.to_string()),
                            },
                        }
                    } else {
                        ControlMsg::ClipboardAck {
                            ok: true,
                            seq,
                            error: None,
                        }
                    };
                    if let Ok(out) = serde_json::to_vec(&ack) {
                        let mut guard = ctrl_send_rx.lock().await;
                        let _ = write_len_prefixed(&mut guard, &out).await;
                    }
                }
                ControlMsg::ClipboardGet => {
                    let resp = if !ctrl_perms.clipboard {
                        ControlMsg::Error {
                            message: "被控端已禁用剪切板同步".into(),
                        }
                    } else {
                        match tokio::task::spawn_blocking(read_os_clipboard).await {
                            Ok(Ok(text)) => {
                                ctrl_tracker.mark_remote_applied(&text);
                                ControlMsg::ClipboardSync { text, seq: 0 }
                            }
                            Ok(Err(e)) => ControlMsg::Error {
                                message: e.to_string(),
                            },
                            Err(e) => ControlMsg::Error {
                                message: e.to_string(),
                            },
                        }
                    };
                    if let Ok(out) = serde_json::to_vec(&resp) {
                        let mut guard = ctrl_send_rx.lock().await;
                        let _ = write_len_prefixed(&mut guard, &out).await;
                    }
                }
                ControlMsg::PresentStart {
                    session_id,
                    presenter_name,
                    display_mode,
                    multicast_addr,
                    ..
                } => {
                    tracing::info!(
                        presenter = %presenter_name,
                        mode = display_mode.label(),
                        multicast = ?multicast_addr,
                        "presentation started by teacher"
                    );
                    if let Some(prev) = mcast_task.take() {
                        prev.abort();
                    }

                    let mut joined_mcast = false;
                    if let Some(ref maddr) = multicast_addr {
                        if let Some((grp, port)) = parse_mcast_addr(maddr) {
                            if let Ok(mut rx) = MulticastReceiver::join(grp, port).await {
                                joined_mcast = true;
                                let vw = ctrl_viewer.clone();
                                mcast_task = Some(tokio::spawn(async move {
                                    while let Some(frame) = rx.recv_frame().await {
                                        vw.push_jpeg_frame(
                                            frame.payload,
                                            Some("📡 UDP 组播 + FEC"),
                                            None,
                                        );
                                    }
                                }));
                            }
                        }
                    }

                    let badge = if joined_mcast {
                        "📡 UDP 组播 + FEC".to_string()
                    } else {
                        ctrl_badge.clone()
                    };
                    *ctrl_present_sid.lock() = Some(session_id.clone());
                    ctrl_viewer.set_policy_handler(Some(viewer_policy_tx.clone()));
                    ctrl_viewer.set_keyframe_handler(Some(viewer_kf_tx.clone()));
                    ctrl_viewer.start_presentation(
                        session_id.clone(),
                        presenter_name,
                        display_mode,
                        badge,
                    );

                    let ack = ControlMsg::PresentAck {
                        session_id,
                        ok: true,
                        joined_multicast: joined_mcast,
                        viewer_url: Some(ctrl_viewer.url()),
                        error: None,
                    };
                    if let Ok(out) = serde_json::to_vec(&ack) {
                        let mut guard = ctrl_send_rx.lock().await;
                        let _ = write_len_prefixed(&mut guard, &out).await;
                    }
                }
                ControlMsg::PresentStats {
                    session_id,
                    rtt_ms,
                    actual_fps,
                    target_fps,
                    width,
                    height,
                    quality,
                    last_frame_kb,
                    strategy_label,
                    auto_fps,
                    auto_clarity,
                    auto_quality,
                    policy_fps,
                    policy_width,
                    policy_quality,
                    transport_label,
                    bytes_per_sec,
                    total_bytes,
                } => {
                    let tel = LiveTelemetry {
                        session_id,
                        rtt_ms,
                        actual_fps,
                        target_fps,
                        width,
                        height,
                        quality,
                        last_frame_kb,
                        strategy_label,
                        auto_fps,
                        auto_clarity,
                        auto_quality,
                        policy_fps,
                        policy_width,
                        policy_quality,
                        transport_label,
                        targets_count: 1,
                        frames_sent: 0,
                        bytes_per_sec,
                        total_bytes,
                        frame_drop_pct: 0.0,
                        frames_dropped: 0,
                    };
                    ctrl_viewer.update_telemetry(&tel);
                }
                ControlMsg::PresentStop { session_id } => {
                    tracing::info!(session_id = %session_id, "presentation stopped by teacher");
                    if let Some(prev) = mcast_task.take() {
                        prev.abort();
                    }
                    *ctrl_present_sid.lock() = None;
                    ctrl_viewer.stop_presentation(Some(&session_id));
                }
                ControlMsg::RemoteDesktopStart {
                    session_id,
                    source,
                    fps,
                    quality,
                    max_width,
                } => {
                    if !ctrl_perms.desktop_view {
                        let err = ControlMsg::Error {
                            message: "被控端未开启桌面画面访问权限".into(),
                        };
                        if let Ok(out) = serde_json::to_vec(&err) {
                            let mut guard = ctrl_send_rx.lock().await;
                            let _ = write_len_prefixed(&mut guard, &out).await;
                        }
                        continue;
                    }
                    if let Some(prev) = rd_stop_tx.take() {
                        let _ = prev.send(true);
                    }
                    let spec = CaptureSourceSpec::parse(&source)
                        .unwrap_or(CaptureSourceSpec::Screen { index: 0 });
                    let (stop_tx, stop_rx) = tokio::sync::watch::channel(false);
                    let (pol_tx, pol_rx) =
                        tokio::sync::mpsc::unbounded_channel::<LivePolicyUpdate>();
                    rd_stop_tx = Some(stop_tx);
                    rd_policy_tx = Some(pol_tx);
                    let sess_c = ctrl_sess.clone();
                    let send_c = ctrl_send_rx.clone();
                    tracing::info!(
                        session_id = %session_id,
                        source = %source,
                        fps,
                        quality,
                        max_width,
                        "remote desktop control stream started"
                    );
                    tokio::spawn(async move {
                        let _ = run_remote_desktop_host(
                            sess_c,
                            send_c,
                            session_id,
                            spec,
                            fps,
                            quality,
                            max_width,
                            pol_rx,
                            stop_rx,
                        )
                        .await;
                    });
                }
                ControlMsg::PresentPolicyUpdate {
                    fps,
                    max_width,
                    quality,
                    preset,
                    codec,
                    ..
                } => {
                    if let Some(ref tx) = rd_policy_tx {
                        let _ = tx.send(LivePolicyUpdate {
                            fps,
                            max_width,
                            quality,
                            preset,
                            request_keyframe: false,
                            codec,
                        });
                    }
                }
                ControlMsg::RequestKeyframe { .. } => {
                    if let Some(ref tx) = rd_policy_tx {
                        let _ = tx.send(LivePolicyUpdate {
                            request_keyframe: true,
                            ..Default::default()
                        });
                    }
                }
                ControlMsg::RemoteDesktopStop { session_id } => {
                    tracing::info!(session_id = %session_id, "remote desktop control stream stopped");
                    if let Some(prev) = rd_stop_tx.take() {
                        let _ = prev.send(true);
                    }
                    rd_policy_tx = None;
                }
                _ => {}
            }
        }
        if let Some(prev) = mcast_task.take() {
            prev.abort();
        }
        if let Some(prev) = rd_stop_tx.take() {
            let _ = prev.send(true);
        }
        *ctrl_present_sid.lock() = None;
        ctrl_viewer.stop_presentation(None);
    });

    // 2. RFC 9221 Unreliable Datagram handler (Ping/Pong RTT, MouseMove, MediaChunk FEC -> Student Viewer!).
    let dgram_sess = session.clone();
    let dgram_viewer = viewer.clone();
    let dgram_badge = transport_badge.clone();
    let dgram_allow_input = meta.permissions.desktop_input;
    let dgram_task = tokio::spawn(async move {
        let mut reassembler = FrameReassembler::new(16, Duration::from_secs(2));
        while let Ok((kind, payload)) = dgram_sess.recv_datagram_typed().await {
            match kind {
                DatagramKind::Ping => {
                    let _ = dgram_sess.send_datagram_typed(DatagramKind::Pong, &payload);
                }
                DatagramKind::MouseMove => {
                    if dgram_allow_input {
                        if let Some((x, y, relative)) = decode_mouse_move_datagram(&payload) {
                            inject_input_event(&InputEvent::MouseMove { x, y, relative });
                        }
                    }
                }
                DatagramKind::MediaChunk => {
                    if let Some(frame) = reassembler.push(&payload) {
                        dgram_viewer.push_jpeg_frame(frame.payload, Some(&dgram_badge), None);
                    }
                }
                DatagramKind::AudioOpus | DatagramKind::Pong => {}
            }
        }
    });

    // 2b. Unified MoQ GOP H.264 + HD JPEG QUIC Unidirectional Stream handler.
    let uni_sess = session.clone();
    let uni_viewer = viewer.clone();
    let uni_badge = transport_badge.clone();
    let uni_task = tokio::spawn(async move {
        let _ = uni_sess
            .run_media_unistream_loop(move |_frame_id, _tag, payload| {
                uni_viewer.push_media_frame(payload, Some(&uni_badge), None);
            })
            .await;
    });

    // 3. Multiplexed service channels loop.
    loop {
        let (kind, mut send, mut recv) = match session.accept_channel().await {
            Ok(v) => v,
            Err(_) => break,
        };
        let sess = session.clone();
        let perms = meta.permissions;
        let root = file_root.clone();
        let dev_id = meta.peer_device_id.clone();

        tokio::spawn(async move {
            let res = match kind {
                ChannelKind::File => {
                    if !perms.file_transfer {
                        tracing::warn!("file transfer denied by session permissions");
                        return;
                    }
                    handle_file_channel(&sess, send, recv, root.as_deref()).await
                }
                ChannelKind::Terminal => {
                    if !perms.terminal {
                        tracing::warn!("terminal denied by session permissions");
                        return;
                    }
                    handle_terminal_channel(send, recv).await
                }
                ChannelKind::Tunnel => {
                    if !perms.tunnel {
                        tracing::warn!("tunnel denied by session permissions");
                        return;
                    }
                    handle_tunnel_channel(send, recv).await
                }
                ChannelKind::InputReliable => {
                    if !perms.desktop_input {
                        return;
                    }
                    handle_input_channel(send, recv, |ev| {
                        tracing::trace!(?ev, "injecting P0 reliable input event");
                        inject_input_event(&ev);
                    })
                    .await
                }
                ChannelKind::Benchmark => {
                    let mut req = [0u8; 9];
                    if recv.read_exact(&mut req).await.is_ok() {
                        let count = u32::from_be_bytes([req[0], req[1], req[2], req[3]]);
                        let frame_sz = u32::from_be_bytes([req[4], req[5], req[6], req[7]]) as usize;
                        let fec = req[8];
                        let mut pipe = SyntheticPipeline::new(1920, 1080, frame_sz);
                        let mut total_pkts = 0u64;
                        for fid in 1..=count {
                            if let Ok(frame) = pipe.capture_encoded() {
                                if let Ok(n) = send_desktop_frame(&sess, fid, &dev_id, &frame, fec) {
                                    total_pkts += n as u64;
                                }
                            }
                            tokio::time::sleep(Duration::from_millis(2)).await;
                        }
                        let _ = send.write_all(&total_pkts.to_be_bytes()).await;
                        let _ = send.finish();
                    }
                    Ok(())
                }
                _ => Ok(()),
            };
            if let Err(e) = res {
                tracing::debug!(?kind, error = %e, "channel ended with error");
            }
        });
    }

    if let Some(t) = clip_watch_task {
        t.abort();
    }
    viewer_policy_task.abort();
    ctrl_task.abort();
    dgram_task.abort();
    uni_task.abort();
    tracing::info!(peer_id = %meta.peer_device_id, "session closed");
}

fn parse_mcast_addr(s: &str) -> Option<(Ipv4Addr, u16)> {
    let idx = s.rfind(':')?;
    let ip: Ipv4Addr = s[..idx].parse().ok()?;
    let port: u16 = s[idx + 1..].parse().ok()?;
    Some((ip, port))
}

async fn resolve_socket_addr(input: &str) -> Result<SocketAddr> {
    if let Ok(sa) = input.parse::<SocketAddr>() {
        return Ok(sa);
    }
    let mut addrs = lookup_host(input).await?;
    addrs
        .find(|a| a.is_ipv4())
        .ok_or_else(|| anyhow::anyhow!("无法解析 IPv4 地址: {input}"))
}

fn compute_host_addrs(
    port: u16,
    observed_public: Option<SocketAddr>,
) -> (Vec<String>, String, Option<String>) {
    let (priv_ips, pub_ips) = local_ipv4_partition();
    let public_addr = if let Some(obs) = observed_public {
        obs.to_string()
    } else if let Some(pub_ip) = pub_ips.first() {
        format!("{pub_ip}:{port}")
    } else {
        String::new()
    };
    let mut lan_list: Vec<String> = priv_ips
        .into_iter()
        .map(|ip| format!("{ip}:{port}"))
        .collect();
    if lan_list.is_empty() && public_addr.is_empty() {
        lan_list.push(format!("127.0.0.1:{port}"));
    }
    let direct_hint = lan_list
        .first()
        .cloned()
        .or_else(|| pub_ips.first().map(|ip| format!("{ip}:{port}")));
    (lan_list, public_addr, direct_hint)
}

fn emit_pin_snapshot(
    device_id: &str,
    public_addr: &str,
    lan_addrs: &str,
    direct_hint: Option<&str>,
    active_grants: usize,
    snap: &AccessPinSnapshot,
) {
    let payload = serde_json::json!({
        "device_id": device_id,
        "public_addr": public_addr,
        "lan_addrs": lan_addrs,
        "direct_hint": direct_hint.unwrap_or(""),
        "active_grants": active_grants,
        "cert_fingerprint": snap.cert_fingerprint,
        "secret": snap.secret,
        "pin": snap.pin,
        "policy": snap.policy,
        "policy_label": snap.policy_label,
        "created_at_unix": snap.created_at_unix,
        "expires_at_unix": snap.expires_at_unix,
    });
    println!("[连接PIN] {payload}");
    let _ = std::io::stdout().flush();
}

/// Listen for live stdin commands (`ISSUE_CODE <1h|1d|7d|30d|permanent>`, `REVOKE_CODES`,
/// `PIN_REFRESH`, `PIN_POLICY <hourly|monthly|permanent> [secret]`, `PIN_GET`, `THEME <light|dark|system>`)
/// so the GUI can issue timed quick-connect links, revoke codes, or hot-switch viewer theme with zero downtime.
fn spawn_stdin_pin_controller(
    mgr: Arc<AccessSecretManager>,
    viewer: Arc<LocalViewerServer>,
    device_id: String,
    cert_fingerprint: String,
    public_addr: String,
    lan_addrs: String,
    direct_hint: Option<String>,
) {
    tokio::spawn(async move {
        let mut lines = BufReader::new(tokio::io::stdin()).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            let trimmed = line.trim();
            if let Some(dur_raw) = trimmed.strip_prefix("ISSUE_CODE ") {
                match AccessGrantDuration::parse(dur_raw.trim()) {
                    Some(dur) => {
                        let grant = mgr.issue_grant(dur);
                        let payload = serde_json::json!({
                            "device_id": device_id,
                            "cert_fingerprint": cert_fingerprint,
                            "secret": grant.secret,
                            "direct_hint": direct_hint.as_deref().unwrap_or(""),
                            "ttl_slug": dur.slug(),
                            "created_at_unix": grant.created_at_unix,
                            "expires_at_unix": grant.expires_at_unix,
                            "active_grants": mgr.active_grants_count(),
                        });
                        println!("[快速连接码] {payload}");
                        let _ = std::io::stdout().flush();
                    }
                    None => {
                        eprintln!("[PIN错误] 无效的连接码有效期: {dur_raw}");
                    }
                }
            } else if trimmed == "REVOKE_CODES" {
                let snap = mgr.revoke_all_grants();
                tracing::info!("all issued quick-connect codes revoked immediately");
                let payload = serde_json::json!({ "active_grants": 0 });
                println!("[连接码统计] {payload}");
                let _ = std::io::stdout().flush();
                emit_pin_snapshot(
                    &device_id,
                    &public_addr,
                    &lan_addrs,
                    direct_hint.as_deref(),
                    0,
                    &snap,
                );
            } else if trimmed == "PIN_REFRESH" {
                let snap = mgr.force_rotate();
                tracing::info!("access secret manually refreshed (old secret invalidated immediately)");
                emit_pin_snapshot(
                    &device_id,
                    &public_addr,
                    &lan_addrs,
                    direct_hint.as_deref(),
                    mgr.active_grants_count(),
                    &snap,
                );
            } else if trimmed == "PIN_GET" {
                emit_pin_snapshot(
                    &device_id,
                    &public_addr,
                    &lan_addrs,
                    direct_hint.as_deref(),
                    mgr.active_grants_count(),
                    &mgr.snapshot(),
                );
            } else if let Some(theme_part) = trimmed.strip_prefix("THEME ") {
                viewer.set_theme(theme_part.trim());
            } else if let Some(rest) = trimmed.strip_prefix("PIN_POLICY ") {
                let mut parts = rest.trim().splitn(2, char::is_whitespace);
                let pol_str = parts.next().unwrap_or("");
                let custom = parts
                    .next()
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty());
                match PinRotationPolicy::parse(pol_str) {
                    Some(pol) => match mgr.set_policy(pol, custom) {
                        Ok(snap) => {
                            tracing::info!(policy = pol.slug(), "pin rotation policy updated live");
                            emit_pin_snapshot(
                                &device_id,
                                &public_addr,
                                &lan_addrs,
                                direct_hint.as_deref(),
                                mgr.active_grants_count(),
                                &snap,
                            );
                        }
                        Err(e) => {
                            eprintln!("[PIN错误] {e}");
                        }
                    },
                    None => {
                        eprintln!("[PIN错误] 无效的密码轮换策略: {pol_str}");
                    }
                }
            }
        }
    });
}

struct PidFileGuard {
    path: PathBuf,
    pid: u32,
}

impl PidFileGuard {
    fn create(path: PathBuf) -> Option<Self> {
        let pid = std::process::id();
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        std::fs::write(&path, pid.to_string()).ok()?;
        Some(Self { path, pid })
    }
}

impl Drop for PidFileGuard {
    fn drop(&mut self) {
        if let Ok(raw) = std::fs::read_to_string(&self.path) {
            if raw.trim().parse::<u32>().ok() == Some(self.pid) {
                let _ = std::fs::remove_file(&self.path);
            }
        }
    }
}

fn terminate_previous_agent_if_running(pid_path: &std::path::Path) {
    let Ok(raw) = std::fs::read_to_string(pid_path) else {
        return;
    };
    let Ok(pid) = raw.trim().parse::<u32>() else {
        return;
    };
    if pid == 0 || pid == std::process::id() {
        return;
    }

    #[cfg(unix)]
    {
        let pid_str = pid.to_string();
        let Ok(out) = std::process::Command::new("ps")
            .args(["-p", &pid_str, "-o", "args="])
            .output()
        else {
            return;
        };
        if !out.status.success() {
            return;
        }
        let cmdline = String::from_utf8_lossy(&out.stdout);
        if !cmdline.contains("qlink-agent") {
            return;
        }
        tracing::info!(old_pid = pid, "terminating previous qlink-agent instance");
        let _ = std::process::Command::new("kill")
            .args(["-TERM", &pid_str])
            .status();
        let deadline = std::time::Instant::now() + Duration::from_millis(1500);
        while std::time::Instant::now() < deadline {
            let alive = std::process::Command::new("kill")
                .args(["-0", &pid_str])
                .stdout(std::process::Stdio::null())
                .stderr(std::process::Stdio::null())
                .status()
                .map(|s| s.success())
                .unwrap_or(false);
            if !alive {
                std::thread::sleep(Duration::from_millis(80));
                return;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        let _ = std::process::Command::new("kill")
            .args(["-KILL", &pid_str])
            .status();
        std::thread::sleep(Duration::from_millis(150));
    }

    #[cfg(windows)]
    {
        let filter = format!("PID eq {pid}");
        let Ok(out) = std::process::Command::new("tasklist")
            .args(["/FI", &filter, "/FO", "CSV", "/NH"])
            .output()
        else {
            return;
        };
        let text = String::from_utf8_lossy(&out.stdout).to_lowercase();
        if !text.contains("qlink-agent") {
            return;
        }
        tracing::info!(old_pid = pid, "terminating previous qlink-agent instance");
        let pid_str = pid.to_string();
        let _ = std::process::Command::new("taskkill")
            .args(["/PID", &pid_str, "/T", "/F"])
            .status();
        std::thread::sleep(Duration::from_millis(200));
    }
}

#[cfg(test)]
mod tests {
    use super::PidFileGuard;

    #[test]
    fn pid_file_guard_writes_and_respects_newer_pid_on_drop() {
        let dir = std::env::temp_dir().join(format!(
            "qlink_agent_pid_test_{}_{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        let pid_path = dir.join("agent.pid");

        {
            let guard = PidFileGuard::create(pid_path.clone()).expect("create pid file");
            assert_eq!(
                std::fs::read_to_string(&pid_path).unwrap().trim(),
                std::process::id().to_string()
            );
            drop(guard);
            assert!(!pid_path.exists());
        }

        {
            let guard = PidFileGuard::create(pid_path.clone()).expect("recreate pid file");
            std::fs::write(&pid_path, "99999999").unwrap();
            drop(guard);
            // Newer PID content must not be deleted by old guard
            assert_eq!(std::fs::read_to_string(&pid_path).unwrap(), "99999999");
        }

        let _ = std::fs::remove_dir_all(&dir);
    }
}
