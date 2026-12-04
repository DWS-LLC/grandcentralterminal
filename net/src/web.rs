//! The web door: the daemon's session in a browser, on one TCP port.
//!
//!   browser ──TLS 1.3, X25519MLKEM768 only──► gctd :<port>
//!     GET /       the page (net/web/, built in)
//!     GET /ws     WebSocket. First message: the token. Then raw gct frames
//!                 both ways ◄─► socketpair fd ─► Swift Server, like a peer
//!
//! The token is the only way in, so a daemon without one keeps the door
//! shut: an open web port is a shell for whoever finds it. Wrong guesses
//! queue behind one another, one a second, whoever sends them.

use std::net::{IpAddr, Ipv6Addr, SocketAddr};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use aws_lc_rs::digest;
use data_encoding::BASE64;
use futures_util::{SinkExt, StreamExt};
use rustls::crypto::CryptoProvider;
use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{Mutex, Notify, Semaphore, mpsc};
use tokio::task::JoinHandle;
use tokio::time::{sleep, timeout};
use tokio_rustls::TlsAcceptor;
use tokio_websockets::{CloseCode, Limits, Message, ServerBuilder, WebSocketStream};

use crate::bridge;
use crate::keys;
use crate::node::Arrival;
use crate::util::{interface_ips, sha256};

const MAX_CLIENTS: usize = 64;
const MAX_HEAD: usize = 8 << 10;
const MAX_MESSAGE: usize = 4 << 20;
const CHUNK: usize = 64 << 10;
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);
const LOGIN_TIMEOUT: Duration = Duration::from_secs(30);
const WRONG_TOKEN_DELAY: Duration = Duration::from_secs(1);
const ACCEPT_BACKOFF: Duration = Duration::from_millis(100);

// RFC 6455 §1.3.
const WS_GUID: &str = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const WS_VERSION: &str = "13";
const WS_PATH: &str = "/ws";
const LOGIN_OK: &str = "ok";
// Private-use close codes (4000-4999): the page tells "log in again" from
// "the line dropped".
const CLOSE_BAD_TOKEN: u16 = 4001;
const CLOSE_NO_TOKEN: u16 = 4003;
const CLOSE_TOKEN_CHANGED: u16 = 4004;

// script-src 'self' keeps injected markup inert; xterm.js sets inline
// styles, hence style-src 'unsafe-inline'. No HSTS: with a self-signed cert
// it would turn the browser's warning into a wall.
const SECURITY_HEADERS: &str = "Content-Security-Policy: default-src 'self'; connect-src 'self'; \
style-src 'self' 'unsafe-inline'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'; form-action 'none'\r\n\
X-Content-Type-Options: nosniff\r\n\
Referrer-Policy: no-referrer\r\n\
X-Frame-Options: DENY\r\n\
Cache-Control: no-cache\r\n";

struct Asset {
    path: &'static str,
    kind: &'static str,
    body: &'static [u8],
}

const ASSETS: &[Asset] = &[
    Asset { path: "/", kind: "text/html; charset=utf-8", body: include_bytes!("../web/index.html") },
    Asset { path: "/app.js", kind: "text/javascript; charset=utf-8", body: include_bytes!("../web/app.js") },
    Asset { path: "/app.css", kind: "text/css; charset=utf-8", body: include_bytes!("../web/app.css") },
    Asset { path: "/manifest.webmanifest", kind: "application/manifest+json", body: include_bytes!("../web/manifest.webmanifest") },
    Asset { path: "/icon-192.png", kind: "image/png", body: include_bytes!("../web/icon-192.png") },
    Asset { path: "/icon-512.png", kind: "image/png", body: include_bytes!("../web/icon-512.png") },
    Asset { path: "/xterm.js", kind: "text/javascript; charset=utf-8", body: include_bytes!("../web/vendor/xterm.js") },
    Asset { path: "/xterm.css", kind: "text/css; charset=utf-8", body: include_bytes!("../web/vendor/xterm.css") },
    Asset { path: "/xterm-LICENSE", kind: "text/plain; charset=utf-8", body: include_bytes!("../web/vendor/xterm-LICENSE") },
];

/// What the door asks the node: is there a token, does this one match, and
/// when did it change.
pub trait Gatekeeper: Send + Sync {
    fn has_token(&self) -> bool;
    fn admits(&self, offered: &[u8]) -> bool;
    fn revoked(&self) -> &Notify;
}

pub struct Door {
    pub gate: Arc<dyn Gatekeeper>,
    pub arrivals: mpsc::Sender<Arrival>,
}

pub enum CertSource {
    // Made here, kept in the key dir.
    SelfSigned,
    // PEM files: a real cert (Let's Encrypt, your own CA).
    Files { cert: PathBuf, key: PathBuf },
}

/// The open door. Dropping it closes the port; sessions already in stay.
pub struct Web {
    task: JoinHandle<()>,
    pub fingerprint: String,
}

impl Drop for Web {
    fn drop(&mut self) {
        self.task.abort();
    }
}

struct Shared {
    door: Door,
    tls: TlsAcceptor,
    clients: Arc<Semaphore>,
    // Held for WRONG_TOKEN_DELAY per wrong guess: one a second, globally.
    wrong: Mutex<()>,
}

pub async fn open(dir: &Path, port: u16, source: CertSource, provider: Arc<CryptoProvider>, door: Door) -> Result<Web, String> {
    let (chain, key) = load_cert(dir, source)?;
    let fingerprint = colon_hex(&sha256(&chain[0]));

    let mut config = rustls::ServerConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&rustls::version::TLS13])
        .map_err(|e| e.to_string())?
        .with_no_client_auth()
        .with_single_cert(chain, key)
        .map_err(|e| format!("web cert: {e}"))?;
    config.alpn_protocols = vec![b"http/1.1".to_vec()];

    let listener = bind(port).await?;
    let shared = Arc::new(Shared {
        door,
        tls: TlsAcceptor::from(Arc::new(config)),
        clients: Arc::new(Semaphore::new(MAX_CLIENTS)),
        wrong: Mutex::new(()),
    });
    let task = tokio::spawn(accept_loop(listener, shared));

    Ok(Web { task, fingerprint })
}

// Dual stack where the OS allows it, else v4 only.
async fn bind(port: u16) -> Result<TcpListener, String> {
    if let Ok(l) = TcpListener::bind(SocketAddr::new(IpAddr::V6(Ipv6Addr::UNSPECIFIED), port)).await {
        return Ok(l);
    }
    TcpListener::bind(("0.0.0.0", port))
        .await
        .map_err(|e| format!("web on tcp {port}: {e}"))
}

fn load_cert(dir: &Path, source: CertSource) -> Result<(Vec<CertificateDer<'static>>, PrivateKeyDer<'static>), String> {
    match source {
        CertSource::Files { cert, key } => {
            let chain = CertificateDer::pem_file_iter(&cert)
                .and_then(|it| it.collect::<Result<Vec<_>, _>>())
                .map_err(|e| format!("{}: {e}", cert.display()))?;
            if chain.is_empty() {
                return Err(format!("{}: no certificate", cert.display()));
            }
            let key = PrivateKeyDer::from_pem_file(&key).map_err(|e| format!("{}: {e}", key.display()))?;
            Ok((chain, key))
        }
        CertSource::SelfSigned => {
            let made = keys::web_cert(dir, &cert_names()).map_err(|e| e.to_string())?;
            let key = PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(made.key));
            Ok((vec![CertificateDer::from(made.cert)], key))
        }
    }
}

// Every name this machine answers to, so a cert you choose to trust matches.
fn cert_names() -> Vec<String> {
    let mut names = vec!["localhost".to_string(), "127.0.0.1".to_string(), "::1".to_string()];
    if let Some(h) = hostname() {
        if !h.contains('.') {
            names.push(format!("{h}.local"));
        }
        names.push(h);
    }
    names.extend(interface_ips().iter().map(IpAddr::to_string));
    names
}

fn hostname() -> Option<String> {
    let mut buf = [0u8; 256];
    if unsafe { libc::gethostname(buf.as_mut_ptr().cast(), buf.len()) } != 0 {
        return None;
    }
    let end = buf.iter().position(|&b| b == 0)?;
    let h = String::from_utf8(buf[..end].to_vec()).ok()?;
    (!h.is_empty()).then_some(h)
}

// "AB:CD:…", the way browsers show a cert's SHA-256.
fn colon_hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02X}")).collect::<Vec<_>>().join(":")
}

async fn accept_loop(listener: TcpListener, shared: Arc<Shared>) {
    loop {
        // Out of fds and the like: back off instead of spinning on it.
        let Ok((tcp, from)) = listener.accept().await else {
            sleep(ACCEPT_BACKOFF).await;
            continue;
        };
        // Full house: refuse instead of queueing handshakes.
        let Ok(permit) = shared.clients.clone().try_acquire_owned() else { continue };

        let shared = shared.clone();
        tokio::spawn(async move {
            let _permit = permit;
            if let Err(e) = serve(tcp, from, &shared).await {
                eprintln!("[gctnet] web {from}: {e}");
            }
        });
    }
}

async fn serve(tcp: TcpStream, from: SocketAddr, shared: &Shared) -> Result<(), String> {
    let _ = tcp.set_nodelay(true);
    let mut tls = timeout(HANDSHAKE_TIMEOUT, shared.tls.accept(tcp))
        .await
        .map_err(|_| "tls handshake timed out".to_string())?
        .map_err(|e| format!("tls: {e}"))?;

    let head = timeout(HANDSHAKE_TIMEOUT, read_head(&mut tls))
        .await
        .map_err(|_| "request timed out".to_string())??;
    let mut headers = [httparse::EMPTY_HEADER; 32];
    let mut req = httparse::Request::new(&mut headers);
    if !matches!(req.parse(&head), Ok(httparse::Status::Complete(_))) {
        return reply(&mut tls, "400 Bad Request", "text/plain", b"bad request").await;
    }

    let path = req.path.unwrap_or("/").split('?').next().unwrap_or("/");
    if req.method != Some("GET") {
        return reply(&mut tls, "405 Method Not Allowed", "text/plain", b"GET only").await;
    }
    if path == WS_PATH {
        return upgrade(tls, &req, from, shared).await;
    }
    match ASSETS.iter().find(|a| a.path == path) {
        Some(a) => reply(&mut tls, "200 OK", a.kind, a.body).await,
        None => reply(&mut tls, "404 Not Found", "text/plain", b"not found").await,
    }
}

// Up to the blank line. The browser sends nothing more until it has our
// answer, so nothing past the head is lost.
async fn read_head<S: AsyncRead + Unpin>(s: &mut S) -> Result<Vec<u8>, String> {
    let mut head = Vec::with_capacity(1024);
    let mut buf = [0u8; 1024];
    while !head.windows(4).any(|w| w == b"\r\n\r\n") {
        if head.len() > MAX_HEAD {
            return Err("request head too big".into());
        }
        let n = s.read(&mut buf).await.map_err(|e| e.to_string())?;
        if n == 0 {
            return Err("closed mid-request".into());
        }
        head.extend_from_slice(&buf[..n]);
    }
    Ok(head)
}

async fn reply<S: AsyncWrite + Unpin>(s: &mut S, status: &str, kind: &str, body: &[u8]) -> Result<(), String> {
    let head = format!(
        "HTTP/1.1 {status}\r\nContent-Type: {kind}\r\nContent-Length: {}\r\n{SECURITY_HEADERS}Connection: close\r\n\r\n",
        body.len()
    );
    s.write_all(head.as_bytes()).await.map_err(|e| e.to_string())?;
    s.write_all(body).await.map_err(|e| e.to_string())?;
    s.shutdown().await.map_err(|e| e.to_string())
}

fn header<'a>(req: &'a httparse::Request, name: &str) -> Option<&'a str> {
    req.headers
        .iter()
        .find(|h| h.name.eq_ignore_ascii_case(name))
        .and_then(|h| std::str::from_utf8(h.value).ok())
        .map(str::trim)
}

async fn upgrade<S>(mut s: S, req: &httparse::Request<'_, '_>, from: SocketAddr, shared: &Shared) -> Result<(), String>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let wants_ws = header(req, "upgrade").is_some_and(|v| v.eq_ignore_ascii_case("websocket"));
    let key = header(req, "sec-websocket-key");
    let (true, Some(key), Some(WS_VERSION)) = (wants_ws, key, header(req, "sec-websocket-version")) else {
        return reply(&mut s, "400 Bad Request", "text/plain", b"websocket only").await;
    };
    // Another site's page can't drive this socket: the origin must be us.
    let host = header(req, "host").unwrap_or_default();
    if header(req, "origin") != Some(&format!("https://{host}")) {
        return reply(&mut s, "403 Forbidden", "text/plain", b"wrong origin").await;
    }

    let accept = BASE64.encode(digest::digest(&digest::SHA1_FOR_LEGACY_USE_ONLY, format!("{key}{WS_GUID}").as_bytes()).as_ref());
    let head = format!(
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n\r\n"
    );
    s.write_all(head.as_bytes()).await.map_err(|e| e.to_string())?;

    let ws = ServerBuilder::new()
        .limits(Limits::default().max_payload_len(Some(MAX_MESSAGE)))
        .serve(s);
    session(ws, from, shared).await
}

// Login, then bridge the socket to a fresh fd for the Swift server until
// either side ends or the token changes.
async fn session<S>(mut ws: WebSocketStream<S>, from: SocketAddr, shared: &Shared) -> Result<(), String>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    // Armed before the check: a token change mid-login still lands.
    let gate = shared.door.gate.clone();
    let revoked = gate.revoked().notified();
    tokio::pin!(revoked);

    let offered = match timeout(LOGIN_TIMEOUT, ws.next()).await {
        Ok(Some(Ok(m))) if m.is_text() => m.into_payload(),
        _ => return Err("no login".into()),
    };
    if !gate.has_token() {
        return close(&mut ws, CLOSE_NO_TOKEN, "this daemon has no token: run `gctd token rotate` on it").await;
    }
    if !gate.admits(&offered) {
        let _turn = shared.wrong.lock().await;
        sleep(WRONG_TOKEN_DELAY).await;
        close(&mut ws, CLOSE_BAD_TOKEN, "bad token").await?;
        return Err("bad token".into());
    }

    let (local, fd) = bridge::socket_pair().map_err(|e| e.to_string())?;
    let arrival = Arrival { fd, peer: format!("web {from}") };
    if shared.door.arrivals.send(arrival).await.is_err() {
        unsafe { libc::close(fd) };
        return Err("daemon not accepting".into());
    }
    ws.send(Message::text(LOGIN_OK)).await.map_err(|e| e.to_string())?;

    let (mut rd, mut wr) = local.into_split();
    let mut buf = vec![0u8; CHUNK];
    loop {
        tokio::select! {
            msg = ws.next() => {
                let Some(Ok(msg)) = msg else { return Ok(()) };
                if msg.is_close() {
                    return Ok(());
                }
                if msg.is_binary() && wr.write_all(&msg.into_payload()).await.is_err() {
                    return Ok(());
                }
            }
            n = rd.read(&mut buf) => {
                let Ok(n @ 1..) = n else { return close(&mut ws, 1000, "daemon closed").await };
                ws.send(Message::binary(buf[..n].to_vec())).await.map_err(|e| e.to_string())?;
            }
            _ = &mut revoked => {
                return close(&mut ws, CLOSE_TOKEN_CHANGED, "token changed").await;
            }
        }
    }
}

async fn close<S>(ws: &mut WebSocketStream<S>, code: u16, why: &str) -> Result<(), String>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let code = CloseCode::try_from(code).ok();
    ws.send(Message::close(code, why)).await.map_err(|e| e.to_string())?;
    // Let the close reach the browser before the socket drops.
    let _ = timeout(Duration::from_secs(1), ws.next()).await;
    Ok(())
}
