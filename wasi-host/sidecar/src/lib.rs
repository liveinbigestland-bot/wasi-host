pub mod config;
pub mod identity;
pub mod ipc;
pub mod network;
pub mod protocol;
pub mod store;

use std::env;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use config::Config;
use identity::Identity;
use ipc::{Ipc, IpcEvent, RpcError};
use network::{Effect, Node};
use crate::config::MAX_IPC_FRAME_BYTES;
use tokio::time::{Instant, MissedTickBehavior};
use tracing_subscriber::EnvFilter;

pub const SIDECAR_VERSION: &str = env!("CARGO_PKG_VERSION");
pub const NETWORK_PROTOCOL: &str = "/wasi-host/1.0.0";

pub async fn run() -> Result<()> {
    let _ = tracing_subscriber::fmt()
        .with_env_filter(EnvFilter::try_from_default_env().unwrap_or_else(|_| "wasi_host_p2pd=trace,libp2p_kad=info".into()))
        .try_init();

    let ipc_addr = required_env("WASI_HOST_P2P_IPC_ADDR")?;
    let token = required_env("WASI_HOST_P2P_IPC_TOKEN")?;
    let config_path = required_env("WASI_HOST_P2P_CONFIG")?;

    if token.len() != 64 || !token.bytes().all(|b| b.is_ascii_hexdigit()) {
        bail!("WASI_HOST_P2P_IPC_TOKEN must be a 256-bit hex string");
    }

    let config = Config::load(&config_path)?;
    let identity = Identity::load(&config.key_file)?;
    tracing::info!(peer_id = %identity.public_key_hex, "identity loaded");
    let mut ipc = Ipc::connect(&ipc_addr, &token, SIDECAR_VERSION, NETWORK_PROTOCOL).await?;
    let epoch = ipc.epoch();
    let mut node = Node::new(config, identity, epoch)
        .map_err(|e| anyhow::anyhow!("{e}"))?;

    let run_duration = Duration::from_secs(node.config().run_duration_s);
    let shutdown_at = Instant::now() + run_duration;
    let mut maintenance = tokio::time::interval(Duration::from_secs(30));
    maintenance.set_missed_tick_behavior(MissedTickBehavior::Delay);
    maintenance.tick().await;
    let mut state_updates = tokio::time::interval(Duration::from_secs(5));
    state_updates.set_missed_tick_behavior(MissedTickBehavior::Delay);
    state_updates.tick().await;
    let mut deadlines = tokio::time::interval(Duration::from_millis(100));
    deadlines.set_missed_tick_behavior(MissedTickBehavior::Delay);

    let mut host_open = true;
    let mut shutting_down = false;
    while !shutting_down {
        tokio::select! {
            event = ipc.next(), if host_open => {
                match event {
                    Some(IpcEvent::Request(request)) => node.handle_host_request(request),
                    Some(IpcEvent::Eof) | None => {
                        host_open = false;
                        tracing::info!("host IPC or stdin closed; shutting down");
                        break;
                    }
                    Some(IpcEvent::Fatal(message)) => {
                        bail!("IPC failure: {message}");
                    }
                }
            }
            event = node.next_swarm_event() => {
                match event {
                    Some(e) => {
                        node.handle_swarm_event(e);
                        node.update_listeners();
                    }
                    None => { /* swarm closed normally */ },
                }
            }
            _ = deadlines.tick() => node.expire_requests(),
            _ = maintenance.tick() => node.maintain(),
            _ = state_updates.tick(), if node.ready() => {
                ipc.send_state(node.state()).await?;
            }
            _ = tokio::time::sleep_until(shutdown_at) => {
                tracing::info!("configured run duration elapsed");
                break;
            }
        }

        let effects: Vec<Effect> = node.drain_effects().collect();
        for effect in effects {
            match effect {
                Effect::Ready { peer_id, listen_addrs } => {
                    ipc.send_ready(peer_id, listen_addrs).await?;
                }
                Effect::Respond { id, result } => {
                    ipc.send_response(id, result).await?;
                    if node.shutdown_ack_id() == Some(id) {
                        shutting_down = true;
                    }
                }
                Effect::RespondChunked { id, result } => {
                    // fetch_parallel 完成：结果可能远超单帧上限，走分片发送。
                    // 阈值 = 单帧上限的一半，留足 JSON 包装余量。
                    let threshold = MAX_IPC_FRAME_BYTES / 2;
                    ipc.send_response_chunked(id, result, threshold).await?;
                }
                Effect::StateChanged => {
                    if node.ready() {
                        ipc.send_state(node.state()).await?;
                    }
                }
                // P1: 主动事件推送 — Zig 侧识别 type="event" 转发给 Core
                Effect::Event { topic, payload } => {
                    ipc.send_event(&topic, payload).await?;
                }
            }
        }
    }

    if host_open && !shutting_down {
        node.store().flush().context("flush store during shutdown")?;
    }
    Ok(())
}

fn required_env(name: &str) -> Result<String> {
    env::var(name).with_context(|| format!("missing environment variable {name}"))
}

impl From<anyhow::Error> for RpcError {
    fn from(value: anyhow::Error) -> Self {
        RpcError::internal(value.to_string())
    }
}
