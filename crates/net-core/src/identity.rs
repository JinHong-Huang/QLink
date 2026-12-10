//! Persistent device identity (DeviceID + self-signed Ed25519 X.509 cert + SHA-256 fingerprint),
//! local LAN IP discovery, and KnownPeersBook (for seamless IP-first -> cross-NAT P2P fallback).

use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, SocketAddr, UdpSocket};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result, anyhow, bail};
use ed25519_dalek::SigningKey;
use parking_lot::RwLock;
use qlink_proto::signaling::{
    CERT_FINGERPRINT_HEX_LEN, MIN_ACCESS_SECRET_LEN, PinRotationPolicy,
};
use rand::RngCore;
use rcgen::{CertificateParams, DistinguishedName, DnType, KeyPair, PKCS_ED25519};
use ring::hmac;
use ring::signature::{ED25519, Ed25519KeyPair, UnparsedPublicKey};
use rustls_pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

#[derive(Debug, Clone, Serialize, Deserialize)]
struct StoredIdentity {
    device_id: String,
    name: String,
    cert_der_hex: String,
    key_der_hex: String,
}

#[derive(Debug, Clone)]
pub struct NodeIdentity {
    pub device_id: String,
    pub name: String,
    pub cert_der: CertificateDer<'static>,
    pub key_der: Vec<u8>,
    pub cert_fingerprint: String,
}

impl NodeIdentity {
    pub fn generate(device_id: Option<String>, name: Option<String>) -> Result<Self> {
        let device_id = device_id.unwrap_or_else(random_device_id);
        let name = name.unwrap_or_else(default_hostname);

        let mut secret = [0u8; 32];
        rand::rng().fill_bytes(&mut secret);
        let _signing = SigningKey::from_bytes(&secret);

        let key_pair = KeyPair::generate_for(&PKCS_ED25519)
            .context("generate Ed25519 keypair for X.509 cert")?;
        let mut params = CertificateParams::new(vec![
            device_id.clone(),
            "qlink.local".to_string(),
            "localhost".to_string(),
        ])?;
        let mut dn = DistinguishedName::new();
        dn.push(DnType::CommonName, device_id.clone());
        params.distinguished_name = dn;
        let cert = params.self_signed(&key_pair)?;

        let cert_der = cert.der().clone().into_owned();
        let key_der = key_pair.serialize_der();
        let cert_fingerprint = cert_sha256_hex(&cert_der);

        Ok(Self {
            device_id,
            name,
            cert_der,
            key_der,
            cert_fingerprint,
        })
    }

    pub fn load_or_create(
        dir: &Path,
        device_id_override: Option<String>,
        name_override: Option<String>,
    ) -> Result<Self> {
        let path = dir.join("identity.json");
        if path.exists() {
            let raw = std::fs::read(&path)?;
            if let Ok(stored) = serde_json::from_slice::<StoredIdentity>(&raw) {
                let cert_bytes = hex::decode(&stored.cert_der_hex)?;
                let key_bytes = hex::decode(&stored.key_der_hex)?;
                let cert_der = CertificateDer::from(cert_bytes);
                let fp = cert_sha256_hex(&cert_der);
                let saved_name = if stored.name.trim().is_empty() || stored.name == "qlink-node" {
                    default_hostname()
                } else {
                    stored.name.clone()
                };
                let mut id = Self {
                    device_id: device_id_override.unwrap_or(stored.device_id),
                    name: name_override.unwrap_or(saved_name),
                    cert_der,
                    key_der: key_bytes,
                    cert_fingerprint: fp,
                };
                if id.device_id.is_empty() {
                    id.device_id = random_device_id();
                }
                // Persist upgraded real hostname if legacy fallback `qlink-node` was stored.
                if stored.name != id.name {
                    let upgraded = StoredIdentity {
                        device_id: id.device_id.clone(),
                        name: id.name.clone(),
                        cert_der_hex: stored.cert_der_hex,
                        key_der_hex: stored.key_der_hex,
                    };
                    let _ = std::fs::write(&path, serde_json::to_vec_pretty(&upgraded)?);
                }
                return Ok(id);
            }
        }

        std::fs::create_dir_all(dir)?;
        let id = Self::generate(device_id_override, name_override)?;
        let stored = StoredIdentity {
            device_id: id.device_id.clone(),
            name: id.name.clone(),
            cert_der_hex: hex::encode(id.cert_der.as_ref()),
            key_der_hex: hex::encode(&id.key_der),
        };
        std::fs::write(&path, serde_json::to_vec_pretty(&stored)?)?;
        Ok(id)
    }

    pub fn private_key_der(&self) -> PrivateKeyDer<'static> {
        PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(self.key_der.clone()))
    }

    /// Regenerate a brand-new Ed25519 keypair + X.509 certificate (invalidates all old 256-bit cert PINs!).
    pub fn reset(
        dir: &Path,
        device_id_override: Option<String>,
        name_override: Option<String>,
    ) -> Result<Self> {
        let path = dir.join("identity.json");
        let (prev_id, prev_name) = if path.exists() {
            std::fs::read(&path)
                .ok()
                .and_then(|raw| serde_json::from_slice::<StoredIdentity>(&raw).ok())
                .map(|s| (Some(s.device_id), Some(s.name)))
                .unwrap_or((None, None))
        } else {
            (None, None)
        };
        let keep_name = name_override.or_else(|| {
            prev_name.filter(|n| !n.trim().is_empty() && n != "qlink-node")
        });
        let id = Self::generate(device_id_override.or(prev_id), keep_name)?;
        std::fs::create_dir_all(dir)?;
        let stored = StoredIdentity {
            device_id: id.device_id.clone(),
            name: id.name.clone(),
            cert_der_hex: hex::encode(id.cert_der.as_ref()),
            key_der_hex: hex::encode(&id.key_der),
        };
        std::fs::write(&path, serde_json::to_vec_pretty(&stored)?)?;
        Ok(id)
    }

    /// Sign an arbitrary message using this node's Ed25519 certificate private key.
    pub fn sign_ed25519(&self, message: &[u8]) -> Result<Vec<u8>> {
        let kp = Ed25519KeyPair::from_pkcs8_maybe_unchecked(&self.key_der)
            .map_err(|_| anyhow!("failed to load Ed25519 PKCS#8 private key"))?;
        Ok(kp.sign(message).as_ref().to_vec())
    }
}

/// Exact RFC 8410 ASN.1 SubjectPublicKeyInfo prefix preceding a 32-byte raw Ed25519 public key.
const ED25519_SPKI_PREFIX: &[u8; 12] = &[
    0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00,
];

/// Extract the 32-byte raw Ed25519 public key embedded inside an X.509 DER certificate.
pub fn extract_ed25519_pubkey_from_cert_der(cert_der: &[u8]) -> Result<[u8; 32]> {
    let pos = cert_der
        .windows(ED25519_SPKI_PREFIX.len())
        .position(|w| w == ED25519_SPKI_PREFIX)
        .ok_or_else(|| anyhow!("certificate does not contain an Ed25519 SubjectPublicKeyInfo"))?;
    let start = pos + ED25519_SPKI_PREFIX.len();
    if start + 32 > cert_der.len() {
        bail!("truncated Ed25519 public key in certificate");
    }
    let mut out = [0u8; 32];
    out.copy_from_slice(&cert_der[start..start + 32]);
    Ok(out)
}

/// Verify an Ed25519 signature against the public key embedded in `cert_der`.
pub fn verify_cert_ed25519_signature(
    cert_der: &[u8],
    message: &[u8],
    signature: &[u8],
) -> Result<()> {
    let pubkey = extract_ed25519_pubkey_from_cert_der(cert_der)?;
    UnparsedPublicKey::new(&ED25519, &pubkey)
        .verify(message, signature)
        .map_err(|_| anyhow!("Ed25519 certificate signature verification failed"))
}

pub fn cert_sha256_hex(cert_der: &[u8]) -> String {
    let digest = Sha256::digest(cert_der);
    hex::encode(digest)
}

/// Validate and normalize a full 256-bit SHA-256 certificate fingerprint (exact 64 hex chars).
pub fn validate_cert_fingerprint_256(raw: &str) -> Result<String> {
    let trimmed = raw.trim();
    let stripped = trimmed
        .strip_prefix("sha256:")
        .or_else(|| trimmed.strip_prefix("SHA256:"))
        .unwrap_or(trimmed);
    let cleaned: String = stripped
        .chars()
        .filter(|c| !matches!(c, ':' | ' ' | '\t' | '\r' | '\n'))
        .map(|c| c.to_ascii_lowercase())
        .collect();
    if cleaned.len() != CERT_FINGERPRINT_HEX_LEN
        || !cleaned.bytes().all(|b| b.is_ascii_hexdigit())
    {
        bail!(
            "证书指纹必须是完整的 256-bit（64位十六进制 SHA-256），当前长度 {}",
            cleaned.len()
        );
    }
    Ok(cleaned)
}

/// Validate an access secret (password): must be at least 14 characters with no control characters.
pub fn validate_access_secret(raw: &str) -> Result<String> {
    if raw.chars().any(|c| c.is_control()) {
        bail!("准入密码不能包含控制字符或换行符");
    }
    if raw.trim() != raw {
        bail!("准入密码首尾不能包含空白字符");
    }
    let len = raw.chars().count();
    if len < MIN_ACCESS_SECRET_LEN {
        bail!(
            "准入密码长度至少需要 {MIN_ACCESS_SECRET_LEN} 个字符（当前仅 {len} 个字符）"
        );
    }
    Ok(raw.to_string())
}

/// Generate a cryptographically random 16-character high-entropy secret (~93 bits entropy).
pub fn generate_access_secret() -> String {
    const ALPHABET: &[u8] = b"ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnpqrstuvwxyz23456789";
    let mut rnd = [0u8; 32];
    rand::rng().fill_bytes(&mut rnd);
    let mut out = String::with_capacity(16);
    let mut idx = 0usize;
    while out.len() < 16 {
        if idx >= rnd.len() {
            rand::rng().fill_bytes(&mut rnd);
            idx = 0;
        }
        let b = rnd[idx];
        idx += 1;
        // Rejection sampling to avoid modulo bias (224 = 4 * 56)
        if b < 224 {
            out.push(ALPHABET[(b as usize) % ALPHABET.len()] as char);
        }
    }
    out
}

/// Format full connection PIN: `<64-hex SHA-256 cert fingerprint>-<access_secret(>=14 chars)>`.
pub fn format_connection_pin(cert_fingerprint: &str, access_secret: &str) -> String {
    format!("{}-{}", cert_fingerprint.to_ascii_lowercase(), access_secret)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedConnectionPin {
    pub cert_fingerprint: String,
    pub access_secret: String,
}

/// Parse a connection PIN (`<64-hex SHA-256>-<secret >=14 chars>`), or (when `pinned_cert_fp`
/// is already known for a saved device) accept a standalone `>=14`-char secret paired with `pinned_cert_fp`.
pub fn parse_connection_pin(
    input: &str,
    pinned_cert_fp: Option<&str>,
) -> Result<ParsedConnectionPin> {
    let trimmed = input.trim();
    if trimmed.is_empty() {
        bail!("请提供完整的连接 PIN（64位SHA-256证书指纹-至少14位准入密码）");
    }

    let body = trimmed
        .strip_prefix("sha256:")
        .or_else(|| trimmed.strip_prefix("SHA256:"))
        .unwrap_or(trimmed);

    // Check if the input starts with a 64-char hex SHA-256 fingerprint followed by `-` (or `:` / `.` / space)
    let bytes = body.as_bytes();
    if bytes.len() > CERT_FINGERPRINT_HEX_LEN
        && bytes[..CERT_FINGERPRINT_HEX_LEN]
            .iter()
            .all(|b| b.is_ascii_hexdigit())
        && matches!(bytes[CERT_FINGERPRINT_HEX_LEN], b'-' | b':' | b'.' | b'@' | b' ')
    {
        let fp = validate_cert_fingerprint_256(&body[..CERT_FINGERPRINT_HEX_LEN])?;
        let secret = validate_access_secret(&body[CERT_FINGERPRINT_HEX_LEN + 1..])?;
        if let Some(saved_raw) = pinned_cert_fp.filter(|s| !s.trim().is_empty()) {
            let saved = validate_cert_fingerprint_256(saved_raw)?;
            if saved != fp {
                bail!(
                    "安全告警：输入的 256-bit 证书指纹与该设备已钉死的证书指纹不匹配（可能存在中间人或对端重置了证书）"
                );
            }
        }
        return Ok(ParsedConnectionPin {
            cert_fingerprint: fp,
            access_secret: secret,
        });
    }

    // If a valid 64-char pinned cert fingerprint is already stored, allow updating just the >=14-char secret.
    if let Some(saved_raw) = pinned_cert_fp.filter(|s| !s.trim().is_empty()) {
        let saved = validate_cert_fingerprint_256(saved_raw)?;
        let secret = validate_access_secret(trimmed)?;
        return Ok(ParsedConnectionPin {
            cert_fingerprint: saved,
            access_secret: secret,
        });
    }

    bail!(
        "连接 PIN 格式无效：必须为 <完整64位SHA-256证书指纹>-<至少{MIN_ACCESS_SECRET_LEN}位准入密码>"
    )
}

/// Compute zero-plaintext one-time `HMAC-SHA256` proof binding access secret + both 256-bit cert
/// fingerprints + both random 32-byte nonces.
pub fn compute_auth_hmac(
    access_secret: &str,
    server_cert_fp: &str,
    client_cert_fp: &str,
    server_nonce: &[u8],
    client_nonce: &[u8],
) -> [u8; 32] {
    let key = hmac::Key::new(hmac::HMAC_SHA256, access_secret.as_bytes());
    let mut ctx = hmac::Context::with_key(&key);
    ctx.update(b"qlink-auth-v2-hmac|");
    ctx.update(server_cert_fp.to_ascii_lowercase().as_bytes());
    ctx.update(b"|");
    ctx.update(client_cert_fp.to_ascii_lowercase().as_bytes());
    ctx.update(b"|");
    ctx.update(server_nonce);
    ctx.update(b"|");
    ctx.update(client_nonce);
    let tag = ctx.sign();
    let mut out = [0u8; 32];
    out.copy_from_slice(tag.as_ref());
    out
}

/// Constant-time `HMAC-SHA256` verification of a client's one-time auth proof.
pub fn verify_auth_hmac(
    access_secret: &str,
    server_cert_fp: &str,
    client_cert_fp: &str,
    server_nonce: &[u8],
    client_nonce: &[u8],
    proof: &[u8],
) -> bool {
    let key = hmac::Key::new(hmac::HMAC_SHA256, access_secret.as_bytes());
    let mut msg = Vec::with_capacity(256);
    msg.extend_from_slice(b"qlink-auth-v2-hmac|");
    msg.extend_from_slice(server_cert_fp.to_ascii_lowercase().as_bytes());
    msg.push(b'|');
    msg.extend_from_slice(client_cert_fp.to_ascii_lowercase().as_bytes());
    msg.push(b'|');
    msg.extend_from_slice(server_nonce);
    msg.push(b'|');
    msg.extend_from_slice(client_nonce);
    hmac::verify(&key, &msg, proof).is_ok()
}

/// 60-second rollover grace window during automatic Hourly / Monthly rotation so a user finishing
/// typing a code right on the boundary isn't dropped mid-entry.
const AUTO_ROTATION_GRACE_SECS: u64 = 60;

/// Duration chosen by the host user when issuing a timed quick-connect access grant.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AccessGrantDuration {
    OneHour,
    OneDay,
    OneWeek,
    OneMonth,
    Permanent,
}

impl AccessGrantDuration {
    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "1h" | "hour" | "hourly" | "one_hour" => Some(Self::OneHour),
            "1d" | "day" | "daily" | "24h" | "one_day" => Some(Self::OneDay),
            "7d" | "1w" | "week" | "weekly" | "one_week" => Some(Self::OneWeek),
            "30d" | "1m" | "month" | "monthly" | "one_month" => Some(Self::OneMonth),
            "permanent" | "forever" | "never" | "perm" => Some(Self::Permanent),
            _ => None,
        }
    }

    pub fn slug(self) -> &'static str {
        match self {
            Self::OneHour => "1h",
            Self::OneDay => "1d",
            Self::OneWeek => "7d",
            Self::OneMonth => "30d",
            Self::Permanent => "permanent",
        }
    }

    pub fn ttl_secs(self) -> Option<u64> {
        match self {
            Self::OneHour => Some(3_600),
            Self::OneDay => Some(86_400),
            Self::OneWeek => Some(7 * 86_400),
            Self::OneMonth => Some(30 * 86_400),
            Self::Permanent => None,
        }
    }

    pub fn label_zh(self) -> &'static str {
        match self {
            Self::OneHour => "1 小时",
            Self::OneDay => "1 天",
            Self::OneWeek => "1 周",
            Self::OneMonth => "1 个月",
            Self::Permanent => "永久有效",
        }
    }
}

/// An individually issued quick-connect secret grant with its own expiration deadline.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct IssuedAccessGrant {
    pub secret: String,
    pub ttl_slug: String,
    pub created_at_unix: u64,
    pub expires_at_unix: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct StoredAccessPin {
    policy: PinRotationPolicy,
    secret: String,
    created_at_unix: u64,
    expires_at_unix: Option<u64>,
    #[serde(default)]
    prev_secret: Option<String>,
    #[serde(default)]
    prev_grace_until_unix: Option<u64>,
    #[serde(default)]
    issued_grants: Vec<IssuedAccessGrant>,
}

/// Serializable snapshot of the host's current 256-bit connection PIN & rotation countdown.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AccessPinSnapshot {
    pub cert_fingerprint: String,
    pub secret: String,
    pub pin: String,
    pub policy: PinRotationPolicy,
    pub policy_label: String,
    pub created_at_unix: u64,
    pub expires_at_unix: Option<u64>,
}

/// Thread-safe host access-secret manager supporting `Hourly` (1h), `Monthly` (30d), and `Permanent`
/// rotation policies with hot live updates and zero-whitelist enforcement.
pub struct AccessSecretManager {
    path: Option<PathBuf>,
    cert_fingerprint: String,
    state: RwLock<StoredAccessPin>,
}

impl AccessSecretManager {
    pub fn load_or_create(
        dir: &Path,
        cert_fingerprint: String,
        policy_override: Option<PinRotationPolicy>,
        custom_secret_override: Option<String>,
    ) -> Result<Arc<Self>> {
        let cert_fp = validate_cert_fingerprint_256(&cert_fingerprint)?;
        let path = dir.join("access_pin.json");
        let now = now_unix_secs();

        let mut state = if let Some(custom) = custom_secret_override {
            let valid = validate_access_secret(&custom)?;
            let policy = policy_override.unwrap_or(PinRotationPolicy::Permanent);
            StoredAccessPin {
                policy,
                secret: valid,
                created_at_unix: now,
                expires_at_unix: policy.ttl_secs().map(|ttl| now.saturating_add(ttl)),
                prev_secret: None,
                prev_grace_until_unix: None,
                issued_grants: Vec::new(),
            }
        } else if path.exists() {
            let loaded = std::fs::read(&path)
                .ok()
                .and_then(|raw| serde_json::from_slice::<StoredAccessPin>(&raw).ok())
                .filter(|s| validate_access_secret(&s.secret).is_ok());
            match loaded {
                Some(mut s) => {
                    if let Some(pol) = policy_override {
                        if s.policy != pol {
                            s.policy = pol;
                            s.created_at_unix = now;
                            s.expires_at_unix = pol.ttl_secs().map(|ttl| now.saturating_add(ttl));
                            s.prev_secret = None;
                            s.prev_grace_until_unix = None;
                        }
                    }
                    s
                }
                None => Self::fresh_state(policy_override.unwrap_or(PinRotationPolicy::Hourly), now),
            }
        } else {
            Self::fresh_state(policy_override.unwrap_or(PinRotationPolicy::Hourly), now)
        };

        // Immediately rotate if a persisted Hourly/Monthly secret already expired while offline.
        if let Some(exp) = state.expires_at_unix {
            if now >= exp {
                let kept_grants = state
                    .issued_grants
                    .into_iter()
                    .filter(|g| g.expires_at_unix.is_none_or(|e| now < e))
                    .collect();
                state = Self::fresh_state(state.policy, now);
                state.issued_grants = kept_grants;
            }
        } else {
            state
                .issued_grants
                .retain(|g| g.expires_at_unix.is_none_or(|e| now < e));
        }

        std::fs::create_dir_all(dir)?;
        let mgr = Arc::new(Self {
            path: Some(path),
            cert_fingerprint: cert_fp,
            state: RwLock::new(state),
        });
        mgr.persist();
        Ok(mgr)
    }

    /// Create an in-memory manager (used in unit & E2E tests).
    pub fn in_memory(
        cert_fingerprint: String,
        policy: PinRotationPolicy,
        custom_secret: Option<String>,
    ) -> Result<Arc<Self>> {
        let cert_fp = validate_cert_fingerprint_256(&cert_fingerprint)?;
        let now = now_unix_secs();
        let state = if let Some(custom) = custom_secret {
            let valid = validate_access_secret(&custom)?;
            StoredAccessPin {
                policy,
                secret: valid,
                created_at_unix: now,
                expires_at_unix: policy.ttl_secs().map(|ttl| now.saturating_add(ttl)),
                prev_secret: None,
                prev_grace_until_unix: None,
                issued_grants: Vec::new(),
            }
        } else {
            Self::fresh_state(policy, now)
        };
        Ok(Arc::new(Self {
            path: None,
            cert_fingerprint: cert_fp,
            state: RwLock::new(state),
        }))
    }

    fn fresh_state(policy: PinRotationPolicy, now: u64) -> StoredAccessPin {
        StoredAccessPin {
            policy,
            secret: generate_access_secret(),
            created_at_unix: now,
            expires_at_unix: policy.ttl_secs().map(|ttl| now.saturating_add(ttl)),
            prev_secret: None,
            prev_grace_until_unix: None,
            issued_grants: Vec::new(),
        }
    }

    fn persist(&self) {
        if let Some(ref p) = self.path {
            if let Ok(json) = serde_json::to_vec_pretty(&*self.state.read()) {
                let _ = std::fs::write(p, json);
            }
        }
    }

    fn build_snapshot(&self, s: &StoredAccessPin) -> AccessPinSnapshot {
        AccessPinSnapshot {
            cert_fingerprint: self.cert_fingerprint.clone(),
            secret: s.secret.clone(),
            pin: format_connection_pin(&self.cert_fingerprint, &s.secret),
            policy: s.policy,
            policy_label: s.policy.label().to_string(),
            created_at_unix: s.created_at_unix,
            expires_at_unix: s.expires_at_unix,
        }
    }

    pub fn snapshot(&self) -> AccessPinSnapshot {
        let _ = self.maybe_rotate();
        let g = self.state.read();
        self.build_snapshot(&g)
    }

    /// Check wall clock; if `Hourly` or `Monthly` TTL elapsed, rotate atomically (preserving 60s grace).
    /// Returns `Some(new_snapshot)` ONLY when a rotation occurred.
    pub fn maybe_rotate(&self) -> Option<AccessPinSnapshot> {
        let now = now_unix_secs();
        let rotated = {
            let mut g = self.state.write();
            if let Some(exp) = g.expires_at_unix {
                if now >= exp {
                    let old_secret = g.secret.clone();
                    let ttl = g.policy.ttl_secs().unwrap_or(3600);
                    g.prev_secret = Some(old_secret);
                    g.prev_grace_until_unix = Some(now.saturating_add(AUTO_ROTATION_GRACE_SECS));
                    g.secret = generate_access_secret();
                    g.created_at_unix = now;
                    g.expires_at_unix = Some(now.saturating_add(ttl));
                    Some(self.build_snapshot(&g))
                } else {
                    None
                }
            } else {
                None
            }
        };
        if rotated.is_some() {
            self.persist();
        }
        rotated
    }

    /// Immediately rotate to a new random 16-char secret and invalidate the old secret right away (no grace).
    pub fn force_rotate(&self) -> AccessPinSnapshot {
        let now = now_unix_secs();
        let snap = {
            let mut g = self.state.write();
            g.secret = generate_access_secret();
            g.created_at_unix = now;
            g.expires_at_unix = g.policy.ttl_secs().map(|ttl| now.saturating_add(ttl));
            g.prev_secret = None;
            g.prev_grace_until_unix = None;
            self.build_snapshot(&g)
        };
        self.persist();
        snap
    }

    /// Hot-update rotation policy (and optional >=14-char custom secret for `Permanent` mode).
    pub fn set_policy(
        &self,
        policy: PinRotationPolicy,
        custom_secret: Option<String>,
    ) -> Result<AccessPinSnapshot> {
        let validated_custom = match custom_secret {
            Some(s) if !s.is_empty() => Some(validate_access_secret(&s)?),
            _ => None,
        };
        let now = now_unix_secs();
        let snap = {
            let mut g = self.state.write();
            g.policy = policy;
            if let Some(cs) = validated_custom {
                g.secret = cs;
                g.prev_secret = None;
                g.prev_grace_until_unix = None;
            }
            g.created_at_unix = now;
            g.expires_at_unix = policy.ttl_secs().map(|ttl| now.saturating_add(ttl));
            self.build_snapshot(&g)
        };
        self.persist();
        Ok(snap)
    }

    /// Issue a fresh independent 16-char high-entropy secret grant with the requested validity duration.
    /// Multiple issued grants can coexist with independent deadlines (e.g., 1h guest + permanent own PC).
    pub fn issue_grant(&self, duration: AccessGrantDuration) -> IssuedAccessGrant {
        let now = now_unix_secs();
        let grant = IssuedAccessGrant {
            secret: generate_access_secret(),
            ttl_slug: duration.slug().to_string(),
            created_at_unix: now,
            expires_at_unix: duration.ttl_secs().map(|ttl| now.saturating_add(ttl)),
        };
        {
            let mut g = self.state.write();
            g.issued_grants
                .retain(|item| item.expires_at_unix.is_none_or(|exp| now < exp));
            g.issued_grants.push(grant.clone());
            const MAX_ACTIVE_GRANTS: usize = 64;
            if g.issued_grants.len() > MAX_ACTIVE_GRANTS {
                let drop_count = g.issued_grants.len() - MAX_ACTIVE_GRANTS;
                g.issued_grants.drain(0..drop_count);
            }
        }
        self.persist();
        grant
    }

    /// Number of currently active (non-expired) quick-connect grants issued by this host.
    pub fn active_grants_count(&self) -> usize {
        let now = now_unix_secs();
        self.state
            .read()
            .issued_grants
            .iter()
            .filter(|item| item.expires_at_unix.is_none_or(|exp| now < exp))
            .count()
    }

    /// Revoke ALL previously issued quick-connect codes AND immediately rotate the primary secret (no grace).
    pub fn revoke_all_grants(&self) -> AccessPinSnapshot {
        let now = now_unix_secs();
        let snap = {
            let mut g = self.state.write();
            g.issued_grants.clear();
            g.secret = generate_access_secret();
            g.created_at_unix = now;
            g.expires_at_unix = g.policy.ttl_secs().map(|ttl| now.saturating_add(ttl));
            g.prev_secret = None;
            g.prev_grace_until_unix = None;
            self.build_snapshot(&g)
        };
        self.persist();
        snap
    }

    /// Verify a client's one-time HMAC proof against the active secret (and 60s rollover grace)
    /// or any non-expired issued quick-connect grant.
    /// Zero whitelist bypass: EVERY connection must pass this check!
    pub fn verify_hmac_proof(
        &self,
        client_cert_fp: &str,
        server_nonce: &[u8],
        client_nonce: &[u8],
        proof: &[u8],
    ) -> bool {
        let _ = self.maybe_rotate();
        let now = now_unix_secs();
        let g = self.state.read();
        if verify_auth_hmac(
            &g.secret,
            &self.cert_fingerprint,
            client_cert_fp,
            server_nonce,
            client_nonce,
            proof,
        ) {
            return true;
        }
        if let (Some(prev), Some(grace_until)) = (&g.prev_secret, g.prev_grace_until_unix) {
            if now <= grace_until
                && verify_auth_hmac(
                    prev,
                    &self.cert_fingerprint,
                    client_cert_fp,
                    server_nonce,
                    client_nonce,
                    proof,
                )
            {
                return true;
            }
        }
        for grant in &g.issued_grants {
            if grant.expires_at_unix.is_none_or(|exp| now < exp)
                && verify_auth_hmac(
                    &grant.secret,
                    &self.cert_fingerprint,
                    client_cert_fp,
                    server_nonce,
                    client_nonce,
                    proof,
                )
            {
                return true;
            }
        }
        false
    }
}

fn now_unix_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

pub fn random_device_id() -> String {
    let mut b = [0u8; 5];
    rand::rng().fill_bytes(&mut b);
    // 9-digit friendly numeric ID like RustDesk/UU remote (e.g. "482-910-374").
    let n = (u64::from_be_bytes([0, 0, 0, b[0], b[1], b[2], b[3], b[4]]) % 900_000_000) + 100_000_000;
    format!("{:03}-{:03}-{:03}", n / 1_000_000, (n / 1_000) % 1_000, n % 1_000)
}

pub fn default_hostname() -> String {
    #[cfg(unix)]
    {
        let mut buf = [0u8; 256];
        let rc = unsafe { libc::gethostname(buf.as_mut_ptr() as *mut libc::c_char, buf.len()) };
        if rc == 0 {
            let end = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
            if let Ok(raw) = std::str::from_utf8(&buf[..end]) {
                let cleaned = clean_hostname(raw);
                if !cleaned.is_empty() {
                    return cleaned;
                }
            }
        }
    }
    std::env::var("HOSTNAME")
        .or_else(|_| std::env::var("COMPUTERNAME"))
        .ok()
        .map(|s| clean_hostname(&s))
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "qlink-node".to_string())
}

fn clean_hostname(raw: &str) -> String {
    let trimmed = raw.trim();
    trimmed
        .strip_suffix(".local")
        .or_else(|| trimmed.strip_suffix(".lan"))
        .unwrap_or(trimmed)
        .trim()
        .to_string()
}

/// Persisted peer book remembering `(device_id, cert_fingerprint, last_lan_addrs)`.
/// Enables the UX: user enters a LAN IP once; later when outside the LAN, direct IP fails ->
/// automatically resolves saved `device_id` via Rendezvous and punches NAT!
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct KnownPeer {
    pub device_id: String,
    pub name: String,
    pub cert_fingerprint: String,
    pub last_lan_addrs: Vec<SocketAddr>,
    pub last_seen_unix: u64,
}

#[derive(Debug, Default, Serialize, Deserialize)]
pub struct KnownPeersBook {
    #[serde(skip)]
    path: Option<PathBuf>,
    pub peers: HashMap<String, KnownPeer>,
}

impl KnownPeersBook {
    pub fn load(dir: &Path) -> Self {
        let path = dir.join("peers.json");
        if let Ok(raw) = std::fs::read(&path) {
            if let Ok(mut book) = serde_json::from_slice::<Self>(&raw) {
                book.path = Some(path);
                return book;
            }
        }
        Self {
            path: Some(path),
            peers: HashMap::new(),
        }
    }

    pub fn save(&self) -> Result<()> {
        if let Some(ref path) = self.path {
            if let Some(parent) = path.parent() {
                std::fs::create_dir_all(parent)?;
            }
            std::fs::write(path, serde_json::to_vec_pretty(self)?)?;
        }
        Ok(())
    }

    pub fn upsert(
        &mut self,
        device_id: String,
        name: String,
        cert_fingerprint: String,
        lan_addr: Option<SocketAddr>,
    ) {
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        let entry = self
            .peers
            .entry(device_id.clone())
            .or_insert_with(|| KnownPeer {
                device_id,
                name: name.clone(),
                cert_fingerprint: cert_fingerprint.clone(),
                last_lan_addrs: Vec::new(),
                last_seen_unix: now,
            });
        if !name.is_empty() {
            entry.name = name;
        }
        if !cert_fingerprint.is_empty() {
            entry.cert_fingerprint = cert_fingerprint;
        }
        if let Some(addr) = lan_addr {
            if !entry.last_lan_addrs.contains(&addr) {
                entry.last_lan_addrs.insert(0, addr);
                entry.last_lan_addrs.truncate(4);
            }
        }
        entry.last_seen_unix = now;
    }

    pub fn find_by_ip(&self, ip: IpAddr) -> Option<&KnownPeer> {
        self.peers
            .values()
            .filter(|p| p.last_lan_addrs.iter().any(|a| a.ip() == ip))
            .max_by_key(|p| p.last_seen_unix)
    }

    pub fn find_by_id(&self, id: &str) -> Option<&KnownPeer> {
        self.peers.get(id)
    }
}

/// Collect real local non-loopback IPv4 addresses for LAN-first connection candidates.
pub fn local_lan_ipv4s() -> Vec<Ipv4Addr> {
    let mut addrs = Vec::new();

    // Primary outbound interface via non-sending UDP connect trick (works on all OSes).
    if let Ok(sock) = UdpSocket::bind("0.0.0.0:0") {
        if sock.connect("192.0.2.1:80").is_ok() {
            if let Ok(SocketAddr::V4(v4)) = sock.local_addr() {
                let ip = *v4.ip();
                if !ip.is_loopback() && !ip.is_unspecified() && !ip.is_link_local() {
                    addrs.push(ip);
                }
            }
        }
    }

    #[cfg(unix)]
    {
        unsafe {
            let mut ifap: *mut libc::ifaddrs = std::ptr::null_mut();
            if libc::getifaddrs(&mut ifap) == 0 && !ifap.is_null() {
                let mut cur = ifap;
                while !cur.is_null() {
                    let ifa = &*cur;
                    let flags = ifa.ifa_flags as i32;
                    let is_up = (flags & libc::IFF_UP) != 0;
                    let is_loopback = (flags & libc::IFF_LOOPBACK) != 0;
                    if is_up && !is_loopback && !ifa.ifa_addr.is_null() {
                        if (*ifa.ifa_addr).sa_family as i32 == libc::AF_INET {
                            let sin = &*(ifa.ifa_addr as *const libc::sockaddr_in);
                            let ip = Ipv4Addr::from(u32::from_be(sin.sin_addr.s_addr));
                            if !ip.is_loopback()
                                && !ip.is_unspecified()
                                && !ip.is_link_local()
                                && !addrs.contains(&ip)
                            {
                                addrs.push(ip);
                            }
                        }
                    }
                    cur = ifa.ifa_next;
                }
                libc::freeifaddrs(ifap);
            }
        }
    }

    addrs
}

fn is_cgnat_ipv4(ip: Ipv4Addr) -> bool {
    let oct = ip.octets();
    oct[0] == 100 && (oct[1] & 0xC0) == 64
}

pub fn is_lan_private_ipv4(ip: Ipv4Addr) -> bool {
    ip.is_private() || is_cgnat_ipv4(ip)
}

pub fn is_globally_routable_ipv4(ip: Ipv4Addr) -> bool {
    !ip.is_private()
        && !is_cgnat_ipv4(ip)
        && !ip.is_loopback()
        && !ip.is_link_local()
        && !ip.is_unspecified()
        && !ip.is_multicast()
        && !ip.is_broadcast()
        && !ip.is_documentation()
}

/// Partition local non-loopback IPv4 interfaces into `(private_lan_ipv4s, direct_public_ipv4s)`.
pub fn local_ipv4_partition() -> (Vec<Ipv4Addr>, Vec<Ipv4Addr>) {
    let mut lan = Vec::new();
    let mut public = Vec::new();
    for ip in local_lan_ipv4s() {
        if is_lan_private_ipv4(ip) {
            lan.push(ip);
        } else if is_globally_routable_ipv4(ip) {
            public.push(ip);
        }
    }
    (lan, public)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clean_hostname_strips_mdns_suffix() {
        assert_eq!(clean_hostname("macmini.local"), "macmini");
        assert_eq!(clean_hostname("office-pc.lan "), "office-pc");
        assert_eq!(clean_hostname("LabPC"), "LabPC");
        assert!(!default_hostname().is_empty());
    }

    #[test]
    fn ed25519_cert_sign_verify_and_256bit_pin_validation() {
        let id = NodeIdentity::generate(Some("test-dev".into()), Some("TestHost".into())).unwrap();
        assert_eq!(id.cert_fingerprint.len(), CERT_FINGERPRINT_HEX_LEN);

        // Ed25519 sign + verify against X.509 DER cert SPKI
        let msg = b"qlink-auth-v2-test-challenge";
        let sig = id.sign_ed25519(msg).unwrap();
        verify_cert_ed25519_signature(id.cert_der.as_ref(), msg, &sig).unwrap();
        assert!(verify_cert_ed25519_signature(id.cert_der.as_ref(), b"tampered", &sig).is_err());

        // Strict 256-bit PIN + >=14-char secret validation
        let secret = generate_access_secret();
        assert!(secret.len() >= MIN_ACCESS_SECRET_LEN);
        let full_pin = format_connection_pin(&id.cert_fingerprint, &secret);
        let parsed = parse_connection_pin(&full_pin, None).unwrap();
        assert_eq!(parsed.cert_fingerprint, id.cert_fingerprint);
        assert_eq!(parsed.access_secret, secret);

        // Reject truncated 12-char hash!
        assert!(parse_connection_pin("a7f39c214b8e-SuperSecretPass1234", None).is_err());
        // Reject <14-char secret!
        let short_pin = format!("{}-short13chars!", id.cert_fingerprint);
        assert!(parse_connection_pin(&short_pin, None).is_err());
        // Allow custom secret containing hyphens when >= 14 chars!
        let hyphen_pin = format!("{}-my-custom-pass-2026!", id.cert_fingerprint);
        let parsed2 = parse_connection_pin(&hyphen_pin, Some(&id.cert_fingerprint)).unwrap();
        assert_eq!(parsed2.access_secret, "my-custom-pass-2026!");
        // Reject mismatched pinned cert fingerprint!
        let wrong_fp = "0".repeat(64);
        assert!(parse_connection_pin(&hyphen_pin, Some(&wrong_fp)).is_err());
    }

    #[test]
    fn access_secret_manager_rotation_and_hmac_no_bypass() {
        let srv_id = NodeIdentity::generate(None, None).unwrap();
        let cli_id = NodeIdentity::generate(None, None).unwrap();
        let mgr = AccessSecretManager::in_memory(
            srv_id.cert_fingerprint.clone(),
            PinRotationPolicy::Hourly,
            None,
        )
        .unwrap();
        let snap1 = mgr.snapshot();
        assert!(snap1.expires_at_unix.is_some());

        let sn = [0x11u8; 32];
        let cn = [0x22u8; 32];
        let proof1 = compute_auth_hmac(
            &snap1.secret,
            &srv_id.cert_fingerprint,
            &cli_id.cert_fingerprint,
            &sn,
            &cn,
        );
        assert!(mgr.verify_hmac_proof(&cli_id.cert_fingerprint, &sn, &cn, &proof1));

        // Force rotate -> old secret MUST fail immediately even for same client!
        let snap2 = mgr.force_rotate();
        assert_ne!(snap1.secret, snap2.secret);
        assert!(!mgr.verify_hmac_proof(&cli_id.cert_fingerprint, &sn, &cn, &proof1));
        let proof2 = compute_auth_hmac(
            &snap2.secret,
            &srv_id.cert_fingerprint,
            &cli_id.cert_fingerprint,
            &sn,
            &cn,
        );
        assert!(mgr.verify_hmac_proof(&cli_id.cert_fingerprint, &sn, &cn, &proof2));

        // Permanent custom >=14-char secret works; <14-char rejected!
        assert!(mgr.set_policy(PinRotationPolicy::Permanent, Some("too-short".into())).is_err());
        let snap3 = mgr
            .set_policy(
                PinRotationPolicy::Permanent,
                Some("QLink-Permanent-2026!".into()),
            )
            .unwrap();
        assert!(snap3.expires_at_unix.is_none());
        assert_eq!(snap3.secret, "QLink-Permanent-2026!");

        // Timed quick-connect grants (1h / 1d / 7d / 30d / permanent) coexist independently!
        let g_1h = mgr.issue_grant(AccessGrantDuration::OneHour);
        let g_1w = mgr.issue_grant(AccessGrantDuration::OneWeek);
        let g_perm = mgr.issue_grant(AccessGrantDuration::Permanent);
        assert_eq!(mgr.active_grants_count(), 3);
        assert!(g_1h.expires_at_unix.is_some());
        assert!(g_1w.expires_at_unix.unwrap() > g_1h.expires_at_unix.unwrap());
        assert!(g_perm.expires_at_unix.is_none());

        let p_1h = compute_auth_hmac(&g_1h.secret, &srv_id.cert_fingerprint, &cli_id.cert_fingerprint, &sn, &cn);
        let p_perm = compute_auth_hmac(&g_perm.secret, &srv_id.cert_fingerprint, &cli_id.cert_fingerprint, &sn, &cn);
        assert!(mgr.verify_hmac_proof(&cli_id.cert_fingerprint, &sn, &cn, &p_1h));
        assert!(mgr.verify_hmac_proof(&cli_id.cert_fingerprint, &sn, &cn, &p_perm));

        // Expired grant MUST be rejected immediately!
        {
            let mut st = mgr.state.write();
            st.issued_grants[0].expires_at_unix = Some(1);
        }
        assert!(!mgr.verify_hmac_proof(&cli_id.cert_fingerprint, &sn, &cn, &p_1h));
        assert!(mgr.verify_hmac_proof(&cli_id.cert_fingerprint, &sn, &cn, &p_perm));
        assert_eq!(mgr.active_grants_count(), 2);

        // Revoking all grants invalidates permanent grant immediately!
        let _ = mgr.revoke_all_grants();
        assert_eq!(mgr.active_grants_count(), 0);
        assert!(!mgr.verify_hmac_proof(&cli_id.cert_fingerprint, &sn, &cn, &p_perm));

        // IPv4 public/private classification sanity
        assert!(is_lan_private_ipv4(Ipv4Addr::new(192, 168, 1, 20)));
        assert!(is_lan_private_ipv4(Ipv4Addr::new(100, 64, 0, 5)));
        assert!(!is_globally_routable_ipv4(Ipv4Addr::new(192, 168, 1, 20)));
        assert!(is_globally_routable_ipv4(Ipv4Addr::new(47, 100, 20, 30)));
    }
}
