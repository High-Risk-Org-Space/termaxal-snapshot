//! Throwaway SSH server for local development of frontends (no sshd needed).
//! Accepts one public key, supports direct-tcpip (`-L`) forwarding.
//!
//!   cargo run -p termaxal-core --example dev_sshd -- 2222 ~/.ssh/id_ed25519.pub

use std::sync::Arc;
use std::time::Duration;

use russh::Channel;
use russh::keys::{Algorithm, PrivateKey, PublicKey};
use russh::server::{self, Auth, ChannelOpenHandle, Msg, Session, VerifiedPublicKey};
use tokio::net::{TcpListener, TcpStream};

#[derive(Clone)]
struct Dev {
    authorized: PublicKey,
}

impl server::Handler for Dev {
    type Error = russh::Error;

    async fn auth_publickey(
        &mut self,
        user: &str,
        key: VerifiedPublicKey<'_>,
    ) -> Result<Auth, Self::Error> {
        let ok = key.public_key.key_data() == self.authorized.key_data();
        eprintln!("auth {user}: {}", if ok { "accepted" } else { "rejected" });
        Ok(if ok { Auth::Accept } else { Auth::reject() })
    }

    async fn channel_open_direct_tcpip(
        &mut self,
        channel: Channel<Msg>,
        host: &str,
        port: u32,
        _oa: &str,
        _op: u32,
        reply: ChannelOpenHandle,
        _s: &mut Session,
    ) -> Result<(), Self::Error> {
        eprintln!("direct-tcpip -> {host}:{port}");
        let Ok(mut tcp) = TcpStream::connect((host, port as u16)).await else {
            reply.reject(russh::ChannelOpenFailure::ConnectFailed).await;
            return Ok(());
        };
        reply.accept().await;
        tokio::spawn(async move {
            let mut ch = channel.into_stream();
            let _ = tokio::io::copy_bidirectional(&mut ch, &mut tcp).await;
        });
        Ok(())
    }

    async fn tcpip_forward(
        &mut self,
        address: &str,
        port: &mut u32,
        session: &mut Session,
    ) -> Result<bool, Self::Error> {
        let bind_host = if address.is_empty() || address == "localhost" {
            "127.0.0.1"
        } else {
            address
        };
        let Ok(listener) = TcpListener::bind((bind_host, *port as u16)).await else {
            return Ok(false);
        };
        let actual_port = listener.local_addr().unwrap().port() as u32;
        *port = actual_port;
        eprintln!("tcpip-forward listening on {bind_host}:{actual_port}");
        let handle = session.handle();
        let connected_addr = address.to_string();
        tokio::spawn(async move {
            while let Ok((mut tcp, peer)) = listener.accept().await {
                let h = handle.clone();
                let addr = connected_addr.clone();
                tokio::spawn(async move {
                    if let Ok(ch) = h
                        .channel_open_forwarded_tcpip(
                            addr,
                            actual_port,
                            peer.ip().to_string(),
                            peer.port() as u32,
                        )
                        .await
                    {
                        let mut s = ch.into_stream();
                        let _ = tokio::io::copy_bidirectional(&mut s, &mut tcp).await;
                    }
                });
            }
        });
        Ok(true)
    }
}

#[tokio::main]
async fn main() {
    let mut args = std::env::args().skip(1);
    let port: u16 = args.next().and_then(|p| p.parse().ok()).unwrap_or(2222);
    let pubkey_path = args
        .next()
        .expect("usage: dev_sshd <port> <authorized.pub>");
    let authorized =
        PublicKey::read_openssh_file(std::path::Path::new(&pubkey_path)).expect("read pubkey");
    let config = Arc::new(server::Config {
        keys: vec![PrivateKey::random(&mut rand::rng(), Algorithm::Ed25519).unwrap()],
        auth_rejection_time: Duration::from_millis(100),
        auth_rejection_time_initial: Some(Duration::ZERO),
        ..Default::default()
    });
    let listener = TcpListener::bind(("127.0.0.1", port)).await.unwrap();
    eprintln!("dev_sshd listening on 127.0.0.1:{port}");
    let dev = Dev { authorized };
    loop {
        let (sock, _) = listener.accept().await.unwrap();
        let (cfg, h) = (config.clone(), dev.clone());
        tokio::spawn(async move {
            if let Ok(s) = server::run_stream(cfg, sock, h).await {
                let _ = s.await;
            }
        });
    }
}
