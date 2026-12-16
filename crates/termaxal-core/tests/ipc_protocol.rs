//! Wire-level tests of `Dispatcher::serve_connection`: NDJSON framing and the
//! JSON-RPC error paths, driven over an in-memory duplex stream. No SSH server
//! is involved; only methods that do not need a remote host are exercised.

use std::sync::Arc;
use std::time::Duration;

use serde_json::{Value, json};
use termaxal_core::error::code;
use termaxal_core::ipc::Dispatcher;
use termaxal_core::{Engine, EngineConfig};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, DuplexStream};

struct Conn {
    reader: BufReader<tokio::io::ReadHalf<DuplexStream>>,
    writer: tokio::io::WriteHalf<DuplexStream>,
}

impl Conn {
    async fn send(&mut self, raw: &str) {
        self.writer.write_all(raw.as_bytes()).await.unwrap();
        self.writer.flush().await.unwrap();
    }

    async fn recv(&mut self) -> Value {
        let mut line = String::new();
        let n = tokio::time::timeout(Duration::from_secs(5), self.reader.read_line(&mut line))
            .await
            .expect("reply within 5s")
            .unwrap();
        assert!(n > 0, "connection closed unexpectedly");
        assert!(line.ends_with('\n'), "replies are newline-terminated");
        serde_json::from_str(&line).unwrap()
    }

    /// True if the server closed the connection (EOF) within the timeout.
    async fn closed(&mut self) -> bool {
        let mut line = String::new();
        matches!(
            tokio::time::timeout(Duration::from_secs(5), self.reader.read_line(&mut line)).await,
            Ok(Ok(0)) | Ok(Err(_))
        )
    }
}

fn dispatcher(tmp: &tempfile::TempDir) -> (Arc<Dispatcher>, Arc<tokio::sync::Notify>) {
    let cfg = EngineConfig {
        ssh_config: None,
        known_hosts: tmp.path().join("known_hosts"),
        use_agent: false,
        default_identities: false,
        ..EngineConfig::default()
    };
    let shutdown = Arc::new(tokio::sync::Notify::new());
    let d = Arc::new(Dispatcher {
        engine: Engine::with_vault(cfg, tmp.path().join("vault.enc")),
        socket_display: "test".into(),
        shutdown: shutdown.clone(),
    });
    (d, shutdown)
}

fn connect(d: &Arc<Dispatcher>) -> Conn {
    let (a, b) = tokio::io::duplex(1 << 16);
    tokio::spawn(d.clone().serve_connection(b));
    let (r, w) = tokio::io::split(a);
    Conn {
        reader: BufReader::new(r),
        writer: w,
    }
}

#[tokio::test]
async fn malformed_json_is_a_parse_error_with_null_id() {
    let tmp = tempfile::tempdir().unwrap();
    let (d, _) = dispatcher(&tmp);
    let mut c = connect(&d);
    c.send("{not json\n").await;
    let r = c.recv().await;
    assert_eq!(r["jsonrpc"], "2.0");
    assert_eq!(r["id"], Value::Null);
    assert_eq!(r["error"]["code"], code::PARSE_ERROR);
    assert!(r.get("result").is_none());

    // The connection stays usable afterwards.
    c.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tunnel.list\"}\n")
        .await;
    let r = c.recv().await;
    assert_eq!(r["id"], 2);
    assert_eq!(r["result"], json!({"tunnels": []}));
}

#[tokio::test]
async fn wrong_jsonrpc_version_is_invalid_request() {
    let tmp = tempfile::tempdir().unwrap();
    let (d, _) = dispatcher(&tmp);
    let mut c = connect(&d);
    c.send("{\"jsonrpc\":\"1.0\",\"id\":\"x\",\"method\":\"tunnel.list\"}\n")
        .await;
    let r = c.recv().await;
    assert_eq!(r["id"], "x");
    assert_eq!(r["error"]["code"], code::INVALID_REQUEST);
}

#[tokio::test]
async fn unknown_method_and_bad_params() {
    let tmp = tempfile::tempdir().unwrap();
    let (d, _) = dispatcher(&tmp);
    let mut c = connect(&d);
    c.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"no.such\"}\n")
        .await;
    let r = c.recv().await;
    assert_eq!(r["error"]["code"], code::METHOD_NOT_FOUND);
    assert_eq!(r["error"]["message"], "unknown method 'no.such'");

    c.send(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tunnel.release\",\"params\":{\"lease_id\":\"x\"}}\n",
    )
    .await;
    let r = c.recv().await;
    assert_eq!(r["id"], 2);
    assert_eq!(r["error"]["code"], code::INVALID_PARAMS);

    // Missing required params (null params are treated as `{}`).
    c.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tunnel.down\"}\n")
        .await;
    let r = c.recv().await;
    assert_eq!(r["error"]["code"], code::INVALID_PARAMS);
}

#[tokio::test]
async fn engine_errors_map_to_application_codes() {
    let tmp = tempfile::tempdir().unwrap();
    let (d, _) = dispatcher(&tmp);
    let mut c = connect(&d);
    c.send(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tunnel.release\",\"params\":{\"lease_id\":42}}\n",
    )
    .await;
    let r = c.recv().await;
    assert_eq!(r["error"]["code"], code::NOT_FOUND);
    assert_eq!(r["error"]["message"], "lease 42 not found");

    c.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tunnel.down\",\"params\":{\"id\":7}}\n")
        .await;
    let r = c.recv().await;
    assert_eq!(r["error"]["code"], code::NOT_FOUND);
}

#[tokio::test]
async fn notifications_and_blank_lines_get_no_reply() {
    let tmp = tempfile::tempdir().unwrap();
    let (d, _) = dispatcher(&tmp);
    let mut c = connect(&d);
    // Blank line, then a notification (no id), then a real request: the first
    // reply on the wire must belong to the real request.
    c.send("\n   \n{\"jsonrpc\":\"2.0\",\"method\":\"tunnel.list\"}\n")
        .await;
    c.send("{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tunnel.list\"}\n")
        .await;
    let r = c.recv().await;
    assert_eq!(r["id"], 9);
}

#[tokio::test]
async fn pipelined_requests_are_answered_in_order() {
    let tmp = tempfile::tempdir().unwrap();
    let (d, _) = dispatcher(&tmp);
    let mut c = connect(&d);
    let mut batch = String::new();
    for id in 1..=5 {
        batch.push_str(&format!(
            "{{\"jsonrpc\":\"2.0\",\"id\":{id},\"method\":\"tunnel.list\"}}\n"
        ));
    }
    c.send(&batch).await;
    for id in 1..=5 {
        assert_eq!(c.recv().await["id"], id);
    }
}

#[tokio::test]
async fn shutdown_notifies_the_daemon() {
    let tmp = tempfile::tempdir().unwrap();
    let (d, shutdown) = dispatcher(&tmp);
    let notified = shutdown.notified();
    let mut c = connect(&d);
    c.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"daemon.shutdown\"}\n")
        .await;
    assert_eq!(c.recv().await["result"], json!({}));
    tokio::time::timeout(Duration::from_secs(5), notified)
        .await
        .expect("shutdown notified");
}

#[tokio::test]
async fn shell_stream_for_unknown_shell_is_rejected() {
    let tmp = tempfile::tempdir().unwrap();
    let (d, _) = dispatcher(&tmp);
    let mut c = connect(&d);
    c.send(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"shell.stream\",\"params\":{\"shell_id\":999999}}\n",
    )
    .await;
    let r = c.recv().await;
    assert_eq!(r["error"]["code"], code::INVALID_PARAMS);
    assert!(
        r["error"]["message"].as_str().unwrap().contains("999999"),
        "{r}"
    );

    c.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"shell.stream\",\"params\":{}}\n")
        .await;
    let r = c.recv().await;
    assert_eq!(r["id"], 2);
    assert_eq!(r["error"]["code"], code::INVALID_PARAMS);
}

#[tokio::test]
async fn oversized_request_line_drops_the_connection() {
    let tmp = tempfile::tempdir().unwrap();
    let (d, _) = dispatcher(&tmp);
    let mut c = connect(&d);
    // More than the 1 MiB per-line limit, without a newline.
    let big = "x".repeat((1 << 20) + 16);
    let writer = tokio::spawn(async move {
        let _ = c.writer.write_all(big.as_bytes()).await;
        c
    });
    let mut c = writer.await.unwrap();
    assert!(c.closed().await, "server should hang up on oversized input");
}
