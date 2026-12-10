use std::net::SocketAddr;

use anyhow::Result;
use clap::Parser;
use qlink_net::RendezvousServer;
use qlink_proto::DEFAULT_RENDEZVOUS_UDP_PORT;
use qlink_proto::channel::TransportMode;
use qlink_proto::signaling::SelfHostedConfig;

#[derive(Parser, Debug)]
#[command(
    name = "qlink-rendezvous",
    about = "Self-hosted single-port STUN + Signaling + Blind UDP Relay server for QLink"
)]
struct Args {
    /// UDP bind address (default 0.0.0.0:21115)
    #[arg(long, default_value_t = format!("0.0.0.0:{DEFAULT_RENDEZVOUS_UDP_PORT}"))]
    bind: String,

    /// Optional access key to prevent unauthorized third-party use
    #[arg(long, env = "QLINK_SERVER_KEY", default_value = "")]
    key: String,

    /// Disable blind UDP relay fallback (allow signaling + STUN hole punching only)
    #[arg(long, default_value_t = false)]
    no_relay: bool,

    /// Optional public host:port used to print a one-click `qlink://...` share code at startup
    #[arg(long)]
    public_addr: Option<String>,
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
    let allow_relay = !args.no_relay;

    let srv = RendezvousServer::bind(bind_addr, args.key.clone(), allow_relay).await?;
    tracing::info!(
        listen = %srv.local_addr(),
        relay = allow_relay,
        key_protected = !args.key.is_empty(),
        "qlink-rendezvous started (STUN + Signaling + Relay on single UDP port)"
    );

    if let Some(pub_addr) = args.public_addr {
        let cfg = SelfHostedConfig {
            rendezvous: pub_addr,
            server_key: args.key,
            default_mode: TransportMode::QuicEncrypted,
            allow_relay,
        };
        if let Ok(code) = cfg.to_share_code() {
            println!("一键分享配置码: {code}");
        }
    }

    srv.run().await
}
