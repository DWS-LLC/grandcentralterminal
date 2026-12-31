//! A gct node: one iroh endpoint per process.
//!
//!   Serve   gctd. Admits peers (auth.rs), then routes each stream by its
//!           first byte:
//!             GCT     ─► fd on the accept queue, for the Swift server
//!             TUNNEL  ─► TCP to localhost:<port> on this machine
//!   Client  canvas and CLI. Dials tickets; keeps one admitted connection
//!           per (daemon, token) and opens streams on it.
//!
//! gctd is both: it serves its session and dials its peers.

use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::os::fd::RawFd;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, RwLock};
use std::time::Duration;

use iroh::endpoint::{Connection, Incoming, presets};
use iroh::{Endpoint, EndpointId, RelayMode};
use iroh_relay::tls::CaTlsConfig;
use iroh_relay::{RelayConfig, RelayMap, RelayQuicConfig};
use rustls::crypto::CryptoProvider;
use rustls::crypto::aws_lc_rs::{default_provider, kx_group};
use tokio::io::AsyncReadExt;
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{Notify, mpsc};
use tokio::task::JoinHandle;
use tokio::time::timeout;

use crate::auth;
use crate::bridge;
use crate::keys::{self, Identity};
use crate::pins::Pins;
use crate::relay::{self, RelayHost};
use crate::ticket::{RelaySpec, Ticket};
use crate::util::interface_ips;
use crate::web::{self, CertSource, Door, Gatekeeper, Web};

const ALPN: &[u8] = b"gct/1";
const KIND_GCT: u8 = 1;
const KIND_TUNNEL: u8 = 2;
const CLOSE_TOKEN_CHANGED: u32 = 1;
const CLOSE_DENIED: u32 = 2;
const CONNECT_TIMEOUT: Duration = Duration::from_secs(20);
const INBOX_DEPTH: usize = 64;

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Mode {
    Serve,
    Client,
}

pub struct Options {
    pub dir: PathBuf,
    pub mode: Mode,
    pub port: u16,
    pub relay_port: u16,
    pub relay_hosts: Vec<String>,
    pub relays: Vec<RelaySpec>,
}

pub struct Arrival {
    pub fd: RawFd,
    // Who: an endpoint id, or "web <address>".
    pub peer: String,
}

pub struct Node {
    endpoint: Endpoint,
    identity: Arc<Identity>,
    pins: Arc<Pins>,
    gate: Arc<Gate>,
    inbox: Mutex<mpsc::Receiver<Arrival>>,
    dialed: Mutex<HashMap<(EndpointId, String), Connection>>,
    forwards: Mutex<HashMap<u16, JoinHandle<()>>>,
    // Relays a ticket of ours advertises: our own first, then configured
    // ones, then those learned from tickets we dialed.
    home: Mutex<Vec<RelaySpec>>,
    _relay: Option<RelayHost>,
    dir: PathBuf,
    // Taken on stop, so next_arrival sees the inbox close.
    arrivals: Mutex<Option<mpsc::Sender<Arrival>>>,
    web: Mutex<Option<Web>>,
}

// The serve side's door: the current token, and who came in with it.
#[derive(Default)]
struct Gate {
    token: RwLock<String>,
    admitted: Mutex<Vec<Connection>>,
    // Fired on every token change; web sessions hang up on it.
    revoked: Notify,
}

impl Gate {
    fn token(&self) -> String {
        self.token.read().expect("token lock").clone()
    }

    fn admit(&self, conn: Connection) {
        let mut list = self.admitted.lock().expect("admitted lock");
        list.retain(|c| c.close_reason().is_none());
        list.push(conn);
    }

    // A new token revokes the old one: everyone who used it reconnects.
    fn replace(&self, token: String) {
        *self.token.write().expect("token lock") = token;
        for conn in self.admitted.lock().expect("admitted lock").drain(..) {
            conn.close(CLOSE_TOKEN_CHANGED.into(), b"token changed");
        }
        self.revoked.notify_waiters();
    }
}

impl Gatekeeper for Gate {
    fn has_token(&self) -> bool {
        !self.token.read().expect("token lock").is_empty()
    }

    fn admits(&self, offered: &[u8]) -> bool {
        auth::token_ok(offered, &self.token())
    }

    fn revoked(&self) -> &Notify {
        &self.revoked
    }
}

// X25519MLKEM768 and nothing else: a peer that can't do post-quantum key
// exchange fails the handshake instead of quietly falling back.
fn pq_only() -> Arc<CryptoProvider> {
    let mut p = default_provider();
    p.kx_groups = vec![kx_group::X25519MLKEM768];
    Arc::new(p)
}

fn relay_config(r: &RelaySpec) -> RelayConfig {
    let qad = (r.qad_port != 0).then(|| RelayQuicConfig::new(r.qad_port));
    RelayConfig::new(r.url.clone(), qad)
}

impl Node {
    pub async fn start(opts: Options) -> Result<Arc<Node>, String> {
        // No dir: a dialer, which needs no lasting identity.
        let keyless = opts.dir.as_os_str().is_empty();
        if keyless && opts.mode == Mode::Serve {
            return Err("serving needs a key directory".into());
        }
        let loaded = if keyless { keys::ephemeral() } else { keys::load(&opts.dir) };
        let identity = Arc::new(loaded.map_err(|e| format!("keys in {}: {e}", opts.dir.display()))?);
        let provider = pq_only();
        let pins = Arc::new(Pins::default());
        for r in &opts.relays {
            pins.add(r.pin);
        }

        let map: RelayMap = opts.relays.iter().map(relay_config).collect();
        let mut builder = Endpoint::builder(presets::Empty)
            .secret_key(identity.secret.clone())
            .crypto_provider(provider.clone())
            .relay_mode(RelayMode::Custom(map))
            .ca_tls_config(CaTlsConfig::custom_server_cert_verifier(pins.verifier_builder()));
        if opts.mode == Mode::Serve {
            builder = builder
                .alpns(vec![ALPN.to_vec()])
                .clear_ip_transports()
                .bind_addr(SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), opts.port))
                .map_err(|e| e.to_string())?
                .bind_addr(SocketAddr::new(IpAddr::V6(Ipv6Addr::UNSPECIFIED), opts.port))
                .map_err(|e| e.to_string())?;
        }
        let endpoint = builder.bind().await.map_err(|e| format!("bind udp {}: {e}", opts.port))?;

        // Our own relay goes first in our tickets, and becomes a home relay.
        let mut home = Vec::new();
        let mut hosted = None;
        if opts.mode == Mode::Serve && opts.relay_port != 0 {
            let r = relay::spawn(&opts.dir, opts.relay_port, &opts.relay_hosts, provider).await?;
            for spec in &r.specs {
                pins.add(spec.pin);
                endpoint.insert_relay(spec.url.clone(), Arc::new(relay_config(spec))).await;
            }
            home.extend(r.specs.iter().cloned());
            hosted = Some(r);
        }
        home.extend(opts.relays);

        let (tx, rx) = mpsc::channel(INBOX_DEPTH);
        let node = Arc::new(Node {
            endpoint,
            identity,
            pins,
            gate: Arc::new(Gate::default()),
            inbox: Mutex::new(rx),
            dialed: Mutex::new(HashMap::new()),
            forwards: Mutex::new(HashMap::new()),
            home: Mutex::new(home),
            _relay: hosted,
            dir: opts.dir,
            arrivals: Mutex::new(Some(tx.clone())),
            web: Mutex::new(None),
        });
        if opts.mode == Mode::Serve {
            tokio::spawn(accept_loop(node.endpoint.clone(), node.identity.clone(), node.gate.clone(), tx));
        }
        Ok(node)
    }

    pub fn ticket(&self) -> Ticket {
        let mut addrs: Vec<SocketAddr> = self.endpoint.addr().ip_addrs().copied().collect();
        // Fresh endpoint, nothing discovered yet: list our interfaces.
        if addrs.is_empty() {
            let bound = self.endpoint.bound_sockets();
            for ip in interface_ips() {
                if let Some(s) = bound.iter().find(|s| s.is_ipv4() == ip.is_ipv4()) {
                    addrs.push(SocketAddr::new(ip, s.port()));
                }
            }
        }
        Ticket {
            id: self.endpoint.id(),
            identity: self.identity.pq_hash(),
            relays: self.home.lock().expect("home lock").clone(),
            addrs,
        }
    }

    pub fn set_token(&self, token: String) {
        self.gate.replace(token);
    }

    pub async fn add_relays(&self, specs: Vec<RelaySpec>) {
        for r in &specs {
            self.pins.add(r.pin);
            self.endpoint.insert_relay(r.url.clone(), Arc::new(relay_config(r))).await;
        }
        let mut home = self.home.lock().expect("home lock");
        for r in specs {
            if !home.contains(&r) {
                home.push(r);
            }
        }
    }

    // Blocks the calling (non-runtime) thread until a peer opens a session
    // stream. None once the node has stopped.
    pub fn next_arrival(&self) -> Option<Arrival> {
        self.inbox.lock().expect("inbox lock").blocking_recv()
    }

    pub async fn dial(&self, t: &Ticket, token: &str) -> Result<RawFd, String> {
        let conn = self.connection(t, token).await?;
        let (mut send, recv) = conn.open_bi().await.map_err(|e| e.to_string())?;
        send.write_all(&[KIND_GCT]).await.map_err(|e| e.to_string())?;
        bridge::hand_off(send, recv).map_err(|e| e.to_string())
    }

    // localhost:<local> here ─► localhost:<remote_port> on the daemon.
    // `want` is the local port to listen on; 0 = any free one.
    pub async fn forward(self: &Arc<Self>, t: Ticket, token: String, remote_port: u16, want: u16) -> Result<u16, String> {
        self.connection(&t, &token).await?;
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, want)).await.map_err(|e| e.to_string())?;
        let local = listener.local_addr().map_err(|e| e.to_string())?.port();

        let node = self.clone();
        let task = tokio::spawn(async move {
            while let Ok((sock, _)) = listener.accept().await {
                let node = node.clone();
                let (t, token) = (t.clone(), token.clone());
                tokio::spawn(async move {
                    let Ok(conn) = node.connection(&t, &token).await else { return };
                    let Ok((mut send, recv)) = conn.open_bi().await else { return };
                    let header = [KIND_TUNNEL, (remote_port >> 8) as u8, remote_port as u8];
                    if send.write_all(&header).await.is_err() {
                        return;
                    }
                    bridge::splice(sock, send, recv).await;
                });
            }
        });
        self.forwards.lock().expect("forwards lock").insert(local, task);
        Ok(local)
    }

    pub fn unforward(&self, local: u16) {
        if let Some(task) = self.forwards.lock().expect("forwards lock").remove(&local) {
            task.abort();
        }
    }

    // The browser door on TCP `port`; returns its cert's SHA-256.
    pub async fn open_web(&self, port: u16, cert: CertSource) -> Result<String, String> {
        if self.dir.as_os_str().is_empty() {
            return Err("the web door needs a key directory".into());
        }
        let Some(arrivals) = self.arrivals.lock().expect("arrivals lock").clone() else {
            return Err("node stopped".into());
        };

        let door = Door { gate: self.gate.clone(), arrivals };
        let w = web::open(&self.dir, port, cert, pq_only(), door).await?;
        let fingerprint = w.fingerprint.clone();
        *self.web.lock().expect("web lock") = Some(w);
        Ok(fingerprint)
    }

    pub async fn stop(&self) {
        for (_, task) in self.forwards.lock().expect("forwards lock").drain() {
            task.abort();
        }
        self.web.lock().expect("web lock").take();
        self.arrivals.lock().expect("arrivals lock").take();
        self.endpoint.close().await;
    }

    // One admitted connection per (daemon, token); a dead one is replaced.
    async fn connection(&self, t: &Ticket, token: &str) -> Result<Connection, String> {
        let key = (t.id, token.to_string());
        if let Some(c) = self.dialed.lock().expect("dialed lock").get(&key) {
            if c.close_reason().is_none() {
                return Ok(c.clone());
            }
        }

        // The daemon's relays are how we reach it, and may become our home
        // relay too: learn them, and advertise them in our own ticket.
        self.add_relays(t.relays.clone()).await;

        let conn = timeout(CONNECT_TIMEOUT, self.endpoint.connect(t.endpoint_addr(), ALPN))
            .await
            .map_err(|_| "unreachable (timed out)".to_string())?
            .map_err(|e| format!("connect: {e}"))?;
        if let Err(e) = auth::prove(&conn, &t.identity, token).await {
            conn.close(CLOSE_DENIED.into(), b"auth failed");
            return Err(e.to_string());
        }

        self.dialed.lock().expect("dialed lock").insert(key, conn.clone());
        Ok(conn)
    }
}

async fn accept_loop(endpoint: Endpoint, me: Arc<Identity>, gate: Arc<Gate>, tx: mpsc::Sender<Arrival>) {
    while let Some(incoming) = endpoint.accept().await {
        let (me, gate, tx) = (me.clone(), gate.clone(), tx.clone());
        tokio::spawn(async move {
            if let Err(e) = serve_peer(incoming, &me, &gate, tx).await {
                eprintln!("[gctnet] peer: {e}");
            }
        });
    }
}

async fn serve_peer(incoming: Incoming, me: &Identity, gate: &Gate, tx: mpsc::Sender<Arrival>) -> Result<(), String> {
    let conn = incoming
        .accept()
        .map_err(|e| e.to_string())?
        .await
        .map_err(|e| e.to_string())?;
    let peer = conn.remote_id();

    if let Err(e) = auth::admit(&conn, me, &gate.token()).await {
        conn.close(CLOSE_DENIED.into(), b"auth failed");
        return Err(format!("{}: {e}", peer.fmt_short()));
    }
    gate.admit(conn.clone());

    while let Ok((send, mut recv)) = conn.accept_bi().await {
        let tx = tx.clone();
        tokio::spawn(async move {
            let Ok(kind) = recv.read_u8().await else { return };
            match kind {
                KIND_GCT => {
                    let Ok(fd) = bridge::hand_off(send, recv) else { return };
                    // Nobody accepting (daemon going down): drop the stream.
                    if tx.send(Arrival { fd, peer: peer.to_string() }).await.is_err() {
                        unsafe { libc::close(fd) };
                    }
                }
                KIND_TUNNEL => {
                    let Ok(port) = recv.read_u16().await else { return };
                    let Some(sock) = localhost(port).await else { return };
                    bridge::splice(sock, send, recv).await;
                }
                _ => {}
            }
        });
    }
    Ok(())
}

// Dev servers bind 127.0.0.1 or ::1, rarely both. Try each.
async fn localhost(port: u16) -> Option<TcpStream> {
    if let Ok(s) = TcpStream::connect((Ipv4Addr::LOCALHOST, port)).await {
        return Some(s);
    }
    TcpStream::connect((Ipv6Addr::LOCALHOST, port)).await.ok()
}

#[cfg(test)]
mod tests {
    use std::io::{Read, Write};
    use std::os::fd::FromRawFd;
    use std::os::unix::net::UnixStream;

    use tokio::io::AsyncWriteExt;

    use super::*;

    const TOKEN: &str = "s3cret-token";
    const LOOPBACK: Ipv4Addr = Ipv4Addr::LOCALHOST;

    fn scratch() -> PathBuf {
        let mut name = [0u8; 8];
        aws_lc_rs::rand::fill(&mut name).unwrap();
        let dir = std::env::temp_dir().join(format!("gctnet-test-{}", crate::ticket::hex(&name)));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    async fn node(mode: Mode, relay_port: u16, relays: Vec<RelaySpec>) -> Arc<Node> {
        // Dialers run keyless, as the canvas and the CLI do.
        let dir = if mode == Mode::Client { PathBuf::new() } else { scratch() };
        let opts = Options { dir, mode, port: 0, relay_port, relay_hosts: vec![LOOPBACK.to_string()], relays };
        Node::start(opts).await.unwrap()
    }

    // Loopback only: the macOS firewall drops what a freshly built test
    // binary is sent on a LAN address, and the dial just times out.
    fn ticket(s: &Node) -> Ticket {
        let mut t = s.ticket();
        t.addrs = s
            .endpoint
            .bound_sockets()
            .iter()
            .filter(|a| a.is_ipv4())
            .map(|a| SocketAddr::new(LOOPBACK.into(), a.port()))
            .collect();
        t
    }

    async fn served() -> Arc<Node> {
        let s = node(Mode::Serve, 0, vec![]).await;
        s.set_token(TOKEN.into());
        s
    }

    async fn arrival(s: &Arc<Node>) -> UnixStream {
        let s = s.clone();
        let a = tokio::task::spawn_blocking(move || s.next_arrival()).await.unwrap().unwrap();
        unsafe { UnixStream::from_raw_fd(a.fd) }
    }

    // Blocking unix I/O off the runtime threads.
    async fn exchange(mut a: UnixStream, mut b: UnixStream, msg: &'static [u8]) -> Vec<u8> {
        tokio::task::spawn_blocking(move || {
            a.write_all(msg).unwrap();
            let mut got = vec![0; msg.len()];
            b.read_exact(&mut got).unwrap();
            got
        })
        .await
        .unwrap()
    }

    // ── Web door ──────────────────────────────────────────────────────

    type Tls = tokio_rustls::client::TlsStream<TcpStream>;

    const WS_TEXT: u8 = 1;
    const WS_BINARY: u8 = 2;
    const WS_CLOSE: u8 = 8;

    async fn web_door(s: &Arc<Node>) -> u16 {
        let probe = std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let port = probe.local_addr().unwrap().port();
        drop(probe);
        s.open_web(port, CertSource::SelfSigned).await.unwrap();
        port
    }

    // Trusts the door's self-signed cert by pin, as a user who checked the
    // fingerprint would.
    async fn web_client(s: &Node, port: u16, provider: Arc<CryptoProvider>) -> std::io::Result<Tls> {
        let pins = Arc::new(Pins::default());
        pins.add(crate::util::sha256(&std::fs::read(s.dir.join("web.der")).unwrap()));
        let verifier = (pins.verifier_builder())(provider.clone()).unwrap();
        let config = rustls::ClientConfig::builder_with_provider(provider)
            .with_protocol_versions(&[&rustls::version::TLS13])
            .unwrap()
            .dangerous()
            .with_custom_certificate_verifier(verifier)
            .with_no_client_auth();
        let tcp = TcpStream::connect((LOOPBACK, port)).await?;
        let name = rustls::pki_types::ServerName::try_from("localhost").unwrap();
        tokio_rustls::TlsConnector::from(Arc::new(config)).connect(name, tcp).await
    }

    async fn head(t: &mut Tls) -> String {
        let mut got = Vec::new();
        let mut b = [0u8; 1];
        while !got.ends_with(b"\r\n\r\n") {
            t.read_exact(&mut b).await.unwrap();
            got.push(b[0]);
        }
        String::from_utf8(got).unwrap()
    }

    async fn ws_open(s: &Node, port: u16, origin: &str) -> (Tls, String) {
        let mut t = web_client(s, port, pq_only()).await.unwrap();
        let req = format!(
            "GET /ws HTTP/1.1\r\nHost: localhost:{port}\r\nOrigin: {origin}\r\nUpgrade: websocket\r\n\
             Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
        );
        t.write_all(req.as_bytes()).await.unwrap();
        let h = head(&mut t).await;
        (t, h)
    }

    async fn ws_login(s: &Node, port: u16, token: &str) -> Tls {
        let (mut t, h) = ws_open(s, port, &format!("https://localhost:{port}")).await;
        assert!(h.starts_with("HTTP/1.1 101"), "{h}");
        // RFC 6455's own example key and answer.
        assert!(h.contains("s3pPLMBiTxaQ9kYGzzhZRbK+xOo="), "{h}");
        ws_send(&mut t, WS_TEXT, token.as_bytes()).await;
        t
    }

    // Client frames are masked; a zero mask keeps the payload readable.
    async fn ws_send(t: &mut Tls, op: u8, payload: &[u8]) {
        assert!(payload.len() < 126);
        let mut f = vec![0x80 | op, 0x80 | payload.len() as u8, 0, 0, 0, 0];
        f.extend_from_slice(payload);
        t.write_all(&f).await.unwrap();
    }

    async fn ws_recv(t: &mut Tls) -> (u8, Vec<u8>) {
        let mut h = [0u8; 2];
        t.read_exact(&mut h).await.unwrap();
        let len = match h[1] & 0x7f {
            126 => t.read_u16().await.unwrap() as usize,
            127 => t.read_u64().await.unwrap() as usize,
            n => n as usize,
        };
        let mut p = vec![0; len];
        t.read_exact(&mut p).await.unwrap();
        (h[0] & 0x0f, p)
    }

    async fn ws_close_code(t: &mut Tls) -> u16 {
        let (op, p) = ws_recv(t).await;
        assert_eq!(op, WS_CLOSE);
        u16::from_be_bytes([p[0], p[1]])
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn web_serves_the_page() {
        let s = served().await;
        let port = web_door(&s).await;
        let mut t = web_client(&s, port, pq_only()).await.unwrap();
        t.write_all(b"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n").await.unwrap();
        let mut got = String::new();
        t.read_to_string(&mut got).await.unwrap();
        assert!(got.starts_with("HTTP/1.1 200 OK"), "{got}");
        assert!(got.contains("Content-Security-Policy"));
        assert!(got.contains("/xterm.js"));
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn web_login_bridges_frames() {
        let s = served().await;
        let port = web_door(&s).await;
        let mut t = ws_login(&s, port, TOKEN).await;
        assert_eq!(ws_recv(&mut t).await, (WS_TEXT, b"ok".to_vec()));

        let mut daemon = arrival(&s).await;
        ws_send(&mut t, WS_BINARY, b"ping").await;
        let got = tokio::task::spawn_blocking(move || {
            let mut got = [0u8; 4];
            daemon.read_exact(&mut got).unwrap();
            daemon.write_all(b"pong").unwrap();
            got
        })
        .await
        .unwrap();
        assert_eq!(&got, b"ping");
        assert_eq!(ws_recv(&mut t).await, (WS_BINARY, b"pong".to_vec()));
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn web_wrong_token_is_denied() {
        let s = served().await;
        let port = web_door(&s).await;
        let mut t = ws_login(&s, port, "guess").await;
        assert_eq!(ws_close_code(&mut t).await, 4001);
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn web_stays_shut_without_a_token() {
        let s = node(Mode::Serve, 0, vec![]).await;
        let port = web_door(&s).await;
        let mut t = ws_login(&s, port, "").await;
        assert_eq!(ws_close_code(&mut t).await, 4003);
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn web_new_token_hangs_up() {
        let s = served().await;
        let port = web_door(&s).await;
        let mut t = ws_login(&s, port, TOKEN).await;
        assert_eq!(ws_recv(&mut t).await, (WS_TEXT, b"ok".to_vec()));
        let _daemon = arrival(&s).await;

        s.set_token("rotated".into());
        assert_eq!(ws_close_code(&mut t).await, 4004);
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn web_refuses_other_origins() {
        let s = served().await;
        let port = web_door(&s).await;
        let (_, h) = ws_open(&s, port, "https://evil.example").await;
        assert!(h.starts_with("HTTP/1.1 403"), "{h}");
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn web_refuses_classical_key_exchange() {
        let s = served().await;
        let port = web_door(&s).await;
        let mut classical = default_provider();
        classical.kx_groups = vec![kx_group::X25519];
        assert!(web_client(&s, port, Arc::new(classical)).await.is_err());
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn session_stream_both_ways() {
        let s = served().await;
        let c = node(Mode::Client, 0, vec![]).await;

        let fd = c.dial(&ticket(&s), TOKEN).await.unwrap();
        let client = unsafe { UnixStream::from_raw_fd(fd) };
        let server = arrival(&s).await;

        let there = exchange(client.try_clone().unwrap(), server.try_clone().unwrap(), b"ping").await;
        assert_eq!(there, b"ping");
        let back = exchange(server, client, b"pong").await;
        assert_eq!(back, b"pong");
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn wrong_token_is_denied() {
        let s = served().await;
        let c = node(Mode::Client, 0, vec![]).await;
        let err = c.dial(&ticket(&s), "guess").await.unwrap_err();
        assert!(err.contains("bad token"), "{err}");
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn wrong_identity_never_gets_the_token() {
        let s = served().await;
        let c = node(Mode::Client, 0, vec![]).await;
        let mut t = ticket(&s);
        t.identity = [0; 32];
        let err = c.dial(&t, TOKEN).await.unwrap_err();
        assert!(err.contains("identity mismatch"), "{err}");
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn new_token_revokes_the_old() {
        let s = served().await;
        let c = node(Mode::Client, 0, vec![]).await;
        let t = ticket(&s);
        c.dial(&t, TOKEN).await.unwrap();

        s.set_token("rotated".into());
        // The close frame is in flight; give it a moment to land.
        tokio::time::sleep(Duration::from_millis(500)).await;
        let err = c.dial(&t, TOKEN).await.unwrap_err();
        assert!(err.contains("bad token"), "{err}");
        c.dial(&t, "rotated").await.unwrap();
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn tunnel_reaches_remote_localhost() {
        let s = served().await;
        let c = node(Mode::Client, 0, vec![]).await;

        // A "dev server" on the daemon's localhost that greets and echoes.
        let dev = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let dev_port = dev.local_addr().unwrap().port();
        tokio::spawn(async move {
            let (mut sock, _) = dev.accept().await.unwrap();
            sock.write_all(b"hello from remote").await.unwrap();
        });

        let local = c.forward(ticket(&s), TOKEN.into(), dev_port, 0).await.unwrap();
        let mut sock = TcpStream::connect((Ipv4Addr::LOCALHOST, local)).await.unwrap();
        let mut got = vec![0; 17];
        sock.read_exact(&mut got).await.unwrap();
        assert_eq!(got, b"hello from remote");
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn classical_key_exchange_is_refused() {
        let s = served().await;
        let mut classical = default_provider();
        classical.kx_groups = vec![kx_group::X25519];
        let ep = Endpoint::builder(presets::Empty)
            .crypto_provider(Arc::new(classical))
            .relay_mode(RelayMode::Disabled)
            .bind()
            .await
            .unwrap();
        let got = timeout(Duration::from_secs(10), ep.connect(ticket(&s).endpoint_addr(), ALPN)).await;
        assert!(!matches!(got, Ok(Ok(_))), "a non-PQ handshake must not complete");
        ep.close().await;
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn relay_alone_is_enough() {
        let _ = tracing_subscriber::fmt().with_env_filter(tracing_subscriber::EnvFilter::from_default_env()).with_test_writer().try_init();
        // A free port for the relay (TCP) and its address discovery (UDP).
        let probe = std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let port = probe.local_addr().unwrap().port();
        drop(probe);

        let s = node(Mode::Serve, port, vec![]).await;
        s.set_token(TOKEN.into());
        let mut t = ticket(&s);
        assert!(!t.relays.is_empty(), "serving node advertises its relay");
        // No direct addresses: the dialer has only the relay to go on.
        t.addrs.clear();

        let c = node(Mode::Client, 0, vec![]).await;
        let fd = c.dial(&t, TOKEN).await.unwrap();
        let client = unsafe { UnixStream::from_raw_fd(fd) };
        let server = arrival(&s).await;
        assert_eq!(exchange(client, server, b"via relay").await, b"via relay");
    }
}
