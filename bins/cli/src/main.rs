use std::io::Write;
use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::{Result, anyhow};
use clap::{Parser, Subcommand, ValueEnum};
use qlink_desktop::{
    CaptureSourceSpec, ClipboardTracker, InputEvent, LivePolicyUpdate, LiveTelemetry,
    LocalViewerServer, MAX_CLIPBOARD_BYTES, PresentConfig, PresentTarget, list_available_sources,
    open_input_channel, read_os_clipboard, run_presentation_live, send_mouse_move,
    send_reliable_input, write_os_clipboard,
};
use qlink_file::{list_remote_dir, pull_file, push_file};
use qlink_net::{
    ConnectOptions, ConnectPhase, KnownPeersBook, NodeIdentity, QlinkNode, discover_lan,
    parse_connection_pin, parse_direct_target, read_len_prefixed, write_len_prefixed,
};
use qlink_proto::channel::{ChannelKind, DatagramKind, Permissions, TransportMode};
use qlink_proto::framepkt::FrameReassembler;
use qlink_proto::signaling::{ControlMsg, PresentDisplayMode, SelfHostedConfig};
use qlink_proto::{DEFAULT_AGENT_UDP_PORT, DEFAULT_LAN_DISCOVER_PORT};
use qlink_terminal::{
    TermFrame, TerminalStart, read_term_frame, run_local_port_forward, run_remote_command,
    run_stdio_proxy, write_term_data, write_term_resize,
};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::lookup_host;

#[derive(Parser, Debug)]
#[command(
    name = "qlink-cli",
    about = "QLink smart client: IP-first LAN direct -> NAT hole punching -> Relay over QUIC (Encrypted & Plaintext)"
)]
struct Cli {
    /// Connection PIN (`<64-hex SHA-256 cert fingerprint>-<access_secret >=14 chars>`),
    /// or standalone >=14-char secret when `--cert-fp` is also provided
    #[arg(long, env = "QLINK_PIN")]
    pin: Option<String>,

    /// Optional pinned 256-bit (64-hex) SHA-256 certificate fingerprint for the target agent
    #[arg(long, env = "QLINK_CERT_FP")]
    cert_fp: Option<String>,

    /// Optional LAN direct address hint (ip:port) tried first when target is a DeviceID
    #[arg(long)]
    lan_hint: Option<String>,

    /// Optional self-hosted public Rendezvous server (host:port) for cross-NAT hole punching
    #[arg(short, long, env = "QLINK_RENDEZVOUS")]
    rendezvous: Option<String>,

    /// Optional one-click `qlink://...` share code
    #[arg(long)]
    share_code: Option<String>,

    /// Optional access key for self-hosted Rendezvous server
    #[arg(long, env = "QLINK_SERVER_KEY", default_value = "")]
    server_key: String,

    /// Use unencrypted Plaintext QUIC (`PlaintextCrypto`, zero encryption overhead) instead of TLS 1.3
    #[arg(long, default_value_t = false)]
    plaintext: bool,

    /// Disable public relay fallback if NAT hole punching fails
    #[arg(long, default_value_t = false)]
    no_relay: bool,

    /// Force public relay mode (skip direct/NAT hole punching; useful for testing or privacy)
    #[arg(long, default_value_t = false)]
    force_relay: bool,

    /// Default target agent UDP port when only an IP is entered
    #[arg(long, default_value_t = DEFAULT_AGENT_UDP_PORT)]
    port: u16,

    /// Local directory for client identity & KnownPeersBook
    #[arg(long, default_value = "./qlink-cli-data")]
    data_dir: PathBuf,

    #[command(subcommand)]
    cmd: Command,
}

#[derive(Debug, Clone, Copy, ValueEnum)]
enum CliPresentMode {
    /// 可缩放普通窗口（学生可边看边操作）
    Windowed,
    /// 全屏强制模式（置顶全屏锁屏观看）
    Fullscreen,
}

impl From<CliPresentMode> for PresentDisplayMode {
    fn from(m: CliPresentMode) -> Self {
        match m {
            CliPresentMode::Windowed => PresentDisplayMode::Windowed,
            CliPresentMode::Fullscreen => PresentDisplayMode::FullscreenLocked,
        }
    }
}

#[derive(Subcommand, Debug)]
enum ClipAction {
    /// Fetch remote OS clipboard text over QUIC
    Get { target: String },
    /// Push text to remote OS clipboard over QUIC (reads local OS clipboard if text omitted)
    Set {
        target: String,
        text: Option<String>,
    },
    /// Run live bidirectional clipboard sync between local & remote over QUIC (Ctrl-C to stop)
    Sync { target: String },
}

#[derive(Subcommand, Debug)]
enum Command {
    /// Zero-config LAN UDP broadcast discovery
    Discover {
        #[arg(long, default_value_t = DEFAULT_LAN_DISCOVER_PORT)]
        discover_port: u16,
        #[arg(long, default_value_t = 1500)]
        timeout_ms: u64,
    },
    /// Print this CLI node's Device ID and 256-bit SHA-256 certificate fingerprint
    Pin,
    /// List available screen/window capture sources for presentation
    Sources,
    /// Present teacher/controller screen(s) to 1 or multiple student agents (supports windowed & fullscreen-locked modes)
    Present {
        /// Target student IP(s) or DeviceID(s) — single or comma-separated multiple (e.g. `192.168.1.20,192.168.1.21`)
        #[arg(short, long, value_delimiter = ',', required = true)]
        targets: Vec<String>,
        /// Optional per-target Connection PIN(s) matching `--targets` order (repeatable `--target-pin <PIN>`)
        #[arg(long = "target-pin")]
        target_pins: Vec<String>,
        /// Optional per-target LAN direct address hint(s) (`ip:port`, or `none`) matching `--targets` order
        #[arg(long = "target-lan-hint")]
        target_lan_hints: Vec<String>,
        /// Student viewer window mode: `windowed` (窗口模式) or `fullscreen` (全屏强制模式)
        #[arg(short, long, value_enum, default_value_t = CliPresentMode::Windowed)]
        mode: CliPresentMode,
        /// Capture source(s) — single or comma-separated multiple stitched side-by-side (`screen:0`, `screen:1`, `window:<id>`, `synthetic`)
        #[arg(short, long, value_delimiter = ',', default_value = "screen:0")]
        sources: Vec<String>,
        /// Presenter display name shown on student viewer HUD
        #[arg(long, default_value = "教师端")]
        name: String,
        /// Target frame rate: `0` = Auto-optimize (default), or unrestricted `1..=1000`
        #[arg(long, default_value_t = 0)]
        fps: u16,
        /// JPEG quality: `0` = Auto-optimize (default), or `30..=100`
        #[arg(long, default_value_t = 0)]
        quality: u8,
        /// Max output width: `-1` = Auto-optimize (default), `0` = Native Original unscaled, or any pixel width
        #[arg(long, allow_hyphen_values = true, default_value_t = -1)]
        width: i32,
        /// XOR FEC parity group size (0 to disable, 6 = 1 parity shard per 6 data shards)
        #[arg(long, default_value_t = 6)]
        fec: u8,
        /// Enable LAN UDP Multicast when presenting to 2+ LAN students
        #[arg(long, default_value_t = false)]
        multicast: bool,
        /// Open teacher's own local preview window
        #[arg(long, default_value_t = false)]
        open_preview: bool,
        /// Optional frame count limit (for automated tests; omit to run until Ctrl-C)
        #[arg(long)]
        max_frames: Option<u32>,
        /// Viewer window theme: `light`, `dark`, or `system`
        #[arg(long, default_value = "system")]
        theme: String,
    },
    /// Open interactive Remote Control desktop window with live FPS/RTT/quality/strategy HUD & live policy tuning
    Control {
        /// Target IP:Port or DeviceID
        target: String,
        /// Remote capture source (default `screen:0`, or `synthetic` for headless test)
        #[arg(short, long, default_value = "screen:0")]
        source: String,
        /// Initial target FPS: `0` = Auto-optimize (default), or unrestricted `1..=1000`
        #[arg(long, default_value_t = 0)]
        fps: u16,
        /// Initial JPEG quality: `0` = Auto-optimize (default), or `30..=100`
        #[arg(long, default_value_t = 0)]
        quality: u8,
        /// Initial max output width: `-1` = Auto-optimize (default), `0` = Native Original unscaled, or any pixel width
        #[arg(long, allow_hyphen_values = true, default_value_t = -1)]
        width: i32,
        /// Do not auto-open browser window (headless/test mode)
        #[arg(long, default_value_t = false)]
        no_open: bool,
        /// Control window theme: `light`, `dark`, or `system`
        #[arg(long, default_value = "system")]
        theme: String,
    },
    /// Connect to IP or DeviceID, test RFC 9221 UDP Datagrams & chunked XOR-FEC media frames
    Ping {
        target: String,
        #[arg(long, default_value_t = 5)]
        count: u32,
        /// Also benchmark synthetic RFC 9221 Datagram video frames with XOR FEC
        #[arg(long, default_value_t = false)]
        media_test: bool,
        /// Output a single structured JSON summary (for GUI device cards / automation)
        #[arg(long, default_value_t = false)]
        json: bool,
    },
    /// Execute a single remote command via PTY
    Exec {
        target: String,
        command: Vec<String>,
    },
    /// Open an interactive remote PTY terminal (no sshd required on target!)
    Shell {
        target: String,
        /// Structured JSON-line base64 PTY mode for GUI embedded xterm terminals (supports live Resize)
        #[arg(long, default_value_t = false)]
        gui: bool,
        /// Initial terminal columns
        #[arg(long, default_value_t = 120)]
        cols: u16,
        /// Initial terminal rows
        #[arg(long, default_value_t = 36)]
        rows: u16,
    },
    /// Upload a local file with BLAKE3 breakpoint resume + Zstd adaptive compression
    Push {
        target: String,
        local_path: PathBuf,
        remote_path: String,
    },
    /// Download a remote file with BLAKE3 breakpoint resume + Zstd adaptive compression
    Pull {
        target: String,
        remote_path: String,
        local_path: PathBuf,
    },
    /// List a remote directory
    Ls {
        target: String,
        #[arg(default_value = ".")]
        path: String,
    },
    /// Local TCP port forward over QUIC (e.g. `127.0.0.1:2222 127.0.0.1:22`)
    Forward {
        target: String,
        listen: SocketAddr,
        remote: String,
    },
    /// Stdio TCP tunnel for `ssh -o ProxyCommand="qlink-cli proxy <target> 127.0.0.1:22"` / VS Code Remote-SSH
    Proxy {
        target: String,
        remote: String,
    },
    /// Bidirectional clipboard operations over QUIC (`get`, `set`, `sync`)
    Clip {
        #[command(subcommand)]
        action: ClipAction,
    },
}

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_writer(std::io::stderr)
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "warn".into()),
        )
        .init();

    let cli = Cli::parse();

    if matches!(cli.cmd, Command::Sources) {
        let srcs = list_available_sources();
        println!("{:<14} {:<10} {}", "SPEC", "KIND", "LABEL");
        for s in srcs {
            println!("{:<14} {:<10} {}", s.spec, s.kind, s.label);
        }
        return Ok(());
    }

    if matches!(cli.cmd, Command::Pin) {
        let id = NodeIdentity::load_or_create(&cli.data_dir, None, None)?;
        println!("设备 ID   : {}", id.device_id);
        println!("设备名称  : {}", id.name);
        println!("256-bit证书: {}", id.cert_fingerprint);
        return Ok(());
    }

    if let Command::Discover {
        discover_port,
        timeout_ms,
    } = cli.cmd
    {
        let found = discover_lan(discover_port, Duration::from_millis(timeout_ms)).await?;
        if found.is_empty() {
            println!("未在局域网发现 QLink 设备（端口 {discover_port}）。");
        } else {
            println!(
                "{:<15} {:<20} {:<18} {:<10} {:<8} {}",
                "DEVICE ID", "LAN ADDRESS", "NAME", "OS", "PLAIN", "AUTH"
            );
            for a in found {
                let os_label = if a.os.is_empty() { "-" } else { &a.os };
                println!(
                    "{:<15} {:<20} {:<18} {:<10} {:<8} {}",
                    a.device_id,
                    format!("{}:{}", a.host_ip, a.udp_port),
                    a.name,
                    os_label,
                    if a.supports_plaintext { "yes" } else { "no" },
                    "需带外 256-bit 证书 PIN"
                );
            }
        }
        return Ok(());
    }

    let (rv_str, server_key, default_mode, allow_relay) = if let Some(ref code) = cli.share_code {
        let cfg = SelfHostedConfig::from_share_code(code)?;
        (
            Some(cfg.rendezvous),
            cfg.server_key,
            if cli.plaintext {
                TransportMode::QuicPlaintext
            } else {
                cfg.default_mode
            },
            cfg.allow_relay && !cli.no_relay,
        )
    } else {
        (
            cli.rendezvous,
            cli.server_key,
            if cli.plaintext {
                TransportMode::QuicPlaintext
            } else {
                TransportMode::QuicEncrypted
            },
            !cli.no_relay,
        )
    };

    let rendezvous = match rv_str {
        Some(ref s) => Some(resolve_socket_addr(s).await?),
        None => None,
    };

    let identity = Arc::new(NodeIdentity::load_or_create(&cli.data_dir, None, None)?);
    let mut book = KnownPeersBook::load(&cli.data_dir);
    let node = QlinkNode::bind("0.0.0.0:0".parse()?, identity, false, true).await?;

    let base_opts = ConnectOptions {
        cert_fingerprint: String::new(),
        access_secret: String::new(),
        mode: default_mode,
        rendezvous,
        server_key,
        allow_relay,
        force_relay: cli.force_relay,
        default_port: cli.port,
        permissions: Permissions::default(),
        ..Default::default()
    };

    let resolve_target_and_opts = |raw_target: &str,
                                   pin_opt: &Option<String>,
                                   fp_opt: &Option<String>,
                                   lan_hint_opt: &Option<String>|
     -> Result<(String, ConnectOptions)> {
        let trimmed = raw_target.trim();
        let raw_pin = pin_opt
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .ok_or_else(|| {
                anyhow!("缺少连接 PIN：请通过 --pin <64位SHA-256证书指纹-至少14位准入密码> 指定")
            })?;
        let parsed = parse_connection_pin(raw_pin, fp_opt.as_deref())?;
        let mut o = base_opts.clone();
        o.cert_fingerprint = parsed.cert_fingerprint;
        o.access_secret = parsed.access_secret;
        if let Some(cli_lh) = lan_hint_opt {
            if !cli_lh.trim().is_empty() {
                o.lan_hint = parse_direct_target(cli_lh.trim(), o.default_port);
            }
        }
        Ok((trimmed.to_string(), o))
    };

    let quiet = matches!(cli.cmd, Command::Proxy { .. });
    match cli.cmd {
        Command::Discover { .. } | Command::Sources | Command::Pin => unreachable!(),

        Command::Present {
            targets,
            target_pins,
            target_lan_hints,
            mode,
            sources,
            name,
            fps,
            quality,
            width,
            fec,
            multicast,
            open_preview,
            max_frames,
            theme,
        } => {
            let parsed_sources: Vec<CaptureSourceSpec> = sources
                .iter()
                .map(|s| CaptureSourceSpec::parse(s))
                .collect::<Result<Vec<_>>>()?;

            let (policy_tx, policy_rx) =
                tokio::sync::mpsc::unbounded_channel::<LivePolicyUpdate>();

            let mut connected = Vec::new();
            let mut student_policy_tasks = Vec::new();
            for (idx, t) in targets.iter().enumerate() {
                let target_clean = t.trim();
                if target_clean.is_empty() {
                    continue;
                }
                let per_target_lan: Option<String> = target_lan_hints
                    .get(idx)
                    .map(|s| s.trim())
                    .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("none"))
                    .map(|s| s.to_string())
                    .or_else(|| cli.lan_hint.clone());
                let (resolved_target, target_opts) = if let Some(tp) = target_pins.get(idx) {
                    match resolve_target_and_opts(
                        target_clean,
                        &Some(tp.clone()),
                        &None,
                        &per_target_lan,
                    ) {
                        Ok(v) => v,
                        Err(e) => {
                            eprintln!("[演示警告] 目标 `{target_clean}` 的连接 PIN 无效: {e}");
                            continue;
                        }
                    }
                } else {
                    match resolve_target_and_opts(
                        target_clean,
                        &cli.pin,
                        &cli.cert_fp,
                        &per_target_lan,
                    ) {
                        Ok(v) => v,
                        Err(e) => {
                            eprintln!("[演示警告] 目标 `{target_clean}` 缺少有效连接 PIN: {e}");
                            continue;
                        }
                    }
                };
                match node
                    .connect_smart(&resolved_target, target_opts, Some(&mut book), |phase| {
                        if let ConnectPhase::Connected {
                            device_id,
                            link,
                            mode: tm,
                            rtt_ms,
                        } = phase
                        {
                            eprintln!(
                                "[演示目标就绪] {} ({} · {} · {}ms)",
                                device_id,
                                link.label(),
                                tm.label(),
                                rtt_ms
                            );
                        }
                    })
                    .await
                {
                    Ok(inc) => {
                        emit_peer_metadata(&inc.session, &resolved_target);
                        // Forward Windowed student viewer HUD policy adjustments back into ABR live!
                        let mut ctrl_r = inc.control_recv;
                        let ptx = policy_tx.clone();
                        student_policy_tasks.push(tokio::spawn(async move {
                            while let Ok(raw) = read_len_prefixed(&mut ctrl_r, 64 * 1024).await {
                                match serde_json::from_slice::<ControlMsg>(&raw) {
                                    Ok(ControlMsg::PresentPolicyUpdate {
                                        fps,
                                        max_width,
                                        quality,
                                        preset,
                                        codec,
                                        ..
                                    }) => {
                                        let _ = ptx.send(LivePolicyUpdate {
                                            fps,
                                            max_width,
                                            quality,
                                            preset,
                                            request_keyframe: false,
                                            codec,
                                        });
                                    }
                                    Ok(ControlMsg::RequestKeyframe { .. }) => {
                                        let _ = ptx.send(LivePolicyUpdate {
                                            request_keyframe: true,
                                            ..Default::default()
                                        });
                                    }
                                    _ => {}
                                }
                            }
                        }));
                        connected.push(PresentTarget {
                            session: inc.session,
                            control_send: inc.control_send,
                        });
                    }
                    Err(e) => {
                        eprintln!("[演示警告] 连接目标 `{target_clean}` 失败: {e}");
                    }
                }
            }

            if connected.is_empty() {
                anyhow::bail!("没有成功连接到任何学生端，无法开始演示");
            }

            let preview = LocalViewerServer::start(0, open_preview).await?;
            preview.set_theme(&theme);
            preview.set_policy_handler(Some(policy_tx.clone()));
            spawn_stdin_policy_reader(policy_tx.clone(), Some(preview.clone()));
            let (pv_kf_tx, mut pv_kf_rx) = tokio::sync::mpsc::unbounded_channel::<()>();
            preview.set_keyframe_handler(Some(pv_kf_tx));
            let ptx_kf = policy_tx.clone();
            let pv_kf_task = tokio::spawn(async move {
                while pv_kf_rx.recv().await.is_some() {
                    let _ = ptx_kf.send(LivePolicyUpdate {
                        request_keyframe: true,
                        ..Default::default()
                    });
                }
            });
            let display_mode: PresentDisplayMode = mode.into();
            println!("[预览] {}", preview.url());
            let fps_desc = match fps {
                0 => "自动最佳".to_string(),
                f if f >= 999 => "不限帧率(原生高刷)".to_string(),
                f => format!("{f}fps"),
            };
            let width_desc = match width {
                w if w < 0 => "自动最佳".to_string(),
                0 => "原画不缩放".to_string(),
                w => format!("{w}px"),
            };
            println!(
                "[演示中] 模式: {} · 目标: {} 台 · 演示源: {} · 清晰度: {} · 帧率: {}（按 Ctrl+C 停止）",
                display_mode.label(),
                connected.len(),
                parsed_sources
                    .iter()
                    .map(|s| s.to_spec_string())
                    .collect::<Vec<_>>()
                    .join(" + "),
                width_desc,
                fps_desc
            );

            let (stop_tx, stop_rx) = tokio::sync::watch::channel(false);
            let stop_tx_sig = stop_tx.clone();
            tokio::spawn(async move {
                let _ = tokio::signal::ctrl_c().await;
                let _ = stop_tx_sig.send(true);
            });

            let cfg = PresentConfig {
                presenter_name: name,
                display_mode,
                sources: parsed_sources,
                fps,
                quality,
                max_width: width,
                fec_group_size: fec,
                use_multicast: multicast,
                max_frames,
                ..Default::default()
            };

            let telemetry_cb = Arc::new(|tel: LiveTelemetry| {
                if let Ok(j) = serde_json::to_string(&tel) {
                    println!("[遥测] {j}");
                }
            });

            let summary = run_presentation_live(
                connected,
                cfg,
                Some(preview),
                stop_rx,
                Some(policy_rx),
                Some(telemetry_cb),
            )
            .await?;
            for t in student_policy_tasks {
                t.abort();
            }
            pv_kf_task.abort();
            println!(
                "[演示结束] 已向 {} 台学生机推送 {} 帧（共 {} 个分片，组播: {}）",
                summary.targets_count,
                summary.frames_sent,
                summary.datagrams_sent,
                if summary.multicast_used { "是" } else { "否" }
            );
        }

        Command::Control {
            target,
            source,
            fps,
            quality,
            width,
            no_open,
            theme,
        } => {
            let (target, opts) =
                resolve_target_and_opts(&target, &cli.pin, &cli.cert_fp, &cli.lan_hint)?;
            let inc = connect_target(&node, &opts, quiet, &target, &mut book).await?;
            let sess = inc.session;
            let meta = sess.meta().clone();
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

            let session_id = uuid::Uuid::new_v4().to_string();
            let viewer = LocalViewerServer::start(0, !no_open).await?;
            viewer.set_theme(&theme);
            let (policy_tx, mut policy_rx) =
                tokio::sync::mpsc::unbounded_channel::<LivePolicyUpdate>();
            let (input_tx, mut input_rx) = tokio::sync::mpsc::unbounded_channel::<InputEvent>();
            let (kf_tx, mut kf_rx) = tokio::sync::mpsc::unbounded_channel::<()>();
            let (closed_tx, mut closed_rx) = tokio::sync::mpsc::unbounded_channel::<()>();
            let (ready_tx, mut ready_rx) = tokio::sync::mpsc::unbounded_channel::<()>();

            viewer.set_policy_handler(Some(policy_tx.clone()));
            viewer.set_input_handler(Some(input_tx));
            viewer.set_keyframe_handler(Some(kf_tx));
            viewer.set_window_closed_handler(Some(closed_tx));
            viewer.set_first_frame_handler(Some(ready_tx));
            spawn_stdin_policy_reader(policy_tx.clone(), Some(viewer.clone()));

            let ready_task = tokio::spawn(async move {
                if ready_rx.recv().await.is_some() {
                    println!("[首帧就绪]");
                    let _ = std::io::stdout().flush();
                }
            });

            viewer.start_remote_control(
                session_id.clone(),
                format!("{} ({})", meta.peer_name, meta.peer_device_id),
                transport_badge.clone(),
            );
            println!("[控制窗口] {}", viewer.url());

            let ctrl_send = Arc::new(tokio::sync::Mutex::new(inc.control_send));
            let mut ctrl_recv = inc.control_recv;

            // Start remote desktop video stream on target agent.
            let start_msg = ControlMsg::RemoteDesktopStart {
                session_id: session_id.clone(),
                source: source.clone(),
                fps,
                quality,
                max_width: width,
            };
            {
                let mut g = ctrl_send.lock().await;
                write_len_prefixed(&mut g, &serde_json::to_vec(&start_msg)?).await?;
            }

            // 1. Receive video frames via RFC 9221 Datagram + XOR FEC.
            let s_dgram = sess.clone();
            let v_dgram = viewer.clone();
            let badge_dgram = transport_badge.clone();
            let dgram_task = tokio::spawn(async move {
                let mut reasm = FrameReassembler::new(16, Duration::from_secs(2));
                while let Ok((kind, payload)) = s_dgram.recv_datagram_typed().await {
                    if kind == DatagramKind::MediaChunk {
                        if let Some(frame) = reasm.push(&payload) {
                            v_dgram.push_jpeg_frame(frame.payload, Some(&badge_dgram), None);
                        }
                    }
                }
            });

            // 2. Receive H.264 MoQ GOP streams & HD JPEG frames via QUIC UniStream.
            let s_uni = sess.clone();
            let v_uni = viewer.clone();
            let badge_uni = transport_badge.clone();
            let uni_task = tokio::spawn(async move {
                let _ = s_uni
                    .run_media_unistream_loop(move |_fid, _tag, payload| {
                        v_uni.push_media_frame(payload, Some(&badge_uni), None);
                    })
                    .await;
            });

            // 2b. Forward browser WebCodecs PLI keyframe requests over QUIC control stream.
            let cs_kf = ctrl_send.clone();
            let sid_kf = session_id.clone();
            let kf_task = tokio::spawn(async move {
                while kf_rx.recv().await.is_some() {
                    let msg = ControlMsg::RequestKeyframe {
                        session_id: sid_kf.clone(),
                    };
                    if let Ok(raw) = serde_json::to_vec(&msg) {
                        let mut g = cs_kf.lock().await;
                        if write_len_prefixed(&mut g, &raw).await.is_err() {
                            break;
                        }
                    }
                }
            });

            // 3. Receive live PresentStats from agent -> update viewer HUD + emit `[遥测]` for Flutter!
            let v_stats = viewer.clone();
            let s_stats = sess.clone();
            let stats_task = tokio::spawn(async move {
                while let Ok(raw) = read_len_prefixed(&mut ctrl_recv, 64 * 1024).await {
                    if let Ok(msg) = serde_json::from_slice::<ControlMsg>(&raw) {
                        match msg {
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
                                let local_rtt = s_stats.rtt().as_millis() as u32;
                                let eff_rtt = if local_rtt > 0 { local_rtt } else { rtt_ms };
                                let vst = v_stats.status();
                                let eff_fps = if vst.fps > 0.0 { vst.fps } else { actual_fps };
                                let tel = LiveTelemetry {
                                    session_id,
                                    rtt_ms: eff_rtt,
                                    actual_fps: eff_fps,
                                    target_fps,
                                    width: if vst.frame_width > 0 { vst.frame_width } else { width },
                                    height: if vst.frame_height > 0 { vst.frame_height } else { height },
                                    quality,
                                    last_frame_kb: if vst.last_frame_kb > 0 {
                                        vst.last_frame_kb
                                    } else {
                                        last_frame_kb
                                    },
                                    strategy_label,
                                    auto_fps,
                                    auto_clarity,
                                    auto_quality,
                                    policy_fps,
                                    policy_width,
                                    policy_quality,
                                    transport_label,
                                    targets_count: 1,
                                    frames_sent: vst.frames_received,
                                    bytes_per_sec: if vst.bytes_per_sec > 0 {
                                        vst.bytes_per_sec
                                    } else {
                                        bytes_per_sec
                                    },
                                    total_bytes: if vst.total_bytes > 0 {
                                        vst.total_bytes
                                    } else {
                                        total_bytes
                                    },
                                    frame_drop_pct: 0.0,
                                    frames_dropped: 0,
                                };
                                v_stats.update_telemetry(&tel);
                                if let Ok(j) = serde_json::to_string(&tel) {
                                    println!("[遥测] {j}");
                                }
                            }
                            ControlMsg::RemoteDesktopStatus {
                                code,
                                message,
                                hint,
                                ..
                            } => {
                                v_stats.set_stream_error(&code, &message, &hint);
                                if code == "ok" || message.is_empty() {
                                    println!("[远控恢复]");
                                } else {
                                    println!(
                                        "[远控告警] {}",
                                        serde_json::json!({
                                            "code": code,
                                            "message": message,
                                            "hint": hint,
                                        })
                                    );
                                }
                            }
                            ControlMsg::Error { message } => {
                                v_stats.set_stream_error(
                                    "remote_error",
                                    &message,
                                    "请检查被控端状态后重新连接。",
                                );
                                eprintln!("[远控错误] {message}");
                                break;
                            }
                            _ => {}
                        }
                    }
                }
            });

            // 4. Forward live policy updates (from Viewer HUD OR Flutter stdin!) to agent over QUIC.
            let cs_pol = ctrl_send.clone();
            let sid_pol = session_id.clone();
            let policy_task = tokio::spawn(async move {
                while let Some(upd) = policy_rx.recv().await {
                    let msg = ControlMsg::PresentPolicyUpdate {
                        session_id: sid_pol.clone(),
                        fps: upd.fps,
                        max_width: upd.max_width,
                        quality: upd.quality,
                        preset: upd.preset,
                        codec: upd.codec,
                    };
                    if let Ok(raw) = serde_json::to_vec(&msg) {
                        let mut g = cs_pol.lock().await;
                        if write_len_prefixed(&mut g, &raw).await.is_err() {
                            break;
                        }
                    }
                }
            });

            // 5. Forward interactive mouse/keyboard inputs over P0 Datagram + reliable InputReliable channel.
            let s_in = sess.clone();
            let input_task = tokio::spawn(async move {
                let mut reliable_send = open_input_channel(&s_in).await.ok().map(|(s, _)| s);
                while let Some(ev) = input_rx.recv().await {
                    match ev {
                        InputEvent::MouseMove { x, y, relative } => {
                            let _ = send_mouse_move(&s_in, x, y, relative);
                        }
                        other => {
                            if let Some(ref mut s) = reliable_send {
                                let _ = send_reliable_input(s, &other).await;
                            }
                        }
                    }
                }
            });

            println!(
                "[远控中] {} · {} · 策略实时可调（按 Ctrl+C 结束）",
                meta.peer_name, transport_badge
            );

            tokio::select! {
                _ = tokio::signal::ctrl_c() => {}
                _ = stats_task => {}
                _ = closed_rx.recv() => {
                    println!("[远控结束] 控制窗口已关闭，自动退出远程会话");
                }
            }

            let stop_msg = ControlMsg::RemoteDesktopStop {
                session_id: session_id.clone(),
            };
            if let Ok(raw) = serde_json::to_vec(&stop_msg) {
                let mut g = ctrl_send.lock().await;
                let _ = write_len_prefixed(&mut g, &raw).await;
                let _ = g.finish();
            }
            tokio::time::sleep(Duration::from_millis(60)).await;
            dgram_task.abort();
            uni_task.abort();
            kf_task.abort();
            policy_task.abort();
            input_task.abort();
            ready_task.abort();
            viewer.stop_presentation(Some(&session_id));
            sess.close("control_done");
            let _ = std::io::stdout().flush();
            tokio::time::sleep(Duration::from_millis(30)).await;
            // Exit explicitly so Tokio runtime doesn't block waiting on piped `stdin` reader thread.
            std::process::exit(0);
        }

        Command::Ping {
            target,
            count,
            media_test,
            json,
        } => {
            let (resolved_target, opts) =
                match resolve_target_and_opts(&target, &cli.pin, &cli.cert_fp, &cli.lan_hint) {
                    Ok(v) => v,
                    Err(e) => {
                        if json {
                            let cand = parse_direct_target(target.trim(), base_opts.default_port)
                                .or_else(|| {
                                    cli.lan_hint.as_deref().and_then(|s| {
                                        parse_direct_target(s.trim(), base_opts.default_port)
                                    })
                                })
                                .or_else(|| {
                                    book.find_by_id(target.trim())
                                        .and_then(|k| k.last_lan_addrs.first().copied())
                                });
                            let alive = match cand {
                                Some(addr) => {
                                    node.probe_udp_alive(addr, Duration::from_millis(650)).await
                                }
                                None => None,
                            };
                            let err_str = e.to_string();
                            let obj = if let Some((dev_id, _)) = alive {
                                let auth_code = if cli
                                    .pin
                                    .as_deref()
                                    .map(|s| s.trim().is_empty())
                                    .unwrap_or(true)
                                {
                                    "missing_pin"
                                } else if err_str.contains("证书指纹") {
                                    "cert_mismatch"
                                } else {
                                    "bad_secret"
                                };
                                serde_json::json!({
                                    "online": false,
                                    "status": "auth_failed",
                                    "auth_error": auth_code,
                                    "target": target,
                                    "device_id": dev_id,
                                    "error": err_str,
                                })
                            } else {
                                serde_json::json!({
                                    "online": false,
                                    "status": "offline",
                                    "auth_error": serde_json::Value::Null,
                                    "target": target,
                                    "error": err_str,
                                })
                            };
                            println!("{obj}");
                            std::process::exit(1);
                        }
                        return Err(e);
                    }
                };
            let conn =
                connect_target(&node, &opts, quiet || json, &resolved_target, &mut book).await;
            let inc = match conn {
                Ok(v) => v,
                Err(e) => {
                    if json {
                        let (status, auth_error) = classify_ping_error(&e);
                        let obj = serde_json::json!({
                            "online": false,
                            "status": status,
                            "auth_error": auth_error,
                            "target": resolved_target,
                            "error": e.to_string(),
                        });
                        println!("{obj}");
                        std::process::exit(1);
                    }
                    return Err(e);
                }
            };
            let sess = inc.session;
            let meta = sess.meta().clone();
            if !json {
                println!(
                    "最大 RFC 9221 Datagram 负载: {:?} 字节",
                    sess.max_datagram_size()
                );
            }
            let total_probes = count.max(1);
            let mut rtts = Vec::with_capacity(total_probes as usize);
            for i in 1..=total_probes {
                let t0 = Instant::now();
                let seq = i.to_be_bytes();
                if sess.send_datagram_typed(DatagramKind::Ping, &seq).is_err() {
                    continue;
                }
                let deadline = Instant::now() + Duration::from_secs(2);
                while Instant::now() < deadline {
                    let rem = deadline.saturating_duration_since(Instant::now());
                    match tokio::time::timeout(rem, sess.recv_datagram_typed()).await {
                        Ok(Ok((DatagramKind::Pong, payload))) if payload.as_ref() == seq => {
                            let ms = t0.elapsed().as_secs_f64() * 1000.0;
                            rtts.push(ms);
                            if !json {
                                println!("RFC 9221 Datagram Pong #{i}: rtt={ms:.2}ms");
                            }
                            break;
                        }
                        Ok(Ok(_)) => continue,
                        _ => break,
                    }
                }
            }

            let mut throughput_mbps: Option<f64> = None;
            if media_test {
                let frames = 10u32;
                let frame_bytes = 32 * 1024u32;
                let fec_group = 4u8;
                if let Ok((mut send, mut recv)) = sess.open_channel(ChannelKind::Benchmark).await {
                    let mut req = [0u8; 9];
                    req[0..4].copy_from_slice(&frames.to_be_bytes());
                    req[4..8].copy_from_slice(&frame_bytes.to_be_bytes());
                    req[8] = fec_group;
                    let _ = send.write_all(&req).await;
                    let _ = send.finish();

                    let mut reassembler = FrameReassembler::new(16, Duration::from_secs(2));
                    let mut got_frames = 0u32;
                    let t0 = Instant::now();
                    while got_frames < frames {
                        match tokio::time::timeout(
                            Duration::from_secs(3),
                            sess.recv_datagram_typed(),
                        )
                        .await
                        {
                            Ok(Ok((DatagramKind::MediaChunk, pkt))) => {
                                if let Some(f) = reassembler.push(&pkt) {
                                    if f.payload.len() == frame_bytes as usize {
                                        got_frames += 1;
                                    }
                                }
                            }
                            Ok(Ok(_)) => {}
                            _ => break,
                        }
                    }
                    let elapsed = t0.elapsed().as_secs_f64().max(0.001);
                    let mut sent_pkts_buf = [0u8; 8];
                    let _ = recv.read_exact(&mut sent_pkts_buf).await;
                    let sent_pkts = u64::from_be_bytes(sent_pkts_buf);
                    let mbps = (f64::from(got_frames) * f64::from(frame_bytes) * 8.0)
                        / (elapsed * 1_000_000.0);
                    throughput_mbps = Some((mbps * 10.0).round() / 10.0);
                    if !json {
                        println!(
                            "RFC 9221 媒体帧 + XOR FEC 测试: 收到 {got_frames}/{frames} 帧 ({} KB/帧, 发送 {sent_pkts} 个分片, 耗时 {:.1}ms, 吞吐 {:.1} Mbps)",
                            frame_bytes / 1024,
                            elapsed * 1000.0,
                            mbps
                        );
                    }
                }
            }

            if json {
                let (rtt_min, rtt_avg, rtt_max, jitter) = if rtts.is_empty() {
                    let base = sess.rtt().as_secs_f64() * 1000.0;
                    (base, base, base, 0.0)
                } else {
                    let min_v = rtts.iter().copied().fold(f64::INFINITY, f64::min);
                    let max_v = rtts.iter().copied().fold(0.0_f64, f64::max);
                    let avg_v = rtts.iter().sum::<f64>() / (rtts.len() as f64);
                    let jit = if rtts.len() >= 2 {
                        let sum_d: f64 = rtts.windows(2).map(|w| (w[1] - w[0]).abs()).sum();
                        sum_d / ((rtts.len() - 1) as f64)
                    } else {
                        0.0
                    };
                    (min_v, avg_v, max_v, jit)
                };
                let loss_pct =
                    ((total_probes.saturating_sub(rtts.len() as u32) as f64) / f64::from(total_probes))
                        * 100.0;
                let loss_rounded = (loss_pct * 10.0).round() / 10.0;
                let reachable = !rtts.is_empty() && loss_rounded < 100.0;
                let obj = serde_json::json!({
                    "online": reachable,
                    "status": if reachable { "online" } else { "offline" },
                    "auth_error": serde_json::Value::Null,
                    "error": if reachable { serde_json::Value::Null } else { serde_json::Value::String("100% packet loss (no ping reply)".to_string()) },
                    "target": resolved_target,
                    "device_id": meta.peer_device_id,
                    "hostname": meta.peer_name,
                    "os": meta.peer_os,
                    "arch": meta.peer_arch,
                    "remote_addr": meta.remote_addr.to_string(),
                    "link_kind": link_kind_slug(meta.link_kind),
                    "transport_mode": transport_mode_slug(meta.transport_mode),
                    "cert_fingerprint": meta.peer_cert_fingerprint,
                    "rtt_min_ms": (rtt_min * 100.0).round() / 100.0,
                    "rtt_avg_ms": (rtt_avg * 100.0).round() / 100.0,
                    "rtt_max_ms": (rtt_max * 100.0).round() / 100.0,
                    "jitter_ms": (jitter * 100.0).round() / 100.0,
                    "loss_pct": loss_rounded,
                    "throughput_mbps": throughput_mbps,
                });
                println!("{obj}");
            }
            sess.close("done");
        }

        Command::Exec { target, command } => {
            let (target, opts) =
                resolve_target_and_opts(&target, &cli.pin, &cli.cert_fp, &cli.lan_hint)?;
            let inc = connect_target(&node, &opts, quiet, &target, &mut book).await?;
            let cmd_str = command.join(" ");
            let (code, output) = run_remote_command(&inc.session, &cmd_str).await?;
            tokio::io::stdout().write_all(&output).await?;
            inc.session.close("done");
            if code != 0 {
                std::process::exit(code);
            }
        }

        Command::Shell {
            target,
            gui,
            cols,
            rows,
        } => {
            let (target, opts) =
                resolve_target_and_opts(&target, &cli.pin, &cli.cert_fp, &cli.lan_hint)?;
            let inc = connect_target(&node, &opts, quiet, &target, &mut book).await?;
            let (mut send, mut recv) = inc.session.open_channel(ChannelKind::Terminal).await?;
            let start = TerminalStart {
                cols: cols.max(2),
                rows: rows.max(2),
                shell: None,
                command: None,
            };
            write_len_prefixed(&mut send, &serde_json::to_vec(&start)?).await?;

            if gui {
                // Structured JSON-line base64 protocol for embedded Flutter xterm widget:
                // stdout -> {"t":"d","b":"<base64>"}\n | {"t":"e","c":<code>}\n
                // stdin  <- {"t":"d","b":"<base64>"}\n | {"t":"r","c":120,"r":36}\n | {"t":"q"}\n
                let read_task = tokio::spawn(async move {
                    while let Ok(Some(frame)) = read_term_frame(&mut recv).await {
                        match frame {
                            TermFrame::Data(d) => {
                                let msg = serde_json::json!({
                                    "t": "d",
                                    "b": b64_encode(&d),
                                });
                                println!("{msg}");
                                let _ = std::io::stdout().flush();
                            }
                            TermFrame::Exit(code) => {
                                let msg = serde_json::json!({ "t": "e", "c": code });
                                println!("{msg}");
                                let _ = std::io::stdout().flush();
                                return code;
                            }
                            TermFrame::Resize { .. } => {}
                        }
                    }
                    0
                });

                let write_task = tokio::spawn(async move {
                    let mut lines = BufReader::new(tokio::io::stdin()).lines();
                    while let Ok(Some(line)) = lines.next_line().await {
                        let t = line.trim();
                        if t.is_empty() {
                            continue;
                        }
                        let Ok(v) = serde_json::from_str::<serde_json::Value>(t) else {
                            continue;
                        };
                        match v.get("t").and_then(|x| x.as_str()).unwrap_or("") {
                            "d" => {
                                if let Some(b64) = v.get("b").and_then(|x| x.as_str()) {
                                    if let Some(bytes) = b64_decode(b64) {
                                        if write_term_data(&mut send, &bytes).await.is_err() {
                                            break;
                                        }
                                    }
                                }
                            }
                            "r" => {
                                let c = v
                                    .get("c")
                                    .and_then(|x| x.as_u64())
                                    .unwrap_or(120)
                                    .clamp(2, 1000) as u16;
                                let r = v
                                    .get("r")
                                    .and_then(|x| x.as_u64())
                                    .unwrap_or(36)
                                    .clamp(2, 500) as u16;
                                if write_term_resize(&mut send, c, r).await.is_err() {
                                    break;
                                }
                            }
                            "q" => break,
                            _ => {}
                        }
                    }
                });

                let mut read_task = read_task;
                let mut write_task = write_task;
                tokio::select! {
                    _ = &mut read_task => { write_task.abort(); }
                    _ = &mut write_task => { read_task.abort(); }
                }
                inc.session.close("shell closed");
                let _ = std::io::stdout().flush();
                tokio::time::sleep(Duration::from_millis(25)).await;
                std::process::exit(0);
            }

            let _raw_guard = RawTerminalGuard::enter();

            let read_task = tokio::spawn(async move {
                let mut stdout = tokio::io::stdout();
                while let Ok(Some(frame)) = read_term_frame(&mut recv).await {
                    match frame {
                        TermFrame::Data(d) => {
                            let _ = stdout.write_all(&d).await;
                            let _ = stdout.flush().await;
                        }
                        TermFrame::Exit(code) => return code,
                        TermFrame::Resize { .. } => {}
                    }
                }
                0
            });

            let write_task = tokio::spawn(async move {
                let mut stdin = tokio::io::stdin();
                let mut buf = [0u8; 1024];
                loop {
                    match stdin.read(&mut buf).await {
                        Ok(0) | Err(_) => break,
                        Ok(n) => {
                            if write_term_data(&mut send, &buf[..n]).await.is_err() {
                                break;
                            }
                        }
                    }
                }
            });

            let code = read_task.await.unwrap_or(0);
            write_task.abort();
            drop(_raw_guard);
            inc.session.close("shell closed");
            if code != 0 {
                std::process::exit(code);
            }
        }

        Command::Push {
            target,
            local_path,
            remote_path,
        } => {
            let (target, opts) =
                resolve_target_and_opts(&target, &cli.pin, &cli.cert_fp, &cli.lan_hint)?;
            let inc = connect_target(&node, &opts, quiet, &target, &mut book).await?;
            let rep = push_file(&inc.session, &local_path, &remote_path).await?;
            let mbps = (rep.total_size as f64 / (1024.0 * 1024.0))
                / rep.elapsed.as_secs_f64().max(0.001);
            println!(
                "上传完成: {} 字节 (续传跳过 {} 字节, 实际传输 {} 字节, 线上传输 {} 字节, {:.2} MB/s)",
                rep.total_size,
                rep.resumed_bytes,
                rep.bytes_transferred,
                rep.wire_bytes,
                mbps
            );
            inc.session.close("done");
        }

        Command::Pull {
            target,
            remote_path,
            local_path,
        } => {
            let (target, opts) =
                resolve_target_and_opts(&target, &cli.pin, &cli.cert_fp, &cli.lan_hint)?;
            let inc = connect_target(&node, &opts, quiet, &target, &mut book).await?;
            let rep = pull_file(&inc.session, &remote_path, &local_path).await?;
            let mbps = (rep.total_size as f64 / (1024.0 * 1024.0))
                / rep.elapsed.as_secs_f64().max(0.001);
            println!(
                "下载完成: {} 字节 (续传跳过 {} 字节, 实际传输 {} 字节, 线上传输 {} 字节, {:.2} MB/s)",
                rep.total_size,
                rep.resumed_bytes,
                rep.bytes_transferred,
                rep.wire_bytes,
                mbps
            );
            inc.session.close("done");
        }

        Command::Ls { target, path } => {
            let (target, opts) =
                resolve_target_and_opts(&target, &cli.pin, &cli.cert_fp, &cli.lan_hint)?;
            let inc = connect_target(&node, &opts, quiet, &target, &mut book).await?;
            let entries = list_remote_dir(&inc.session, &path).await?;
            for e in entries {
                println!(
                    "{} {:>12}  {}",
                    if e.is_dir { "DIR " } else { "FILE" },
                    e.size,
                    e.name
                );
            }
            inc.session.close("done");
        }

        Command::Forward {
            target,
            listen,
            remote,
        } => {
            let (target, opts) =
                resolve_target_and_opts(&target, &cli.pin, &cli.cert_fp, &cli.lan_hint)?;
            let (host, port) = split_host_port(&remote)?;
            let inc = connect_target(&node, &opts, quiet, &target, &mut book).await?;
            println!("端口转发已启动: {listen} -> {host}:{port}（按 Ctrl+C 停止）");
            run_local_port_forward(inc.session, listen, host, port).await?;
        }

        Command::Proxy { target, remote } => {
            let (target, opts) =
                resolve_target_and_opts(&target, &cli.pin, &cli.cert_fp, &cli.lan_hint)?;
            let (host, port) = split_host_port(&remote)?;
            let inc = connect_target(&node, &opts, quiet, &target, &mut book).await?;
            run_stdio_proxy(&inc.session, &host, port).await?;
            inc.session.close("done");
        }

        Command::Clip { action } => match action {
            ClipAction::Get { target } => {
                let (target, opts) =
                    resolve_target_and_opts(&target, &cli.pin, &cli.cert_fp, &cli.lan_hint)?;
                let mut inc = connect_target(&node, &opts, quiet, &target, &mut book).await?;
                let req = serde_json::to_vec(&ControlMsg::ClipboardGet)?;
                write_len_prefixed(&mut inc.control_send, &req).await?;
                let raw =
                    read_len_prefixed(&mut inc.control_recv, MAX_CLIPBOARD_BYTES + 64 * 1024).await?;
                match serde_json::from_slice::<ControlMsg>(&raw)? {
                    ControlMsg::ClipboardSync { text, .. } => print!("{text}"),
                    ControlMsg::Error { message } => anyhow::bail!("{message}"),
                    _ => anyhow::bail!("unexpected clipboard response"),
                }
                inc.session.close("done");
            }
            ClipAction::Set { target, text } => {
                let (target, opts) =
                    resolve_target_and_opts(&target, &cli.pin, &cli.cert_fp, &cli.lan_hint)?;
                let payload = match text {
                    Some(t) => t,
                    None => read_os_clipboard()?,
                };
                let mut inc = connect_target(&node, &opts, quiet, &target, &mut book).await?;
                let req = serde_json::to_vec(&ControlMsg::ClipboardSync {
                    text: payload.clone(),
                    seq: 1,
                })?;
                write_len_prefixed(&mut inc.control_send, &req).await?;
                let raw = read_len_prefixed(&mut inc.control_recv, 64 * 1024).await?;
                match serde_json::from_slice::<ControlMsg>(&raw)? {
                    ControlMsg::ClipboardAck { ok: true, .. } => {
                        println!("已推送 {} 字节到远端剪切板", payload.len());
                    }
                    ControlMsg::ClipboardAck {
                        ok: false, error, ..
                    } => anyhow::bail!("{}", error.unwrap_or_else(|| "远端拒绝写入剪切板".into())),
                    _ => anyhow::bail!("unexpected clipboard ack"),
                }
                inc.session.close("done");
            }
            ClipAction::Sync { target } => {
                let (target, opts) =
                    resolve_target_and_opts(&target, &cli.pin, &cli.cert_fp, &cli.lan_hint)?;
                let inc = connect_target(&node, &opts, quiet, &target, &mut book).await?;
                let tracker = Arc::new(ClipboardTracker::new());
                if let Ok(cur) = read_os_clipboard() {
                    tracker.mark_remote_applied(&cur);
                }
                eprintln!("[剪切板] 双向剪切板实时同步已启动（按 Ctrl+C 停止）");

                let mut ctrl_send = inc.control_send;
                let mut ctrl_recv = inc.control_recv;
                let t_in = tracker.clone();
                let rx_task = tokio::spawn(async move {
                    while let Ok(raw) =
                        read_len_prefixed(&mut ctrl_recv, MAX_CLIPBOARD_BYTES + 64 * 1024).await
                    {
                        if let Ok(ControlMsg::ClipboardSync { text, .. }) =
                            serde_json::from_slice::<ControlMsg>(&raw)
                        {
                            if t_in.mark_remote_applied(&text) {
                                let len = text.len();
                                let _ =
                                    tokio::task::spawn_blocking(move || write_os_clipboard(&text))
                                        .await;
                                eprintln!("[剪切板 ← 远端] 已同步 {len} 字节到本机");
                            }
                        }
                    }
                });

                let mut seq = 1u64;
                let mut interval = tokio::time::interval(Duration::from_millis(600));
                loop {
                    tokio::select! {
                        _ = tokio::signal::ctrl_c() => break,
                        _ = interval.tick() => {
                            if let Ok(Ok(text)) = tokio::task::spawn_blocking(read_os_clipboard).await {
                                if tracker.poll_changed(&text) {
                                    seq += 1;
                                    let len = text.len();
                                    let msg = ControlMsg::ClipboardSync { text, seq };
                                    if let Ok(raw) = serde_json::to_vec(&msg) {
                                        if write_len_prefixed(&mut ctrl_send, &raw).await.is_err() {
                                            break;
                                        }
                                        eprintln!("[剪切板 → 远端] 已推送 {len} 字节");
                                    }
                                }
                            }
                        }
                    }
                }
                rx_task.abort();
                inc.session.close("done");
            }
        },
    }

    Ok(())
}

async fn connect_target(
    node: &Arc<QlinkNode>,
    opts: &ConnectOptions,
    quiet: bool,
    target: &str,
    book: &mut KnownPeersBook,
) -> Result<qlink_net::IncomingSession> {
    let res = node
        .connect_smart(target, opts.clone(), Some(book), |phase| {
            if !quiet {
                match phase {
                    ConnectPhase::TryingLanDirect(a) => {
                        eprintln!("[连接] ① 尝试局域网直连 {a} ...");
                    }
                    ConnectPhase::QueryingRendezvous(r) => {
                        eprintln!("[连接] ② 直连未达，查询自建公网服务器 {r} ...");
                    }
                    ConnectPhase::TryingLanCandidates(list) => {
                        eprintln!(
                            "[连接] ③ 局域网优先竞速探测 ({} 个内网地址) ...",
                            list.len()
                        );
                    }
                    ConnectPhase::PunchingNat(p) => {
                        eprintln!("[连接] ④ 正在双向 NAT 打洞 -> {p} ...");
                    }
                    ConnectPhase::FallbackRelay(r) => {
                        eprintln!("[连接] ⑤ 打洞未通，自动切换公网中继 {r} ...");
                    }
                    ConnectPhase::Handshaking { addr, link, mode } => {
                        eprintln!(
                            "[连接] 正在建立 {} 握手 ({} -> {addr}) ...",
                            mode.label(),
                            link.label()
                        );
                    }
                    ConnectPhase::Connected {
                        device_id,
                        link,
                        mode,
                        rtt_ms,
                    } => {
                        let badge = if mode.is_encrypted() { "🔒" } else { "⚡" };
                        eprintln!(
                            "[已连接] {badge} {} · {} · RTT {}ms · 对端 {}",
                            link.label(),
                            mode.label(),
                            rtt_ms,
                            device_id
                        );
                    }
                }
            }
        })
        .await?;
    if !quiet {
        emit_peer_metadata(&res.session, target);
    }
    Ok(res)
}

fn link_kind_slug(kind: qlink_proto::channel::LinkKind) -> &'static str {
    match kind {
        qlink_proto::channel::LinkKind::LanDirect => "lan_direct",
        qlink_proto::channel::LinkKind::P2pPunch => "p2p_punch",
        qlink_proto::channel::LinkKind::Relay => "relay",
    }
}

fn transport_mode_slug(mode: TransportMode) -> &'static str {
    match mode {
        TransportMode::QuicEncrypted => "quic_encrypted",
        TransportMode::QuicPlaintext => "quic_plaintext",
    }
}

fn classify_ping_error(err: &anyhow::Error) -> (&'static str, Option<&'static str>) {
    let s = format!("{err:#}");
    let lower = s.to_ascii_lowercase();
    if lower.contains("certificate fingerprint mismatch")
        || s.contains("证书指纹")
        || s.contains("安全告警")
        || lower.contains("bad certificate")
        || lower.contains("invalid peer certificate")
        || s.contains("签名")
    {
        ("auth_failed", Some("cert_mismatch"))
    } else if s.contains("准入密码")
        || s.contains("认证失败")
        || lower.contains("bad access secret")
        || lower.contains("authentication rejected")
    {
        ("auth_failed", Some("bad_secret"))
    } else {
        ("offline", None)
    }
}

fn emit_peer_metadata(session: &qlink_net::QlinkSession, target: &str) {
    let m = session.meta();
    let rtt_ms = (session.rtt().as_secs_f64() * 1000.0 * 100.0).round() / 100.0;
    let obj = serde_json::json!({
        "target": target,
        "device_id": m.peer_device_id,
        "hostname": m.peer_name,
        "os": m.peer_os,
        "arch": m.peer_arch,
        "remote_addr": m.remote_addr.to_string(),
        "link_kind": link_kind_slug(m.link_kind),
        "transport_mode": transport_mode_slug(m.transport_mode),
        "rtt_ms": rtt_ms,
        "cert_fingerprint": m.peer_cert_fingerprint,
    });
    eprintln!("[设备元数据] {obj}");
}

fn split_host_port(s: &str) -> Result<(String, u16)> {
    let idx = s
        .rfind(':')
        .ok_or_else(|| anyhow!("远端地址格式应为 host:port，收到: {s}"))?;
    let host = s[..idx].trim_matches(|c| c == '[' || c == ']').to_string();
    let port: u16 = s[idx + 1..].parse()?;
    Ok((host, port))
}

async fn resolve_socket_addr(input: &str) -> Result<SocketAddr> {
    if let Ok(sa) = input.parse::<SocketAddr>() {
        return Ok(sa);
    }
    let mut addrs = lookup_host(input).await?;
    addrs
        .find(|a| a.is_ipv4())
        .ok_or_else(|| anyhow!("无法解析 IPv4 地址: {input}"))
}

struct RawTerminalGuard {
    #[cfg(unix)]
    orig: Option<libc::termios>,
}

impl RawTerminalGuard {
    fn enter() -> Self {
        #[cfg(unix)]
        unsafe {
            if libc::isatty(0) == 1 {
                let mut orig: libc::termios = std::mem::zeroed();
                if libc::tcgetattr(0, &mut orig) == 0 {
                    let mut raw = orig;
                    libc::cfmakeraw(&mut raw);
                    let _ = libc::tcsetattr(0, libc::TCSANOW, &raw);
                    return Self { orig: Some(orig) };
                }
            }
            Self { orig: None }
        }
        #[cfg(not(unix))]
        Self {}
    }
}

impl Drop for RawTerminalGuard {
    fn drop(&mut self) {
        #[cfg(unix)]
        if let Some(ref orig) = self.orig {
            unsafe {
                let _ = libc::tcsetattr(0, libc::TCSANOW, orig);
            }
        }
    }
}

/// Listen for live `POLICY <json>\n` and `THEME <light|dark|system>\n` commands on stdin
/// (e.g. from the Flutter UI) so strategy and Day/Night theme update mid-stream with zero flicker!
fn spawn_stdin_policy_reader(
    policy_tx: tokio::sync::mpsc::UnboundedSender<LivePolicyUpdate>,
    viewer: Option<Arc<LocalViewerServer>>,
) {
    tokio::spawn(async move {
        let mut lines = BufReader::new(tokio::io::stdin()).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            let trimmed = line.trim();
            if let Some(json_part) = trimmed.strip_prefix("POLICY ") {
                if let Ok(upd) = serde_json::from_str::<LivePolicyUpdate>(json_part.trim()) {
                    let _ = policy_tx.send(upd);
                }
            } else if let Some(theme_part) = trimmed.strip_prefix("THEME ") {
                if let Some(ref vw) = viewer {
                    vw.set_theme(theme_part.trim());
                }
            }
        }
    });
}

fn b64_encode(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
    for chunk in input.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((n >> 18) & 0x3F) as usize] as char);
        out.push(TABLE[((n >> 12) & 0x3F) as usize] as char);
        out.push(if chunk.len() > 1 {
            TABLE[((n >> 6) & 0x3F) as usize] as char
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            TABLE[(n & 0x3F) as usize] as char
        } else {
            '='
        });
    }
    out
}

fn b64_decode(input: &str) -> Option<Vec<u8>> {
    fn val(b: u8) -> Option<u32> {
        match b {
            b'A'..=b'Z' => Some((b - b'A') as u32),
            b'a'..=b'z' => Some((b - b'a' + 26) as u32),
            b'0'..=b'9' => Some((b - b'0' + 52) as u32),
            b'+' => Some(62),
            b'/' => Some(63),
            _ => None,
        }
    }
    let clean: Vec<u8> = input
        .bytes()
        .filter(|b| !b.is_ascii_whitespace())
        .collect();
    if clean.len() % 4 != 0 {
        return None;
    }
    let mut out = Vec::with_capacity((clean.len() / 4) * 3);
    for chunk in clean.chunks(4) {
        let v0 = val(chunk[0])?;
        let v1 = val(chunk[1])?;
        let p2 = chunk[2] == b'=';
        let p3 = chunk[3] == b'=';
        let v2 = if p2 { 0 } else { val(chunk[2])? };
        let v3 = if p3 { 0 } else { val(chunk[3])? };
        let n = (v0 << 18) | (v1 << 12) | (v2 << 6) | v3;
        out.push(((n >> 16) & 0xFF) as u8);
        if !p2 {
            out.push(((n >> 8) & 0xFF) as u8);
        }
        if !p3 {
            out.push((n & 0xFF) as u8);
        }
    }
    Some(out)
}
