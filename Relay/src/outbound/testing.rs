//! What the tests of outgoing connections need: a throwaway certificate authority, a TLS
//! server it vouches for and a small HTTP proxy, all on 127.0.0.1. Nothing here leaves the
//! computer, and no certificate or key is ever written to a file.

use ring::signature::{Ed25519KeyPair, KeyPair};
use rustls::pki_types::{CertificateDer, PrivatePkcs8KeyDer};
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

/// One DER value: the tag, the length, and the parts one after the other.
fn der(tag: u8, parts: &[&[u8]]) -> Vec<u8> {
    let body = parts.concat();
    let mut out = vec![tag];
    match body.len() {
        n @ 0..=0x7f => out.push(n as u8),
        n @ 0x80..=0xff => out.extend([0x81, n as u8]),
        n => out.extend([0x82, (n >> 8) as u8, n as u8]),
    }
    out.extend(body);
    out
}

const SEQUENCE: u8 = 0x30;
/// `id-Ed25519`, as an AlgorithmIdentifier.
const ED25519: [u8; 7] = [0x30, 5, 6, 3, 0x2b, 0x65, 0x70];

fn name(common: &str) -> Vec<u8> {
    let attribute = der(SEQUENCE, &[&[6, 3, 0x55, 4, 3], &der(0x0c, &[common.as_bytes()])]);
    der(SEQUENCE, &[&der(0x31, &[&attribute])])
}

/// A certificate for `key`, signed by `signer`. `extension` is the value of its one extension.
fn certificate(subject: &str, key: &Ed25519KeyPair, issuer: &str, signer: &Ed25519KeyPair, id: &[u8], extension: &[u8]) -> Vec<u8> {
    let valid = der(SEQUENCE, &[&der(0x17, &[b"200101000000Z"]), &der(0x17, &[b"491231235959Z"])]);
    let public = der(SEQUENCE, &[&ED25519, &der(3, &[&[0], key.public_key().as_ref()])]);
    let extension = der(SEQUENCE, &[&der(6, &[id]), &der(1, &[&[0xff]]), &der(4, &[extension])]);
    let body = der(
        SEQUENCE,
        &[
            &[0xa0, 3, 2, 1, 2],
            &[2, 1, 1],
            &ED25519,
            &name(issuer),
            &valid,
            &name(subject),
            &public,
            &der(0xa3, &[&der(SEQUENCE, &[&extension])]),
        ],
    );
    let signature = signer.sign(&body);
    der(SEQUENCE, &[&body, &ED25519, &der(3, &[&[0], signature.as_ref()])])
}

fn new_key() -> (Vec<u8>, Ed25519KeyPair) {
    let pkcs8 = Ed25519KeyPair::generate_pkcs8(&ring::rand::SystemRandom::new()).unwrap();
    (pkcs8.as_ref().to_vec(), Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).unwrap())
}

/// A certificate authority that exists for one test.
pub struct Authority {
    key: Ed25519KeyPair,
    pub root: CertificateDer<'static>,
}

impl Authority {
    pub fn new() -> Authority {
        let (_, key) = new_key();
        // basicConstraints: a certificate authority.
        let root = certificate("Test Authority", &key, "Test Authority", &key, &[0x55, 0x1d, 0x13], &der(SEQUENCE, &[&[1, 1, 0xff]]));
        Authority { key, root: root.into() }
    }

    /// A TLS server for `host` that answers every request with `200` and "hello".
    pub async fn serve(&self, host: &str) -> SocketAddr {
        let (pkcs8, key) = new_key();
        // subjectAltName: one DNS name.
        let names = der(SEQUENCE, &[&der(0x82, &[host.as_bytes()])]);
        let leaf = certificate("Test Server", &key, "Test Authority", &self.key, &[0x55, 0x1d, 0x11], &names);
        let config = rustls::ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(vec![leaf.into()], PrivatePkcs8KeyDer::from(pkcs8).into())
            .unwrap();
        let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(config));
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let at = listener.local_addr().unwrap();
        tokio::spawn(async move {
            while let Ok((tcp, _)) = listener.accept().await {
                let acceptor = acceptor.clone();
                tokio::spawn(async move {
                    let Ok(mut tls) = acceptor.accept(tcp).await else { return };
                    let mut buf = [0u8; 4096];
                    let _ = tls.read(&mut buf).await;
                    let _ = tls.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello").await;
                    let _ = tls.shutdown().await;
                });
            }
        });
        at
    }
}

/// What the fake proxy does with a request.
#[derive(Clone)]
pub enum Does {
    /// Opens the tunnel, whatever name was asked for, to this address.
    Tunnel(SocketAddr),
    /// The same after a while.
    Late(Duration, SocketAddr),
    /// Sends these bytes and keeps the connection open.
    Says(Vec<u8>),
    /// Takes the request and never answers.
    Nothing,
    /// Sends header lines without an end.
    Endless,
    /// Sends a good answer one byte at a time, one a second.
    Drips,
}

/// Starts a proxy. Returns its port and the head of every request it got.
pub async fn proxy(does: Does) -> (u16, Arc<Mutex<Vec<String>>>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let heads = Arc::new(Mutex::new(vec![]));
    let log = heads.clone();
    tokio::spawn(async move {
        while let Ok((mut client, _)) = listener.accept().await {
            let (does, log) = (does.clone(), log.clone());
            tokio::spawn(async move {
                let mut head = vec![];
                while !head.ends_with(b"\r\n\r\n") {
                    let Ok(byte) = client.read_u8().await else { return };
                    head.push(byte);
                }
                log.lock().unwrap().push(String::from_utf8(head).unwrap());
                if let Does::Late(wait, _) = does {
                    tokio::time::sleep(wait).await;
                }
                match does {
                    Does::Tunnel(to) | Does::Late(_, to) => {
                        let mut server = TcpStream::connect(to).await.unwrap();
                        // The client may have given up by now.
                        let _ = client.write_all(b"HTTP/1.1 200 Connection established\r\n\r\n").await;
                        let _ = tokio::io::copy_bidirectional(&mut client, &mut server).await;
                    }
                    Does::Says(bytes) => {
                        let _ = client.write_all(&bytes).await;
                        std::future::pending::<()>().await;
                    }
                    Does::Nothing => std::future::pending().await,
                    Does::Endless => while client.write_all(b"X-Padding: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\r\n").await.is_ok() {},
                    Does::Drips => {
                        for byte in b"HTTP/1.1 200 OK\r\n\r\n" {
                            if client.write_all(&[*byte]).await.is_err() {
                                return;
                            }
                            tokio::time::sleep(Duration::from_secs(1)).await;
                        }
                    }
                }
            });
        }
    });
    (port, heads)
}
