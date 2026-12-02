//! libp2p Node 占位。Phase 2.1 构建探针：提供 crate 其余模块所需 API 轮廓，
//! 使 cargo build 能通过。完整 Swarm/Kademlia/AutoNAT/Relay v2 在 Phase 2.4/2.5。

use std::collections::VecDeque;

use anyhow::Result;
use libp2p::identity::PeerId;
use serde::Serialize;
use serde_json::{Value, json};

use crate::config::Config;
use crate::identity::Identity;
use crate::ipc::{HostRequest, RpcError};
use crate::store::Store;

pub enum Effect {
    Ready {
        peer_id: String,
        listen_addrs: Vec<String>,
    },
    Respond {
        id: u64,
        result: Result<Value, RpcError>,
    },
    StateChanged,
}

#[derive(Serialize, Default, Clone)]
pub struct State {
    pub management_id: String,
    pub peer_id: String,
    pub public_key: String,
    pub listen_addrs: Vec<String>,
    pub external_addrs: Vec<String>,
    pub connected_peers: u32,
    pub routing_peers: u32,
    pub store_count: u64,
    pub autonat_status: String,
    pub relay_peer_id: Option<String>,
    pub relay_reservation: bool,
    pub epoch: u64,
}

pub struct Node {
    pub peer_id: PeerId,
    config: Config,
    identity: Identity,
    epoch: u64,
    store: Store,
    effects: VecDeque<Effect>,
    shutdown_ack_id: Option<u64>,
    state: State,
    listen_addrs_raw: Vec<String>,
}

impl Node {
    pub fn new(config: Config, identity: Identity, epoch: u64) -> Result<Self> {
        let peer_id = identity.keypair.public().to_peer_id();
        let store = Store::in_memory(1024 * 1024);
        let listen_addrs_raw: Vec<String> = config.listen_addrs.iter().map(|a| a.to_string()).collect();
        let external_addrs: Vec<String> = config.external_addrs.iter().map(|a| a.to_string()).collect();
        let relay_peer_id = config.relay_addresses.first().map(|a| a.peer_id.clone());
        let management_id = identity.management_id.clone();
        let public_key_hex = identity.public_key_hex.clone();
        Ok(Self {
            peer_id,
            listen_addrs_raw: listen_addrs_raw.clone(),
            config,
            identity,
            epoch,
            store,
            effects: VecDeque::new(),
            shutdown_ack_id: None,
            state: State {
                management_id,
                peer_id: peer_id.to_string(),
                public_key: public_key_hex,
                listen_addrs: listen_addrs_raw.clone(),
                external_addrs,
                connected_peers: 0,
                routing_peers: 0,
                store_count: 0,
                autonat_status: "private".to_string(),
                relay_peer_id: relay_peer_id.map(|p| p.to_string()),
                relay_reservation: false,
                epoch,
            },
        })
    }

    pub fn config(&self) -> &Config { &self.config }
    pub fn identity(&self) -> &Identity { &self.identity }
    pub fn store(&self) -> &Store { &self.store }

    pub fn ready(&self) -> bool { !self.state.listen_addrs.is_empty() || !self.listen_addrs_raw.is_empty() }
    pub fn state(&self) -> Value { serde_json::to_value(&self.state).unwrap_or(json!({})) }
    pub fn shutdown_ack_id(&self) -> Option<u64> { self.shutdown_ack_id }

    pub fn drain_effects(&mut self) -> impl Iterator<Item = Effect> + use<'_> { self.effects.drain(..) }

    pub fn handle_host_request(&mut self, request: HostRequest) {
        let id = request.id;
        let response = match request.method.as_str() {
            "ping" => Ok(json!({"ok": true})),
            "shutdown" => {
                self.shutdown_ack_id = Some(id);
                Ok(json!({"ok": true}))
            }
            "get" => match request.params.get("key").and_then(|v| v.as_str()) {
                Some(_) => Ok(json!({"entry": null})),
                None => Err(RpcError::invalid("missing key")),
            },
            "put" => {
                let accepted = request.params.get("key").and_then(|v| v.as_str()).is_some()
                    && request.params.get("value").and_then(|v| v.as_str()).is_some();
                if accepted {
                    self.state.store_count += 1;
                    Ok(json!({"accepted": true}))
                } else {
                    Err(RpcError::invalid("missing key/value"))
                }
            }
            "state" => Ok(self.state()),
            other => Err(RpcError::invalid(format!("unknown method {other}"))),
        };
        self.effects.push_back(Effect::Respond { id, result: response });
    }

    pub fn swarm_mut(&mut self) -> Option<()> { None }
    pub fn handle_swarm_event(&mut self, _event: ()) {}
    pub fn expire_requests(&mut self) {}
    pub fn maintain(&mut self) {}
}
