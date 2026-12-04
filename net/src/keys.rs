//! Identity on disk. One directory, 0700; every file 0600, written once.
//! Only a serving node keeps one: dialers get `ephemeral()`.
//!
//!   node.key     Ed25519 secret (32 bytes): the iroh endpoint id (QUIC/TLS)
//!   node.mldsa   ML-DSA-65 PKCS#8: the post-quantum identity
//!   relay.der    self-signed cert of the bundled relay (dialers pin its hash)
//!   relay.key    the cert's private key (PKCS#8)
//!   web.der      self-signed cert of the web door (unless you bring one)
//!   web.key      its private key

use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::Path;

use aws_lc_rs::signature::{KeyPair, ML_DSA_65_SIGNING, PqdsaKeyPair};
use iroh::SecretKey;

use crate::util::sha256;

const NODE_KEY: &str = "node.key";
const PQ_KEY: &str = "node.mldsa";
const RELAY_CERT: &str = "relay.der";
const RELAY_KEY: &str = "relay.key";
const PRIVATE_FILE: u32 = 0o600;
const PRIVATE_DIR: u32 = 0o700;
// SAN on the relay cert. Never checked (the pin is), but rustls wants one.
const RELAY_CERT_NAME: &str = "gct-relay";
const WEB_CERT: &str = "web.der";
const WEB_KEY: &str = "web.key";
const WEB_CERT_NAME: &str = "gct web";
// Apple's cap for a trusted server cert is 825 days.
const WEB_CERT_DAYS: i64 = 800;
const WEB_CERT_REISSUE_DAYS: i64 = 700;
const SECS_PER_DAY: u64 = 86_400;

pub struct Identity {
    pub secret: SecretKey,
    pub pq: PqdsaKeyPair,
}

impl Identity {
    pub fn pq_public(&self) -> &[u8] {
        self.pq.public_key().as_ref()
    }

    // What tickets carry: the ML-DSA key is 1952 bytes, its hash is 32.
    pub fn pq_hash(&self) -> [u8; 32] {
        sha256(self.pq_public())
    }
}

pub struct CertKey {
    pub cert: Vec<u8>,
    pub key: Vec<u8>,
}

impl CertKey {
    pub fn pin(&self) -> [u8; 32] {
        sha256(&self.cert)
    }
}

pub fn load(dir: &Path) -> io::Result<Identity> {
    ensure_dir(dir)?;

    let node = dir.join(NODE_KEY);
    if !node.exists() {
        write_private(&node, &SecretKey::generate().to_bytes())?;
    }
    let raw: [u8; 32] = fs::read(&node)?
        .try_into()
        .map_err(|_| invalid("node.key is not 32 bytes"))?;

    let pq_path = dir.join(PQ_KEY);
    if !pq_path.exists() {
        let fresh = PqdsaKeyPair::generate(&ML_DSA_65_SIGNING).map_err(|_| invalid("ml-dsa keygen"))?;
        let doc = fresh.to_pkcs8v1().map_err(|_| invalid("ml-dsa encode"))?;
        write_private(&pq_path, doc.as_ref())?;
    }
    let pq = PqdsaKeyPair::from_pkcs8(&ML_DSA_65_SIGNING, &fs::read(&pq_path)?)
        .map_err(|_| invalid("node.mldsa is not an ML-DSA-65 key"))?;

    Ok(Identity { secret: SecretKey::from_bytes(&raw), pq })
}

/// A throwaway identity, never written: what a dial-only node uses. The
/// daemon admits by token, not by who calls, and a fresh id per process
/// keeps two CLIs from fighting over one endpoint id at a relay.
pub fn ephemeral() -> io::Result<Identity> {
    let pq = PqdsaKeyPair::generate(&ML_DSA_65_SIGNING).map_err(|_| invalid("ml-dsa keygen"))?;

    Ok(Identity { secret: SecretKey::generate(), pq })
}

pub fn relay_cert(dir: &Path) -> io::Result<CertKey> {
    ensure_dir(dir)?;
    let cert_path = dir.join(RELAY_CERT);
    let key_path = dir.join(RELAY_KEY);

    if !cert_path.exists() || !key_path.exists() {
        let made = rcgen::generate_simple_self_signed(vec![RELAY_CERT_NAME.to_string()])
            .map_err(|e| invalid(&format!("relay cert: {e}")))?;
        write_private(&key_path, &made.signing_key.serialize_der())?;
        write_private(&cert_path, made.cert.der())?;
    }

    Ok(CertKey { cert: fs::read(cert_path)?, key: fs::read(key_path)? })
}

/// The web door's self-signed cert, for `names` (DNS names and IPs).
/// Browsers check it, unlike the relay's: a server cert, valid for
/// WEB_CERT_DAYS (Apple refuses longer ones even when you trust them), and
/// reissued before then.
pub fn web_cert(dir: &Path, names: &[String]) -> io::Result<CertKey> {
    ensure_dir(dir)?;
    let cert_path = dir.join(WEB_CERT);
    let key_path = dir.join(WEB_KEY);

    if !fresh(&cert_path) || !key_path.exists() {
        let key = rcgen::KeyPair::generate().map_err(|e| invalid(&format!("web key: {e}")))?;
        let made = web_params(names)?
            .self_signed(&key)
            .map_err(|e| invalid(&format!("web cert: {e}")))?;
        write_private(&key_path, &key.serialize_der())?;
        write_private(&cert_path, made.der())?;
    }

    Ok(CertKey { cert: fs::read(cert_path)?, key: fs::read(key_path)? })
}

fn web_params(names: &[String]) -> io::Result<rcgen::CertificateParams> {
    let mut p = rcgen::CertificateParams::new(names.to_vec()).map_err(|e| invalid(&format!("web cert names: {e}")))?;
    let now = time::OffsetDateTime::now_utc();
    p.not_before = now - time::Duration::days(1);
    p.not_after = now + time::Duration::days(WEB_CERT_DAYS);
    p.extended_key_usages = vec![rcgen::ExtendedKeyUsagePurpose::ServerAuth];
    p.distinguished_name.push(rcgen::DnType::CommonName, WEB_CERT_NAME);
    Ok(p)
}

// Issued within WEB_CERT_REISSUE_DAYS: well short of expiry.
fn fresh(path: &Path) -> bool {
    let Ok(age) = fs::metadata(path).and_then(|m| m.modified()).map(|t| t.elapsed().unwrap_or_default()) else {
        return false;
    };
    age.as_secs() < WEB_CERT_REISSUE_DAYS as u64 * SECS_PER_DAY
}

fn ensure_dir(dir: &Path) -> io::Result<()> {
    fs::DirBuilder::new().recursive(true).mode(PRIVATE_DIR).create(dir)
}

// Temp + rename: a crash mid-write never leaves half a key behind.
fn write_private(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let tmp = path.with_extension("tmp");
    let mut f = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(PRIVATE_FILE)
        .open(&tmp)?;
    f.write_all(bytes)?;
    f.sync_all()?;
    fs::rename(tmp, path)
}

fn invalid(msg: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, msg.to_string())
}
