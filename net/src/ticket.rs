//! Tickets: what a dialer needs to reach a gctd and know it's the right one.
//!
//!   "gct1" + base32(
//!     endpoint id      32 bytes   iroh Ed25519 key (QUIC/TLS)
//!     identity hash    32 bytes   SHA-256 of the ML-DSA-65 key (post-quantum)
//!     relays   u8 n × { url: u16 len + utf8, cert pin: 32, qad port: u16 }
//!     addrs    u8 n × { family: 4 | 6, ip, port: u16 }
//!   )
//!
//! Not a secret: it says who and where. The token is what gets you in.

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};

use data_encoding::BASE32_NOPAD;
use iroh::{EndpointAddr, EndpointId, RelayUrl};

const PREFIX: &str = "gct1";
const FAMILY_V4: u8 = 4;
const FAMILY_V6: u8 = 6;
const MAX_ENTRIES: usize = u8::MAX as usize;

// A relay as gct knows it: where, which cert to accept, and its QUIC address
// discovery port (0 = none).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RelaySpec {
    pub url: RelayUrl,
    pub pin: [u8; 32],
    pub qad_port: u16,
}

impl RelaySpec {
    // Config form: "<url> <hex pin> [qad port]", e.g.
    //   "https://203.0.113.7:7420 9f86d0...0f00a08 7421"
    pub fn parse(line: &str) -> Option<RelaySpec> {
        let mut words = line.split_whitespace();
        let url: RelayUrl = words.next()?.parse().ok()?;
        let pin = hex32(words.next()?)?;
        let qad_port = match words.next() {
            Some(p) => p.parse().ok()?,
            None => 0,
        };
        Some(RelaySpec { url, pin, qad_port })
    }

    pub fn render(&self) -> String {
        format!("{} {} {}", self.url, hex(&self.pin), self.qad_port)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Ticket {
    pub id: EndpointId,
    pub identity: [u8; 32],
    pub relays: Vec<RelaySpec>,
    pub addrs: Vec<SocketAddr>,
}

impl Ticket {
    pub fn endpoint_addr(&self) -> EndpointAddr {
        let mut addr = EndpointAddr::new(self.id);
        for r in &self.relays {
            addr = addr.with_relay_url(r.url.clone());
        }
        for a in &self.addrs {
            addr = addr.with_ip_addr(*a);
        }
        addr
    }

    pub fn encode(&self) -> String {
        let mut b = Vec::new();
        b.extend_from_slice(self.id.as_bytes());
        b.extend_from_slice(&self.identity);

        let relays = &self.relays[..self.relays.len().min(MAX_ENTRIES)];
        b.push(relays.len() as u8);
        for r in relays {
            let url = r.url.to_string();
            b.extend_from_slice(&(url.len() as u16).to_be_bytes());
            b.extend_from_slice(url.as_bytes());
            b.extend_from_slice(&r.pin);
            b.extend_from_slice(&r.qad_port.to_be_bytes());
        }

        let addrs = &self.addrs[..self.addrs.len().min(MAX_ENTRIES)];
        b.push(addrs.len() as u8);
        for a in addrs {
            match a.ip() {
                IpAddr::V4(ip) => {
                    b.push(FAMILY_V4);
                    b.extend_from_slice(&ip.octets());
                }
                IpAddr::V6(ip) => {
                    b.push(FAMILY_V6);
                    b.extend_from_slice(&ip.octets());
                }
            }
            b.extend_from_slice(&a.port().to_be_bytes());
        }

        format!("{PREFIX}{}", BASE32_NOPAD.encode(&b).to_ascii_lowercase())
    }

    pub fn decode(s: &str) -> Option<Ticket> {
        let body = s.trim().strip_prefix(PREFIX)?;
        let bytes = BASE32_NOPAD.decode(body.to_ascii_uppercase().as_bytes()).ok()?;
        let mut r = Reader { b: &bytes };

        let id = EndpointId::from_bytes(&r.array()?).ok()?;
        let identity = r.array()?;

        let mut relays = Vec::new();
        for _ in 0..r.u8()? {
            let len = r.u16()? as usize;
            let url = std::str::from_utf8(r.take(len)?).ok()?.parse().ok()?;
            let pin = r.array()?;
            let qad_port = r.u16()?;
            relays.push(RelaySpec { url, pin, qad_port });
        }

        let mut addrs = Vec::new();
        for _ in 0..r.u8()? {
            let ip = match r.u8()? {
                FAMILY_V4 => IpAddr::V4(Ipv4Addr::from(r.array::<4>()?)),
                FAMILY_V6 => IpAddr::V6(Ipv6Addr::from(r.array::<16>()?)),
                _ => return None,
            };
            addrs.push(SocketAddr::new(ip, r.u16()?));
        }

        r.b.is_empty().then_some(Ticket { id, identity, relays, addrs })
    }
}

struct Reader<'a> {
    b: &'a [u8],
}

impl Reader<'_> {
    fn take(&mut self, n: usize) -> Option<&[u8]> {
        if self.b.len() < n {
            return None;
        }
        let (head, rest) = self.b.split_at(n);
        self.b = rest;
        Some(head)
    }

    fn array<const N: usize>(&mut self) -> Option<[u8; N]> {
        self.take(N)?.try_into().ok()
    }

    fn u8(&mut self) -> Option<u8> {
        Some(self.take(1)?[0])
    }

    fn u16(&mut self) -> Option<u16> {
        Some(u16::from_be_bytes(self.array()?))
    }
}

pub fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn hex32(s: &str) -> Option<[u8; 32]> {
    if s.len() != 64 {
        return None;
    }
    let mut out = [0u8; 32];
    for (i, slot) in out.iter_mut().enumerate() {
        *slot = u8::from_str_radix(s.get(i * 2..i * 2 + 2)?, 16).ok()?;
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trip() {
        let id = iroh::SecretKey::generate().public();
        let t = Ticket {
            id,
            identity: [7; 32],
            relays: vec![RelaySpec {
                url: "https://203.0.113.7:7420".parse().unwrap(),
                pin: [9; 32],
                qad_port: 7421,
            }],
            addrs: vec!["192.168.1.38:7420".parse().unwrap(), "[2001:db8::1]:7420".parse().unwrap()],
        };
        let s = t.encode();
        assert!(s.starts_with(PREFIX));
        assert_eq!(Ticket::decode(&s), Some(t));
    }

    #[test]
    fn rejects_garbage() {
        assert_eq!(Ticket::decode("gct1"), None);
        assert_eq!(Ticket::decode("nope"), None);
    }

    #[test]
    fn relay_spec_line() {
        let line = format!("https://relay.example:7420 {} 7421", hex(&[0xab; 32]));
        let spec = RelaySpec::parse(&line).unwrap();
        assert_eq!(spec.qad_port, 7421);
        assert_eq!(RelaySpec::parse(&spec.render()), Some(spec));
    }
}
