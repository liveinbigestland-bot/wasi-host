use std::io;
use std::net::SocketAddr;
use std::sync::Arc;

use anyhow::{Context, Result, bail};
use base64::Engine as _;
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::{TcpStream, tcp::OwnedWriteHalf};
use tokio::sync::{Mutex, mpsc};
use tokio::time::Duration;

use crate::config::MAX_IPC_FRAME_BYTES;

/// 分片响应时，每个 IPC chunk 事件携带的原始字节数（分片前）。
/// base64 后 ~1.33x，加上 JSON 包装，单帧约 350KB，远低于 16MB 上限，
/// 也避免 16MB 一次性分配。取 256KB 与 fetch_chunk_size 默认值对齐。
pub const IPC_CHUNK_PAYLOAD_BYTES: usize = 256 * 1024;

#[derive(Clone, Debug, Deserialize)]
pub struct HostRequest {
    pub v: u8,
    pub epoch: u64,
    pub id: u64,
    pub method: String,
    pub params: Value,
    /// Relative operation budget in milliseconds, not an absolute timestamp.
    pub deadline_ms: u64,
}

#[derive(Debug)]
pub enum IpcEvent {
    Request(HostRequest),
    Eof,
    Fatal(String),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RpcError {
    pub code: &'static str,
    pub message: String,
}

impl RpcError {
    pub fn invalid(message: impl Into<String>) -> Self {
        Self { code: "invalid_request", message: message.into() }
    }

    pub fn stale_epoch() -> Self {
        Self { code: "stale_epoch", message: "request epoch does not match active session".into() }
    }

    pub fn timeout() -> Self {
        Self { code: "timeout", message: "operation exceeded its deadline".into() }
    }

    pub fn unavailable(message: impl Into<String>) -> Self {
        Self { code: "unavailable", message: message.into() }
    }

    pub fn internal(message: impl Into<String>) -> Self {
        Self { code: "internal", message: message.into() }
    }
}

pub struct Ipc {
    epoch: u64,
    max_frame_bytes: usize,
    writer: Arc<Mutex<OwnedWriteHalf>>,
    events: mpsc::Receiver<IpcEvent>,
}

impl Ipc {
    pub async fn connect(
        address: &str,
        token: &str,
        sidecar_version: &str,
        network_protocol: &str,
    ) -> Result<Self> {
        let socket: SocketAddr = address.parse().context("invalid WASI_HOST_P2P_IPC_ADDR")?;
        if !socket.ip().is_loopback() {
            bail!("host IPC address must be loopback");
        }
        // 重试：host 可能还没开始 listen（Windows 上 spawn 有调度延迟）
        let mut last_err: Option<anyhow::Error> = None;
        let mut stream = None;
        const MAX_RETRIES: u32 = 50;
        for attempt in 1..=MAX_RETRIES {
            match TcpStream::connect(socket).await {
                Ok(s) => { stream = Some(s); break; }
                Err(e) => {
                    last_err = Some(anyhow::Error::new(e));
                    tokio::time::sleep(Duration::from_millis(100)).await;
                }
            }
        }
        let mut stream = stream.context("connect host IPC: retries exhausted")?;
        let mut stream = stream;
        stream.set_nodelay(true)?;
        let hello = json!({
            "v": 1,
            "type": "hello",
            "token": token,
            "sidecar_version": sidecar_version,
            "network_protocol": network_protocol,
        });
        write_frame(&mut stream, &serde_json::to_vec(&hello)?, MAX_IPC_FRAME_BYTES).await?;
        let response = read_frame(&mut stream, MAX_IPC_FRAME_BYTES)
            .await?
            .context("host closed during hello")?;
        let hello_ok: HelloOk = serde_json::from_slice(&response).context("invalid hello_ok")?;
        if hello_ok.v != 1 || hello_ok.kind != "hello_ok" {
            bail!("host did not return hello_ok");
        }

        let (mut reader, writer) = stream.into_split();
        let (sender, events) = mpsc::channel(256);
        let reader_sender = sender.clone();
        tokio::spawn(async move {
            loop {
                match read_frame(&mut reader, MAX_IPC_FRAME_BYTES).await {
                    Ok(Some(bytes)) => match serde_json::from_slice::<HostRequest>(&bytes) {
                        Ok(request) => {
                            if reader_sender.send(IpcEvent::Request(request)).await.is_err() {
                                return;
                            }
                        }
                        Err(error) => {
                            let _ = reader_sender
                                .send(IpcEvent::Fatal(format!("invalid request frame: {error}")))
                                .await;
                            return;
                        }
                    },
                    Ok(None) => {
                        let _ = reader_sender.send(IpcEvent::Eof).await;
                        return;
                    }
                    Err(error) => {
                        let _ = reader_sender
                            .send(IpcEvent::Fatal(format!("frame read failed: {error}")))
                            .await;
                        return;
                    }
                }
            }
        });
        Ok(Self {
            epoch: hello_ok.epoch,
            max_frame_bytes: MAX_IPC_FRAME_BYTES,
            writer: Arc::new(Mutex::new(writer)),
            events,
        })
    }

    pub fn epoch(&self) -> u64 {
        self.epoch
    }

    pub async fn next(&mut self) -> Option<IpcEvent> {
        self.events.recv().await
    }

    pub async fn send_ready(&self, peer_id: String, listen_addrs: Vec<String>) -> Result<()> {
        self.send(&json!({
            "v": 1,
            "type": "ready",
            "epoch": self.epoch,
            "peer_id": peer_id,
            "listen_addrs": listen_addrs,
        }))
        .await
    }

    pub async fn send_state(&self, state: Value) -> Result<()> {
        self.send(&json!({
            "v": 1,
            "type": "state",
            "epoch": self.epoch,
            "state": state,
        }))
        .await
    }

    pub async fn send_response(&self, id: u64, result: Result<Value, RpcError>) -> Result<()> {
        let value = match result {
            Ok(result) => json!({"v": 1, "epoch": self.epoch, "id": id, "result": result}),
            Err(error) => json!({
                "v": 1,
                "epoch": self.epoch,
                "id": id,
                "error": {"code": error.code, "message": error.message},
            }),
        };
        self.send(&value).await
    }

    /// 分片响应：当 result 序列化后超过 `threshold`（单帧上限）时，
    /// 先逐段发 `type=chunk` 事件（Zig reader 累积），最后发只带元数据的响应帧。
    /// result 小于 threshold 时退化为普通 send_response（向后兼容）。
    ///
    /// 背景：fetch_parallel 完成后所有 chunk base64 拼进一个响应，大 wasm（>2MB）
    /// 会让单帧超过 MAX_IPC_FRAME_BYTES，write_frame 直接报错导致 sidecar 崩溃。
    pub async fn send_response_chunked(
        &self,
        id: u64,
        result: Value,
        threshold: usize,
    ) -> Result<()> {
        let bytes = serde_json::to_vec(&result)?;
        if bytes.len() <= threshold {
            // 小结果：单帧直接返回
            let value = json!({"v": 1, "epoch": self.epoch, "id": id, "result": result});
            return self.send(&value).await;
        }

        // 大结果：先发分片，最终 result 只留 {chunked:true, total:N} 元数据
        let total = bytes.len();
        let mut offset: usize = 0;
        let mut seq: u64 = 0;
        while offset < total {
            let end = std::cmp::min(offset + IPC_CHUNK_PAYLOAD_BYTES, total);
            let payload = &bytes[offset..end];
            let encoded = base64::engine::general_purpose::STANDARD.encode(payload);
            // chunk 事件不带 id（Zig 按 topic=ipc_chunk 分流，累积到当前响应的缓冲）
            let chunk = json!({
                "v": 1,
                "type": "event",
                "epoch": self.epoch,
                "topic": "ipc_chunk",
                "payload": {
                    "id": id,
                    "seq": seq,
                    "offset": offset,
                    "total": total,
                    "data": encoded,
                },
            });
            self.send(&chunk).await?;
            offset = end;
            seq += 1;
        }

        let meta = json!({"chunked": true, "total": total});
        let value = json!({"v": 1, "epoch": self.epoch, "id": id, "result": meta});
        self.send(&value).await
    }

    /// P1: 主动事件推送（无 id，Zig 侧识别 type="event"）
    pub async fn send_event(&self, topic: &str, payload: Value) -> Result<()> {
        self.send(&json!({
            "v": 1,
            "type": "event",
            "epoch": self.epoch,
            "topic": topic,
            "payload": payload,
        }))
        .await
    }

    async fn send(&self, value: &Value) -> Result<()> {
        let bytes = serde_json::to_vec(value)?;
        let mut writer = self.writer.lock().await;
        write_frame(&mut *writer, &bytes, self.max_frame_bytes).await?;
        writer.flush().await.context("flush host IPC")
    }
}

#[derive(Deserialize)]
struct HelloOk {
    v: u8,
    #[serde(rename = "type")]
    kind: String,
    epoch: u64,
}

pub async fn read_frame<R>(reader: &mut R, maximum: usize) -> io::Result<Option<Vec<u8>>>
where
    R: AsyncRead + Unpin,
{
    let mut header = [0_u8; 4];
    match reader.read_exact(&mut header).await {
        Ok(_) => {}
        Err(error) if error.kind() == io::ErrorKind::UnexpectedEof => {
            let mut probe = [0_u8; 1];
            if header == [0; 4] && reader.read(&mut probe).await? == 0 {
                return Ok(None);
            }
            return Err(error);
        }
        Err(error) => return Err(error),
    }
    let length = u32::from_be_bytes(header) as usize;
    if length > maximum.min(MAX_IPC_FRAME_BYTES) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("frame length {length} exceeds limit"),
        ));
    }
    let mut body = vec![0; length];
    reader.read_exact(&mut body).await?;
    Ok(Some(body))
}

pub async fn write_frame<W>(writer: &mut W, body: &[u8], maximum: usize) -> io::Result<()>
where
    W: AsyncWrite + Unpin,
{
    if body.len() > maximum.min(MAX_IPC_FRAME_BYTES) || body.len() > u32::MAX as usize {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "outgoing frame exceeds limit",
        ));
    }
    writer.write_all(&(body.len() as u32).to_be_bytes()).await?;
    writer.write_all(body).await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn handles_fragmented_and_coalesced_frames() {
        let (mut writer, mut reader) = tokio::io::duplex(128);
        let task = tokio::spawn(async move {
            write_frame(&mut writer, br#"{"id":1}"#, 1024).await.unwrap();
            write_frame(&mut writer, br#"{"id":2}"#, 1024).await.unwrap();
        });
        let first = read_frame(&mut reader, 1024).await.unwrap().unwrap();
        let second = read_frame(&mut reader, 1024).await.unwrap().unwrap();
        assert_eq!(first, br#"{"id":1}"#);
        assert_eq!(second, br#"{"id":2}"#);
        task.await.unwrap();

        // 人工构造分裂帧：header(4) + 部分 body，然后剩余 body
        // body = {"id":1} = 8 字节
        let bytes = [0, 0, 0, 8, b'{', b'"', b'i', b'd', b'"', b':'];
        let (mut input, mut output) = tokio::io::duplex(32);
        tokio::spawn(async move {
            output.write_all(&bytes).await.unwrap();
            output.write_all(b"1}").await.unwrap();
        });
        assert_eq!(read_frame(&mut input, 1024).await.unwrap().unwrap(), br#"{"id":1}"#);
    }

    #[tokio::test]
    async fn rejects_oversized_frames_before_allocating_body() {
        let (mut input, mut output) = tokio::io::duplex(32);
        output.write_all(&1025_u32.to_be_bytes()).await.unwrap();
        let error = read_frame(&mut input, 1024).await.unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
        let error = write_frame(&mut output, &vec![0; 1025], 1024).await.unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
    }

    #[tokio::test]
    async fn clean_eof_is_not_an_error() {
        let (mut input, output) = tokio::io::duplex(32);
        drop(output);
        assert!(read_frame(&mut input, 1024).await.unwrap().is_none());
    }
}
