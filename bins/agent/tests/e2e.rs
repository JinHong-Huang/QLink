use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::Arc;
use std::time::Duration;

use qlink_desktop::{
    CaptureSourceSpec, EncodedFrameKind, InputEvent, LivePolicyUpdate, LiveTelemetry,
    LocalViewerServer, PresentConfig, PresentTarget, open_input_channel, pack_qh26_frame,
    run_presentation, run_remote_desktop_host, send_reliable_input,
};
use qlink_file::{handle_file_channel, hash_whole_file, pull_file, push_file};
use qlink_net::{
    AccessSecretManager, ConnectOptions, ConnectPhase, IncomingSession, KnownPeersBook,
    MediaGopSender, NodeIdentity, QlinkNode, RendezvousServer, discover_lan, read_len_prefixed,
    write_len_prefixed,
};
use qlink_proto::channel::{
    ChannelKind, DatagramKind, LinkKind, Permissions, STREAM_DESKTOP, TransportMode,
};
use qlink_proto::framepkt::FrameReassembler;
use qlink_proto::signaling::{ControlMsg, PinRotationPolicy, PresentDisplayMode};
use qlink_terminal::{
    handle_terminal_channel, handle_tunnel_channel, open_tcp_tunnel, run_remote_command,
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

const TEST_SECRET_1: &str = "QLinkTestSecret2026!";
const TEST_SECRET_WRONG: &str = "WrongTestSecret9999!";

fn test_secret_mgr(id: &NodeIdentity, secret: &str) -> Arc<AccessSecretManager> {
    AccessSecretManager::in_memory(
        id.cert_fingerprint.clone(),
        PinRotationPolicy::Permanent,
        Some(secret.to_string()),
    )
    .unwrap()
}

fn test_opts(id: &NodeIdentity, secret: &str, mode: TransportMode) -> ConnectOptions {
    ConnectOptions {
        cert_fingerprint: id.cert_fingerprint.clone(),
        access_secret: secret.to_string(),
        mode,
        ..Default::default()
    }
}

fn spawn_test_agent_handler(mut incoming: tokio::sync::mpsc::Receiver<IncomingSession>) {
    tokio::spawn(async move {
        while let Some(inc) = incoming.recv().await {
            let sess = inc.session;
            let _ctrl_s = inc.control_send;
            let _ctrl_r = inc.control_recv;

            // Datagram echo + frame reassembly
            let ds = sess.clone();
            tokio::spawn(async move {
                let mut reasm = FrameReassembler::new(8, Duration::from_secs(2));
                while let Ok((kind, payload)) = ds.recv_datagram_typed().await {
                    match kind {
                        DatagramKind::Ping => {
                            let _ = ds.send_datagram_typed(DatagramKind::Pong, &payload);
                        }
                        DatagramKind::MediaChunk => {
                            if let Some(f) = reasm.push(&payload) {
                                // Ack completed frame length via Pong datagram: `[0xEE, frame_id(4), len(4)]`
                                let mut ack = Vec::with_capacity(9);
                                ack.push(0xEE);
                                ack.extend_from_slice(&f.frame_id.to_be_bytes());
                                ack.extend_from_slice(&(f.payload.len() as u32).to_be_bytes());
                                let _ = ds.send_datagram_typed(DatagramKind::Pong, &ack);
                            }
                        }
                        _ => {}
                    }
                }
            });

            // Stream dispatcher
            tokio::spawn(async move {
                while let Ok((kind, send, recv)) = sess.accept_channel().await {
                    let s2 = sess.clone();
                    tokio::spawn(async move {
                        match kind {
                            ChannelKind::File => {
                                let _ = handle_file_channel(&s2, send, recv, None).await;
                            }
                            ChannelKind::Terminal => {
                                let _ = handle_terminal_channel(send, recv).await;
                            }
                            ChannelKind::Tunnel => {
                                let _ = handle_tunnel_channel(send, recv).await;
                            }
                            ChannelKind::InputReliable => {
                                let _ = qlink_desktop::handle_input_channel(send, recv, |_| {}).await;
                            }
                            _ => {}
                        }
                    });
                }
            });
        }
    });
}

#[tokio::test]
async fn e2e_encrypted_and_plaintext_quic_simultaneous_on_single_port() {
    let agent_id = Arc::new(NodeIdentity::generate(Some("agent-dual".into()), Some("LabPC".into())).unwrap());
    let agent = QlinkNode::bind("127.0.0.1:0".parse().unwrap(), agent_id.clone(), true, true)
        .await
        .unwrap();
    let agent_addr = agent.local_addr();
    let incoming =
        agent.start_accept_loop(test_secret_mgr(&agent_id, TEST_SECRET_1), Permissions::default());
    spawn_test_agent_handler(incoming);

    let client_id = Arc::new(NodeIdentity::generate(Some("client-1".into()), Some("Mac".into())).unwrap());
    let client = QlinkNode::bind("127.0.0.1:0".parse().unwrap(), client_id, false, true)
        .await
        .unwrap();

    // 1. Wrong password must be rejected!
    let bad_opts = test_opts(&agent_id, TEST_SECRET_WRONG, TransportMode::QuicEncrypted);
    let bad = client
        .connect_smart(&agent_addr.to_string(), bad_opts, None, |_| {})
        .await;
    assert!(bad.is_err(), "wrong password must fail auth");

    // 2. Encrypted QUIC (TLS 1.3 mTLS + RFC 9221 Datagrams)
    let enc_opts = test_opts(&agent_id, TEST_SECRET_1, TransportMode::QuicEncrypted);
    let enc = client
        .connect_smart(&agent_addr.to_string(), enc_opts, None, |_| {})
        .await
        .expect("encrypted QUIC connect should succeed");
    assert_eq!(enc.session.meta().transport_mode, TransportMode::QuicEncrypted);
    assert_eq!(enc.session.meta().link_kind, LinkKind::LanDirect);
    assert_eq!(enc.session.meta().peer_cert_fingerprint, agent_id.cert_fingerprint);

    // 3. Plaintext QUIC (Zero Encryption `PlaintextCrypto` + Ed25519 challenge-response) on the EXACT SAME AGENT PORT!
    let plain_opts = test_opts(&agent_id, TEST_SECRET_1, TransportMode::QuicPlaintext);
    let plain = client
        .connect_smart(&agent_addr.to_string(), plain_opts, None, |_| {})
        .await
        .expect("plaintext QUIC connect should succeed on same UDP port");
    assert_eq!(plain.session.meta().transport_mode, TransportMode::QuicPlaintext);
    assert_eq!(plain.session.meta().link_kind, LinkKind::LanDirect);

    // 4. Test RFC 9221 Datagram Ping/Pong AND 40KB XOR-FEC frame on BOTH sessions simultaneously!
    for (label, sess) in [("encrypted", &enc.session), ("plaintext", &plain.session)] {
        sess.send_datagram_typed(DatagramKind::Ping, b"hello-9221")
            .unwrap();
        let (kind, payload) = tokio::time::timeout(Duration::from_secs(2), sess.recv_datagram_typed())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(kind, DatagramKind::Pong, "{label}: expected Pong");
        assert_eq!(payload.as_ref(), b"hello-9221");

        let frame_data: Vec<u8> = (0..40_000).map(|i| (i % 251) as u8).collect();
        let sent_pkts = sess
            .send_media_frame_datagrams(77, STREAM_DESKTOP, "client-1", &frame_data, 4)
            .unwrap();
        assert!(sent_pkts > 30, "{label}: should split 40KB frame into >30 datagrams");

        let (ack_kind, ack_payload) =
            tokio::time::timeout(Duration::from_secs(3), sess.recv_datagram_typed())
                .await
                .unwrap()
                .unwrap();
        assert_eq!(ack_kind, DatagramKind::Pong);
        assert_eq!(ack_payload[0], 0xEE);
        let got_fid = u32::from_be_bytes([ack_payload[1], ack_payload[2], ack_payload[3], ack_payload[4]]);
        let got_len = u32::from_be_bytes([ack_payload[5], ack_payload[6], ack_payload[7], ack_payload[8]]);
        assert_eq!(got_fid, 77);
        assert_eq!(got_len as usize, frame_data.len());
    }

    // 5. Verify P0 reliable input stream works cleanly.
    let (mut in_s, _in_r) = open_input_channel(&enc.session).await.unwrap();
    send_reliable_input(&mut in_s, &InputEvent::Key { scancode: 30, pressed: true })
        .await
        .unwrap();
    send_reliable_input(&mut in_s, &InputEvent::Key { scancode: 30, pressed: false })
        .await
        .unwrap();
    let _ = in_s.finish();

    enc.session.close("done");
    plain.session.close("done");
}

#[tokio::test]
async fn e2e_rendezvous_stun_hole_punch_and_ip_first_fallback() {
    let rv = RendezvousServer::bind("127.0.0.1:0".parse().unwrap(), "my-secret-key".into(), true)
        .await
        .unwrap();
    let rv_addr = rv.local_addr();
    tokio::spawn(rv.clone().run());

    let agent_id = Arc::new(NodeIdentity::generate(Some("100-200-300".into()), Some("OfficePC".into())).unwrap());
    let agent = QlinkNode::bind("127.0.0.1:0".parse().unwrap(), agent_id.clone(), true, true)
        .await
        .unwrap();
    let incoming =
        agent.start_accept_loop(test_secret_mgr(&agent_id, TEST_SECRET_1), Permissions::default());
    spawn_test_agent_handler(incoming);

    // 1. Verify RFC 5389 STUN works on the shared UDP socket.
    let mapped = agent
        .stun_probe(rv_addr, Duration::from_secs(2))
        .await
        .expect("STUN probe should succeed");
    assert_eq!(mapped, agent.local_addr());

    // 2. Register agent with self-hosted Rendezvous server.
    let obs = agent
        .register_with_rendezvous(rv_addr, "my-secret-key".into())
        .await
        .expect("register should succeed");
    assert_eq!(obs, Some(agent.local_addr()));

    let client_id = Arc::new(NodeIdentity::generate(Some("999-888-777".into()), Some("Laptop".into())).unwrap());
    let client = QlinkNode::bind("127.0.0.1:0".parse().unwrap(), client_id, false, true)
        .await
        .unwrap();

    // 3. Connect by DeviceID via Rendezvous (both Encrypted & Plaintext!).
    for mode in [TransportMode::QuicEncrypted, TransportMode::QuicPlaintext] {
        let mut phases = Vec::new();
        let opts = ConnectOptions {
            cert_fingerprint: agent_id.cert_fingerprint.clone(),
            access_secret: TEST_SECRET_1.into(),
            mode,
            rendezvous: Some(rv_addr),
            server_key: "my-secret-key".into(),
            ..Default::default()
        };
        let inc = client
            .connect_smart("100-200-300", opts, None, |p| phases.push(p))
            .await
            .expect("DeviceID P2P connect should succeed");
        assert_eq!(inc.session.meta().peer_device_id, "100-200-300");
        assert_eq!(inc.session.meta().transport_mode, mode);
        assert!(
            phases.iter().any(|p| matches!(p, ConnectPhase::QueryingRendezvous(_))),
            "should query Rendezvous"
        );
        inc.session.close("done");
    }

    // 4. Test IP-first direct fail -> automatic fallback to Rendezvous using KnownPeersBook!
    let mut book = KnownPeersBook::default();
    let unreachable_lan: SocketAddr = "192.0.2.99:21116".parse().unwrap();
    book.upsert(
        "100-200-300".into(),
        "OfficePC".into(),
        agent_id.cert_fingerprint.clone(),
        Some(unreachable_lan),
    );

    let mut phases = Vec::new();
    let opts = ConnectOptions {
        cert_fingerprint: agent_id.cert_fingerprint.clone(),
        access_secret: TEST_SECRET_1.into(),
        mode: TransportMode::QuicEncrypted,
        rendezvous: Some(rv_addr),
        server_key: "my-secret-key".into(),
        lan_timeout: Duration::from_millis(200),
        ..Default::default()
    };
    let inc = client
        .connect_smart(&unreachable_lan.to_string(), opts, Some(&mut book), |p| {
            phases.push(p)
        })
        .await
        .expect("IP-first failing should fall back to Rendezvous P2P via KnownPeersBook");
    assert!(matches!(phases[0], ConnectPhase::TryingLanDirect(a) if a == unreachable_lan));
    assert!(phases.iter().any(|p| matches!(p, ConnectPhase::QueryingRendezvous(_))));
    assert_eq!(inc.session.meta().peer_device_id, "100-200-300");
    inc.session.close("done");
}

#[tokio::test]
async fn e2e_blind_udp_relay_preserves_quic_tls_e2ee() {
    let rv = RendezvousServer::bind("127.0.0.1:0".parse().unwrap(), String::new(), true)
        .await
        .unwrap();
    let rv_addr = rv.local_addr();
    tokio::spawn(rv.clone().run());

    let agent_id = Arc::new(NodeIdentity::generate(Some("relay-target".into()), Some("BehindSymNAT".into())).unwrap());
    let agent = QlinkNode::bind("127.0.0.1:0".parse().unwrap(), agent_id.clone(), true, true)
        .await
        .unwrap();
    let incoming =
        agent.start_accept_loop(test_secret_mgr(&agent_id, TEST_SECRET_1), Permissions::default());
    spawn_test_agent_handler(incoming);

    // Manually register agent with an unreachable LAN address and then test relay directly by
    // binding on Rendezvous and using a 0ms punch timeout? Even better: test full relay route!
    agent
        .register_with_rendezvous(rv_addr, String::new())
        .await
        .unwrap();

    // Exercise the REAL Blind UDP Relay fallback path (`[0x13][token][encrypted QUIC]`)!
    let client_id = Arc::new(NodeIdentity::generate(Some("relay-client".into()), Some("Client".into())).unwrap());
    let client = QlinkNode::bind("127.0.0.1:0".parse().unwrap(), client_id, false, true)
        .await
        .unwrap();

    let mut phases = Vec::new();
    let opts = ConnectOptions {
        cert_fingerprint: agent_id.cert_fingerprint.clone(),
        access_secret: TEST_SECRET_1.into(),
        mode: TransportMode::QuicEncrypted,
        rendezvous: Some(rv_addr),
        allow_relay: true,
        force_relay: true,
        ..Default::default()
    };
    let inc = client
        .connect_smart("relay-target", opts, None, |p| phases.push(p))
        .await
        .expect("blind UDP relay QUIC-TLS should succeed");
    assert_eq!(inc.session.meta().peer_device_id, "relay-target");
    assert_eq!(inc.session.meta().link_kind, LinkKind::Relay);
    assert_eq!(inc.session.meta().transport_mode, TransportMode::QuicEncrypted);
    assert!(phases.iter().any(|p| matches!(p, ConnectPhase::FallbackRelay(_))));

    // Verify RFC 9221 Datagram Ping/Pong works end-to-end THROUGH the blind UDP relay!
    inc.session
        .send_datagram_typed(DatagramKind::Ping, b"via-relay")
        .unwrap();
    let (kind, payload) =
        tokio::time::timeout(Duration::from_secs(2), inc.session.recv_datagram_typed())
            .await
            .unwrap()
            .unwrap();
    assert_eq!(kind, DatagramKind::Pong);
    assert_eq!(payload.as_ref(), b"via-relay");
    inc.session.close("done");
}

#[tokio::test]
async fn e2e_blake3_resumable_file_transfer_pty_and_tcp_tunnel() {
    let agent_id = Arc::new(NodeIdentity::generate(Some("svc-agent".into()), Some("Server".into())).unwrap());
    let agent = QlinkNode::bind("127.0.0.1:0".parse().unwrap(), agent_id.clone(), true, true)
        .await
        .unwrap();
    let agent_addr = agent.local_addr();
    let incoming =
        agent.start_accept_loop(test_secret_mgr(&agent_id, TEST_SECRET_1), Permissions::default());
    spawn_test_agent_handler(incoming);

    let client_id = Arc::new(NodeIdentity::generate(Some("svc-client".into()), Some("Client".into())).unwrap());
    let client = QlinkNode::bind("127.0.0.1:0".parse().unwrap(), client_id, false, true)
        .await
        .unwrap();

    let opts = test_opts(&agent_id, TEST_SECRET_1, TransportMode::QuicEncrypted);
    let inc = client
        .connect_smart(&agent_addr.to_string(), opts, None, |_| {})
        .await
        .unwrap();
    let sess = inc.session;

    // 1. BLAKE3 chunked file push + Zstd compression + 100% breakpoint resume skip + pull!
    let tmp = std::env::temp_dir().join(format!("qlink-e2e-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&tmp);
    std::fs::create_dir_all(&tmp).unwrap();

    let src_file = tmp.join("sample.txt");
    let dst_file = tmp.join("pushed.txt");
    let pulled_file = tmp.join("pulled.txt");

    // 2.3 MiB repetitive text -> tests 3 chunks (1MB + 1MB + 0.3MB) AND Zstd compression!
    let mut content = Vec::with_capacity(2_350_000);
    for i in 0..50_000u32 {
        content.extend_from_slice(format!("QLink BLAKE3 resumable line #{i:06}\n").as_bytes());
    }
    std::fs::write(&src_file, &content).unwrap();

    let push1 = push_file(&sess, &src_file, dst_file.to_str().unwrap())
        .await
        .expect("initial zero-prescan QUIC push should succeed");
    assert_eq!(push1.resumed_bytes, 0);
    assert_eq!(push1.bytes_transferred, content.len() as u64);
    assert!(
        push1.wire_bytes < push1.total_size / 2,
        "Zstd should compress text file heavily: wire={} vs total={}",
        push1.wire_bytes,
        push1.total_size
    );

    // Push identical file again -> instant on-demand skip (0 bytes transferred)!
    let push2 = push_file(&sess, &src_file, dst_file.to_str().unwrap())
        .await
        .expect("identical push should skip instantly");
    assert_eq!(push2.resumed_bytes, push2.total_size);
    assert_eq!(push2.bytes_transferred, 0);

    // Mid-file breakpoint resume: seed `.qlink.part` with first 512 KiB, verify only tail streams!
    let resumed_target = tmp.join("resumed.txt");
    let part_path = tmp.join("resumed.txt.qlink.part");
    std::fs::write(&part_path, &content[..512 * 1024]).unwrap();
    let push3 = push_file(&sess, &src_file, resumed_target.to_str().unwrap())
        .await
        .expect("mid-file offset resume over QUIC should succeed");
    assert_eq!(push3.resumed_bytes, 512 * 1024);
    assert_eq!(push3.bytes_transferred, (content.len() - 512 * 1024) as u64);
    assert_eq!(std::fs::read(&resumed_target).unwrap(), content);

    // Pull file back & verify exact integrity!
    let pull1 = pull_file(&sess, dst_file.to_str().unwrap(), &pulled_file)
        .await
        .expect("zero-prescan QUIC pull should succeed");
    let (_, orig_hash) = hash_whole_file(&src_file).unwrap();
    let (_, pulled_hash) = hash_whole_file(&pulled_file).unwrap();
    assert_eq!(orig_hash, pulled_hash);
    assert_eq!(pull1.file_blake3, orig_hash);

    // 2. Interactive PTY remote command execution (no sshd needed!)
    let (code, output) = run_remote_command(&sess, "echo QLINK_PTY_VERIFIED_2026")
        .await
        .expect("remote PTY exec should succeed");
    assert_eq!(code, 0);
    let out_str = String::from_utf8_lossy(&output);
    assert!(
        out_str.contains("QLINK_PTY_VERIFIED_2026"),
        "unexpected PTY output: {out_str:?}"
    );

    // 3. Generic TCP Port Forwarding / SSH ProxyCommand Tunnel over QUIC BiStream!
    let echo_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let echo_port = echo_listener.local_addr().unwrap().port();
    tokio::spawn(async move {
        if let Ok((mut sock, _)) = echo_listener.accept().await {
            let mut buf = [0u8; 256];
            if let Ok(n) = sock.read(&mut buf).await {
                let _ = sock.write_all(&buf[..n]).await;
            }
        }
    });

    let (mut ts, mut tr) = open_tcp_tunnel(&sess, "127.0.0.1", echo_port)
        .await
        .expect("open TCP tunnel over QUIC should succeed");
    ts.write_all(b"SSH-2.0-QLINK-TUNNEL-TEST").await.unwrap();
    let mut echoed = vec![0u8; 25];
    tr.read_exact(&mut echoed).await.unwrap();
    assert_eq!(&echoed, b"SSH-2.0-QLINK-TUNNEL-TEST");
    let _ = ts.finish();

    sess.close("done");
    let _ = std::fs::remove_dir_all(&tmp);
}

#[test]
fn ip_v4_private_classification_sanity() {
    let lan = IpAddr::V4(Ipv4Addr::new(192, 168, 1, 20));
    assert!(matches!(lan, IpAddr::V4(v) if v.is_private()));
}

#[tokio::test]
async fn e2e_multi_target_presentation_windowed_and_fullscreen_multi_source() {
    // Spawn 2 student agents (with headless LocalViewerServer) and present 2 stitched sources to both!
    let mut student_addrs = Vec::new();
    let mut student_ids = Vec::new();
    let mut viewers = Vec::new();

    for idx in 0..2 {
        let id = Arc::new(
            NodeIdentity::generate(Some(format!("stu-{idx}")), Some(format!("Student-{idx}")))
                .unwrap(),
        );
        let agent = QlinkNode::bind("127.0.0.1:0".parse().unwrap(), id.clone(), true, true)
            .await
            .unwrap();
        let addr = agent.local_addr();
        let viewer = LocalViewerServer::start(0, false).await.unwrap();
        let mut incoming =
            agent.start_accept_loop(test_secret_mgr(&id, TEST_SECRET_1), Permissions::default());

        let vw_c = viewer.clone();
        tokio::spawn(async move {
            while let Some(inc) = incoming.recv().await {
                let sess = inc.session;
                let mut ctrl_recv = inc.control_recv;
                let _ctrl_send = inc.control_send;

                let v1 = vw_c.clone();
                tokio::spawn(async move {
                    while let Ok(raw) = read_len_prefixed(&mut ctrl_recv, 64 * 1024).await {
                        if let Ok(msg) = serde_json::from_slice::<ControlMsg>(&raw) {
                            match msg {
                                ControlMsg::PresentStart {
                                    session_id,
                                    presenter_name,
                                    display_mode,
                                    ..
                                } => {
                                    v1.start_presentation(
                                        session_id,
                                        presenter_name,
                                        display_mode,
                                        "QUIC-TLS".into(),
                                    );
                                }
                                ControlMsg::PresentStop { session_id } => {
                                    v1.stop_presentation(Some(&session_id));
                                }
                                _ => {}
                            }
                        }
                    }
                });

                let v2 = vw_c.clone();
                let s_dgram = sess.clone();
                tokio::spawn(async move {
                    let mut reasm = FrameReassembler::new(8, Duration::from_secs(2));
                    while let Ok((kind, payload)) = s_dgram.recv_datagram_typed().await {
                        if kind == DatagramKind::MediaChunk {
                            if let Some(f) = reasm.push(&payload) {
                                v2.push_jpeg_frame(f.payload, Some("QUIC-TLS"), None);
                            }
                        }
                    }
                });

                let v3 = vw_c.clone();
                tokio::spawn(async move {
                    while let Ok((_fid, _tag, jpeg)) = sess.accept_media_frame_unistream().await {
                        v3.push_jpeg_frame(jpeg, Some("QUIC-TLS · HD"), None);
                    }
                });
            }
        });

        student_addrs.push(addr);
        student_ids.push(id);
        viewers.push(viewer);
    }

    let teacher_id =
        Arc::new(NodeIdentity::generate(Some("teacher-1".into()), Some("Teacher".into())).unwrap());
    let teacher = QlinkNode::bind("127.0.0.1:0".parse().unwrap(), teacher_id, false, true)
        .await
        .unwrap();

    for mode in [PresentDisplayMode::Windowed, PresentDisplayMode::FullscreenLocked] {
        let mut targets = Vec::new();
        for (addr, sid) in student_addrs.iter().zip(student_ids.iter()) {
            let inc = teacher
                .connect_smart(
                    &addr.to_string(),
                    test_opts(sid, TEST_SECRET_1, TransportMode::QuicEncrypted),
                    None,
                    |_| {},
                )
                .await
                .unwrap();
            targets.push(PresentTarget {
                session: inc.session,
                control_send: inc.control_send,
            });
        }

        let (_stop_tx, stop_rx) = tokio::sync::watch::channel(false);
        // Exercise BOTH explicit manual mode (Windowed) AND Auto ABR mode (FullscreenLocked)!
        let cfg = if mode == PresentDisplayMode::Windowed {
            PresentConfig {
                presenter_name: "张老师".into(),
                display_mode: mode,
                // Multi-source stitched side-by-side!
                sources: vec![CaptureSourceSpec::Synthetic, CaptureSourceSpec::Synthetic],
                fps: 20,
                quality: 65,
                max_width: 960,
                fec_group_size: 4,
                use_multicast: false,
                max_frames: Some(4),
                ..Default::default()
            }
        } else {
            PresentConfig {
                presenter_name: "张老师".into(),
                display_mode: mode,
                sources: vec![CaptureSourceSpec::Synthetic, CaptureSourceSpec::Synthetic],
                // Auto ABR defaults: fps=0, quality=0, max_width=-1!
                fps: 0,
                quality: 0,
                max_width: -1,
                fec_group_size: 4,
                use_multicast: false,
                max_frames: Some(4),
                ..Default::default()
            }
        };

        let summary = run_presentation(targets, cfg, None, stop_rx)
            .await
            .expect("multi-target presentation should complete");
        assert_eq!(summary.targets_count, 2);
        assert_eq!(summary.frames_sent, 4);
        assert!(summary.datagrams_sent >= 4);

        // Give student control & datagram loops a brief beat to process final frame + PresentStop.
        tokio::time::sleep(Duration::from_millis(120)).await;
        for vw in &viewers {
            let st = vw.status();
            assert_eq!(st.display_mode, mode);
            assert_eq!(st.presenter_name, "张老师");
            assert!(st.frames_received >= 2, "student viewer should have received JPEG frames");
            assert!(!st.active, "PresentStop should deactivate student viewer");
        }
    }
}

#[tokio::test]
async fn e2e_bidirectional_clipboard_sync_over_quic() {
    let agent_id = Arc::new(NodeIdentity::generate(Some("clip-agent".into()), Some("ClipHost".into())).unwrap());
    let agent = QlinkNode::bind("127.0.0.1:0".parse().unwrap(), agent_id.clone(), true, true)
        .await
        .unwrap();
    let addr = agent.local_addr();
    let mut incoming =
        agent.start_accept_loop(test_secret_mgr(&agent_id, TEST_SECRET_1), Permissions::default());

    // Virtual agent clipboard state (avoids touching developer's real macOS clipboard during tests).
    let remote_clip = Arc::new(parking_lot::Mutex::new(String::from("initial-remote-clip")));
    let rc_srv = remote_clip.clone();
    tokio::spawn(async move {
        if let Some(mut inc) = incoming.recv().await {
            while let Ok(raw) = read_len_prefixed(&mut inc.control_recv, 1024 * 1024).await {
                if let Ok(msg) = serde_json::from_slice::<ControlMsg>(&raw) {
                    match msg {
                        ControlMsg::ClipboardGet => {
                            let cur = rc_srv.lock().clone();
                            let out = serde_json::to_vec(&ControlMsg::ClipboardSync {
                                text: cur,
                                seq: 1,
                            })
                            .unwrap();
                            let _ = write_len_prefixed(&mut inc.control_send, &out).await;
                        }
                        ControlMsg::ClipboardSync { text, seq } => {
                            *rc_srv.lock() = text;
                            let ack = serde_json::to_vec(&ControlMsg::ClipboardAck {
                                ok: true,
                                seq,
                                error: None,
                            })
                            .unwrap();
                            let _ = write_len_prefixed(&mut inc.control_send, &ack).await;
                        }
                        _ => {}
                    }
                }
            }
        }
    });

    let client_id = Arc::new(NodeIdentity::generate(Some("clip-client".into()), Some("Mac".into())).unwrap());
    let client = QlinkNode::bind("127.0.0.1:0".parse().unwrap(), client_id, false, true)
        .await
        .unwrap();

    let mut inc = client
        .connect_smart(
            &addr.to_string(),
            test_opts(&agent_id, TEST_SECRET_1, TransportMode::QuicEncrypted),
            None,
            |_| {},
        )
        .await
        .unwrap();

    // Direction 1: Agent -> Client (pull remote clipboard)
    write_len_prefixed(
        &mut inc.control_send,
        &serde_json::to_vec(&ControlMsg::ClipboardGet).unwrap(),
    )
    .await
    .unwrap();
    let got_raw = read_len_prefixed(&mut inc.control_recv, 64 * 1024).await.unwrap();
    match serde_json::from_slice::<ControlMsg>(&got_raw).unwrap() {
        ControlMsg::ClipboardSync { text, .. } => assert_eq!(text, "initial-remote-clip"),
        other => panic!("unexpected response: {other:?}"),
    }

    // Direction 2: Client -> Agent (push to remote clipboard)
    write_len_prefixed(
        &mut inc.control_send,
        &serde_json::to_vec(&ControlMsg::ClipboardSync {
            text: "双向剪切板测试_QLink_2026".into(),
            seq: 2,
        })
        .unwrap(),
    )
    .await
    .unwrap();
    let ack_raw = read_len_prefixed(&mut inc.control_recv, 64 * 1024).await.unwrap();
    match serde_json::from_slice::<ControlMsg>(&ack_raw).unwrap() {
        ControlMsg::ClipboardAck { ok: true, seq: 2, .. } => {}
        other => panic!("unexpected ack: {other:?}"),
    }
    assert_eq!(*remote_clip.lock(), "双向剪切板测试_QLink_2026");

    inc.session.close("done");
}

#[tokio::test]
async fn e2e_remote_control_live_telemetry_and_http_policy_tuning() {
    let agent_id = Arc::new(
        NodeIdentity::generate(Some("rc-host".into()), Some("RemotePC".into())).unwrap(),
    );
    let agent = QlinkNode::bind("127.0.0.1:0".parse().unwrap(), agent_id.clone(), true, true)
        .await
        .unwrap();
    let addr = agent.local_addr();
    let mut incoming =
        agent.start_accept_loop(test_secret_mgr(&agent_id, TEST_SECRET_1), Permissions::default());

    // Host side: accept RemoteDesktopStart + PresentPolicyUpdate and stream frames + telemetry back.
    tokio::spawn(async move {
        if let Some(inc) = incoming.recv().await {
            let sess = inc.session;
            let ctrl_send = Arc::new(tokio::sync::Mutex::new(inc.control_send));
            let mut ctrl_recv = inc.control_recv;
            let mut stop_tx: Option<tokio::sync::watch::Sender<bool>> = None;
            let mut pol_tx: Option<tokio::sync::mpsc::UnboundedSender<LivePolicyUpdate>> = None;

            while let Ok(raw) = read_len_prefixed(&mut ctrl_recv, 64 * 1024).await {
                if let Ok(msg) = serde_json::from_slice::<ControlMsg>(&raw) {
                    match msg {
                        ControlMsg::RemoteDesktopStart {
                            session_id,
                            fps,
                            quality,
                            max_width,
                            ..
                        } => {
                            let (stx, srx) = tokio::sync::watch::channel(false);
                            let (ptx, prx) = tokio::sync::mpsc::unbounded_channel();
                            stop_tx = Some(stx);
                            pol_tx = Some(ptx);
                            let sc = sess.clone();
                            let csc = ctrl_send.clone();
                            tokio::spawn(async move {
                                let _ = run_remote_desktop_host(
                                    sc,
                                    csc,
                                    session_id,
                                    CaptureSourceSpec::Synthetic,
                                    fps,
                                    quality,
                                    max_width,
                                    prx,
                                    srx,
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
                            if let Some(ref tx) = pol_tx {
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
                        ControlMsg::RemoteDesktopStop { .. } => {
                            if let Some(stx) = stop_tx.take() {
                                let _ = stx.send(true);
                            }
                            break;
                        }
                        _ => {}
                    }
                }
            }
            if let Some(stx) = stop_tx.take() {
                let _ = stx.send(true);
            }
        }
    });

    // Controller side: connect, launch headless LocalViewerServer, wire POST /policy -> QUIC!
    let client_id = Arc::new(
        NodeIdentity::generate(Some("rc-ctrl".into()), Some("Controller".into())).unwrap(),
    );
    let client = QlinkNode::bind("127.0.0.1:0".parse().unwrap(), client_id, false, true)
        .await
        .unwrap();
    let inc = client
        .connect_smart(
            &addr.to_string(),
            test_opts(&agent_id, TEST_SECRET_1, TransportMode::QuicEncrypted),
            None,
            |_| {},
        )
        .await
        .unwrap();

    let viewer = LocalViewerServer::start(0, false).await.unwrap();
    let (policy_tx, mut policy_rx) = tokio::sync::mpsc::unbounded_channel::<LivePolicyUpdate>();
    viewer.set_policy_handler(Some(policy_tx));
    viewer.start_remote_control("rc-sess-1".into(), "RemotePC".into(), "🔒 QUIC-TLS".into());

    let ctrl_send = Arc::new(tokio::sync::Mutex::new(inc.control_send));
    let mut ctrl_recv = inc.control_recv;

    // Receive frames (both datagram & unistream) into viewer.
    let s_dg = inc.session.clone();
    let v_dg = viewer.clone();
    let dg_task = tokio::spawn(async move {
        let mut reasm = FrameReassembler::new(8, Duration::from_secs(2));
        while let Ok((kind, payload)) = s_dg.recv_datagram_typed().await {
            if kind == DatagramKind::MediaChunk {
                if let Some(f) = reasm.push(&payload) {
                    v_dg.push_jpeg_frame(f.payload, None, None);
                }
            }
        }
    });
    let s_uni = inc.session.clone();
    let v_uni = viewer.clone();
    let uni_task = tokio::spawn(async move {
        let _ = s_uni
            .run_media_unistream_loop(move |_fid, _tag, payload| {
                v_uni.push_media_frame(payload, None, None);
            })
            .await;
    });

    // Receive PresentStats telemetry -> update viewer HUD status.
    let v_st = viewer.clone();
    let stats_task = tokio::spawn(async move {
        while let Ok(raw) = read_len_prefixed(&mut ctrl_recv, 64 * 1024).await {
            if let Ok(ControlMsg::PresentStats {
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
            }) = serde_json::from_slice::<ControlMsg>(&raw)
            {
                v_st.update_telemetry(&LiveTelemetry {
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
                });
            }
        }
    });

    // Forward Viewer POST /policy -> QUIC PresentPolicyUpdate.
    let cs_pol = ctrl_send.clone();
    let pol_task = tokio::spawn(async move {
        while let Some(upd) = policy_rx.recv().await {
            let msg = ControlMsg::PresentPolicyUpdate {
                session_id: "rc-sess-1".into(),
                fps: upd.fps,
                max_width: upd.max_width,
                quality: upd.quality,
                preset: upd.preset,
                codec: upd.codec,
            };
            let mut g = cs_pol.lock().await;
            let _ = write_len_prefixed(&mut g, &serde_json::to_vec(&msg).unwrap()).await;
        }
    });

    // Start remote desktop in Auto ABR mode (fps=0, quality=0, max_width=-1).
    {
        let start = ControlMsg::RemoteDesktopStart {
            session_id: "rc-sess-1".into(),
            source: "synthetic".into(),
            fps: 0,
            quality: 0,
            max_width: -1,
        };
        let mut g = ctrl_send.lock().await;
        write_len_prefixed(&mut g, &serde_json::to_vec(&start).unwrap())
            .await
            .unwrap();
    }

    // Wait for frames + initial Auto telemetry to arrive!
    let mut initial_ok = false;
    for _ in 0..40 {
        let st = viewer.status();
        if st.frames_received >= 1 && st.quality > 0 && st.auto_fps && st.auto_clarity {
            initial_ok = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(initial_ok, "viewer should receive live frames & initial Auto ABR telemetry");

    // Now send a REAL HTTP POST /policy directly to the viewer window server to switch live to 120fps / 1920p / Q84!
    let port: u16 = viewer
        .url()
        .trim_start_matches("http://127.0.0.1:")
        .trim_end_matches('/')
        .parse()
        .unwrap();
    let body = r#"{"preset":"high_fps"}"#;
    let req = format!(
        "POST /policy HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
        body.len(),
        body
    );
    let mut http = tokio::net::TcpStream::connect(("127.0.0.1", port))
        .await
        .unwrap();
    http.write_all(req.as_bytes()).await.unwrap();
    let mut resp = String::new();
    http.read_to_string(&mut resp).await.unwrap();
    assert!(resp.contains("200 OK") && resp.contains(r#""ok":true"#), "POST /policy response: {resp}");

    // Verify remote host applied it live and pushed updated telemetry back to the viewer HUD!
    let mut switched = false;
    for _ in 0..40 {
        let st = viewer.status();
        if st.target_fps == 120 && st.quality == 84 && st.policy_width == 1920 && !st.auto_fps {
            switched = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(
        switched,
        "live POST /policy should update remote host strategy & telemetry, got {:?}",
        viewer.status()
    );

    // Clean stop!
    {
        let stop = ControlMsg::RemoteDesktopStop {
            session_id: "rc-sess-1".into(),
        };
        let mut g = ctrl_send.lock().await;
        let _ = write_len_prefixed(&mut g, &serde_json::to_vec(&stop).unwrap()).await;
    }
    dg_task.abort();
    uni_task.abort();
    stats_task.abort();
    pol_task.abort();
    inc.session.close("done");
}

#[tokio::test]
async fn e2e_h264_moq_gop_stream_and_viewer_binary_endpoint() {
    let srv_id =
        Arc::new(NodeIdentity::generate(Some("h264-host".into()), Some("H264Host".into())).unwrap());
    let server = QlinkNode::bind("127.0.0.1:0".parse().unwrap(), srv_id.clone(), true, true)
        .await
        .unwrap();
    let addr = server.local_addr();
    let mut incoming =
        server.start_accept_loop(test_secret_mgr(&srv_id, TEST_SECRET_1), Permissions::default());

    let key1_annexb: Vec<u8> = vec![
        0x00, 0x00, 0x00, 0x01, 0x67, 0x64, 0x00, 0x33, 0xAC, // SPS
        0x00, 0x00, 0x00, 0x01, 0x68, 0xEE, 0x3C, 0x80,       // PPS
        0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84, 0x00, 0x11, // IDR
    ];
    let delta1_annexb: Vec<u8> = vec![0x00, 0x00, 0x00, 0x01, 0x41, 0x9A, 0x22, 0x33, 0x44];
    let key2_annexb: Vec<u8> = vec![
        0x00, 0x00, 0x00, 0x01, 0x67, 0x64, 0x00, 0x33, 0xAC,
        0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x99, 0xAA,
    ];

    let (send_gop2_tx, send_gop2_rx) = tokio::sync::oneshot::channel::<()>();
    let k1_c = key1_annexb.clone();
    let d1_c = delta1_annexb.clone();
    let k2_c = key2_annexb.clone();

    tokio::spawn(async move {
        if let Some(inc) = incoming.recv().await {
            let mut gop = MediaGopSender::new(STREAM_DESKTOP);
            let wire_k1 = pack_qh26_frame(EncodedFrameKind::H264Key, 1920, 1080, 100, &k1_c);
            let wire_d1 = pack_qh26_frame(EncodedFrameKind::H264Delta, 1920, 1080, 116, &d1_c);
            gop.send_frame(&inc.session, 1, true, &wire_k1).await.unwrap();
            gop.send_frame(&inc.session, 2, false, &wire_d1).await.unwrap();

            // Wait until test connects a late-joining `/stream.bin` HTTP reader, then push GOP #2!
            let _ = send_gop2_rx.await;
            let wire_k2 = pack_qh26_frame(EncodedFrameKind::H264Key, 2560, 1440, 200, &k2_c);
            gop.send_frame(&inc.session, 3, true, &wire_k2).await.unwrap();
            gop.finish();
            tokio::time::sleep(Duration::from_millis(500)).await;
        }
    });

    let cli_id =
        Arc::new(NodeIdentity::generate(Some("h264-cli".into()), Some("H264Cli".into())).unwrap());
    let client = QlinkNode::bind("127.0.0.1:0".parse().unwrap(), cli_id, false, true)
        .await
        .unwrap();
    let inc = client
        .connect_smart(
            &addr.to_string(),
            test_opts(&srv_id, TEST_SECRET_1, TransportMode::QuicEncrypted),
            None,
            |_| {},
        )
        .await
        .unwrap();

    let viewer = LocalViewerServer::start(0, false).await.unwrap();
    let (kf_tx, mut kf_rx) = tokio::sync::mpsc::unbounded_channel::<()>();
    viewer.set_keyframe_handler(Some(kf_tx));
    viewer.start_remote_control("h264-sess".into(), "H264Host".into(), "🔒 QUIC-TLS".into());

    let s_uni = inc.session.clone();
    let v_uni = viewer.clone();
    let uni_task = tokio::spawn(async move {
        let _ = s_uni
            .run_media_unistream_loop(move |_fid, _tag, payload| {
                v_uni.push_media_frame(payload, None, None);
            })
            .await;
    });

    // Wait for GOP #1 (Key + Delta) to arrive in LocalViewerServer & populate GOP cache.
    let mut got_gop1 = false;
    for _ in 0..40 {
        let st = viewer.status();
        if st.frames_received >= 2 {
            assert_eq!(st.codec_label, "H.264 帧间硬编");
            assert_eq!(st.frame_width, 1920);
            assert_eq!(st.frame_height, 1080);
            got_gop1 = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    assert!(got_gop1, "viewer should receive H.264 GOP #1 via MoQ UniStream");

    let port: u16 = viewer
        .url()
        .trim_start_matches("http://127.0.0.1:")
        .trim_end_matches('/')
        .parse()
        .unwrap();

    // Verify HTTP POST /keyframe triggers PLI keyframe handler!
    {
        let mut http = tokio::net::TcpStream::connect(("127.0.0.1", port))
            .await
            .unwrap();
        let req = "POST /keyframe HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
        http.write_all(req.as_bytes()).await.unwrap();
        let mut resp = String::new();
        http.read_to_string(&mut resp).await.unwrap();
        assert!(resp.contains("200 OK"), "POST /keyframe response: {resp}");
        tokio::time::timeout(Duration::from_secs(1), kf_rx.recv())
            .await
            .expect("PLI keyframe signal timed out")
            .expect("PLI keyframe channel closed");
    }

    // Verify late-joining HTTP GET /stream.bin receives cached GOP #1 (Key + Delta) + live GOP #2!
    let mut bin_http = tokio::net::TcpStream::connect(("127.0.0.1", port))
        .await
        .unwrap();
    bin_http
        .write_all(b"GET /stream.bin HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
        .await
        .unwrap();

    // Read until end of HTTP response headers (`\r\n\r\n`), preserving any buffered body bytes.
    let mut buf = Vec::with_capacity(4096);
    let mut tmp = [0u8; 1024];
    let body_start = loop {
        let n = bin_http.read(&mut tmp).await.unwrap();
        assert!(n > 0, "unexpected EOF reading /stream.bin headers");
        buf.extend_from_slice(&tmp[..n]);
        if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            let hdr_str = String::from_utf8_lossy(&buf[..pos]);
            assert!(hdr_str.contains("200 OK") && hdr_str.contains("application/octet-stream"));
            break pos + 4;
        }
    };
    let mut body = buf.split_off(body_start);

    async fn read_qlf1(
        stream: &mut tokio::net::TcpStream,
        buf: &mut Vec<u8>,
    ) -> (u8, u16, u16, u32, Vec<u8>) {
        let mut tmp = [0u8; 1024];
        while buf.len() < 18 {
            let n = stream.read(&mut tmp).await.unwrap();
            assert!(n > 0, "unexpected EOF waiting for QLF1 header");
            buf.extend_from_slice(&tmp[..n]);
        }
        assert_eq!(&buf[0..4], b"QLF1");
        let kind = buf[4];
        let w = u16::from_be_bytes([buf[6], buf[7]]);
        let h = u16::from_be_bytes([buf[8], buf[9]]);
        let ts = u32::from_be_bytes([buf[10], buf[11], buf[12], buf[13]]);
        let len = u32::from_be_bytes([buf[14], buf[15], buf[16], buf[17]]) as usize;
        while buf.len() < 18 + len {
            let n = stream.read(&mut tmp).await.unwrap();
            assert!(n > 0, "unexpected EOF waiting for QLF1 payload");
            buf.extend_from_slice(&tmp[..n]);
        }
        let payload = buf[18..18 + len].to_vec();
        buf.drain(..18 + len);
        (kind, w, h, ts, payload)
    }

    // Cached GOP #1 flush: Keyframe + Delta frame arrive immediately!
    let (k1_kind, k1_w, k1_h, k1_ts, k1_pay) = read_qlf1(&mut bin_http, &mut body).await;
    assert_eq!((k1_kind, k1_w, k1_h, k1_ts), (1, 1920, 1080, 100));
    assert_eq!(k1_pay, key1_annexb);

    let (d1_kind, d1_w, d1_h, d1_ts, d1_pay) = read_qlf1(&mut bin_http, &mut body).await;
    assert_eq!((d1_kind, d1_w, d1_h, d1_ts), (2, 1920, 1080, 116));
    assert_eq!(d1_pay, delta1_annexb);

    // Trigger live GOP #2 (new resolution 2560x1440!) and verify it arrives seamlessly on `/stream.bin`.
    let _ = send_gop2_tx.send(());
    let (k2_kind, k2_w, k2_h, k2_ts, k2_pay) =
        tokio::time::timeout(Duration::from_secs(2), read_qlf1(&mut bin_http, &mut body))
            .await
            .expect("live GOP #2 timed out");
    assert_eq!((k2_kind, k2_w, k2_h, k2_ts), (1, 2560, 1440, 200));
    assert_eq!(k2_pay, key2_annexb);

    uni_task.abort();
    inc.session.close("done");
}

#[tokio::test]
async fn e2e_256bit_cert_pin_mtls_hmac_rotation_and_no_whitelist() {
    let agent_id = Arc::new(
        NodeIdentity::generate(Some("sec-agent".into()), Some("SecHost".into())).unwrap(),
    );
    let agent = QlinkNode::bind("127.0.0.1:0".parse().unwrap(), agent_id.clone(), true, true)
        .await
        .unwrap();
    let addr = agent.local_addr();
    let secret_mgr = AccessSecretManager::in_memory(
        agent_id.cert_fingerprint.clone(),
        PinRotationPolicy::Hourly,
        None,
    )
    .unwrap();
    let snap1 = secret_mgr.snapshot();
    assert_eq!(snap1.cert_fingerprint.len(), 64);
    assert!(snap1.secret.len() >= 14);

    let incoming = agent.start_accept_loop(secret_mgr.clone(), Permissions::default());
    spawn_test_agent_handler(incoming);

    let client_id = Arc::new(
        NodeIdentity::generate(Some("sec-client".into()), Some("SecClient".into())).unwrap(),
    );
    let client = QlinkNode::bind("127.0.0.1:0".parse().unwrap(), client_id.clone(), false, true)
        .await
        .unwrap();

    // 1. Truncated 12-char hash MUST be rejected upfront!
    let trunc_err = client
        .connect_smart(
            &addr.to_string(),
            ConnectOptions {
                cert_fingerprint: agent_id.cert_fingerprint[..12].to_string(),
                access_secret: snap1.secret.clone(),
                mode: TransportMode::QuicEncrypted,
                ..Default::default()
            },
            None,
            |_| {},
        )
        .await;
    assert!(trunc_err.is_err(), "truncated 12-char cert hash must be rejected");

    // 2. Short (<14 chars) secret MUST be rejected upfront!
    let short_err = client
        .connect_smart(
            &addr.to_string(),
            ConnectOptions {
                cert_fingerprint: agent_id.cert_fingerprint.clone(),
                access_secret: "13charsShort!".into(),
                mode: TransportMode::QuicEncrypted,
                ..Default::default()
            },
            None,
            |_| {},
        )
        .await;
    assert!(short_err.is_err(), "<14-char secret must be rejected");

    // 3. Wrong 256-bit cert fingerprint (MITM simulation) MUST be rejected in BOTH Encrypted & Plaintext!
    let wrong_fp = "f".repeat(64);
    for mode in [TransportMode::QuicEncrypted, TransportMode::QuicPlaintext] {
        let mitm = client
            .connect_smart(
                &addr.to_string(),
                ConnectOptions {
                    cert_fingerprint: wrong_fp.clone(),
                    access_secret: snap1.secret.clone(),
                    mode,
                    ..Default::default()
                },
                None,
                |_| {},
            )
            .await;
        assert!(mitm.is_err(), "mismatched 256-bit cert fp must fail in {mode:?}");
    }

    // 4. Wrong secret MUST be rejected in BOTH Encrypted (mTLS) & Plaintext (Ed25519)!
    for mode in [TransportMode::QuicEncrypted, TransportMode::QuicPlaintext] {
        let bad_sec = client
            .connect_smart(
                &addr.to_string(),
                test_opts(&agent_id, TEST_SECRET_WRONG, mode),
                None,
                |_| {},
            )
            .await;
        assert!(bad_sec.is_err(), "wrong secret must fail in {mode:?}");
    }

    // 5. Valid full 256-bit PIN connects cleanly in BOTH Encrypted (mTLS) & Plaintext!
    for mode in [TransportMode::QuicEncrypted, TransportMode::QuicPlaintext] {
        let opts = ConnectOptions {
            mode,
            ..ConnectOptions::with_pin(&snap1.pin, None).unwrap()
        };
        let inc = client
            .connect_smart(&addr.to_string(), opts, None, |_| {})
            .await
            .unwrap_or_else(|e| panic!("valid 256-bit PIN should succeed in {mode:?}: {e}"));
        assert_eq!(inc.session.meta().peer_cert_fingerprint, agent_id.cert_fingerprint);
        inc.session.close("done");
    }

    // 6. Force-rotate secret -> EXACT SAME CLIENT using old secret MUST FAIL (zero whitelist bypass!)
    let snap2 = secret_mgr.force_rotate();
    assert_ne!(snap1.secret, snap2.secret);
    for mode in [TransportMode::QuicEncrypted, TransportMode::QuicPlaintext] {
        let old_pin_opts = ConnectOptions {
            mode,
            ..ConnectOptions::with_pin(&snap1.pin, None).unwrap()
        };
        let denied = client
            .connect_smart(&addr.to_string(), old_pin_opts, None, |_| {})
            .await;
        assert!(
            denied.is_err(),
            "NO WHITELIST BYPASS: previously connected client must be rejected after rotation in {mode:?}"
        );
    }

    // 7. Same client reconnects with rotated secret -> MUST SUCCEED in both modes!
    for mode in [TransportMode::QuicEncrypted, TransportMode::QuicPlaintext] {
        let new_pin_opts = ConnectOptions {
            mode,
            ..ConnectOptions::with_pin(&snap2.pin, None).unwrap()
        };
        let ok = client
            .connect_smart(&addr.to_string(), new_pin_opts, None, |_| {})
            .await
            .unwrap_or_else(|e| panic!("rotated secret should succeed in {mode:?}: {e}"));
        ok.session.close("done");
    }

    // 8. Verify LAN discovery broadcast does NOT leak the 256-bit cert fingerprint!
    let probe_sock = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
    let disc_port = probe_sock.local_addr().unwrap().port();
    drop(probe_sock);
    agent.start_lan_discovery_responder(disc_port).await.unwrap();
    let found = discover_lan(disc_port, Duration::from_millis(350))
        .await
        .unwrap();
    let mine = found
        .iter()
        .find(|a| a.device_id == "sec-agent")
        .expect("should discover local agent on loopback");
    assert!(
        mine.cert_fingerprint.is_empty(),
        "LAN broadcast MUST NOT leak cert_fingerprint, got: {}",
        mine.cert_fingerprint
    );
    assert_eq!(mine.os, std::env::consts::OS);
    assert_eq!(mine.arch, std::env::consts::ARCH);
}

#[tokio::test]
async fn e2e_device_id_lan_hint_os_handshake_and_udp_liveness_probe() {
    let agent_id = Arc::new(
        NodeIdentity::generate(Some("620-310-427".into()), Some("lab-mac".into())).unwrap(),
    );
    let secret_mgr = test_secret_mgr(&agent_id, TEST_SECRET_1);
    let snap = secret_mgr.snapshot();

    let agent = QlinkNode::bind("127.0.0.1:0".parse().unwrap(), agent_id.clone(), true, true)
        .await
        .unwrap();
    let addr = agent.local_addr();
    let mut incoming = agent.start_accept_loop(secret_mgr, Permissions::default());
    tokio::spawn(async move {
        while let Some(inc) = incoming.recv().await {
            let _ = inc.session;
        }
    });

    let client_id =
        Arc::new(NodeIdentity::generate(Some("cli-ql-test".into()), None).unwrap());
    let client = QlinkNode::bind("127.0.0.1:0".parse().unwrap(), client_id, false, true)
        .await
        .unwrap();

    // 1. Connect by DeviceID with structured `lan_hint` (no Rendezvous!) -> LAN direct succeeds AND auto-reports OS/arch!
    let mut opts = ConnectOptions::with_pin(&snap.pin, None).unwrap();
    opts.lan_hint = Some(addr);
    let inc = client
        .connect_smart(&agent_id.device_id, opts, None, |_| {})
        .await
        .expect("DeviceID + lan_hint should connect directly over LAN");
    assert_eq!(inc.session.meta().peer_device_id, "620-310-427");
    assert_eq!(inc.session.meta().peer_name, "lab-mac");
    assert_eq!(inc.session.meta().peer_os, std::env::consts::OS);
    assert_eq!(inc.session.meta().peer_arch, std::env::consts::ARCH);
    inc.session.close("done");

    // 3. Lightweight UDP liveness probe distinguishes live agent vs closed port (leaking zero cert fp)
    let alive = client.probe_udp_alive(addr, Duration::from_millis(500)).await;
    assert_eq!(alive, Some(("620-310-427".to_string(), true)));

    let unused_sock = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
    let dead_addr = unused_sock.local_addr().unwrap();
    drop(unused_sock);
    let dead = client
        .probe_udp_alive(dead_addr, Duration::from_millis(250))
        .await;
    assert_eq!(dead, None);
}
