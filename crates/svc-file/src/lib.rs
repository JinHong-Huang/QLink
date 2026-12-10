//! Pure QUIC streaming file transfer service (`ChannelKind::File`).
//!
//! Design:
//! - **Brand-new files (zero pre-scan)**: streams bytes straight into the QUIC stream immediately
//!   with zero upfront disk scanning. An in-flight BLAKE3 digest is computed in RAM while streaming
//!   and sent as a 32-byte trailer (protects even unencrypted `PlaintextCrypto` QUIC from UDP bit-flips
//!   at zero extra disk I/O).
//! - **On-demand breakpoint resume & instant skip**: only when a `.qlink.part` or same-size target file
//!   already exists does either side hash the existing bytes to safely skip/resume from `resume_offset`.
//! - **Adaptive Zstd**: compresses compressible files on the fly; streams `.zip/.mp4/.jpg` etc. raw.
//! - **RTT-aware QoS yielding**: yields briefly if QUIC RTT spikes so P0 input & P1 desktop stay smooth.

use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, bail};
use qlink_net::{QlinkSession, read_len_prefixed, write_len_prefixed};
use qlink_proto::channel::ChannelKind;
use quinn::{RecvStream, SendStream};
use serde::{Deserialize, Serialize};

const STREAM_BUF_SIZE: usize = 256 * 1024; // 256 KiB streaming blocks
const MAX_CTRL_BYTES: usize = 1024 * 1024;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DirEntryInfo {
    pub name: String,
    pub is_dir: bool,
    pub size: u64,
    pub modified_unix: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
enum FileReq {
    ListDir {
        path: String,
    },
    /// Zero-pre-scan push offer: sends only metadata first!
    PushOffer {
        remote_path: String,
        total_size: u64,
        compress: bool,
    },
    /// Client's final decision after server reports any existing `.part` / target file.
    PushBegin {
        start_offset: u64,
        skip_transfer: bool,
    },
    /// Zero-pre-scan pull request (unless local `.part` or same-size file already exists).
    PullReq {
        remote_path: String,
        resume_offset: u64,
        #[serde(default)]
        prefix_blake3: Option<String>,
        #[serde(default)]
        existing_size: Option<u64>,
        #[serde(default)]
        existing_blake3: Option<String>,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
enum FileResp {
    DirEntries {
        ok: bool,
        entries: Vec<DirEntryInfo>,
        #[serde(default)]
        error: Option<String>,
    },
    PushOfferAck {
        ok: bool,
        /// Non-zero only if a `.qlink.part` file exists on receiver.
        part_len: u64,
        #[serde(default)]
        part_blake3: Option<String>,
        /// Set only if final target already exists with identical `total_size`.
        #[serde(default)]
        existing_complete_blake3: Option<String>,
        #[serde(default)]
        error: Option<String>,
    },
    PullAck {
        ok: bool,
        total_size: u64,
        start_offset: u64,
        already_complete: bool,
        compress: bool,
        #[serde(default)]
        file_blake3: Option<String>,
        #[serde(default)]
        error: Option<String>,
    },
    Done {
        ok: bool,
        file_blake3: String,
        #[serde(default)]
        error: Option<String>,
    },
}

#[derive(Debug, Clone)]
pub struct TransferReport {
    pub total_size: u64,
    pub resumed_bytes: u64,
    pub bytes_transferred: u64,
    pub wire_bytes: u64,
    pub elapsed: Duration,
    pub file_blake3: String,
}

fn should_compress(path: &Path) -> bool {
    let ext = path
        .extension()
        .and_then(|s| s.to_str())
        .map(|s| s.to_ascii_lowercase());
    !matches!(
        ext.as_deref(),
        Some(
            "zip"
                | "gz"
                | "tgz"
                | "zst"
                | "xz"
                | "bz2"
                | "7z"
                | "rar"
                | "mp4"
                | "mkv"
                | "mov"
                | "avi"
                | "webm"
                | "mp3"
                | "aac"
                | "ogg"
                | "opus"
                | "jpg"
                | "jpeg"
                | "png"
                | "webp"
                | "heic"
                | "gif"
                | "dmg"
                | "iso"
                | "pdf"
        )
    )
}

fn part_file_path(target: &Path) -> PathBuf {
    let mut os = target.as_os_str().to_os_string();
    os.push(".qlink.part");
    PathBuf::from(os)
}

/// Compute BLAKE3 hash of the first `max_bytes` of `path` (only invoked on-demand for resume/skip).
pub fn hash_file_prefix(path: &Path, max_bytes: u64) -> Result<(u64, String)> {
    let mut f = std::fs::File::open(path).with_context(|| format!("open {}", path.display()))?;
    let mut hasher = blake3::Hasher::new();
    let mut buf = vec![0u8; STREAM_BUF_SIZE];
    let mut remaining = max_bytes;
    let mut read_total = 0u64;

    while remaining > 0 {
        let to_read = (buf.len() as u64).min(remaining) as usize;
        let n = f.read(&mut buf[..to_read])?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
        remaining -= n as u64;
        read_total += n as u64;
    }

    Ok((read_total, hasher.finalize().to_hex().to_string()))
}

pub fn hash_whole_file(path: &Path) -> Result<(u64, String)> {
    let len = std::fs::metadata(path)?.len();
    hash_file_prefix(path, len)
}

/// Stream file tail starting at `start_offset` directly into QUIC `SendStream`, computing
/// the full-file BLAKE3 in-flight (with zero extra disk reads for `start_offset == 0`) and
/// appending a 32-byte trailer hash at EOF.
async fn stream_file_to_quic(
    session: &QlinkSession,
    send: &mut SendStream,
    path: &Path,
    start_offset: u64,
    total_size: u64,
    compress: bool,
) -> Result<(u64, u64, String)> {
    let mut f = std::fs::File::open(path)?;
    let mut hasher = blake3::Hasher::new();
    let mut buf = vec![0u8; STREAM_BUF_SIZE];

    // Seed hasher with resumed prefix only if resuming mid-file.
    if start_offset > 0 {
        let mut rem = start_offset;
        while rem > 0 {
            let take = (buf.len() as u64).min(rem) as usize;
            let n = f.read(&mut buf[..take])?;
            if n == 0 {
                break;
            }
            hasher.update(&buf[..n]);
            rem -= n as u64;
        }
        f.seek(SeekFrom::Start(start_offset))?;
    }

    let baseline_rtt = session.rtt().max(Duration::from_millis(5));
    let mut remaining = total_size.saturating_sub(start_offset);
    let mut bytes_sent = 0u64;
    let mut wire_bytes = 0u64;

    while remaining > 0 {
        let to_read = (buf.len() as u64).min(remaining) as usize;
        let n = f.read(&mut buf[..to_read])?;
        if n == 0 {
            break;
        }
        let raw = &buf[..n];
        hasher.update(raw);

        let (flag, wire): (u8, &[u8]) = if compress && n >= 1024 {
            match zstd::bulk::compress(raw, 3) {
                Ok(c) if c.len() + 64 < n => {
                    let mut hdr = [0u8; 9];
                    hdr[0] = 1; // compressed block
                    hdr[1..5].copy_from_slice(&(n as u32).to_be_bytes());
                    hdr[5..9].copy_from_slice(&(c.len() as u32).to_be_bytes());
                    send.write_all(&hdr).await?;
                    send.write_all(&c).await?;
                    bytes_sent += n as u64;
                    wire_bytes += (9 + c.len()) as u64;
                    remaining -= n as u64;
                    if session.rtt() > baseline_rtt * 3 + Duration::from_millis(25) {
                        tokio::time::sleep(Duration::from_millis(5)).await;
                    }
                    continue;
                }
                _ => (0, raw),
            }
        } else {
            (0, raw)
        };

        let mut hdr = [0u8; 9];
        hdr[0] = flag;
        hdr[1..5].copy_from_slice(&(n as u32).to_be_bytes());
        hdr[5..9].copy_from_slice(&(wire.len() as u32).to_be_bytes());
        send.write_all(&hdr).await?;
        send.write_all(wire).await?;

        bytes_sent += n as u64;
        wire_bytes += (9 + wire.len()) as u64;
        remaining -= n as u64;

        if session.rtt() > baseline_rtt * 3 + Duration::from_millis(25) {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    }

    // End-of-stream marker (flag = 0xFF) + 32-byte in-flight BLAKE3 trailer.
    let final_hash = hasher.finalize();
    let mut trailer = [0u8; 33];
    trailer[0] = 0xFF;
    trailer[1..33].copy_from_slice(final_hash.as_bytes());
    send.write_all(&trailer).await?;
    wire_bytes += 33;

    Ok((bytes_sent, wire_bytes, final_hash.to_hex().to_string()))
}

/// Receive QUIC file stream into `.qlink.part` starting at `start_offset`, verifying the
/// in-flight 32-byte BLAKE3 trailer before atomically renaming to `final_path`.
async fn recv_file_from_quic(
    recv: &mut RecvStream,
    part_path: &Path,
    final_path: &Path,
    start_offset: u64,
    total_size: u64,
) -> Result<(u64, u64, String)> {
    if let Some(parent) = final_path.parent() {
        if !parent.as_os_str().is_empty() {
            std::fs::create_dir_all(parent)?;
        }
    }

    let mut hasher = blake3::Hasher::new();
    let mut out = if start_offset > 0 && part_path.exists() {
        let mut f = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open(part_path)?;
        let mut buf = vec![0u8; STREAM_BUF_SIZE];
        let mut rem = start_offset;
        while rem > 0 {
            let take = (buf.len() as u64).min(rem) as usize;
            let n = f.read(&mut buf[..take])?;
            if n == 0 {
                bail!("partial file shorter than start_offset");
            }
            hasher.update(&buf[..n]);
            rem -= n as u64;
        }
        f.set_len(start_offset)?;
        f.seek(SeekFrom::Start(start_offset))?;
        f
    } else {
        std::fs::File::create(part_path)?
    };

    let mut bytes_received = 0u64;
    let mut wire_bytes = 0u64;

    loop {
        let mut tag = [0u8; 1];
        recv.read_exact(&mut tag).await?;
        if tag[0] == 0xFF {
            let mut expected = [0u8; 32];
            recv.read_exact(&mut expected).await?;
            wire_bytes += 33;

            out.flush()?;
            drop(out);

            let got = hasher.finalize();
            if got.as_bytes() != &expected {
                bail!("in-flight BLAKE3 verification failed (corrupted transfer)");
            }
            if start_offset + bytes_received != total_size {
                bail!(
                    "unexpected file size: expected {total_size}, got {}",
                    start_offset + bytes_received
                );
            }
            std::fs::rename(part_path, final_path)?;
            return Ok((bytes_received, wire_bytes, got.to_hex().to_string()));
        }

        let mut lens = [0u8; 8];
        recv.read_exact(&mut lens).await?;
        let raw_len = u32::from_be_bytes([lens[0], lens[1], lens[2], lens[3]]) as usize;
        let wire_len = u32::from_be_bytes([lens[4], lens[5], lens[6], lens[7]]) as usize;
        if raw_len > STREAM_BUF_SIZE * 2 || wire_len > STREAM_BUF_SIZE * 2 + 65_536 {
            bail!("invalid stream block size: raw={raw_len}, wire={wire_len}");
        }

        let mut wire = vec![0u8; wire_len];
        recv.read_exact(&mut wire).await?;
        wire_bytes += (9 + wire_len) as u64;

        let raw = if tag[0] == 1 {
            zstd::bulk::decompress(&wire, raw_len).context("zstd decompress block")?
        } else {
            wire
        };
        hasher.update(&raw);
        out.write_all(&raw)?;
        bytes_received += raw.len() as u64;
    }
}

/// Client: push a local file directly over QUIC Stream (zero pre-scan for brand-new files;
/// automatic offset resume / instant skip when target already exists).
pub async fn push_file(
    session: &QlinkSession,
    local_path: &Path,
    remote_path: &str,
) -> Result<TransferReport> {
    let started = Instant::now();
    let total_size = std::fs::metadata(local_path)
        .with_context(|| format!("stat {}", local_path.display()))?
        .len();
    let compress = should_compress(local_path);

    let (mut send, mut recv) = session.open_channel(ChannelKind::File).await?;
    let offer = FileReq::PushOffer {
        remote_path: remote_path.to_string(),
        total_size,
        compress,
    };
    write_len_prefixed(&mut send, &serde_json::to_vec(&offer)?).await?;

    let ack_raw = read_len_prefixed(&mut recv, MAX_CTRL_BYTES).await?;
    let (part_len, part_hash, existing_complete_hash) =
        match serde_json::from_slice::<FileResp>(&ack_raw)? {
            FileResp::PushOfferAck {
                ok: true,
                part_len,
                part_blake3,
                existing_complete_blake3,
                ..
            } => (part_len, part_blake3, existing_complete_blake3),
            FileResp::PushOfferAck {
                ok: false, error, ..
            } => bail!("remote rejected push: {}", error.unwrap_or_default()),
            _ => bail!("unexpected PushOfferAck"),
        };

    // On-demand check ONLY if remote already has a same-sized file or a `.part` file!
    if let Some(remote_complete) = existing_complete_hash {
        let (_, local_hash) = hash_whole_file(local_path)?;
        if local_hash == remote_complete {
            let begin = FileReq::PushBegin {
                start_offset: total_size,
                skip_transfer: true,
            };
            write_len_prefixed(&mut send, &serde_json::to_vec(&begin)?).await?;
            let _ = send.finish();
            return Ok(TransferReport {
                total_size,
                resumed_bytes: total_size,
                bytes_transferred: 0,
                wire_bytes: 0,
                elapsed: started.elapsed(),
                file_blake3: local_hash,
            });
        }
    }

    let mut start_offset = 0u64;
    if part_len > 0 && part_len < total_size {
        if let Some(want_prefix) = part_hash {
            let (got_len, local_prefix) = hash_file_prefix(local_path, part_len)?;
            if got_len == part_len && local_prefix == want_prefix {
                start_offset = part_len;
            }
        }
    }

    let begin = FileReq::PushBegin {
        start_offset,
        skip_transfer: false,
    };
    write_len_prefixed(&mut send, &serde_json::to_vec(&begin)?).await?;

    let (bytes_transferred, wire_bytes, file_blake3) =
        stream_file_to_quic(session, &mut send, local_path, start_offset, total_size, compress)
            .await?;

    let done_raw = read_len_prefixed(&mut recv, MAX_CTRL_BYTES).await?;
    match serde_json::from_slice::<FileResp>(&done_raw)? {
        FileResp::Done { ok: true, .. } => {
            let _ = send.finish();
            Ok(TransferReport {
                total_size,
                resumed_bytes: start_offset,
                bytes_transferred,
                wire_bytes,
                elapsed: started.elapsed(),
                file_blake3,
            })
        }
        FileResp::Done {
            ok: false, error, ..
        } => bail!("remote finalize failed: {}", error.unwrap_or_default()),
        _ => bail!("unexpected Done response"),
    }
}

/// Client: pull a remote file directly over QUIC Stream (zero pre-scan for brand-new files;
/// automatic offset resume / instant skip if local `.part` or same-size file exists).
pub async fn pull_file(
    session: &QlinkSession,
    remote_path: &str,
    local_path: &Path,
) -> Result<TransferReport> {
    let started = Instant::now();
    let part_path = part_file_path(local_path);

    let (resume_offset, prefix_blake3) = if part_path.exists() {
        let len = std::fs::metadata(&part_path)?.len();
        if len > 0 {
            let (_, h) = hash_file_prefix(&part_path, len)?;
            (len, Some(h))
        } else {
            (0, None)
        }
    } else {
        (0, None)
    };

    let (existing_size, existing_blake3) = if resume_offset == 0 && local_path.exists() {
        let (len, h) = hash_whole_file(local_path)?;
        (Some(len), Some(h))
    } else {
        (None, None)
    };

    let (mut send, mut recv) = session.open_channel(ChannelKind::File).await?;
    let req = FileReq::PullReq {
        remote_path: remote_path.to_string(),
        resume_offset,
        prefix_blake3,
        existing_size,
        existing_blake3: existing_blake3.clone(),
    };
    write_len_prefixed(&mut send, &serde_json::to_vec(&req)?).await?;

    let ack_raw = read_len_prefixed(&mut recv, MAX_CTRL_BYTES).await?;
    let (total_size, start_offset, already_complete, remote_hash) =
        match serde_json::from_slice::<FileResp>(&ack_raw)? {
            FileResp::PullAck {
                ok: true,
                total_size,
                start_offset,
                already_complete,
                file_blake3,
                ..
            } => (total_size, start_offset, already_complete, file_blake3),
            FileResp::PullAck {
                ok: false, error, ..
            } => bail!("remote pull failed: {}", error.unwrap_or_default()),
            _ => bail!("unexpected PullAck"),
        };

    if already_complete {
        let _ = send.finish();
        return Ok(TransferReport {
            total_size,
            resumed_bytes: total_size,
            bytes_transferred: 0,
            wire_bytes: 0,
            elapsed: started.elapsed(),
            file_blake3: remote_hash.or(existing_blake3).unwrap_or_default(),
        });
    }

    let (bytes_transferred, wire_bytes, file_blake3) =
        recv_file_from_quic(&mut recv, &part_path, local_path, start_offset, total_size).await?;
    let _ = send.finish();

    Ok(TransferReport {
        total_size,
        resumed_bytes: start_offset,
        bytes_transferred,
        wire_bytes,
        elapsed: started.elapsed(),
        file_blake3,
    })
}

/// Client: list remote directory contents.
pub async fn list_remote_dir(session: &QlinkSession, path: &str) -> Result<Vec<DirEntryInfo>> {
    let (mut send, mut recv) = session.open_channel(ChannelKind::File).await?;
    let req = FileReq::ListDir {
        path: path.to_string(),
    };
    write_len_prefixed(&mut send, &serde_json::to_vec(&req)?).await?;
    let resp_raw = read_len_prefixed(&mut recv, MAX_CTRL_BYTES).await?;
    let _ = send.finish();
    match serde_json::from_slice::<FileResp>(&resp_raw)? {
        FileResp::DirEntries {
            ok: true, entries, ..
        } => Ok(entries),
        FileResp::DirEntries {
            ok: false, error, ..
        } => bail!("list dir failed: {}", error.unwrap_or_default()),
        _ => bail!("unexpected DirEntries response"),
    }
}

/// Agent/server side handler for an incoming `ChannelKind::File` QUIC stream.
pub async fn handle_file_channel(
    session: &QlinkSession,
    mut send: SendStream,
    mut recv: RecvStream,
    root_dir: Option<&Path>,
) -> Result<()> {
    let req_raw = read_len_prefixed(&mut recv, MAX_CTRL_BYTES).await?;
    let req: FileReq = serde_json::from_slice(&req_raw)?;

    match req {
        FileReq::ListDir { path } => {
            let resolved = resolve_path(root_dir, &path);
            let resp = match read_dir_entries(&resolved) {
                Ok(entries) => FileResp::DirEntries {
                    ok: true,
                    entries,
                    error: None,
                },
                Err(e) => FileResp::DirEntries {
                    ok: false,
                    entries: vec![],
                    error: Some(e.to_string()),
                },
            };
            write_len_prefixed(&mut send, &serde_json::to_vec(&resp)?).await?;
            let _ = send.finish();
        }

        FileReq::PushOffer {
            remote_path,
            total_size,
            ..
        } => {
            let target = resolve_path(root_dir, &remote_path);
            let part_path = part_file_path(&target);

            // Only hash existing files on demand; brand-new files skip hashing completely!
            let (part_len, part_blake3) = if part_path.exists() {
                let len = std::fs::metadata(&part_path).map(|m| m.len()).unwrap_or(0);
                if len > 0 && len < total_size {
                    match hash_file_prefix(&part_path, len) {
                        Ok((n, h)) => (n, Some(h)),
                        Err(_) => (0, None),
                    }
                } else {
                    (0, None)
                }
            } else {
                (0, None)
            };

            let existing_complete_blake3 = if part_len == 0 && target.exists() {
                let len = std::fs::metadata(&target).map(|m| m.len()).unwrap_or(u64::MAX);
                if len == total_size {
                    hash_whole_file(&target).ok().map(|(_, h)| h)
                } else {
                    None
                }
            } else {
                None
            };

            let ack = FileResp::PushOfferAck {
                ok: true,
                part_len,
                part_blake3,
                existing_complete_blake3,
                error: None,
            };
            write_len_prefixed(&mut send, &serde_json::to_vec(&ack)?).await?;

            let begin_raw = read_len_prefixed(&mut recv, MAX_CTRL_BYTES).await?;
            let (start_offset, skip_transfer) = match serde_json::from_slice::<FileReq>(&begin_raw)?
            {
                FileReq::PushBegin {
                    start_offset,
                    skip_transfer,
                } => (start_offset, skip_transfer),
                _ => bail!("expected PushBegin"),
            };

            if skip_transfer {
                let _ = send.finish();
                return Ok(());
            }

            match recv_file_from_quic(&mut recv, &part_path, &target, start_offset, total_size)
                .await
            {
                Ok((_, _, hash)) => {
                    let done = FileResp::Done {
                        ok: true,
                        file_blake3: hash,
                        error: None,
                    };
                    write_len_prefixed(&mut send, &serde_json::to_vec(&done)?).await?;
                }
                Err(e) => {
                    let fail = FileResp::Done {
                        ok: false,
                        file_blake3: String::new(),
                        error: Some(e.to_string()),
                    };
                    let _ = write_len_prefixed(&mut send, &serde_json::to_vec(&fail)?).await;
                    return Err(e);
                }
            }
            let _ = send.finish();
        }

        FileReq::PullReq {
            remote_path,
            resume_offset,
            prefix_blake3,
            existing_size,
            existing_blake3,
        } => {
            let source = resolve_path(root_dir, &remote_path);
            let total_size = match std::fs::metadata(&source) {
                Ok(m) if m.is_file() => m.len(),
                Ok(_) => {
                    let fail = FileResp::PullAck {
                        ok: false,
                        total_size: 0,
                        start_offset: 0,
                        already_complete: false,
                        compress: false,
                        file_blake3: None,
                        error: Some("not a regular file".into()),
                    };
                    write_len_prefixed(&mut send, &serde_json::to_vec(&fail)?).await?;
                    let _ = send.finish();
                    return Ok(());
                }
                Err(e) => {
                    let fail = FileResp::PullAck {
                        ok: false,
                        total_size: 0,
                        start_offset: 0,
                        already_complete: false,
                        compress: false,
                        file_blake3: None,
                        error: Some(e.to_string()),
                    };
                    write_len_prefixed(&mut send, &serde_json::to_vec(&fail)?).await?;
                    let _ = send.finish();
                    return Ok(());
                }
            };

            let compress = should_compress(&source);

            // Check instant skip only if client already has same-sized complete file.
            if existing_size == Some(total_size) {
                if let Some(want_hash) = existing_blake3 {
                    if let Ok((_, got_hash)) = hash_whole_file(&source) {
                        if got_hash == want_hash {
                            let ack = FileResp::PullAck {
                                ok: true,
                                total_size,
                                start_offset: total_size,
                                already_complete: true,
                                compress,
                                file_blake3: Some(got_hash),
                                error: None,
                            };
                            write_len_prefixed(&mut send, &serde_json::to_vec(&ack)?).await?;
                            let _ = send.finish();
                            return Ok(());
                        }
                    }
                }
            }

            // Check mid-file offset resume only if client sent a partial prefix hash.
            let mut start_offset = 0u64;
            if resume_offset > 0 && resume_offset < total_size {
                if let Some(want_prefix) = prefix_blake3 {
                    if let Ok((n, got_prefix)) = hash_file_prefix(&source, resume_offset) {
                        if n == resume_offset && got_prefix == want_prefix {
                            start_offset = resume_offset;
                        }
                    }
                }
            }

            let ack = FileResp::PullAck {
                ok: true,
                total_size,
                start_offset,
                already_complete: false,
                compress,
                file_blake3: None,
                error: None,
            };
            write_len_prefixed(&mut send, &serde_json::to_vec(&ack)?).await?;

            stream_file_to_quic(session, &mut send, &source, start_offset, total_size, compress)
                .await?;
            let _ = send.finish();
        }

        FileReq::PushBegin { .. } => bail!("unexpected PushBegin as first message"),
    }

    Ok(())
}

fn resolve_path(root_dir: Option<&Path>, raw: &str) -> PathBuf {
    let p = PathBuf::from(raw);
    if p.is_absolute() {
        return p;
    }
    match root_dir {
        Some(root) => root.join(p),
        None => p,
    }
}

fn read_dir_entries(dir: &Path) -> Result<Vec<DirEntryInfo>> {
    let mut out = Vec::new();
    for entry in std::fs::read_dir(dir)? {
        let entry = entry?;
        let meta = entry.metadata()?;
        let modified_unix = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|d| d.as_secs())
            .unwrap_or(0);
        out.push(DirEntryInfo {
            name: entry.file_name().to_string_lossy().into_owned(),
            is_dir: meta.is_dir(),
            size: if meta.is_dir() { 0 } else { meta.len() },
            modified_unix,
        });
    }
    out.sort_by(|a, b| b.is_dir.cmp(&a.is_dir).then_with(|| a.name.cmp(&b.name)));
    Ok(out)
}
