//! The relay every reachable gctd can host: an iroh-relay server inside the
//! daemon, so gct users don't depend on anyone else's infrastructure.
//!
//!   TCP <port>   HTTPS relay (websocket), self-signed cert, dialers pin it
//!   UDP <port>   QUIC address discovery: "what's my public address?"
//!
//! Relays only shuffle end-to-end encrypted QUIC packets; they can't read
//! them. The relay's own TLS uses the same PQ-only key exchange.

use std::net::{IpAddr, Ipv6Addr, SocketAddr};
use std::num::NonZeroU32;
use std::path::Path;
use std::sync::Arc;

use iroh_relay::server::{
    CertConfig, ClientRateLimit, QuicConfig, RelayConfig, Server, ServerConfig, TlsConfig,
};
use rustls::crypto::CryptoProvider;
use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};

use crate::keys;
use crate::ticket::RelaySpec;
use crate::util::interface_ips;

// Strangers can relay through us too; cap what one client can push.
const CLIENT_BYTES_PER_SEC: u32 = 4 << 20;
const CLIENT_BURST_BYTES: u32 = 16 << 20;

pub struct RelayHost {
    // Held so the relay lives as long as the node.
    _server: Server,
    pub specs: Vec<RelaySpec>,
}

pub async fn spawn(
    dir: &Path,
    port: u16,
    hosts: &[String],
    provider: Arc<CryptoProvider>,
) -> Result<RelayHost, String> {
    let qad_port = port;
    let cert = keys::relay_cert(dir).map_err(|e| e.to_string())?;
    let pin = cert.pin();

    let tls = rustls::ServerConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&rustls::version::TLS13])
        .map_err(|e| e.to_string())?
        .with_no_client_auth()
        .with_single_cert(
            vec![CertificateDer::from(cert.cert.clone())],
            PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(cert.key.clone())),
        )
        .map_err(|e| e.to_string())?;

    let any = IpAddr::V6(Ipv6Addr::UNSPECIFIED);
    // Plain HTTP only serves captive-portal probes; keep it off the network.
    let mut relay = RelayConfig::new(SocketAddr::from(([127, 0, 0, 1], 0)));
    relay.tls = Some(TlsConfig::new(
        SocketAddr::new(any, port),
        CertConfig::Manual { server_config: tls.clone() },
    ));
    let mut limit = ClientRateLimit::new(NonZeroU32::new(CLIENT_BYTES_PER_SEC).expect("nonzero"));
    limit.max_burst_bytes = NonZeroU32::new(CLIENT_BURST_BYTES);
    relay.limits.client_rx = Some(limit);

    let mut quic = QuicConfig::new(SocketAddr::new(any, qad_port));
    quic.server_config = Some(tls);
    let mut config = ServerConfig::default();
    config.relay = Some(relay);
    config.quic = Some(quic);
    let server = Server::spawn(config)
        .await
        .map_err(|e| format!("relay on {port}: {e}"))?;

    let specs = advertised(hosts, port)
        .into_iter()
        .filter_map(|url| Some(RelaySpec { url: url.parse().ok()?, pin, qad_port }))
        .collect();
    Ok(RelayHost { _server: server, specs })
}

// Where dialers find the relay: the hosts we were told, else our IPv4
// interface addresses (a VPS's public IP is usually one of them). IPv6
// literals are out: iroh's relay client can't make a TLS name of one, so a
// v6-only relay needs a DNS name in relay_hosts.
fn advertised(hosts: &[String], port: u16) -> Vec<String> {
    if !hosts.is_empty() {
        return hosts.iter().map(|h| format!("https://{h}:{port}")).collect();
    }
    interface_ips()
        .into_iter()
        .filter(IpAddr::is_ipv4)
        .map(|ip| format!("https://{ip}:{port}"))
        .collect()
}
