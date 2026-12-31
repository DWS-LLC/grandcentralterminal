//! gctnet: GCT's network layer, for Swift, over a C ABI (Sources/CGCTNet).
//!
//!   gctd / canvas / CLI (Swift)
//!        │  gctnet_*: blocking calls, fds back
//!   ─────┼───────────────────────────────────────────────
//!        ▼
//!   node.rs    iroh endpoint: hole punching, relays, streams
//!   auth.rs    ML-DSA-65 identity proof + token gate
//!   relay.rs   the relay a gctd hosts for everyone
//!   bridge.rs  QUIC stream ◄─► unix socketpair fd
//!   ticket.rs  "gct1…" addresses
//!   web.rs     HTTPS + WebSocket door for the browser client
//!
//! Every key exchange is X25519MLKEM768, every daemon identity is ML-DSA-65
//! on top of iroh's Ed25519. Calls block the calling thread, never the
//! runtime. Strings in are UTF-8 C strings; strings out are freed with
//! gctnet_free.

mod auth;
mod bridge;
mod keys;
mod node;
mod pins;
mod relay;
mod ticket;
mod util;
mod web;

use std::ffi::{CStr, CString, c_char, c_int};
use std::path::PathBuf;
use std::ptr;
use std::sync::{Arc, LazyLock};

use tokio::runtime::Runtime;

use node::{Mode, Node, Options};
use ticket::{RelaySpec, Ticket};
use web::CertSource;

static RUNTIME: LazyLock<Runtime> = LazyLock::new(|| {
    tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .thread_name("gctnet")
        .build()
        .expect("gctnet runtime")
});

/// Matches GctNetMode in gctnet.h.
pub const GCTNET_SERVE: c_int = 0;
pub const GCTNET_CLIENT: c_int = 1;

pub struct GctNet {
    node: Arc<Node>,
}

fn text(s: *const c_char) -> String {
    if s.is_null() {
        return String::new();
    }
    unsafe { CStr::from_ptr(s) }.to_string_lossy().into_owned()
}

fn give(s: String) -> *mut c_char {
    CString::new(s).map(CString::into_raw).unwrap_or(ptr::null_mut())
}

fn fail(err: *mut *mut c_char, msg: String) {
    if !err.is_null() {
        unsafe { *err = give(msg) };
    }
}

fn relay_lines(s: *const c_char) -> Vec<RelaySpec> {
    text(s).lines().filter_map(RelaySpec::parse).collect()
}

/// Start this process's node. `dir` holds its keys ("" = a throwaway
/// identity, client mode only). Serve mode binds UDP
/// `port` (0 = any) and, with `relay_port` set, hosts a relay on that port
/// (HTTPS on TCP, address discovery on UDP). `relay_hosts`: comma-separated names to
/// advertise it under ("" = interface addresses). `relays`: one spec per
/// line, "<url> <hex pin> [qad port]". Null + *err on failure.
#[unsafe(no_mangle)]
pub extern "C" fn gctnet_start(
    dir: *const c_char,
    mode: c_int,
    port: u16,
    relay_port: u16,
    relay_hosts: *const c_char,
    relays: *const c_char,
    err: *mut *mut c_char,
) -> *mut GctNet {
    // Writes to a closed peer must fail with EPIPE, not kill the process.
    unsafe { libc::signal(libc::SIGPIPE, libc::SIG_IGN) };

    let opts = Options {
        dir: PathBuf::from(text(dir)),
        mode: if mode == GCTNET_SERVE { Mode::Serve } else { Mode::Client },
        port,
        relay_port,
        relay_hosts: text(relay_hosts)
            .split(',')
            .map(str::trim)
            .filter(|h| !h.is_empty())
            .map(String::from)
            .collect(),
        relays: relay_lines(relays),
    };
    match RUNTIME.block_on(Node::start(opts)) {
        Ok(node) => Box::into_raw(Box::new(GctNet { node })),
        Err(e) => {
            fail(err, e);
            ptr::null_mut()
        }
    }
}

/// Serve the session to browsers on TCP `port`: HTTPS + WebSocket, TLS 1.3
/// with X25519MLKEM768 only, token login. `cert`/`key`: PEM files, both ""
/// for a self-signed cert kept in the key dir. Returns the cert's SHA-256
/// ("AB:CD:…"); null + *err on failure.
#[unsafe(no_mangle)]
pub extern "C" fn gctnet_web(
    net: *const GctNet,
    port: u16,
    cert: *const c_char,
    key: *const c_char,
    err: *mut *mut c_char,
) -> *mut c_char {
    let net = unsafe { &*net };
    let (cert, key) = (text(cert), text(key));
    let source = match (cert.is_empty(), key.is_empty()) {
        (true, true) => CertSource::SelfSigned,
        (false, false) => CertSource::Files { cert: cert.into(), key: key.into() },
        _ => {
            fail(err, "a cert needs its key, and a key its cert".into());
            return ptr::null_mut();
        }
    };
    match RUNTIME.block_on(net.node.open_web(port, source)) {
        Ok(fingerprint) => give(fingerprint),
        Err(e) => {
            fail(err, e);
            ptr::null_mut()
        }
    }
}

/// Close every connection and free the node. Pending accepts return -1.
#[unsafe(no_mangle)]
pub extern "C" fn gctnet_stop(net: *mut GctNet) {
    if net.is_null() {
        return;
    }
    let net = unsafe { Box::from_raw(net) };
    RUNTIME.block_on(net.node.stop());
}

/// This node's ticket, "gct1…". Not a secret.
#[unsafe(no_mangle)]
pub extern "C" fn gctnet_ticket(net: *const GctNet) -> *mut c_char {
    let net = unsafe { &*net };
    give(net.node.ticket().encode())
}

/// The relays this node advertises, one spec per line: the lines another
/// machine puts in its config to use them.
#[unsafe(no_mangle)]
pub extern "C" fn gctnet_relays(net: *const GctNet) -> *mut c_char {
    let net = unsafe { &*net };
    let lines: Vec<String> = net.node.ticket().relays.iter().map(RelaySpec::render).collect();
    give(lines.join("\n"))
}

/// The endpoint id `ticket` names (hex), or null when it doesn't parse. Stable
/// across a daemon's tickets; the addresses in them are not.
#[unsafe(no_mangle)]
pub extern "C" fn gctnet_ticket_id(ticket: *const c_char) -> *mut c_char {
    match Ticket::decode(&text(ticket)) {
        Some(t) => give(t.id.to_string()),
        None => ptr::null_mut(),
    }
}

/// 1 when `ticket` parses, else 0.
#[unsafe(no_mangle)]
pub extern "C" fn gctnet_ticket_valid(ticket: *const c_char) -> c_int {
    Ticket::decode(&text(ticket)).is_some() as c_int
}

/// The token serve mode admits ("" = anyone). Changing it drops every peer
/// that came in with the old one.
#[unsafe(no_mangle)]
pub extern "C" fn gctnet_set_token(net: *const GctNet, token: *const c_char) {
    let net = unsafe { &*net };
    net.node.set_token(text(token));
}

/// More relays to use and advertise, same format as gctnet_start's.
#[unsafe(no_mangle)]
pub extern "C" fn gctnet_add_relays(net: *const GctNet, relays: *const c_char) {
    let net = unsafe { &*net };
    RUNTIME.block_on(net.node.add_relays(relay_lines(relays)));
}

/// Serve mode: block until an admitted peer opens a session stream. Returns
/// its fd (caller owns it) and the peer's endpoint id in *peer; -1 once the
/// node stopped.
#[unsafe(no_mangle)]
pub extern "C" fn gctnet_accept(net: *const GctNet, peer: *mut *mut c_char) -> c_int {
    let net = unsafe { &*net };
    let Some(a) = net.node.next_arrival() else { return -1 };
    if !peer.is_null() {
        unsafe { *peer = give(a.peer.to_string()) };
    }
    a.fd
}

/// A session stream to the daemon `ticket` names, as an fd. -1 + *err on
/// failure (unreachable, wrong identity, bad token).
#[unsafe(no_mangle)]
pub extern "C" fn gctnet_dial(
    net: *const GctNet,
    ticket: *const c_char,
    token: *const c_char,
    err: *mut *mut c_char,
) -> c_int {
    let net = unsafe { &*net };
    let Some(t) = Ticket::decode(&text(ticket)) else {
        fail(err, "not a gct ticket".into());
        return -1;
    };
    match RUNTIME.block_on(net.node.dial(&t, &text(token))) {
        Ok(fd) => fd,
        Err(e) => {
            fail(err, e);
            -1
        }
    }
}

/// Forward a localhost port here to `remote_port` on the daemon's machine.
/// *local_port is the port to listen on (0 = any) and, after, the one that
/// is. 0 on success, -1 + *err.
#[unsafe(no_mangle)]
pub extern "C" fn gctnet_forward(
    net: *const GctNet,
    ticket: *const c_char,
    token: *const c_char,
    remote_port: u16,
    local_port: *mut u16,
    err: *mut *mut c_char,
) -> c_int {
    let net = unsafe { &*net };
    let Some(t) = Ticket::decode(&text(ticket)) else {
        fail(err, "not a gct ticket".into());
        return -1;
    };
    let want = if local_port.is_null() { 0 } else { unsafe { *local_port } };
    match RUNTIME.block_on(net.node.forward(t, text(token), remote_port, want)) {
        Ok(port) => {
            if !local_port.is_null() {
                unsafe { *local_port = port };
            }
            0
        }
        Err(e) => {
            fail(err, e);
            -1
        }
    }
}

/// Stop forwarding `local_port`. Open tunnels finish on their own.
#[unsafe(no_mangle)]
pub extern "C" fn gctnet_unforward(net: *const GctNet, local_port: u16) {
    let net = unsafe { &*net };
    net.node.unforward(local_port);
}

#[unsafe(no_mangle)]
pub extern "C" fn gctnet_free(s: *mut c_char) {
    if !s.is_null() {
        drop(unsafe { CString::from_raw(s) });
    }
}
