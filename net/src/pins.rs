//! Relay certs are self-signed, so no CA vouches for them. Dialers accept a
//! relay's cert only when its SHA-256 is one they were told about (config or
//! ticket), then check the handshake signature against that cert as usual.

use std::collections::HashSet;
use std::io;
use std::sync::{Arc, RwLock};

use iroh_relay::tls::ServerCertVerifierBuilder;
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::{CryptoProvider, verify_tls13_signature};
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::{DigitallySignedStruct, Error, SignatureScheme};

use crate::util::sha256;

#[derive(Default, Debug)]
pub struct Pins {
    known: RwLock<HashSet<[u8; 32]>>,
}

impl Pins {
    pub fn add(&self, pin: [u8; 32]) {
        self.known.write().expect("pins lock").insert(pin);
    }

    fn holds(&self, cert: &[u8]) -> bool {
        self.known.read().expect("pins lock").contains(&sha256(cert))
    }

    pub fn verifier_builder(self: &Arc<Self>) -> ServerCertVerifierBuilder {
        let pins = self.clone();
        Arc::new(move |provider: Arc<CryptoProvider>| -> io::Result<Arc<dyn ServerCertVerifier>> {
            Ok(Arc::new(PinVerifier { pins: pins.clone(), provider }))
        })
    }
}

#[derive(Debug)]
struct PinVerifier {
    pins: Arc<Pins>,
    provider: Arc<CryptoProvider>,
}

impl ServerCertVerifier for PinVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, Error> {
        if self.pins.holds(end_entity) {
            return Ok(ServerCertVerified::assertion());
        }
        Err(Error::General("relay cert matches no pin".into()))
    }

    // Relays speak TLS 1.3 only; 1.2 never gets this far.
    fn verify_tls12_signature(
        &self,
        _message: &[u8],
        _cert: &CertificateDer<'_>,
        _dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, Error> {
        Err(Error::General("tls 1.2 refused".into()))
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, Error> {
        verify_tls13_signature(message, cert, dss, &self.provider.signature_verification_algorithms)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.provider.signature_verification_algorithms.supported_schemes()
    }
}
