//! Post-quantum identity and the token gate, on each connection's first stream.
//!
//! iroh's QUIC already ran X25519MLKEM768 and nothing else, so the channel is
//! quantum-safe. Its endpoint id is Ed25519, though, and a quantum adversary
//! could forge that. So the server proves itself again, with ML-DSA-65:
//!
//!   client                                          server
//!     ── "GCTA" v1 ─────────────────────────────────►
//!     ◄── ML-DSA key ‖ sign(exporter ‖ "gct server")
//!     hash(key) == ticket pin? signature valid?
//!     ── token ─────────────────────────────────────►  token matches?
//!     ◄── ok | denied ────────────────────────────────
//!
//! The exporter secret is unique to this QUIC session, so the signature can't
//! be lifted onto another one. The token leaves only after the server passed.

use std::time::Duration;

use aws_lc_rs::constant_time::verify_slices_are_equal;
use aws_lc_rs::signature::{ML_DSA_65, UnparsedPublicKey};
use iroh::endpoint::Connection;
use tokio::time::timeout;

use crate::keys::Identity;
use crate::util::{read_field, sha256, write_field};

const MAGIC: &[u8; 4] = b"GCTA";
const VERSION: u8 = 1;
const EXPORTER_LABEL: &[u8] = b"gct pq identity v1";
const SERVER_ROLE: &[u8] = b"gct server";
const ACCEPTED: u8 = 0;
const DENIED: u8 = 1;
// Generous: covers a relayed handshake on a slow link.
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(15);
const MAX_KEY: usize = 4096;
const MAX_SIG: usize = 8192;
const MAX_TOKEN: usize = 1024;

#[derive(Debug)]
pub enum AuthError {
    Io(String),
    WrongIdentity,
    BadSignature,
    Denied,
    TimedOut,
}

impl std::fmt::Display for AuthError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            AuthError::Io(e) => write!(f, "handshake: {e}"),
            AuthError::WrongIdentity => write!(f, "not the daemon the ticket names (identity mismatch)"),
            AuthError::BadSignature => write!(f, "daemon failed its post-quantum identity proof"),
            AuthError::Denied => write!(f, "bad token"),
            AuthError::TimedOut => write!(f, "handshake timed out"),
        }
    }
}

impl<E: std::error::Error> From<E> for AuthError {
    fn from(e: E) -> Self {
        AuthError::Io(e.to_string())
    }
}

// What the signature covers: this session's exporter secret, then the role.
fn transcript(conn: &Connection) -> Result<Vec<u8>, AuthError> {
    let mut secret = [0u8; 32];
    conn.export_keying_material(&mut secret, EXPORTER_LABEL, b"")
        .map_err(|_| AuthError::Io("no exporter secret".into()))?;
    Ok([&secret[..], SERVER_ROLE].concat())
}

// Server: prove the identity, then check the token. Ok = let the peer in.
pub async fn admit(conn: &Connection, me: &Identity, token: &str) -> Result<(), AuthError> {
    timeout(HANDSHAKE_TIMEOUT, admit_inner(conn, me, token))
        .await
        .map_err(|_| AuthError::TimedOut)?
}

async fn admit_inner(conn: &Connection, me: &Identity, token: &str) -> Result<(), AuthError> {
    let (mut send, mut recv) = conn.accept_bi().await?;

    let mut hello = [0u8; 5];
    recv.read_exact(&mut hello).await?;
    if &hello[..4] != MAGIC || hello[4] != VERSION {
        return Err(AuthError::Io("not a gct client".into()));
    }

    let msg = transcript(conn)?;
    let mut sig = vec![0u8; ML_DSA_65_SIGNING_LEN];
    let n = me.pq.sign(&msg, &mut sig).map_err(|_| AuthError::Io("sign".into()))?;
    write_field(&mut send, me.pq_public()).await?;
    write_field(&mut send, &sig[..n]).await?;

    let offered = read_field(&mut recv, MAX_TOKEN).await?;
    let ok = token_ok(&offered, token);
    send.write_all(&[if ok { ACCEPTED } else { DENIED }]).await?;
    send.finish()?;

    if !ok {
        // Let the verdict reach the client before the connection goes.
        let _ = timeout(Duration::from_secs(1), send.stopped()).await;
        return Err(AuthError::Denied);
    }
    Ok(())
}

// Client: check the server is who the ticket says, then hand over the token.
pub async fn prove(conn: &Connection, identity: &[u8; 32], token: &str) -> Result<(), AuthError> {
    timeout(HANDSHAKE_TIMEOUT, prove_inner(conn, identity, token))
        .await
        .map_err(|_| AuthError::TimedOut)?
}

async fn prove_inner(conn: &Connection, identity: &[u8; 32], token: &str) -> Result<(), AuthError> {
    let (mut send, mut recv) = conn.open_bi().await?;
    send.write_all(MAGIC).await?;
    send.write_all(&[VERSION]).await?;

    let key = read_field(&mut recv, MAX_KEY).await?;
    let sig = read_field(&mut recv, MAX_SIG).await?;
    if verify_slices_are_equal(&sha256(&key), identity).is_err() {
        return Err(AuthError::WrongIdentity);
    }
    UnparsedPublicKey::new(&ML_DSA_65, &key)
        .verify(&transcript(conn)?, &sig)
        .map_err(|_| AuthError::BadSignature)?;

    write_field(&mut send, token.as_bytes()).await?;
    send.finish()?;

    let mut verdict = [0u8; 1];
    recv.read_exact(&mut verdict).await?;
    if verdict[0] != ACCEPTED {
        return Err(AuthError::Denied);
    }
    Ok(())
}

// Hash both sides: equal lengths, so the comparison is constant-time.
pub fn token_ok(offered: &[u8], token: &str) -> bool {
    verify_slices_are_equal(&sha256(offered), &sha256(token.as_bytes())).is_ok()
}

// FIPS 204: ML-DSA-65 signatures are 3309 bytes.
const ML_DSA_65_SIGNING_LEN: usize = 3309;
