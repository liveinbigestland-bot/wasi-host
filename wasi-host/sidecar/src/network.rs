//! libp2p Node：真实 Swarm + 组合 behaviour + 事件驱动主循环。
//!
//! libp2p 版本 =0.57.1。关键变化见文件底部注释。

use std::collections::{HashMap, HashSet, VecDeque};
use std::error::Error;
use std::sync::Arc;

use futures::StreamExt;
use libp2p::core::transport::OrTransport;
use libp2p::core::Transport;
use libp2p::{
    PeerId, Swarm,
    autonat, dcutr, identify, kad, noise, ping,
    request_response, relay, tcp, websocket, yamux,
    multiaddr::Multiaddr,
    identity::Keypair,
    swarm::{NetworkBehaviour, SwarmEvent},
};
use libp2p::swarm::Config as SwarmConfig;
use serde::Serialize;
use serde_json::{Value, json};

use crate::config::Config;
use crate::identity::Identity;
use crate::ipc::{HostRequest, RpcError};
use crate::protocol::{self, DhtRequest, DhtResponse, key_hash, request_response as build_request_response};
use crate::store::Store;

type DhtBehaviour = request_response::json::Behaviour<DhtRequest, DhtResponse>;
type DhtEvent = request_response::Event<DhtRequest, DhtResponse>;

#[derive(NetworkBehaviour)]
#[behaviour(to_swarm = "NodeEvent")]
pub struct NodeBehaviour {
    pub identify: identify::Behaviour,
    pub ping: ping::Behaviour,
    pub kademlia: kad::Behaviour<kad::store::MemoryStore>,
    pub dht: DhtBehaviour,
    pub autonat: autonat::Behaviour,
    pub relay: relay::Behaviour,
    pub dcutr: dcutr::Behaviour,
}

#[derive(Debug)]
pub enum NodeEvent {
    Identify(identify::Event),
    Ping(ping::Event),
    Kademlia(kad::Event),
    Dht(DhtEvent),
    AutoNat(autonat::Event),
    Relay(relay::Event),
    Dcutr(dcutr::Event),
}

impl From<identify::Event> for NodeEvent { fn from(e: identify::Event) -> Self { Self::Identify(e) } }
impl From<ping::Event> for NodeEvent { fn from(e: ping::Event) -> Self { Self::Ping(e) } }
impl From<kad::Event> for NodeEvent { fn from(e: kad::Event) -> Self { Self::Kademlia(e) } }
impl From<DhtEvent> for NodeEvent { fn from(e: DhtEvent) -> Self { Self::Dht(e) } }
impl From<autonat::Event> for NodeEvent { fn from(e: autonat::Event) -> Self { Self::AutoNat(e) } }
impl From<relay::Event> for NodeEvent { fn from(e: relay::Event) -> Self { Self::Relay(e) } }
impl From<dcutr::Event> for NodeEvent { fn from(e: dcutr::Event) -> Self { Self::Dcutr(e) } }

// ═══════════════════════════════════════════════════════════════
// Effect / State
// ═══════════════════════════════════════════════════════════════

pub enum Effect {
    Ready { peer_id: String, listen_addrs: Vec<String> },
    Respond { id: u64, result: Result<Value, RpcError> },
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
    pub relay_enabled: bool,
    pub epoch: u64,
}

// ═══════════════════════════════════════════════════════════════
// 挂起的远程 get/put 请求
// ═══════════════════════════════════════════════════════════════

#[derive(Debug, Clone, Copy)]
enum QueryStage { WaitingForPeers, WaitingForResponses }

struct PendingRequest {
    host_id: u64,
    started_at: std::time::Instant,
    deadline_ms: u64,
    sent: HashSet<PeerId>,
    results: Vec<(PeerId, Result<DhtResponse, String>)>,
    kind: PendingKind,
}

enum PendingKind {
    Get {
        key: String,
        local: Option<crate::store::Record>,
    },
    Put {
        record: crate::store::Record,
    },
}

// ═══════════════════════════════════════════════════════════════
// Node
// ═══════════════════════════════════════════════════════════════

pub struct Node {
    pub swarm: Swarm<NodeBehaviour>,
    pub peer_id: PeerId,
    config: Config,
    identity: Identity,
    epoch: u64,
    store: Store,

    effects: VecDeque<Effect>,
    shutdown_ack_id: Option<u64>,
    state: State,

    pending_requests: HashMap<u64, PendingRequest>,
    outstanding_queries: HashMap<kad::QueryId, (u64, QueryStage)>,
    outgoing_rpcs: HashMap<request_response::OutboundRequestId, (u64, PeerId)>,
}

// ——— Swarm 构造 ———

pub fn build_swarm(
    keypair: &Keypair,
    local_peer_id: PeerId,
    config: &Config,
) -> Result<Swarm<NodeBehaviour>, Box<dyn Error + Send + Sync>> {
    // WebSocket transport (plain WS over TCP, no TLS)
    let ws_transport = websocket::Config::new(tcp::tokio::Transport::new(tcp::Config::default()));

    // Raw TCP transport for direct connections
    let tcp_transport = tcp::tokio::Transport::new(tcp::Config::default());

    // Combine WS and TCP — libp2p auto-selects based on multiaddr.
    // OrTransport::new(priority, fallback): addresses ending in `/ws` or `/wss` hit WS, plain `/tcp` hit TCP.
    let mut ws_transport = ws_transport;
    // Detect whether any listen_addr requests WSS and auto-provision a self-signed TLS cert.
    let needs_wss = config.listen_addrs.iter().any(|a| {
        a.iter().any(|p| matches!(p, libp2p::multiaddr::Protocol::Wss(_)))
            || a.iter().any(|p| matches!(p, libp2p::multiaddr::Protocol::Tls))
    });
    if needs_wss {
        match provision_tls_cert(config) {
            Ok((key_der, cert_der)) => {
                let tls_cfg = websocket::tls::Config::new(
                    websocket::tls::PrivateKey::new(key_der),
                    [websocket::tls::Certificate::new(cert_der)],
                );
                match tls_cfg {
                    Ok(tls) => {
                        ws_transport.set_tls_config(tls);
                        tracing::info!("WSS: self-signed TLS configured");
                    }
                    Err(e) => {
                        tracing::warn!("WSS: TLS config failed: {e} — /wss listen addrs will error");
                    }
                }
            }
            Err(e) => {
                tracing::warn!("WSS: cert provision failed: {e} — falling back to plain WS only");
            }
        }
    }

    let combined = OrTransport::new(ws_transport, tcp_transport);

    let transport = combined
        .upgrade(libp2p::core::upgrade::Version::V1Lazy)
        .authenticate(noise::Config::new(keypair)?)
        .multiplex(yamux::Config::default())
        .boxed();

    // 构造 behaviour
    let identify = identify::Behaviour::new(
        identify::Config::new("wasi-host/identify".to_string(), keypair.public())
    );
    let ping = ping::Behaviour::new(ping::Config::default());
    let kademlia = kad::Behaviour::new(
        local_peer_id,
        kad::store::MemoryStore::new(local_peer_id),
    );
    let dht = build_request_response();
    let autonat = autonat::Behaviour::new(local_peer_id, Default::default());
    // relay Behaviour 默认同时支持 client + server, 映射 JSON 里的限制参数
    let relay_config = relay::Config {
        max_reservations: config.relay.max_reservations as usize,
        max_reservations_per_peer: relay::Config::default().max_reservations_per_peer,
        reservation_duration: relay::Config::default().reservation_duration,
        reservation_rate_limiters: Vec::new(),
        max_circuits: config.relay.max_reservations as usize, // 默认上限
        max_circuits_per_peer: config.relay.max_circuits_per_peer as usize,
        max_circuit_duration: std::time::Duration::from_secs(config.relay.max_circuit_duration_s),
        max_circuit_bytes: config.relay.max_circuit_bytes,
        circuit_src_rate_limiters: Vec::new(),
    };
    let relay = relay::Behaviour::new(local_peer_id, relay_config);
    let dcutr = dcutr::Behaviour::new(local_peer_id);

    let behaviour = NodeBehaviour {
        identify,
        ping,
        kademlia,
        dht,
        autonat,
        relay,
        dcutr,
    };

    let swarm_config = SwarmConfig::with_executor(|f| { tokio::spawn(f); });
    let mut swarm = Swarm::new(transport, behaviour, local_peer_id, swarm_config);

    for addr in &config.listen_addrs {
        let _ = swarm.listen_on(addr.clone())?;
    }
    for addr in &config.external_addrs {
        swarm.add_external_address(addr.clone());
    }

    for peer_addr in &config.bootstrap {
        swarm.behaviour_mut().kademlia.add_address(&peer_addr.peer_id, peer_addr.address.clone());
        let _ = swarm.dial(peer_addr.full_address.clone());
    }
    if !config.bootstrap.is_empty() {
        let _ = swarm.behaviour_mut().kademlia.bootstrap();
    }

    // 连接已知 relay servers (作为 relay client)
    for relay_addr in &config.relay_addresses {
        tracing::info!(peer=%relay_addr.peer_id, "dialing relay server");
        let _ = swarm.dial(relay_addr.full_address.clone());
    }

    Ok(swarm)
}

/// 让 swarm 用 tokio executor。
///
/// libp2p swarm::Executor trait 有 blanket impl `impl<F: Fn(Pin<Box<...>>)> Executor for F`，
/// 所以直接传闭包即可：`SwarmConfig::with_executor(|f| tokio::spawn(f))`

impl Node {
    pub fn new(
        config: Config,
        identity: Identity,
        epoch: u64,
    ) -> Result<Self, Box<dyn Error + Send + Sync>> {
        let peer_id = identity.keypair.public().to_peer_id();
        let public_key_hex = identity.public_key_hex.clone();
        let management_id = identity.management_id.clone();
        let external_addrs: Vec<String> = config.external_addrs.iter().map(|a| a.to_string()).collect();
        // relay_enabled = 作为 server 开启 OR 作为 client 连接了 relay
        let relay_enabled = config.relay.server || !config.relay_addresses.is_empty();
        let data_dir = config.data_dir.clone();
        let max_record_bytes = config.max_record_bytes;

        let store = if data_dir.as_os_str().is_empty() {
            Store::in_memory(max_record_bytes)
        } else {
            Store::load(&data_dir, max_record_bytes)?
        };
        let store_count = store.count() as u64;

        let swarm = build_swarm(&identity.keypair, peer_id, &config)?;

        let mut node = Self {
            swarm,
            peer_id,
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
                listen_addrs: Vec::new(),
                external_addrs,
                connected_peers: 0,
                routing_peers: 0,
                store_count,
                autonat_status: "unknown".to_string(),
                relay_enabled,
                epoch,
            },
            pending_requests: HashMap::new(),
            outstanding_queries: HashMap::new(),
            outgoing_rpcs: HashMap::new(),
        };
        // 立即用 swarm 当前 listeners 生成 Ready effect，不等第一个 swarm 事件
        node.update_listeners();
        Ok(node)
    }

    pub fn config(&self) -> &Config { &self.config }
    pub fn identity(&self) -> &Identity { &self.identity }
    pub fn store(&self) -> &Store { &self.store }
    pub fn store_mut(&mut self) -> &mut Store { &mut self.store }
    pub fn ready(&self) -> bool { !self.state.listen_addrs.is_empty() }
    pub fn state(&self) -> Value { serde_json::to_value(&self.state).unwrap_or(json!({})) }
    pub fn shutdown_ack_id(&self) -> Option<u64> { self.shutdown_ack_id }
    pub fn drain_effects(&mut self) -> impl Iterator<Item = Effect> + use<'_> { self.effects.drain(..) }

    // — Host request 入口 —

    pub fn handle_host_request(&mut self, request: HostRequest) {
        let id = request.id;
        let result = match request.method.as_str() {
            "ping" => Some(Ok(json!({"ok": true}))),
            "shutdown" => {
                self.shutdown_ack_id = Some(id);
                Some(Ok(json!({"ok": true})))
            }
            "state" => Some(Ok(self.state())),
            "get" => self.handle_get_host(id, &request, request.deadline_ms),
            "put" => Some(self.handle_put_host(id, &request)),
            other => Some(Err(RpcError::invalid(format!("unknown method {other}")))),
        };
        if let Some(result) = result {
            self.effects.push_back(Effect::Respond { id, result });
        }
        // None = 异步 pending，稍后 try_complete_pending / expire_requests 会发真正的 response
    }

    /// 返回 Some(result) 表示同步完成；返回 None 表示已建立 pending，稍后 async 完成。
    fn handle_get_host(&mut self, host_id: u64, request: &HostRequest, request_deadline_ms: u64) -> Option<Result<Value, RpcError>> {
        let key = match request.params.get("key").and_then(|v| v.as_str()) {
            Some(k) => k.to_string(),
            None => return Some(Err(RpcError::invalid("missing key"))),
        };
        let local = self.store.get(&key).cloned();

        // 本地有且可见 → 立即返回
        if local.as_ref().is_some_and(|r| r.visible_to_host()) {
            return Some(Ok(build_get_response(&key, local.as_ref())));
        }

        // 本地 miss / 不可见 → 查找远端 peer 发 DhtRequest
        let h = key_hash(&key);
        // 顶层 deadline_ms 是现行协议；保留 params 覆盖以兼容旧调用方。
        let deadline_ms = request.params.get("deadline_ms")
            .and_then(|v| v.as_u64())
            .filter(|ms| *ms > 0)
            .unwrap_or(if request_deadline_ms > 0 {
                request_deadline_ms
            } else {
                self.config.request_timeout_ms
            });
        let num_copies = 3;

        // 优先用同步的本地 routing table peers
        let binding = kad::KBucketKey::new(h.to_vec());
        let peers: Vec<PeerId> = self.swarm.behaviour_mut().kademlia
            .get_closest_local_peers(&binding)
            .take(num_copies)
            .map(|k| *k.preimage())
            .collect();

        // 如果本地有 peers → 直接发 request-response，不经过 kademlia 异步查询
        if !peers.is_empty() {
            let mut pending = PendingRequest {
                host_id,
                started_at: std::time::Instant::now(),
                deadline_ms,
                sent: HashSet::new(),
                results: Vec::new(),
                kind: PendingKind::Get { key: key.clone(), local: local.clone() },
            };
            for peer_id in &peers {
                let request = dht_request_from_kind(&pending.kind);
                let rpc_id = self.swarm.behaviour_mut().dht.send_request(peer_id, request);
                self.outgoing_rpcs.insert(rpc_id, (host_id, *peer_id));
                pending.sent.insert(*peer_id);
            }
            self.pending_requests.insert(host_id, pending);
            return None;
        }

        // 本地无 peers → fallback 到 Kademlia 异步查询
        let query_id = self.swarm.behaviour_mut().kademlia.get_closest_peers(h.to_vec());
        self.pending_requests.insert(host_id, PendingRequest {
            host_id,
            started_at: std::time::Instant::now(),
            deadline_ms,
            sent: HashSet::new(),
            results: Vec::new(),
            kind: PendingKind::Get { key: key.clone(), local: local.clone() },
        });
        self.outstanding_queries.insert(query_id, (host_id, QueryStage::WaitingForPeers));
        None
    }

    fn handle_put_host(&mut self, host_id: u64, request: &HostRequest) -> Result<Value, RpcError> {
        let key = request.params.get("key").and_then(|v| v.as_str())
            .ok_or_else(|| RpcError::invalid("missing key"))?
            .to_string();
        let value = request.params.get("value").and_then(|v| v.as_str())
            .ok_or_else(|| RpcError::invalid("missing value"))?
            .to_string();
        let owner = request.params.get("owner").and_then(|v| v.as_str())
            .unwrap_or(self.identity.management_id.as_str())
            .to_string();
        let permission = request.params.get("permission").and_then(|v| v.as_u64())
            .map(|v| v as u8).unwrap_or(0);

        let record = match self.store.put_local(key.clone(), value, owner, permission) {
            Ok(r) => r,
            Err(e) => return Err(RpcError::internal(e.to_string())),
        };
        self.state.store_count = self.store.count() as u64;
        self.effects.push_back(Effect::StateChanged);

        // 异步 closest peers + put replicated
        let h = key_hash(&key);
        let query_id = self.swarm.behaviour_mut().kademlia.get_closest_peers(h.to_vec());
        self.outstanding_queries.insert(query_id, (host_id, QueryStage::WaitingForPeers));
        self.pending_requests.insert(host_id, PendingRequest {
            host_id,
            started_at: std::time::Instant::now(),
            deadline_ms: self.config.request_timeout_ms,
            sent: HashSet::new(),
            results: Vec::new(),
            kind: PendingKind::Put { record: record.clone() },
        });

        Ok(json!({"accepted": true, "version": record.version, "owner": record.owner, "permission": record.permission}))
    }

    pub fn store_count(&self) -> usize { self.store.count() }

    /// 判断一个 listen addr 里的 IP 是否应该广播出去。
    /// 过滤掉 Docker/bridge/临时容器网段（172.17-19.0.0/16 默认 Docker bridge），
    /// 以及 127.0.0.1（loopback）和 0.0.0.0（通配符）。
    /// 保留：公网 IP、物理 LAN（192.168.x.x、10.x.x.x）、
    ///       用户在 config 里显式指定的 listen addr（/ip4/0.0.0.0/tcp/* 除外）。
    fn should_broadcast_listen(addr: &str, is_config: bool) -> bool {
        // loopback 永远不广播
        if addr.contains("/ip4/127.0.0.1/") || addr.contains("/ip6/::1/") { return false; }
        // 通配符 0.0.0.0 只用于 listen_on，不作为外部地址广播
        if addr.contains("/ip4/0.0.0.0/") { return is_config; } // config 里保留给 swarm 内部使用
        // 提取 IPv4 地址做网段过滤
        if let Some(ip_start) = addr.find("/ip4/") {
            let ip_part = &addr[ip_start + 5..]; // e.g. "172.17.0.1/tcp/20808"
            if let Some(slash) = ip_part.find('/') {
                let ip = &ip_part[..slash]; // e.g. "172.17.0.1"
                // 先允许 config 里显式配置的（用户知道自己在做什么）
                if is_config { return true; }
                let octets: Vec<u8> = ip.split('.').filter_map(|s| s.parse().ok()).collect();
                if octets.len() == 4 {
                    // 172.17.x.x / 172.18.x.x / 172.19.x.x / 172.20-31.x.x — Docker bridge range
                    if octets[0] == 172 && (17..=31).contains(&octets[1]) {
                        return false;
                    }
                    // 10.x.x.x /8 — 保守放行（有些集群用这个）
                    // 192.168.x.x — 放行
                    // 其他公网 IPv4 — 放行
                }
            }
        }
        true
    }

    /// 从 config.listen_addrs + swarm 已记录的 listeners 合并更新 listen 地址并 push Ready effect。
    /// libp2p 0.57 的 Swarm::listeners() 在 listen_on 后可能异步填充，所以直接用 config 的地址更可靠。
    pub fn update_listeners(&mut self) {
        if !self.state.listen_addrs.is_empty() { return; }
        let mut addrs: Vec<String> = Vec::new();
        // 先用 config 声明的 listen_addrs（swarm 已经 listen_on 过）— 不过滤，用户自己配的
        for a in &self.config.listen_addrs {
            let s = a.to_string();
            if Self::should_broadcast_listen(&s, true) && !addrs.contains(&s) { addrs.push(s); }
        }
        // 再用 swarm.listeners() 补充 — 过滤 Docker/bridge 网段
        for a in self.swarm.listeners() {
            let s = a.to_string();
            if Self::should_broadcast_listen(&s, false) && !addrs.contains(&s) { addrs.push(s); }
        }
        if addrs.is_empty() {
            // 保底：至少用 config listen_on 的第一个（让 libp2p 自己处理 NAT）
            if let Some(a) = self.config.listen_addrs.first() {
                addrs.push(a.to_string());
            }
        }
        if addrs.is_empty() { return; }
        tracing::info!(listen_addrs = ?addrs, "swarm: ready listen addrs");
        self.state.listen_addrs = addrs.clone();
        let peer_id = self.peer_id.to_string();
        self.effects.push_back(Effect::Ready { peer_id, listen_addrs: addrs });
    }

    pub fn handle_swarm_event(&mut self, event: NodeEvent) {
        tracing::debug!("handle_swarm_event: {:?}", std::mem::discriminant(&event));
        match event {
            NodeEvent::Identify(e) => self.on_identify(e),
            NodeEvent::Ping(e) => self.on_ping(e),
            NodeEvent::Kademlia(e) => self.on_kademlia(e),
            NodeEvent::Dht(e) => self.on_dht(e),
            NodeEvent::AutoNat(e) => self.on_autonat(e),
            NodeEvent::Relay(e) => self.on_relay(e),
            NodeEvent::Dcutr(e) => self.on_dcutr(e),
        }
    }

    fn on_identify(&mut self, event: identify::Event) {
        match event {
            identify::Event::Received { peer_id, info, .. } => {
                let mut addrs = info.listen_addrs;
                // 如果 identify 还没报告 listen addrs（race: listen_on 异步注册），
                // 用已知 bootstrap peer 的地址作为 fallback
                if addrs.is_empty() {
                    for b in &self.config.bootstrap {
                        if b.peer_id == peer_id {
                            addrs.push(b.address.clone());
                        }
                    }
                }
                if !addrs.is_empty() {
                    for addr in &addrs {
                        let _ = self.swarm.behaviour_mut().kademlia.add_address(&peer_id, addr.clone());
                    }
                    let _ = self.swarm.behaviour_mut().kademlia.bootstrap();
                }
                self.state.routing_peers = self.swarm.connected_peers().count() as u32;
                self.effects.push_back(Effect::StateChanged);
            }
            _ => {}
        }
    }
    fn on_ping(&mut self, event: ping::Event) { let _ = event; }

    fn on_kademlia(&mut self, event: kad::Event) {
        match event {
            kad::Event::OutboundQueryProgressed { id, result, .. } => {
                self.on_query_progressed(id, result);
            }
            _ => {}
        }
    }

    fn on_query_progressed(&mut self, id: kad::QueryId, result: kad::QueryResult) {
        let Some((host_id, _)) = self.outstanding_queries.remove(&id) else {
            return;
        };
        let pending = match self.pending_requests.get_mut(&host_id) {
            Some(p) => p,
            None => return,
        };

        match result {
            kad::QueryResult::GetClosestPeers(Ok(closest)) => {
                let peers: Vec<PeerId> = closest.peers.iter().map(|p| p.peer_id).collect();
                let num_copies = 3.min(peers.len().max(1));
                for peer_id in peers.iter().take(num_copies) {
                    if pending.sent.contains(peer_id) { continue; }
                    let request = match &pending.kind {
                        PendingKind::Get { local, .. } => {
                            if local.as_ref().is_some_and(|r| r.visible_to_host()) { break; }
                            dht_request_from_kind(&pending.kind)
                        }
                        PendingKind::Put { .. } => dht_request_from_kind(&pending.kind),
                    };
                    let rpc_id = self.swarm.behaviour_mut().dht.send_request(peer_id, request);
                    self.outgoing_rpcs.insert(rpc_id, (host_id, *peer_id));
                    pending.sent.insert(*peer_id);
                }
            }
            kad::QueryResult::GetClosestPeers(Err(_e)) => {
                self.pending_requests.remove(&host_id);
                self.effects.push_back(Effect::Respond {
                    id: host_id,
                    result: Err(RpcError::unavailable("kademlia query failed")),
                });
            }
            _ => {}
        }
    }

    fn on_dht(&mut self, event: DhtEvent) {
        use request_response::{Event, Message, OutboundFailure};
        match event {
            Event::Message { peer, message, .. } => match message {
                Message::Request { request, channel, .. } => {
                    self.handle_inbound_dht(peer, request, channel);
                }
                Message::Response { request_id, response } => {
                    let Some((host_id, remote)) = self.outgoing_rpcs.remove(&request_id) else { return };
                    let pending = match self.pending_requests.get_mut(&host_id) {
                        Some(p) => p,
                        None => return,
                    };
                    pending.results.push((remote, Ok(response)));
                    self.try_complete_pending(host_id);
                }
            },
            Event::OutboundFailure { request_id, error, .. } => {
                let Some((host_id, _remote)) = self.outgoing_rpcs.remove(&request_id) else { return };
                let pending = match self.pending_requests.get_mut(&host_id) {
                    Some(p) => p,
                    None => return,
                };
                let msg = match error {
                    OutboundFailure::DialFailure => "dial failure",
                    OutboundFailure::ConnectionClosed => "connection closed",
                    OutboundFailure::UnsupportedProtocols => "unsupported protocol",
                    OutboundFailure::Timeout => "timeout",
                    _ => "other",
                };
                let last_peer = pending.sent.iter().last().copied().unwrap_or(PeerId::random());
                pending.results.push((last_peer, Err(msg.to_string())));
                self.try_complete_pending(host_id);
            }
            _ => {}
        }
    }

    fn handle_inbound_dht(
        &mut self,
        peer: PeerId,
        request: DhtRequest,
        channel: request_response::ResponseChannel<DhtResponse>,
    ) {
        let response = match request {
            DhtRequest::Get { key, key_hash: received_hash } => {
                let local_hash = protocol::key_hash(&key);
                if local_hash != received_hash {
                    DhtResponse::Internal { message: "key_hash mismatch".into() }
                } else {
                    match self.store.get(&key) {
                        Some(record) => {
                            if record.visible_to_peer(&peer) {
                                DhtResponse::Found { record: record.clone() }
                            } else {
                                DhtResponse::Forbidden
                            }
                        }
                        None => DhtResponse::NotFound,
                    }
                }
            }
            DhtRequest::Put { record, replicated } => {
                if !replicated {
                    if record.owner != self.identity.management_id {
                        DhtResponse::Forbidden
                    } else {
                        match self.store.put_local(record.key.clone(), record.value.clone(), record.owner.clone(), record.permission) {
                            Ok(r) => DhtResponse::Accepted { outcome: "inserted".into(), new_version: Some(r.version) },
                            Err(e) => DhtResponse::Internal { message: e.to_string() },
                        }
                    }
                } else {
                    match self.store.apply_replica(record) {
                        Ok(crate::store::ApplyOutcome::Inserted) => DhtResponse::Accepted { outcome: "inserted".into(), new_version: None },
                        Ok(crate::store::ApplyOutcome::Updated) => DhtResponse::Accepted { outcome: "updated".into(), new_version: None },
                        Ok(crate::store::ApplyOutcome::Duplicate) => DhtResponse::Accepted { outcome: "duplicate".into(), new_version: None },
                        Ok(crate::store::ApplyOutcome::Stale) => DhtResponse::Accepted { outcome: "stale".into(), new_version: None },
                        Err(e) => DhtResponse::Internal { message: e.to_string() },
                    }
                }
            }
        };
        let _ = self.swarm.behaviour_mut().dht.send_response(channel, response);
    }

    fn try_complete_pending(&mut self, host_id: u64) {
        let Some(pending) = self.pending_requests.get(&host_id) else { return };
        let num_sent = pending.sent.len();
        let num_done = pending.results.len();
        let deadline_hit = std::time::Instant::now()
            .duration_since(pending.started_at)
            .as_millis() as u64 >= pending.deadline_ms;

        if !deadline_hit && num_done < num_sent { return; }

        let result = match &pending.kind {
            PendingKind::Get { key, local } => {
                let mut found: Option<crate::store::Record> = None;
                let mut forbidden = false;
                for (_peer_id, res) in &pending.results {
                    match res {
                        Ok(DhtResponse::Found { record }) => {
                            if found.is_none() || record.version > found.as_ref().unwrap().version {
                                found = Some(record.clone());
                            }
                        }
                        Ok(DhtResponse::Forbidden) => { forbidden = true; }
                        _ => {}
                    }
                }
                match (found, local) {
                    (Some(f), Some(l)) if l.version >= f.version && l.visible_to_host() =>
                        Ok(build_get_response(key, Some(l))),
                    (Some(f), _) => Ok(build_get_response(key, Some(&f))),
                    (None, Some(l)) if l.visible_to_host() => Ok(build_get_response(key, Some(l))),
                    (None, _) if forbidden => Err(RpcError::unavailable("permission denied")),
                    (None, _) => Ok(build_get_response(key, None)),
                }
            }
            PendingKind::Put { .. } => {
                let any_ok = pending.results.iter().any(|(_, r)| matches!(r, Ok(DhtResponse::Accepted { .. })));
                if any_ok {
                    Ok(json!({"accepted": true, "replicated": true}))
                } else if pending.results.is_empty() {
                    Err(RpcError::timeout())
                } else {
                    Ok(json!({"accepted": false, "replicated": false}))
                }
            }
        };

        self.pending_requests.remove(&host_id);
        self.effects.push_back(Effect::Respond { id: host_id, result });
    }

    pub fn expire_requests(&mut self) {
        let mut expired = Vec::new();
        for (host_id, pending) in &self.pending_requests {
            let elapsed = std::time::Instant::now()
                .duration_since(pending.started_at).as_millis() as u64;
            if elapsed >= pending.deadline_ms {
                expired.push(*host_id);
            }
        }
        for id in expired {
            self.try_complete_pending(id);
        }
    }

    pub fn maintain(&mut self) {
        let connected = self.swarm.connected_peers().count() as u32;
        let changed = self.state.connected_peers != connected
            || self.state.store_count != self.store.count() as u64;
        self.state.connected_peers = connected;
        self.state.store_count = self.store.count() as u64;
        if changed {
            self.effects.push_back(Effect::StateChanged);
        }
    }

    fn on_autonat(&mut self, event: autonat::Event) {
        match event {
            autonat::Event::StatusChanged { new, .. } => {
                self.state.autonat_status = format!("{new:?}").to_ascii_lowercase();
                self.effects.push_back(Effect::StateChanged);
            }
            _ => {}
        }
    }

    fn on_relay(&mut self, event: relay::Event) { let _ = event; }
    fn on_dcutr(&mut self, event: dcutr::Event) { let _ = event; }

    pub async fn next_swarm_event(&mut self) -> Option<NodeEvent> {
        let ev = self.swarm.next().await;
        match &ev {
            Some(SwarmEvent::NewListenAddr { address, .. }) => tracing::info!(%address, "swarm: new listen addr"),
            Some(SwarmEvent::ConnectionEstablished { peer_id, .. }) => {
                tracing::info!(%peer_id, "swarm: connection established");
            }
            Some(SwarmEvent::ConnectionClosed { peer_id, .. }) => {
                tracing::info!(%peer_id, "swarm: connection closed");
            }
            Some(SwarmEvent::Dialing { peer_id: Some(p), .. }) => tracing::info!(%p, "swarm: dialing"),
            Some(SwarmEvent::OutgoingConnectionError { peer_id: Some(p), error, .. }) => {
                tracing::warn!(%p, ?error, "swarm: dial failure");
            }
            _ => {}
        }
        match ev {
            Some(SwarmEvent::Behaviour(e)) => Some(e),
            _ => None,
        }
    }
}

// ═══════════════════════════════════════════════════════════════
// helpers
// ═══════════════════════════════════════════════════════════════

fn build_get_response(key: &str, record: Option<&crate::store::Record>) -> Value {
    match record {
        Some(r) => json!({"found": true, "entry": {
            "found": true,
            "key": key,
            "value": r.value,
            "owner": r.owner,
            "permission": r.permission,
            "version": r.version,
        }}),
        None => json!({"found": false}),
    }
}

fn dht_request_from_kind(kind: &PendingKind) -> DhtRequest {
    match kind {
        PendingKind::Get { key, .. } => {
            let h = key_hash(key);
            DhtRequest::Get { key: key.clone(), key_hash: h }
        }
        PendingKind::Put { record } => {
            DhtRequest::Put { record: record.clone(), replicated: true }
        }
    }
}

// ═══════════════════════════════════════════════════════════════
// WSS — self-signed TLS cert provisioning (rcgen 0.13)
// ═══════════════════════════════════════════════════════════════

/// Generate (or load cached) a self-signed TLS certificate for WSS.
///
/// Files are stored in `<data_dir>/wss_cert.der` + `<data_dir>/wss_key.der`.
/// SANs are collected from listen_addrs, external_addrs, loopback + OS-discovered local IPs.
/// We intentionally cover external_addrs (user-declared public IPs/DNS) so that HTTPS
/// clients (browsers) can connect without SAN-mismatch errors.
fn provision_tls_cert(config: &Config) -> Result<(Vec<u8>, Vec<u8>), Box<dyn Error + Send + Sync>> {
    use std::fs;

    let data_dir = &config.data_dir;
    if !data_dir.as_os_str().is_empty() {
        fs::create_dir_all(data_dir)?;
    }
    let cert_path = data_dir.join("wss_cert.der");
    let key_path = data_dir.join("wss_key.der");

    // Return cached if both files exist on disk.
    if cert_path.exists() && key_path.exists() {
        tracing::info!("WSS: loading cached cert from {}", cert_path.display());
        let cert = fs::read(&cert_path)?;
        let key = fs::read(&key_path)?;
        return Ok((key, cert));
    }

    // Collect SAN strings (rcgen auto-detects DNS vs IP from the string content).
    let mut san_strings: Vec<String> = Vec::new();
    san_strings.push("localhost".into());
    san_strings.push("127.0.0.1".into());
    san_strings.push("::1".into());

    let mut extract_from_addr = |addr: &libp2p::multiaddr::Multiaddr| {
        for proto in addr.iter() {
            match proto {
                libp2p::multiaddr::Protocol::Ip4(ip) if !ip.is_unspecified() => {
                    san_strings.push(ip.to_string());
                }
                libp2p::multiaddr::Protocol::Ip6(ip) if !ip.is_unspecified() => {
                    san_strings.push(ip.to_string());
                }
                libp2p::multiaddr::Protocol::Dns(h)
                | libp2p::multiaddr::Protocol::Dns4(h)
                | libp2p::multiaddr::Protocol::Dns6(h)
                | libp2p::multiaddr::Protocol::Dnsaddr(h) => {
                    san_strings.push(h.to_string());
                }
                _ => {}
            }
        }
    };

    // Primary source: listen_addrs (what we bind on).
    for addr in &config.listen_addrs {
        extract_from_addr(addr);
    }

    // CRITICAL for WSS: user-declared public addresses. Without these SANs,
    // browsers connecting via the public IP will hit ERR_CERT_COMMON_NAME_INVALID.
    for addr in &config.external_addrs {
        extract_from_addr(addr);
    }

    // Best-effort: discover the local non-loopback IPv4 from routing table.
    match local_ipv4_candidates() {
        Ok(ips) => {
            for ip in ips {
                san_strings.push(ip.to_string());
            }
        }
        Err(e) => tracing::debug!("WSS: local IP discovery: {e}"),
    }

    // Dedup.
    san_strings.sort();
    san_strings.dedup();

    tracing::info!("WSS: generating self-signed cert with {} SANs", san_strings.len());

    let certified = rcgen::generate_simple_self_signed(san_strings)?;
    let cert_der = certified.cert.der().to_vec();
    let key_der = certified.key_pair.serialize_der();

    // Persist.
    if !data_dir.as_os_str().is_empty() {
        fs::write(&cert_path, &cert_der)?;
        fs::write(&key_path, &key_der)?;
        tracing::info!("WSS: cert cached → {}", cert_path.display());
    }

    Ok((key_der, cert_der))
}

/// Discover a non-loopback IPv4 address configured on this host (best-effort).
fn local_ipv4_candidates() -> Result<Vec<std::net::Ipv4Addr>, String> {
    let sock = std::net::UdpSocket::bind("0.0.0.0:0").map_err(|e| e.to_string())?;
    let _ = sock.connect("8.8.8.8:80");
    let local = sock.local_addr().map_err(|e| e.to_string())?;
    if let std::net::SocketAddr::V4(v4) = local {
        let ip = *v4.ip();
        if !ip.is_loopback() && !ip.is_unspecified() {
            return Ok(vec![ip]);
        }
    }
    Ok(Vec::new())
}
