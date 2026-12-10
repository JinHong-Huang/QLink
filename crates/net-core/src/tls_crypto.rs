//! Encrypted QUIC (TLS 1.3 via `rustls` + `ring`) configuration and SPKI/cert fingerprint pinning.
//!
//! Works across x86_64, ARM64, and LoongArch64 (`ring` natively supports `loongarch64`).

use std::sync::Arc;
use std::time::Duration;

use anyhow::Result;
use qlink_proto::ALPN_QLINK;
use quinn::crypto::rustls::{QuicClientConfig, QuicServerConfig};
use quinn::{ClientConfig, EndpointConfig, ServerConfig, TransportConfig, VarInt};
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::server::danger::{ClientCertVerified, ClientCertVerifier};
use rustls::{DigitallySignedStruct, DistinguishedName, SignatureScheme};

use crate::identity::{
    NodeIdentity, cert_sha256_hex, extract_ed25519_pubkey_from_cert_der,
    validate_cert_fingerprint_256,
};

/// Shared QUIC transport tuning used by BOTH Encrypted QUIC and Plaintext QUIC.
pub fn build_transport_config() -> Arc<TransportConfig> {
    let mut cfg = TransportConfig::default();
    // Enable RFC 9221 Unreliable Datagram Extension (UDP Extension).
    cfg.datagram_receive_buffer_size(Some(4 * 1024 * 1024));
    cfg.datagram_send_buffer_size(4 * 1024 * 1024);

    // Keep NAT mappings alive & detect dead links quickly.
    cfg.max_idle_timeout(Some(Duration::from_secs(30).try_into().unwrap()));
    cfg.keep_alive_interval(Some(Duration::from_secs(8)));

    // Generous stream concurrency for Desktop + File + SSH + multiple TCP tunnels.
    cfg.max_concurrent_bidi_streams(VarInt::from_u32(256));
    cfg.max_concurrent_uni_streams(VarInt::from_u32(256));
    cfg.stream_receive_window(VarInt::from_u32(8 * 1024 * 1024));
    cfg.receive_window(VarInt::from_u32(32 * 1024 * 1024));
    cfg.send_window(32 * 1024 * 1024);

    let mut bbr = quinn::congestion::BbrConfig::default();
    bbr.initial_window(128 * 1024);
    cfg.congestion_controller_factory(Arc::new(bbr));

    Arc::new(cfg)
}

/// Endpoint config with QUIC GREASE bit disabled so first-byte UDP demultiplexing
/// (`0x40..0x7F` / `0xC0..0xFF`) is guaranteed collision-free with STUN (`0x00..0x03`)
/// and Plaintext QUIC (`0x10`).
pub fn build_endpoint_config() -> EndpointConfig {
    let mut cfg = EndpointConfig::default();
    cfg.grease_quic_bit(false);
    cfg
}

pub fn build_encrypted_server_config(identity: &NodeIdentity) -> Result<ServerConfig> {
    #[allow(deprecated)]
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let client_verifier = Arc::new(MandatoryEd25519ClientCertVerifier {
        provider: provider.clone(),
    });
    let mut tls = rustls::ServerConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&rustls::version::TLS13])?
        .with_client_cert_verifier(client_verifier)
        .with_single_cert(vec![identity.cert_der.clone()], identity.private_key_der())?;
    tls.alpn_protocols = vec![ALPN_QLINK.to_vec()];
    tls.max_early_data_size = 0;

    let quic_crypto = QuicServerConfig::try_from(tls)?;
    let mut server_cfg = ServerConfig::with_crypto(Arc::new(quic_crypto));
    server_cfg.transport_config(build_transport_config());
    Ok(server_cfg)
}

pub fn build_encrypted_client_config(
    identity: &NodeIdentity,
    expected_fingerprint: Option<String>,
) -> Result<ClientConfig> {
    #[allow(deprecated)]
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let expected = match expected_fingerprint {
        Some(fp) => Some(validate_cert_fingerprint_256(&fp)?),
        None => None,
    };
    let verifier = Arc::new(FingerprintVerifier {
        expected,
        provider: provider.clone(),
    });
    let mut tls = rustls::ClientConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&rustls::version::TLS13])?
        .dangerous()
        .with_custom_certificate_verifier(verifier)
        .with_client_auth_cert(vec![identity.cert_der.clone()], identity.private_key_der())?;
    tls.alpn_protocols = vec![ALPN_QLINK.to_vec()];

    let quic_crypto = QuicClientConfig::try_from(tls)?;
    let mut client_cfg = ClientConfig::new(Arc::new(quic_crypto));
    client_cfg.transport_config(build_transport_config());
    Ok(client_cfg)
}

/// Server-side mTLS verifier requiring every client to present a valid Ed25519 certificate
/// and prove private-key possession via TLS 1.3 `CertificateVerify`.
#[derive(Debug)]
struct MandatoryEd25519ClientCertVerifier {
    provider: Arc<rustls::crypto::CryptoProvider>,
}

impl ClientCertVerifier for MandatoryEd25519ClientCertVerifier {
    fn root_hint_subjects(&self) -> &[DistinguishedName] {
        &[]
    }

    fn offer_client_auth(&self) -> bool {
        true
    }

    fn client_auth_mandatory(&self) -> bool {
        true
    }

    fn verify_client_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _now: UnixTime,
    ) -> std::result::Result<ClientCertVerified, rustls::Error> {
        extract_ed25519_pubkey_from_cert_der(end_entity.as_ref()).map_err(|e| {
            rustls::Error::General(format!("invalid client Ed25519 certificate: {e}"))
        })?;
        Ok(ClientCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> std::result::Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls12_signature(
            message,
            cert,
            dss,
            &self.provider.signature_verification_algorithms,
        )
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> std::result::Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(
            message,
            cert,
            dss,
            &self.provider.signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.provider
            .signature_verification_algorithms
            .supported_schemes()
    }
}

#[derive(Debug)]
struct FingerprintVerifier {
    expected: Option<String>,
    provider: Arc<rustls::crypto::CryptoProvider>,
}

impl ServerCertVerifier for FingerprintVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> std::result::Result<ServerCertVerified, rustls::Error> {
        let Some(ref want) = self.expected else {
            return Err(rustls::Error::General(
                "missing mandatory 256-bit server certificate fingerprint pin".to_string(),
            ));
        };
        let actual = cert_sha256_hex(end_entity.as_ref());
        if &actual != want {
            return Err(rustls::Error::General(format!(
                "certificate fingerprint mismatch: expected {want}, got {actual}"
            )));
        }
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> std::result::Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls12_signature(
            message,
            cert,
            dss,
            &self.provider.signature_verification_algorithms,
        )
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> std::result::Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(
            message,
            cert,
            dss,
            &self.provider.signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.provider
            .signature_verification_algorithms
            .supported_schemes()
    }
}
