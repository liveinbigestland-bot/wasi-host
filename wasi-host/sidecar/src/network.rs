//! libp2p Node：真实 Swarm + 组合 behaviour + 事件驱动主循环。
//!
//! libp2p 版本 =0.57.1。关键变化见文件底部注释。

use std::collections::{HashMap, HashSet, VecDeque};
use std::error::Error;
use std::io;
use std::net::SocketAddr;
use std::pin::Pin;
use std::task::{Context, Poll};

use futures::{FutureExt, StreamExt};
use base64::Engine;
use libp2p::core::transport::{DialOpts, ListenerId, TransportError, TransportEvent};
use libp2p::core::Transport;
use libp2p::{
    PeerId, Swarm,
    autonat, dcutr, identify, kad, noise, ping,
    request_response, relay, tcp, websocket, yamux,
    multiaddr::{Multiaddr, Protocol},
    identity::Keypair,
    swarm::{NetworkBehaviour, SwarmEvent},
};
use libp2p::swarm::Config as SwarmConfig;
use serde::Serialize;
use serde_json::{Value, json};
use tokio::io::{AsyncRead, AsyncWrite};

use crate::config::Config;
use crate::identity::Identity;
use crate::ipc::{HostRequest, RpcError};
use crate::protocol::{self, DhtRequest, DhtResponse, ContentRequest, ContentResponse, key_hash, request_response as build_request_response, content_request_response as build_content_request_response};
use crate::store::Store;

type DhtBehaviour = request_response::json::Behaviour<DhtRequest, DhtResponse>;
type DhtEvent = request_response::Event<DhtRequest, DhtResponse>;
type ContentBehaviour = request_response::json::Behaviour<ContentRequest, ContentResponse>;
type ContentEvent = request_response::Event<ContentRequest, ContentResponse>;

#[derive(NetworkBehaviour)]
#[behaviour(to_swarm = "NodeEvent")]
pub struct NodeBehaviour {
    pub identify: identify::Behaviour,
    pub ping: ping::Behaviour,
    pub kademlia: kad::Behaviour<kad::store::MemoryStore>,
    pub dht: DhtBehaviour,
    pub content: ContentBehaviour,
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
    Content(ContentEvent),
    AutoNat(autonat::Event),
    Relay(relay::Event),
    Dcutr(dcutr::Event),
}

impl From<identify::Event> for NodeEvent { fn from(e: identify::Event) -> Self { Self::Identify(e) } }
impl From<ping::Event> for NodeEvent { fn from(e: ping::Event) -> Self { Self::Ping(e) } }
impl From<kad::Event> for NodeEvent { fn from(e: kad::Event) -> Self { Self::Kademlia(e) } }
impl From<DhtEvent> for NodeEvent { fn from(e: DhtEvent) -> Self { Self::Dht(e) } }
impl From<ContentEvent> for NodeEvent { fn from(e: ContentEvent) -> Self { Self::Content(e) } }
impl From<autonat::Event> for NodeEvent { fn from(e: autonat::Event) -> Self { Self::AutoNat(e) } }
impl From<relay::Event> for NodeEvent { fn from(e: relay::Event) -> Self { Self::Relay(e) } }
impl From<dcutr::Event> for NodeEvent { fn from(e: dcutr::Event) -> Self { Self::Dcutr(e) } }

// ═══════════════════════════════════════════════════════════════
// Effect / State
// ═══════════════════════════════════════════════════════════════

pub enum Effect {
    Ready { peer_id: String, listen_addrs: Vec<String> },
    Respond { id: u64, result: Result<Value, RpcError> },
    /// 大响应分片发送（fetch_parallel 完成时用）：Rust 侧把 result 按 IPC 帧上限
    /// 拆成 chunk 事件流，最终帧只带元数据。普通 Respond 发不出去的超大结果走这里。
    RespondChunked { id: u64, result: Value },
    StateChanged,
    /// P1: 主动事件推送（拓扑变化等）。Zig 收到后转发给 Core。
    Event { topic: String, payload: Value },
}

#[derive(Serialize, Default, Clone)]
pub struct State {
    pub management_id: String,
    pub peer_id: String,
    pub public_key: String,
    pub listen_addrs: Vec<String>,
    pub external_addrs: Vec<String>,
    pub connected_peers: u32,
    pub connected_peer_ids: Vec<String>,
    pub routing_peers: u32,
    pub store_count: u64,
    pub autonat_status: String,
    pub relay_enabled: bool,
    pub epoch: u64,
    // ── 诊断字段（P0/P1）────────────────────────────────
    pub reachable_from_public: bool,
    pub relay_client: bool,
    pub relay_server: bool,
    pub relay_reservations: Vec<RelayReservationInfo>,
    pub bootstrap_health: Vec<BootstrapHealth>,
    pub warnings: Vec<String>,
}

#[derive(Serialize, Default, Clone)]
pub struct RelayReservationInfo {
    pub relay_peer: String,
    pub status: String,       // "active" | "expired" | "pending"
    pub circuits: u32,
}

#[derive(Serialize, Default, Clone)]
pub struct BootstrapHealth {
    pub peer_id: String,
    pub reachable: bool,
    pub last_seen_ms: u64,   // 距上次 maintain() 确认可达的毫秒数；不可达时=0
}

// ═══════════════════════════════════════════════════════════════
// 挂起的远程 get/put 请求
// ═══════════════════════════════════════════════════════════════

#[derive(Debug, Clone, Copy)]
enum QueryStage { WaitingForPeers, WaitingForResponses }

#[derive(Debug, Clone, Copy)]
struct PartialNotFoundConsensus {
    since: std::time::Instant,
    sent: usize,
    completed: usize,
}

struct PendingRequest {
    host_id: u64,
    started_at: std::time::Instant,
    deadline_ms: u64,
    sent: HashSet<PeerId>,
    results: Vec<(PeerId, Result<DhtResponse, String>)>,
    first_found_at: Option<std::time::Instant>,
    partial_not_found: Option<PartialNotFoundConsensus>,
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
    /// 过渡方案：并行 fetch 累积状态（host_id → 已收 chunk 数据）。
    fetch_parallel_state: HashMap<u64, FetchParallelState>,
    local_interface_ips: HashSet<std::net::IpAddr>,

    // ── 诊断追踪（P0/P1）────────────────────────────────
    relay_reservations: HashMap<PeerId, RelayReservationInfo>,
    bootstrap_last_ok: HashMap<PeerId, std::time::Instant>,
    startup_instant: std::time::Instant,

    // ── dial 冷却（防 Windows 10048 AddrInUse）────────────
    // 同一 peer 两次 dial 之间至少间隔 DIAL_COOLDOWN_MS。
    // Windows TIME_WAIT 默认 2min，高频并发 dial 同一远端会耗尽临时端口。
    last_dial_attempt: HashMap<PeerId, std::time::Instant>,
}

/// 同一 peer 的 dial 最小间隔（毫秒）。
/// 15s 足够让 Windows TIME_WAIT 端口快速回收（默认 2min，但
/// 实际短连接 + 低并发下 15s 足够释放），同时让失败重试保持合理频率。
const DIAL_COOLDOWN_MS: u64 = 15_000;

/// 过渡方案：并行 fetch 度（默认 4 路同时拉不同 chunk）。
/// 实际值从 config.fetch_parallelism 读取，可配置。
const DEFAULT_FETCH_PARALLELISM: usize = 4;
/// 过渡方案：单 chunk 大小（默认 256KB）。
/// 实际值从 config.fetch_chunk_size 读取，可配置。
const DEFAULT_FETCH_CHUNK_SIZE: u64 = 262_144;

/// 获取当前配置的 chunk 大小（fallback 到默认值）。
fn chunk_size(cfg: &Config) -> u64 {
    if cfg.fetch_chunk_size == 0 { DEFAULT_FETCH_CHUNK_SIZE } else { cfg.fetch_chunk_size }
}
/// 获取当前配置的并行度（fallback 到默认值）。
fn parallelism(cfg: &Config) -> usize {
    if cfg.fetch_parallelism == 0 { DEFAULT_FETCH_PARALLELISM } else { cfg.fetch_parallelism }
}

/// 过渡方案：并行 fetch 的累积状态。
struct FetchParallelState {
    /// 目标 peer（所有 chunk 都从这个 peer 拉）
    peer: PeerId,
    /// 要拉取的 hash
    hash: String,
    /// bin 总大小（已知后才能算 chunk 数）
    total: u64,
    /// 已发起的 chunk offset 列表
    pending_offsets: Vec<u64>,
    /// 已收到的 chunk 数据（offset → data）
    chunks: std::collections::BTreeMap<u64, Vec<u8>>,
    /// 断点续传：已跳过的 offset（Zig 本地已有的 chunk）
    skip_offsets: std::collections::HashSet<u64>,
    /// 已完成的 chunk 数
    completed: usize,
    /// 总共需要的 chunk 数
    total_chunks: usize,
}

// —──── SOCKS5 Proxy TCP Transport ───────────────────────────────────────
//
// Outbound dial() goes through a configurable SOCKS5 proxy (e.g. sing-box
// running locally on the same host). Inbound listen_on() is completely
// unaffected — LAN nodes reserve relay on node36's EIP normally.

use futures::io::{AsyncRead as FutAsyncRead, AsyncWrite as FutAsyncWrite};

/// Composed futures-0.3 read+write trait, dyn-compatible.
trait FutRW: FutAsyncRead + FutAsyncWrite {}
impl<T: FutAsyncRead + FutAsyncWrite> FutRW for T {}

/// Boxed trait object for any futures-0.3 AsyncRead+AsyncWrite stream.
/// tokio-socks returns tokio streams; tokio_util::compat wraps them into this.
type FutRWBox = Pin<Box<dyn FutRW + Send>>;

#[derive(Debug, thiserror::Error)]
enum ProxyTransportError {
    #[error("SOCKS5 handshake failed: {0}")]
    Socks(#[from] tokio_socks::Error),
    #[error("I/O error: {0}")]
    Io(#[from] io::Error),
}

/// TCP transport where outbound `dial()` is tunneled through a SOCKS5 proxy.
/// `listen_on()` + `poll()` passthrough to the inner tcp transport (inbound untouched).
///
/// Output type `(FutRW, SocketAddr)` is a unified trait object so that both
/// the inner tcp stream (compat-wrapped) and the SOCKS5 stream (compat-wrapped)
/// satisfy the same `authenticate(noise)` bound.
struct ProxyTcpTransport {
    proxy: SocketAddr,
    inner: tcp::tokio::Transport,
}

impl ProxyTcpTransport {
    fn new(proxy: SocketAddr) -> Self {
        Self {
            proxy,
            inner: tcp::tokio::Transport::new(tcp::Config::default()),
        }
    }
}

impl Transport for ProxyTcpTransport {
    type Output = FutRWBox;
    type Error = ProxyTransportError;
    type ListenerUpgrade = Pin<Box<
        dyn std::future::Future<Output = Result<Self::Output, Self::Error>> + Send,
    >>;
    type Dial = Pin<Box<
        dyn std::future::Future<Output = Result<Self::Output, Self::Error>> + Send,
    >>;

    fn listen_on(
        &mut self,
        id: ListenerId,
        addr: Multiaddr,
    ) -> Result<(), TransportError<Self::Error>> {
        self.inner.listen_on(id, addr).map_err(|e| e.map(ProxyTransportError::Io))
    }

    fn remove_listener(&mut self, id: ListenerId) -> bool {
        self.inner.remove_listener(id)
    }

    fn dial(
        &mut self,
        addr: Multiaddr,
        _opts: DialOpts,
    ) -> Result<Self::Dial, TransportError<Self::Error>> {
        let target = parse_tcp_target(&addr)
            .ok_or_else(|| TransportError::MultiaddrNotSupported(addr.clone()))?;
        let proxy = self.proxy;
        Ok(Box::pin(async move {
            let stream = tokio_socks::tcp::socks5::Socks5Stream::connect(proxy, target).await?;
            Ok(Box::pin(tokio_util::compat::TokioAsyncReadCompatExt::compat(stream)) as FutRWBox)
        }))
    }

    fn poll(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<TransportEvent<Self::ListenerUpgrade, Self::Error>> {
        let this = unsafe { self.map_unchecked_mut(|s| &mut s.inner) };

        match this.poll(cx) {
            Poll::Ready(TransportEvent::Incoming {
                listener_id,
                upgrade,
                local_addr,
                send_back_addr,
            }) => {
                // inner upgrade: Ready<Result<TcpStream, io::Error>>
                // libp2p's TcpStream already implements futures::AsyncRead + AsyncWrite + Unpin
                let mapped = upgrade.map(|res| {
                    res.map_err(ProxyTransportError::Io).map(|stream| {
                        Box::pin(stream) as FutRWBox
                    })
                });
                Poll::Ready(TransportEvent::Incoming {
                    listener_id,
                    upgrade: Box::pin(mapped),
                    local_addr,
                    send_back_addr,
                })
            }
            Poll::Ready(TransportEvent::ListenerClosed { listener_id, reason }) => {
                Poll::Ready(TransportEvent::ListenerClosed {
                    listener_id,
                    reason: reason.map_err(ProxyTransportError::Io),
                })
            }
            Poll::Ready(TransportEvent::ListenerError { listener_id, error }) => {
                Poll::Ready(TransportEvent::ListenerError {
                    listener_id,
                    error: ProxyTransportError::Io(error),
                })
            }
            Poll::Ready(TransportEvent::NewAddress { listener_id, listen_addr }) => {
                Poll::Ready(TransportEvent::NewAddress { listener_id, listen_addr })
            }
            Poll::Ready(TransportEvent::AddressExpired { listener_id, listen_addr }) => {
                Poll::Ready(TransportEvent::AddressExpired { listener_id, listen_addr })
            }
            Poll::Pending => Poll::Pending,
        }
    }
}

/// Parse a plain `/ip4/<ip>/tcp/<port>` or `/ip6/<ip>/tcp/<port>` multiaddr.
/// Returns `None` for any address containing non-IP/tcp protocols (WS, WSS, p2p, etc.).
fn parse_tcp_target(addr: &Multiaddr) -> Option<std::net::SocketAddr> {
    let mut ip: Option<std::net::IpAddr> = None;
    let mut port: Option<u16> = None;
    for proto in addr.iter() {
        match proto {
            Protocol::Ip4(v) => ip = Some(v.into()),
            Protocol::Ip6(v) => ip = Some(v.into()),
            Protocol::Tcp(p) => port = Some(p),
            _ => return None, // bail on anything else
        }
    }
    match (ip, port) {
        (Some(ip), Some(port)) => Some((ip, port).into()),
        _ => None,
    }
}

/// Parse "socks5://host:port" or "socks5h://host:port" → SocketAddr.
fn parse_proxy_url(url: &str) -> Option<SocketAddr> {
    let rest = url
        .strip_prefix("socks5://")
        .or_else(|| url.strip_prefix("socks5h://"))?;
    rest.parse::<SocketAddr>().ok()
}

// ───────────────────────────────────────────────────────────────────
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

    // ═══════════════════════════════════════════════════════════
    let local_interface_ips = local_interface_ips();
    let explicitly_trusted = config.bootstrap.iter()
        .flat_map(|peer| [peer.address.clone(), peer.full_address.clone()])
        .chain(config.relay_addresses.iter().flat_map(|peer| {
            [peer.address.clone(), peer.full_address.clone()]
        }))
        .collect::<HashSet<_>>();

    let transport = if let Some(proxy_url) = &config.proxy_url {
        let proxy_addr = parse_proxy_url(proxy_url)
            .unwrap_or_else(|| panic!("invalid proxy_url (expected socks5://host:port): {proxy_url}"));
        tracing::info!("SOCKS5 proxy enabled: outbound -> {proxy_addr}");
        DiscoveredAddressFilter::new(
            ProxyTcpTransport::new(proxy_addr),
            explicitly_trusted.clone(),
            local_interface_ips.clone(),
        )
        .upgrade(libp2p::core::upgrade::Version::V1Lazy)
        .authenticate(noise::Config::new(keypair)?)
        .multiplex(yamux::Config::default())
        .boxed()
    } else {
        DiscoveredAddressFilter::new(
            libp2p::core::transport::OrTransport::new(ws_transport, tcp_transport),
            explicitly_trusted.clone(),
            local_interface_ips.clone(),
        )
        .upgrade(libp2p::core::upgrade::Version::V1Lazy)
        .authenticate(noise::Config::new(keypair)?)
        .multiplex(yamux::Config::default())
        .boxed()
    };
    // 构造 behaviour
    let identify = identify::Behaviour::new(
        identify::Config::new("wasi-host/identify".to_string(), keypair.public())
    );
    let ping = ping::Behaviour::new(ping::Config::default());
    // 使用 FilterBoth 模式：inbound PutRecord 事件会携带完整 Record（key+value），
    // 而非默认 Unfiltered 模式下直接静默存储。这样我们能 hook registry/ 前缀的
    // record 变更并推 peer_updated 事件给 Core。
    // 注意：FilterBoth 下 record 不会自动写入 MemoryStore，需在事件回调中手动存储。
    let mut kad_config = kad::Config::default();
    kad_config.set_record_filtering(kad::StoreInserts::FilterBoth);
    let kademlia = kad::Behaviour::with_config(
        local_peer_id,
        kad::store::MemoryStore::new(local_peer_id),
        kad_config,
    );
    let dht = build_request_response();
    let content = build_content_request_response();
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
        content,
        autonat,
        relay,
        dcutr,
    };

    // 默认 idle_connection_timeout = 10s，空闲连接 10s 后被关闭。
    // DHT/kademlia query 完成后连接进入空闲，需要更长超时保持 peer 连接，
    // 否则会 established → 10s closed → redial 循环。设为 10 分钟。
    let swarm_config = SwarmConfig::with_executor(|f| { tokio::spawn(f); })
        .with_idle_connection_timeout(std::time::Duration::from_secs(600));
    let mut swarm = Swarm::new(transport, behaviour, local_peer_id, swarm_config);

    for addr in &config.listen_addrs {
        let _ = swarm.listen_on(addr.clone())?;
    }
    for addr in &config.external_addrs {
        swarm.add_external_address(addr.clone());
    }

    for peer_addr in &config.bootstrap {
        swarm.behaviour_mut().kademlia.add_address(&peer_addr.peer_id, peer_addr.address.clone());
    }
    if !config.bootstrap.is_empty() {
        let _ = swarm.behaviour_mut().kademlia.bootstrap();
    }

    // 注意：初始 dial 由 Node::new 中的 try_dial 统一发起（带冷却去重）。
    // 这里不再直接 swarm.dial()，避免启动阶段并发 dial 多个 peer 导致
    // Windows 10048 AddrInUse（TIME_WAIT 端口耗尽）。

    Ok(swarm)
}

/// Blocks non-routable addresses learned through identify/Kademlia before they
/// reach TCP or DNS. Explicitly configured bootstrap and relay addresses bypass
/// this filter because operators may intentionally run a loopback/Docker peer.
struct DiscoveredAddressFilter<T> {
    inner: T,
    explicitly_trusted: HashSet<Multiaddr>,
    local_interface_ips: HashSet<std::net::IpAddr>,
}

impl<T> DiscoveredAddressFilter<T> {
    fn new(
        inner: T,
        explicitly_trusted: HashSet<Multiaddr>,
        local_interface_ips: HashSet<std::net::IpAddr>,
    ) -> Self {
        Self { inner, explicitly_trusted, local_interface_ips }
    }

    fn is_permitted(&self, addr: &Multiaddr) -> bool {
        self.explicitly_trusted.contains(addr)
            || !is_undesirable_discovered_address(addr, &self.local_interface_ips)
    }

    #[cfg(test)]
    fn permits_for_test(&self, addr: &Multiaddr) -> bool {
        self.is_permitted(addr)
    }
}

impl<T: Transport + Unpin> Transport for DiscoveredAddressFilter<T> {
    type Output = T::Output;
    type Error = T::Error;
    type ListenerUpgrade = T::ListenerUpgrade;
    type Dial = T::Dial;

    fn listen_on(
        &mut self,
        id: ListenerId,
        addr: Multiaddr,
    ) -> Result<(), TransportError<Self::Error>> {
        self.inner.listen_on(id, addr)
    }

    fn remove_listener(&mut self, id: ListenerId) -> bool {
        self.inner.remove_listener(id)
    }

    fn dial(
        &mut self,
        addr: Multiaddr,
        opts: DialOpts,
    ) -> Result<Self::Dial, TransportError<Self::Error>> {
        if !self.is_permitted(&addr) {
            tracing::warn!(%addr, "swarm: rejected non-routable discovered dial address");
            return Err(TransportError::MultiaddrNotSupported(addr));
        }
        self.inner.dial(addr, opts)
    }

    fn poll(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<TransportEvent<Self::ListenerUpgrade, Self::Error>> {
        Pin::new(&mut self.get_mut().inner).poll(cx)
    }
}

fn is_undesirable_discovered_address(
    addr: &Multiaddr,
    local_interface_ips: &HashSet<std::net::IpAddr>,
) -> bool {
    addr.iter().any(|protocol| match protocol {
        libp2p::multiaddr::Protocol::Ip4(ip) => {
            let ip = std::net::IpAddr::V4(ip);
            ip.is_loopback() || ip.is_unspecified() || local_interface_ips.contains(&ip)
        }
        libp2p::multiaddr::Protocol::Ip6(ip) => {
            let ip = std::net::IpAddr::V6(ip);
            ip.is_loopback() || ip.is_unspecified() || local_interface_ips.contains(&ip)
        }
        libp2p::multiaddr::Protocol::Dns(host)
        | libp2p::multiaddr::Protocol::Dns4(host)
        | libp2p::multiaddr::Protocol::Dns6(host)
        | libp2p::multiaddr::Protocol::Dnsaddr(host) => {
            let host = host.trim_end_matches('.');
            host.eq_ignore_ascii_case("localhost")
        }
        _ => false,
    })
}

fn local_interface_ips() -> HashSet<std::net::IpAddr> {
    if_addrs::get_if_addrs()
        .map(|interfaces| interfaces.into_iter().map(|interface| interface.ip()).collect())
        .unwrap_or_default()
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
        let relay_server = config.relay.server;
        let relay_client = !config.relay_addresses.is_empty();
        let relay_enabled = relay_server || relay_client;
        let data_dir = config.data_dir.clone();
        let max_record_bytes = config.max_record_bytes;

        let store = if data_dir.as_os_str().is_empty() {
            Store::in_memory(max_record_bytes)
        } else {
            Store::load(&data_dir, max_record_bytes)?
        };
        let store_count = store.count() as u64;

        let swarm = build_swarm(&identity.keypair, peer_id, &config)?;

        // 先把初始 dial 需要的地址 clone 出来（config 下面会被 move 进 Self）
        let bootstrap_addrs: Vec<_> = config.bootstrap.clone();
        let relay_addrs: Vec<_> = config.relay_addresses.clone();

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
                connected_peer_ids: Vec::new(),
                routing_peers: 0,
                store_count,
                autonat_status: "unknown".to_string(),
                relay_enabled,
                epoch,
                reachable_from_public: false,
                relay_client,
                relay_server,
                relay_reservations: Vec::new(),
                bootstrap_health: Vec::new(),
                warnings: Vec::new(),
            },
            pending_requests: HashMap::new(),
            outstanding_queries: HashMap::new(),
            outgoing_rpcs: HashMap::new(),
            fetch_parallel_state: HashMap::new(),
            local_interface_ips: local_interface_ips(),
            relay_reservations: HashMap::new(),
            bootstrap_last_ok: HashMap::new(),
            startup_instant: std::time::Instant::now(),
            last_dial_attempt: HashMap::new(),
        };
        // 立即用 swarm 当前 listeners 生成 Ready effect，不等第一个 swarm 事件
        node.update_listeners();

        // ── 初始 bootstrap + relay dial（串行、带冷却）───────────────
        // 逐个发起，不并发。Windows TIME_WAIT 端口回收慢，
        // 同一远端被多路并发 dial 会快速耗尽临时端口 → 10048 AddrInUse。
        for peer_addr in bootstrap_addrs {
            tracing::info!(peer=%peer_addr.peer_id, "initial bootstrap dial");
            node.try_dial(peer_addr.peer_id, peer_addr.full_address);
        }
        for relay_addr in relay_addrs {
            tracing::info!(peer=%relay_addr.peer_id, "initial relay dial");
            node.try_dial(relay_addr.peer_id, relay_addr.full_address);
        }

        Ok(node)
    }

    pub fn config(&self) -> &Config { &self.config }

    /// 带冷却检查的 dial。返回 true 表示真正发起了 dial；false 表示冷却中跳过。
    /// Windows 10048 AddrInUse 根因：TIME_WAIT 端口未回收就再次 dial 同一远端。
    fn try_dial(&mut self, peer_id: PeerId, address: Multiaddr) -> bool {
        let now = std::time::Instant::now();
        if let Some(last) = self.last_dial_attempt.get(&peer_id) {
            let elapsed_ms = now.duration_since(*last).as_millis() as u64;
            if elapsed_ms < DIAL_COOLDOWN_MS {
                tracing::debug!(
                    %peer_id,
                    remaining_ms = DIAL_COOLDOWN_MS - elapsed_ms,
                    "swarm: dial throttled (cooldown)"
                );
                return false;
            }
        }
        self.last_dial_attempt.insert(peer_id, now);
        let _ = self.swarm.dial(address);
        true
    }

    fn is_explicit_bootstrap_address(&self, peer_id: &PeerId, addr: &Multiaddr) -> bool {
        self.config.bootstrap.iter().chain(self.config.relay_addresses.iter()).any(|peer| {
            peer.peer_id == *peer_id && (peer.address == *addr || peer.full_address == *addr)
        })
    }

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
            "diagnose" => Some(Ok(self.diagnose_report())),
            "get" => self.handle_get_host(id, &request, request.deadline_ms),
            "put" => Some(self.handle_put_host(id, &request)),
            // 过渡方案：注册本地能提供的 bin 文件
            "provide" => Some(self.handle_provide_host(&request)),
            // 过渡方案：从指定 peer 分块拉取 bin
            "fetch" => self.handle_fetch_host(id, &request),
            // 过渡方案：4 路并行拉取整个 bin
            "fetch_parallel" => self.handle_fetch_parallel_host(id, &request),
            other => Some(Err(RpcError::invalid(format!("unknown method {other}")))),
        };
        if let Some(result) = result {
            self.effects.push_back(Effect::Respond { id, result });
        }
        // None = 异步 pending，稍后 try_complete_pending / expire_requests 会发真正的 response
    }

    /// 过渡方案：host 通知 sidecar 注册本地 bin 文件路径。
    fn handle_provide_host(&mut self, request: &HostRequest) -> Result<Value, RpcError> {
        let hash = request.params.get("hash").and_then(|v| v.as_str())
            .ok_or_else(|| RpcError::invalid("missing hash"))?
            .to_string();
        let path = request.params.get("path").and_then(|v| v.as_str())
            .ok_or_else(|| RpcError::invalid("missing path"))?
            .to_string();
        self.store.provide_bin(hash, path);
        Ok(json!({"ok": true}))
    }

    /// 单次拉取一个 chunk（Content protocol 独立通道）。
    fn handle_fetch_host(&mut self, host_id: u64, request: &HostRequest) -> Option<Result<Value, RpcError>> {
        let peer_str = request.params.get("peer").and_then(|v| v.as_str())?;
        let peer: PeerId = peer_str.parse().ok()?;
        let hash = request.params.get("hash").and_then(|v| v.as_str())?.to_string();
        let offset = request.params.get("offset").and_then(|v| v.as_u64()).unwrap_or(0);
        let len = request.params.get("len").and_then(|v| v.as_u64()).unwrap_or(chunk_size(&self.config));

        let content_request = ContentRequest::FetchChunk { hash, offset, len };
        let rpc_id = self.swarm.behaviour_mut().content.send_request(&peer, content_request);
        self.outgoing_rpcs.insert(rpc_id, (host_id, peer));
        // 注册 pending（让 outbound failure 能清理）
        self.pending_requests.insert(host_id, PendingRequest {
            host_id,
            started_at: std::time::Instant::now(),
            deadline_ms: self.config.request_timeout_ms,
            sent: HashSet::new(),
            results: Vec::new(),
            first_found_at: None,
            partial_not_found: None,
            kind: PendingKind::Put { record: crate::store::Record {
                key: String::new(), value: String::new(), owner: String::new(),
                permission: 0, version: 0, timestamp: 0, public_key: String::new(), signature: String::new(),
            }},
        });
        None
    }

    /// 4 路并行拉取整个 bin（Content protocol 独立通道）。
    /// 流程：先拉 offset=0 拿到 total → 算总 chunk 数 → 并行拉剩余 chunk。
    fn handle_fetch_parallel_host(&mut self, host_id: u64, request: &HostRequest) -> Option<Result<Value, RpcError>> {
        let peer_str = request.params.get("peer").and_then(|v| v.as_str())?;
        let peer: PeerId = peer_str.parse().ok()?;
        let hash = request.params.get("hash").and_then(|v| v.as_str())?.to_string();

        // 断点续传：解析 skip_offsets（Zig 告诉 Rust 哪些 chunk 已经有了）
        let skip_offsets: std::collections::HashSet<u64> = request.params.get("skip_offsets")
            .and_then(|v| v.as_array())
            .map(|arr| arr.iter().filter_map(|v| v.as_u64()).collect())
            .unwrap_or_default();

        // 第一步：先拉 offset=0，拿 total（除非 offset=0 已经在 skip 列表里）
        let chunk = chunk_size(&self.config);
        let content_request = if skip_offsets.contains(&0) {
            // offset=0 已有，先随便拉一个非 skip 的 chunk 拿 total
            // 找第一个不在 skip 列表的 offset
            let probe_offset = (0..).map(|i| i * chunk)
                .find(|off| !skip_offsets.contains(off))?;
            ContentRequest::FetchChunk { hash: hash.clone(), offset: probe_offset, len: chunk }
        } else {
            ContentRequest::FetchChunk { hash: hash.clone(), offset: 0, len: chunk }
        };
        let rpc_id = self.swarm.behaviour_mut().content.send_request(&peer, content_request);

        // 注册并行 fetch 状态
        self.fetch_parallel_state.insert(host_id, FetchParallelState {
            peer,
            hash: hash.clone(),
            total: 0,
            pending_offsets: Vec::new(),
            chunks: std::collections::BTreeMap::new(),
            skip_offsets: skip_offsets.clone(),
            completed: 0,
            total_chunks: 0,
        });

        self.outgoing_rpcs.insert(rpc_id, (host_id, peer));
        // 注册 pending（让 outbound failure 能清理）
        self.pending_requests.insert(host_id, PendingRequest {
            host_id,
            started_at: std::time::Instant::now(),
            deadline_ms: self.config.request_timeout_ms * 4, // 并行 fetch 给更多时间
            sent: HashSet::new(),
            results: Vec::new(),
            first_found_at: None,
            partial_not_found: None,
            kind: PendingKind::Put { record: crate::store::Record {
                key: String::new(), value: String::new(), owner: String::new(),
                permission: 0, version: 0, timestamp: 0, public_key: String::new(), signature: String::new(),
            }},
        });
        None
    }

    /// 综合诊断报告（P0/P1）：一次调用返回所有网络健康信息 + warnings。
    pub fn diagnose_report(&mut self) -> Value {
        // 确保 state 是最新的（maintain 每 30s 才跑一次，主动诊断时刷新）
        self.recompute_reachability_and_warnings();

        let uptime_ms = self.startup_instant.elapsed().as_millis() as u64;
        let store_max = self.store.max_record_bytes();
        let store_total = self.store.total_bytes();

        json!({
            "ok": true,
            "uptime_ms": uptime_ms,
            "peer_id": self.state.peer_id,
            "management_id": self.state.management_id,

            "network": {
                "listen_addrs": self.state.listen_addrs,
                "external_addrs": self.state.external_addrs,
                "autonat_status": self.state.autonat_status,
                "reachable_from_public": self.state.reachable_from_public,
                "connected_peers": self.state.connected_peers,
                "connected_peer_ids": self.state.connected_peer_ids,
                "routing_peers": self.state.routing_peers,
            },

            "relay": {
                "client": self.state.relay_client,
                "server": self.state.relay_server,
                "enabled": self.state.relay_enabled,
                "reservations": self.state.relay_reservations,
            },

            "bootstrap": self.state.bootstrap_health,

            "store": {
                "record_count": self.state.store_count,
                "total_bytes": store_total,
                "max_record_bytes": store_max,
                "max_records": Store::MAX_RECORDS,
                "max_total_bytes": Store::MAX_TOTAL_BYTES,
            },

            "warnings": self.state.warnings,
        })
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
                first_found_at: None,
                partial_not_found: None,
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

        // 本地无 peers → fallback 到 Kademlia 异步查询。查询返回空集合时
        // 立即完成本地查询，避免拖到 request deadline。
        let query_id = self.swarm.behaviour_mut().kademlia.get_closest_peers(h.to_vec());
        self.pending_requests.insert(host_id, PendingRequest {
            host_id,
            started_at: std::time::Instant::now(),
            deadline_ms,
            sent: HashSet::new(),
            results: Vec::new(),
            first_found_at: None,
            partial_not_found: None,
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
        // `owner` from the host/Core is not an identity assertion. Every
        // local write is owned by this sidecar and signed with its key.
        let permission = request.params.get("permission").and_then(|v| v.as_u64())
            .map(|v| v as u8).unwrap_or(0);

        let record = match self.store.put_local(&self.identity, key.clone(), value, permission) {
            Ok(r) => r,
            Err(e) => return Err(RpcError::internal(e.to_string())),
        };
        self.state.store_count = self.store.count() as u64;
        self.effects.push_back(Effect::StateChanged);

        // P2: 本节点发布 registry 时推事件 — Core 收到后知道"我有新版本了"
        // （远端节点的 registry 变化仍靠 10min 兜底 poll，完整事件化需 hook Kademlia RecordReceived）
        if key.starts_with("registry/") {
            self.effects.push_back(Effect::Event {
                topic: "registry_published".into(),
                payload: json!({"key": key, "owner": record.owner}),
            });
        }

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
            first_found_at: None,
            partial_not_found: None,
            kind: PendingKind::Put { record: record.clone() },
        });

        Ok(json!({"accepted_local": true, "version": record.version, "owner": record.owner, "permission": record.permission}))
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
            NodeEvent::Content(e) => self.on_content(e),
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
                    let accepted: Vec<Multiaddr> = addrs
                        .into_iter()
                        .filter(|addr| {
                            !is_undesirable_discovered_address(addr, &self.local_interface_ips)
                                || self.is_explicit_bootstrap_address(&peer_id, addr)
                        })
                        .collect();
                    for addr in &accepted {
                        let _ = self.swarm.behaviour_mut().kademlia.add_address(&peer_id, addr.clone());
                    }
                    if !accepted.is_empty() {
                        let _ = self.swarm.behaviour_mut().kademlia.bootstrap();
                    }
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
            // P2: 远端 put record 到本节点时触发 — hook Kademlia RecordReceived
            // 检测 registry/ key → 推 peer_updated 事件 → Core 定向 discover
            kad::Event::InboundRequest { request } => {
                if let kad::InboundRequest::PutRecord { source, record, .. } = request {
                    let key_str = record.as_ref()
                        .map(|rec| String::from_utf8_lossy(rec.key.as_ref()).to_string())
                        .unwrap_or_else(|| "<no record>".to_string());
                    tracing::info!(%source, key = %key_str, "swarm: inbound PutRecord (RecordReceived hook)");
                    if let Some(rec) = record {
                        // FilterBoth 模式下 record 不会自动写入 store，需手动存储
                        use kad::store::RecordStore;
                        let _ = self.swarm.behaviour_mut().kademlia
                            .store_mut()
                            .put(rec.clone());
                        if key_str.starts_with("registry/") {
                            // 提取 record value 的 SHA256 前 16 字符作为 hash
                            let value_hash = {
                                use sha2::{Sha256, Digest};
                                let mut hasher = Sha256::new();
                                hasher.update(&rec.value);
                                hex::encode(&hasher.finalize()[..8])
                            };
                            self.effects.push_back(Effect::Event {
                                topic: "peer_updated".into(),
                                payload: json!({
                                    "key": key_str,
                                    "source": source.to_string(),
                                    "event": "registry_received",
                                    "value_hash": value_hash,
                                    "value_len": rec.value.len(),
                                }),
                            });
                        }
                    }
                }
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
                if peers.is_empty() {
                    self.try_complete_pending(host_id);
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
        use request_response::{Event, Message};
        match event {
            Event::Message { peer, message, .. } => match message {
                Message::Request { request, channel, .. } => {
                    self.handle_inbound_dht(peer, request, channel);
                }
                Message::Response { request_id, response } => {
                    let Some((host_id, remote)) = self.outgoing_rpcs.remove(&request_id) else { return };
                    let response = self.authorize_remote_found(host_id, &remote, response);
                    let pending = match self.pending_requests.get_mut(&host_id) {
                        Some(p) => p,
                        None => return,
                    };
                    if matches!(response, DhtResponse::Found { .. }) && pending.first_found_at.is_none() {
                        pending.first_found_at = Some(std::time::Instant::now());
                    }
                    pending.results.push((remote, Ok(response)));
                    self.try_complete_pending(host_id);
                }
            },
            Event::OutboundFailure { request_id, error, peer, .. } => {
                let Some((host_id, _registered_peer)) = self.outgoing_rpcs.remove(&request_id) else { return };
                let pending = match self.pending_requests.get_mut(&host_id) {
                    Some(p) => p,
                    None => return,
                };
                push_outbound_failure(&mut pending.results, peer, &error);
                self.try_complete_pending(host_id);
            }
            _ => {}
        }
    }

    /// 处理 Content protocol 事件（独立于 DHT 通道，专门用于 bin 分块拉取）。
    fn on_content(&mut self, event: ContentEvent) {
        use request_response::{Event, Message};
        match event {
            Event::Message { peer, message, .. } => match message {
                // 入站：别人来拉 bin chunk
                Message::Request { request, channel, .. } => {
                    let response = self.classify_inbound_content(request);
                    let _ = self.swarm.behaviour_mut().content.send_response(channel, response);
                }
                // 出站：我们发出去的 fetch 请求的响应回来
                Message::Response { request_id, response } => {
                    self.handle_content_response(request_id, response);
                }
            },
            Event::OutboundFailure { request_id, .. } => {
                let Some((host_id, _)) = self.outgoing_rpcs.remove(&request_id) else { return };
                let result = Err(RpcError::internal("content fetch: outbound failure"));
                self.effects.push_back(Effect::Respond { id: host_id, result });
                self.pending_requests.remove(&host_id);
                self.fetch_parallel_state.remove(&host_id);
            }
            Event::InboundFailure { .. } => {}
            Event::ResponseSent { .. } => {}
        }
    }

    /// 处理 outbound Content response（chunk 数据回来）。
    fn handle_content_response(&mut self, request_id: libp2p::request_response::OutboundRequestId, response: ContentResponse) {
        let Some((host_id, _remote)) = self.outgoing_rpcs.remove(&request_id) else { return };

        match response {
            ContentResponse::Chunk { data, offset, total } => {
                // base64 解码 chunk
                let chunk_bytes = base64::engine::general_purpose::STANDARD.decode(&data)
                    .unwrap_or_default();

                // 检查是不是并行 fetch 的 host
                if let Some(state) = self.fetch_parallel_state.get_mut(&host_id) {
                    // 第一个 chunk：拿到 total，算总 chunk 数，并行发起剩余 chunk
                    if state.total == 0 {
                        let chunk = chunk_size(&self.config);
                        state.total = total;
                        let all_chunks = ((total + chunk - 1) / chunk) as usize;
                        // 断点续传：total_chunks = 总 chunk 数 - 已 skip 的 chunk 数
                        // 注意：已 skip 的 chunk 不计入 completed，因为不需要拉
                        state.total_chunks = all_chunks.saturating_sub(state.skip_offsets.len());
                        // 并行发起剩余 chunk（跳过 skip_offsets 里已有的）
                        for i in 1..all_chunks {
                            let next_offset = (i as u64) * chunk;
                            // 断点续传：跳过 Zig 本地已有的 chunk
                            if state.skip_offsets.contains(&next_offset) {
                                continue;
                            }
                            let req = ContentRequest::FetchChunk {
                                hash: state.hash.clone(),
                                offset: next_offset,
                                len: chunk,
                            };
                            let rpc = self.swarm.behaviour_mut().content.send_request(&state.peer, req);
                            state.pending_offsets.push(next_offset);
                            self.outgoing_rpcs.insert(rpc, (host_id, state.peer));
                        }
                    }
                    state.completed += 1;
                    state.chunks.insert(offset, chunk_bytes);

                    // 全部完成 → 返回分块数组（让 Zig 端自己管理 offset 拼接）
                    if state.completed == state.total_chunks {
                        let mut chunks_arr = Vec::new();
                        for (off, chunk) in state.chunks.iter() {
                            let encoded = base64::engine::general_purpose::STANDARD.encode(chunk);
                            chunks_arr.push(json!({ "offset": off, "data": encoded }));
                        }
                        // 整个 wasm 的所有 chunk base64 拼在一起可能远超单帧上限，
                        // 走 RespondChunked 由 IPC 层分片发送。
                        let result = json!({ "chunks": chunks_arr });
                        self.effects.push_back(Effect::RespondChunked { id: host_id, result });
                        self.fetch_parallel_state.remove(&host_id);
                        self.pending_requests.remove(&host_id);
                    }
                } else {
                    // 串行 fetch：直接返回单个 chunk
                    let result = Ok(json!({
                        "data": data,
                        "offset": offset,
                        "total": total,
                    }));
                    self.effects.push_back(Effect::Respond { id: host_id, result });
                    self.pending_requests.remove(&host_id);
                }
            }
            ContentResponse::NotFound => {
                let result = Err(RpcError::internal("content fetch: hash not found"));
                self.effects.push_back(Effect::Respond { id: host_id, result });
                self.pending_requests.remove(&host_id);
                self.fetch_parallel_state.remove(&host_id);
            }
            ContentResponse::Internal { message } => {
                let result = Err(RpcError::internal(&format!("content fetch: {message}")));
                self.effects.push_back(Effect::Respond { id: host_id, result });
                self.pending_requests.remove(&host_id);
                self.fetch_parallel_state.remove(&host_id);
            }
        }
    }

    fn authorize_remote_found(
        &self,
        host_id: u64,
        remote: &PeerId,
        response: DhtResponse,
    ) -> DhtResponse {
        let expected_key = match self.pending_requests.get(&host_id).map(|pending| &pending.kind) {
            Some(PendingKind::Get { key, .. }) => Some(key.clone()),
            _ => None,
        };
        let Some(expected_key) = expected_key else {
            return response;
        };
        let DhtResponse::Found { record } = &response else {
            return response;
        };
        match self.store.validate_found(record, &expected_key) {
            Ok(()) => response,
            Err(error) => {
                tracing::warn!(
                    host_request_id = host_id,
                    peer = %remote,
                    key = %expected_key,
                    %error,
                    "rejected invalid remote Found record"
                );
                DhtResponse::Internal { message: "invalid signed record".into() }
            }
        }
    }

    fn handle_inbound_dht(
        &mut self,
        peer: PeerId,
        request: DhtRequest,
        channel: request_response::ResponseChannel<DhtResponse>,
    ) {
        let response = self.classify_inbound_dht(peer, request);
        let _ = self.swarm.behaviour_mut().dht.send_response(channel, response);
    }

    fn classify_inbound_dht(&mut self, peer: PeerId, request: DhtRequest) -> DhtResponse {
        match request {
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
            DhtRequest::Put { record, replicated: _ } => {
                // `replicated` is only a compatibility marker, never an
                // authorization bit. Every Put must carry a valid signature
                // and preserve the owner of an existing key.
                let key = record.key.clone();
                match self.store.apply_replica(record) {
                    Ok(crate::store::ApplyOutcome::Inserted) => DhtResponse::Accepted { outcome: "inserted".into(), new_version: None },
                    Ok(crate::store::ApplyOutcome::Updated) => DhtResponse::Accepted { outcome: "updated".into(), new_version: None },
                    Ok(crate::store::ApplyOutcome::Duplicate) => DhtResponse::Accepted { outcome: "duplicate".into(), new_version: None },
                    Ok(crate::store::ApplyOutcome::Stale) => DhtResponse::Accepted { outcome: "stale".into(), new_version: None },
                    Err(error @ (crate::store::StoreError::InvalidSignature
                    | crate::store::StoreError::InvalidPublicKey
                    | crate::store::StoreError::OwnerMismatch
                    | crate::store::StoreError::OwnerConflict
                    | crate::store::StoreError::LegacyRecord
                    | crate::store::StoreError::LegacyConflict)) => {
                        tracing::warn!(peer = %peer, key = %key, %error, "rejected unauthorized DHT Put");
                        DhtResponse::Forbidden
                    }
                    Err(e) => DhtResponse::Internal { message: e.to_string() },
                }
            }
        }
    }

    /// 处理入站 Content 请求（独立协议通道，别人来拉 bin）。
    fn classify_inbound_content(&mut self, request: ContentRequest) -> ContentResponse {
        match request {
            ContentRequest::FetchChunk { hash, offset, len } => {
                match self.store.read_bin_chunk(&hash, offset, len) {
                    Some((data, total)) => {
                        let encoded = base64::engine::general_purpose::STANDARD.encode(&data);
                        ContentResponse::Chunk { data: encoded, offset, total }
                    }
                    None => ContentResponse::NotFound,
                }
            }
        }
    }

    fn try_complete_pending(&mut self, host_id: u64) {
        let partial_window_ms = self.config.get_partial_not_found_settle_ms;
        let Some(pending) = self.pending_requests.get_mut(&host_id) else { return };
        let num_sent = pending.sent.len();
        let num_done = pending.results.len();
        let lookup_pending = self.outstanding_queries.values()
            .any(|(pending_host_id, _)| *pending_host_id == host_id);
        let mut partial_not_found_settled = false;
        if matches!(pending.kind, PendingKind::Get { .. }) {
            update_partial_not_found_consensus(pending, num_sent, num_done, lookup_pending);
            partial_not_found_settled = partial_not_found_is_settled(
                pending.partial_not_found,
                num_sent,
                num_done,
                lookup_pending,
                partial_window_ms,
            );
        }
        let deadline_hit = std::time::Instant::now()
            .duration_since(pending.started_at)
            .as_millis() as u64 >= pending.deadline_ms;

        if matches!(pending.kind, PendingKind::Get { .. }) {
            let found_settled_after_ms = pending.first_found_at
                .map(|at| at.elapsed().as_millis() as u64 >= FOUND_SETTLE_WINDOW_MS);
            if !should_finish_get(num_sent, num_done, found_settled_after_ms, deadline_hit, lookup_pending)
                && !partial_not_found_settled
            {
                return;
            }
        } else if !deadline_hit && num_done < num_sent {
            return;
        }

        let result = match &pending.kind {
            PendingKind::Get { key, local } => {
                let mut evaluation = evaluate_get_results(
                    key,
                    local.as_ref(),
                    &pending.results,
                    pending.sent.len(),
                    num_done,
                    deadline_hit,
                    lookup_pending,
                );
                if partial_not_found_settled && !deadline_hit {
                    if let GetEvaluation::Incomplete { reason } = &mut evaluation {
                        reason.push_str(", partial_not_found_settle_hit=true");
                    }
                }
                if let GetEvaluation::Incomplete { reason } = &evaluation {
                    tracing::warn!(
                        host_request_id = host_id,
                        sent = pending.sent.len(),
                        completed = num_done,
                        deadline_hit,
                        partial_not_found_settled,
                        reason = %reason,
                        "DHT get finished without a conclusive result"
                    );
                }
                evaluation.into_result()
            }
            PendingKind::Put { .. } => {
                let replicated_count = pending.results.iter()
                    .filter(|(_, r)| matches!(r, Ok(DhtResponse::Accepted { .. })))
                    .count();
                let total_sent = pending.sent.len();
                let replicated = replicated_count > 0 && replicated_count >= total_sent.saturating_sub(1);
                Ok(json!({
                    "replicated_count": replicated_count,
                    "total_sent": total_sent,
                    "replicated": replicated,
                    "diagnostic": if pending.results.is_empty() { "timeout" } else { "completed" },
                }))
            }
        };

        self.pending_requests.remove(&host_id);
        self.outgoing_rpcs.retain(|_, (rpc_host_id, _)| *rpc_host_id != host_id);
        self.outstanding_queries.retain(|_, (query_host_id, _)| *query_host_id != host_id);
        self.effects.push_back(Effect::Respond { id: host_id, result });
    }

    pub fn expire_requests(&mut self) {
        let mut expired = Vec::new();
        for (host_id, pending) in &mut self.pending_requests {
            if matches!(pending.kind, PendingKind::Get { .. }) {
                let lookup_pending = self.outstanding_queries.values()
                    .any(|(pending_host_id, _)| pending_host_id == host_id);
                update_partial_not_found_consensus(
                    pending,
                    pending.sent.len(),
                    pending.results.len(),
                    lookup_pending,
                );
            }
            let elapsed = std::time::Instant::now()
                .duration_since(pending.started_at).as_millis() as u64;
            let found_settled = pending.first_found_at.is_some_and(|at| {
                at.elapsed().as_millis() as u64 >= FOUND_SETTLE_WINDOW_MS
            });
            let lookup_pending = self.outstanding_queries.values()
                .any(|(pending_host_id, _)| pending_host_id == host_id);
            let partial_not_found_settled = partial_not_found_is_settled(
                pending.partial_not_found,
                pending.sent.len(),
                pending.results.len(),
                lookup_pending,
                self.config.get_partial_not_found_settle_ms,
            );
            if elapsed >= pending.deadline_ms || found_settled || partial_not_found_settled {
                expired.push(*host_id);
            }
        }
        for id in expired {
            self.try_complete_pending(id);
        }
    }

    pub fn maintain(&mut self) {
        // ── bootstrap peer 保活 + 健康度采样 ────────────────────────
        let connected_set: HashSet<PeerId> = self.swarm.connected_peers().copied().collect();

        // ── 取消冷却期内正在进行的 dial ────────────────────────────
        // libp2p 内部（Kademlia bootstrap、Identify 报告新地址）可能在
        // 我们 try_dial 之外对同一 peer 发起多路 dial——每次失败都会 TIME_WAIT
        // 占掉临时端口。这里主动 disconnect 掉冷却期内的 in-flight dial。
        let now = std::time::Instant::now();
        let cooldown_peers: Vec<PeerId> = self.last_dial_attempt.iter()
            .filter_map(|(peer, t)| {
                if (now.duration_since(*t).as_millis() as u64) < DIAL_COOLDOWN_MS {
                    Some(*peer)
                } else { None }
            })
            .collect();
        for peer in &cooldown_peers {
            // 不关闭已建立的连接（已连接说明 TIME_WAIT 已过）
            if !connected_set.contains(peer) {
                self.swarm.disconnect_peer_id(*peer);
            }
        }

        let mut need_bootstrap = false;

        // 先 collect 到 Vec，避免 &self.config 的 immutable borrow 和
        // self.try_dial() 的 mutable borrow 冲突
        let bootstrap_addrs: Vec<_> = self.config.bootstrap.clone();
        let relay_addrs: Vec<_> = self.config.relay_addresses.clone();

        for bootstrap in &bootstrap_addrs {
            let is_connected = connected_set.contains(&bootstrap.peer_id);

            if is_connected {
                // 记录最近可达时间
                self.bootstrap_last_ok.insert(bootstrap.peer_id, std::time::Instant::now());
            } else {
                // 尝试重连（带冷却去重）
                self.swarm
                    .behaviour_mut()
                    .kademlia
                    .add_address(&bootstrap.peer_id, bootstrap.address.clone());
                if self.try_dial(bootstrap.peer_id, bootstrap.full_address.clone()) {
                    need_bootstrap = true;
                }
            }
        }

        // relay 也做同样的离线重拨
        for relay_addr in &relay_addrs {
            if !connected_set.contains(&relay_addr.peer_id) {
                self.swarm
                    .behaviour_mut()
                    .kademlia
                    .add_address(&relay_addr.peer_id, relay_addr.address.clone());
                let _ = self.try_dial(relay_addr.peer_id, relay_addr.full_address.clone());
            }
        }

        if need_bootstrap {
            let _ = self.swarm.behaviour_mut().kademlia.bootstrap();
        }

        // ── 同步 bootstrap_health 到 state ─────────────────────────
        let now = std::time::Instant::now();
        let mut health = Vec::with_capacity(self.config.bootstrap.len());
        for bootstrap in &self.config.bootstrap {
            let is_connected = connected_set.contains(&bootstrap.peer_id);
            let last_ok_ms = self.bootstrap_last_ok.get(&bootstrap.peer_id)
                .map(|t| now.duration_since(*t).as_millis() as u64)
                .unwrap_or(0);
            health.push(BootstrapHealth {
                peer_id: bootstrap.peer_id.to_string(),
                reachable: is_connected,
                last_seen_ms: if is_connected { last_ok_ms } else { 0 },
            });
        }
        self.state.bootstrap_health = health;

        // ── 状态同步 ────────────────────────────────────────────
        let connected = connected_set.len() as u32;
        let changed = self.state.connected_peers != connected
            || self.state.store_count != self.store.count() as u64;
        self.state.connected_peers = connected;
        self.state.connected_peer_ids = connected_set.iter().map(|p| p.to_string()).collect();
        self.state.store_count = self.store.count() as u64;

        self.recompute_reachability_and_warnings();

        if changed {
            self.effects.push_back(Effect::StateChanged);
        }
    }

    /// 综合判断"别人能通过公网直接连我吗"，并生成 warnings 列表。
    /// 在 maintain()、on_relay()、on_autonat() 后调用以保持同步。
    fn recompute_reachability_and_warnings(&mut self) {
        let status = self.state.autonat_status.as_str();
        let has_external = !self.state.external_addrs.is_empty();
        let has_active_relay = self.relay_reservations.values()
            .any(|r| r.status == "active" || r.status == "pending");

        // reachable_from_public 的综合判断
        let reachable = match status {
            "public" => true,
            "unknown" => has_external,   // 刚启动还没探测完，但 operator 配了 external_addrs → 假设可达
            "private" => has_active_relay, // NAT 后面但有 relay slot → 可达
            _ => false,
        };
        self.state.reachable_from_public = reachable;

        // 生成 warnings
        let mut warnings = Vec::new();
        let bootstraps_down = self.state.bootstrap_health.iter()
            .filter(|b| !b.reachable).count();

        if bootstraps_down > 0 {
            warnings.push(format!("{bootstraps_down} bootstrap peer(s) unreachable"));
        }
        if status == "private" && !has_active_relay && self.state.relay_client {
            warnings.push("behind NAT but no active relay reservation — other nodes cannot reach this node".into());
        }
        if status == "public" && !has_external && !self.state.listen_addrs.is_empty() {
            warnings.push("public reachable but no external_addrs configured — other nodes may use discovered addresses".into());
        }
        if self.state.relay_server && self.relay_reservations.values().any(|r| r.status == "denied") {
            warnings.push("relay server denied some reservation requests — may be at max_reservations".into());
        }
        let max_store = self.store.max_record_bytes();
        let total_store = self.store.total_bytes();
        if total_store as usize > (max_store * 9 / 10) {
            warnings.push(format!("store usage >90% ({total_store}B / {}B)", max_store * 1024));
        }

        self.state.warnings = warnings;
    }

    fn on_autonat(&mut self, event: autonat::Event) {
        match event {
            autonat::Event::StatusChanged { new, .. } => {
                self.state.autonat_status = format!("{new:?}").to_ascii_lowercase();
                self.recompute_reachability_and_warnings();
                self.effects.push_back(Effect::StateChanged);
            }
            _ => {}
        }
    }

    fn on_relay(&mut self, event: relay::Event) {
        // libp2p 0.57 的 relay Event 来自 handler 层（relay 0.22.0），
        // 没有 src_peer_id 字段——因为 behaviour 层 handler 内部已经消化了。
        // 我们在 behaviour 层监听，event 本身不携带 peer 信息。
        //
        // 因此 relay_reservations 的追踪改用更轻量的方式：
        // - ReservationReqAccepted / ReservationTimedOut / CircuitReqAccepted
        //   作为 relay server 侧自己状态变化的标志（有 peer 申请、有 circuit 通了）
        // - 作为 relay client 侧，没有 handler 层事件（priv_client 是独立实现）
        //   只在 NetworkEvent 中暴露 NetworkEvent::NewExternalRelayCandidate 等
        let kind = match event {
            relay::Event::ReservationReqAccepted { .. } => {
                tracing::info!("relay: reservation accepted");
                Some(("active".to_string(), None))
            }
            relay::Event::ReservationReqDenied { .. } => {
                tracing::info!("relay: reservation denied");
                Some(("denied".to_string(), None))
            }
            relay::Event::ReservationTimedOut { src_peer_id: _ } => {
                tracing::info!("relay: reservation timed out");
                Some(("expired".to_string(), None))
            }
            relay::Event::CircuitReqAccepted { dst_peer_id, .. } => {
                tracing::info!(%dst_peer_id, "relay: circuit accepted");
                if let Some(r) = self.relay_reservations.get_mut(&dst_peer_id) {
                    r.circuits += 1;
                } else {
                    self.relay_reservations.insert(dst_peer_id, RelayReservationInfo {
                        relay_peer: dst_peer_id.to_string(),
                        status: "active".into(),
                        circuits: 1,
                    });
                }
                None
            }
            relay::Event::CircuitClosed { dst_peer_id, .. } => {
                tracing::info!(%dst_peer_id, "relay: circuit closed");
                if let Some(r) = self.relay_reservations.get_mut(&dst_peer_id) {
                    r.circuits = r.circuits.saturating_sub(1);
                }
                None
            }
            _ => None,
        };

        if let Some((status, relay_peer)) = kind {
            // 简化追踪：用一个聚合条 relay info，不细分到具体 peer
            let peer = relay_peer.unwrap_or_else(|| {
                // 最后一次相关 peer 或 "relay" 占位
                self.relay_reservations.keys()
                    .last()
                    .cloned()
                    .unwrap_or(self.peer_id)
            });
            self.relay_reservations.insert(peer, RelayReservationInfo {
                relay_peer: peer.to_string(),
                status,
                circuits: 0,
            });
        }

        self.state.relay_reservations = self.relay_reservations.values().cloned().collect();
        self.recompute_reachability_and_warnings();
        self.effects.push_back(Effect::StateChanged);
    }

    fn on_dcutr(&mut self, event: dcutr::Event) {
        // hole punching 事件 —— 简单记录，不影响核心诊断
        let msg = format!("{event:?}");
        if msg.contains("Succeeded") {
            tracing::info!("dcutr: hole punch succeeded ({msg})");
        } else if msg.contains("Failed") {
            tracing::info!("dcutr: hole punch failed ({msg})");
        }
    }

    pub async fn next_swarm_event(&mut self) -> Option<NodeEvent> {
        let ev = self.swarm.next().await;
        match &ev {
            Some(SwarmEvent::NewListenAddr { address, .. }) => tracing::info!(%address, "swarm: new listen addr"),
            Some(SwarmEvent::ConnectionEstablished { peer_id, .. }) => {
                tracing::info!(%peer_id, "swarm: connection established");
                // P1: 拓扑变化事件推送 — Core 收到后才 pollDhtTopology，替代 30s 盲拉
                self.effects.push_back(Effect::Event {
                    topic: "topology_changed".into(),
                    payload: json!({"event": "peer_connected", "peer_id": peer_id.to_string()}),
                });
            }
            Some(SwarmEvent::ConnectionClosed { peer_id, .. }) => {
                tracing::info!(%peer_id, "swarm: connection closed");
                // P1: 拓扑变化事件推送
                self.effects.push_back(Effect::Event {
                    topic: "topology_changed".into(),
                    payload: json!({"event": "peer_disconnected", "peer_id": peer_id.to_string()}),
                });
            }
            Some(SwarmEvent::Dialing { peer_id: Some(p), .. }) => {
                tracing::info!(%p, "swarm: dialing");
                // Dialing 事件来自 libp2p 内部（Kademlia/Identify 触发），
                // 不一定经过我们的 try_dial。不管谁发起的，都刷新冷却时间戳，
                // 避免 libp2p 层多路并发起同一远端 dial → TIME_WAIT 耗尽 → 10048。
                self.last_dial_attempt.insert(*p, std::time::Instant::now());
            }
            Some(SwarmEvent::OutgoingConnectionError { peer_id: Some(p), error, .. }) => {
                tracing::warn!(%p, ?error, "swarm: dial failure");
                // 失败也刷新冷却计时——TIME_WAIT 端口刚被用过，
                // 立即重试同一远端极易触发 Windows 10048 AddrInUse。
                self.last_dial_attempt.insert(*p, std::time::Instant::now());
            }
            _ => {}
        }
        match ev {
            Some(SwarmEvent::OutgoingConnectionError { peer_id: Some(peer_id), error, .. }) => {
                match error {
                    libp2p::swarm::DialError::WrongPeerId { address, .. }
                    | libp2p::swarm::DialError::LocalPeerId { address } => {
                        if !self.is_explicit_bootstrap_address(&peer_id, &address) {
                            self.swarm.behaviour_mut().kademlia.remove_address(&peer_id, &address);
                            tracing::warn!(%peer_id, %address, "swarm: removed wrong-peer address from Kademlia");
                        }
                    }
                    libp2p::swarm::DialError::Transport(addresses) => {
                        for (address, _) in addresses {
                            if is_undesirable_discovered_address(&address, &self.local_interface_ips)
                                && !self.is_explicit_bootstrap_address(&peer_id, &address)
                            {
                                self.swarm.behaviour_mut().kademlia.remove_address(&peer_id, &address);
                            }
                        }
                    }
                    _ => {}
                }
            }
            Some(SwarmEvent::Behaviour(e)) => return Some(e),
            _ => {}
        }
        None
    }
}

// ═══════════════════════════════════════════════════════════════
// helpers
// ═══════════════════════════════════════════════════════════════

enum GetEvaluation {
    Response(Value),
    Incomplete { reason: String },
}

impl GetEvaluation {
    fn into_result(self) -> Result<Value, RpcError> {
        match self {
            Self::Response(value) => Ok(value),
            Self::Incomplete { reason } => Err(RpcError::unavailable(reason)),
        }
    }
}

const FOUND_SETTLE_WINDOW_MS: u64 = 250;

fn update_partial_not_found_consensus(
    pending: &mut PendingRequest,
    sent: usize,
    completed: usize,
    lookup_pending: bool,
) {
    let eligible = !lookup_pending
        && sent >= 2
        && completed + 1 == sent
        && pending.first_found_at.is_none()
        && pending.results.len() == completed
        && pending.results.iter().all(|(_, result)| {
            matches!(result, Ok(DhtResponse::NotFound))
        });
    if !eligible {
        pending.partial_not_found = None;
        return;
    }

    let unchanged = pending.partial_not_found.is_some_and(|consensus| {
        consensus.sent == sent && consensus.completed == completed
    });
    if !unchanged {
        pending.partial_not_found = Some(PartialNotFoundConsensus {
            since: std::time::Instant::now(),
            sent,
            completed,
        });
    }
}

fn partial_not_found_is_settled(
    consensus: Option<PartialNotFoundConsensus>,
    sent: usize,
    completed: usize,
    lookup_pending: bool,
    window_ms: u64,
) -> bool {
    if lookup_pending || window_ms == 0 {
        return false;
    }
    consensus.is_some_and(|consensus| {
        consensus.sent == sent
            && consensus.completed == completed
            && consensus.since.elapsed().as_millis() as u64 >= window_ms
    })
}

fn push_outbound_failure(
    results: &mut Vec<(PeerId, Result<DhtResponse, String>)>,
    peer: PeerId,
    error: &request_response::OutboundFailure,
) {
    use request_response::OutboundFailure;
    let message = match error {
        OutboundFailure::DialFailure => "dial failure",
        OutboundFailure::ConnectionClosed => "connection closed",
        OutboundFailure::UnsupportedProtocols => "unsupported protocol",
        OutboundFailure::Timeout => "timeout",
        OutboundFailure::Io(_) => "io error",
    };
    results.push((peer, Err(message.to_string())));
}

fn should_finish_get(
    sent: usize,
    completed: usize,
    found_settled: Option<bool>,
    deadline_hit: bool,
    lookup_pending: bool,
) -> bool {
    deadline_hit
        || (!lookup_pending && completed >= sent)
        || found_settled == Some(true)
}

fn evaluate_get_results(
    key: &str,
    local: Option<&crate::store::Record>,
    results: &[(PeerId, Result<DhtResponse, String>)],
    sent: usize,
    completed: usize,
    deadline_hit: bool,
    lookup_pending: bool,
) -> GetEvaluation {
    let mut found: Option<crate::store::Record> = None;
    let mut found_owners = HashSet::new();
    let mut forbidden = false;
    let mut failed = 0_usize;
    let mut not_found = 0_usize;
    let mut internal_errors = Vec::new();

    for (_peer, result) in results {
        match result {
            Ok(DhtResponse::Found { record }) => {
                found_owners.insert(record.owner.as_str());
                if found.as_ref().is_none_or(|current| record.version > current.version) {
                    found = Some(record.clone());
                }
            }
            Ok(DhtResponse::Forbidden) => forbidden = true,
            Ok(DhtResponse::NotFound) => not_found += 1,
            Ok(DhtResponse::Internal { message }) => {
                failed += 1;
                internal_errors.push(message.clone());
            }
            Ok(_) => failed += 1,
            Err(_) => failed += 1,
        }
    }

    if let Some(local_record) = local {
        found_owners.insert(local_record.owner.as_str());
    }
    if found_owners.len() > 1 {
        return GetEvaluation::Incomplete {
            reason: "conflicting signed owners for the same key; no version selected".to_string(),
        };
    }

    if let Some(remote) = found {
        return match local {
            Some(local) if local.visible_to_host() && local.version >= remote.version => {
                GetEvaluation::Response(build_get_response(key, Some(local)))
            }
            _ => GetEvaluation::Response(build_get_response(key, Some(&remote))),
        };
    }
    if let Some(local) = local.filter(|record| record.visible_to_host()) {
        return GetEvaluation::Response(build_get_response(key, Some(local)));
    }
    if forbidden {
        return GetEvaluation::Incomplete { reason: "permission denied".to_string() };
    }

    let pending = sent.saturating_sub(completed);
    if sent == 0 {
        if lookup_pending {
            return GetEvaluation::Incomplete {
                reason: format!(
                    "DHT peer lookup did not finish before deadline: sent=0, completed=0, deadline_hit={deadline_hit}"
                ),
            };
        }
        // The lookup completed with no usable peers, or this is a single-node
        // query. The local visible store was checked above and missed.
        return GetEvaluation::Response(build_get_response(key, None));
    }
    if pending > 0 || failed > 0 || not_found != sent {
        let detail = if internal_errors.is_empty() {
            String::new()
        } else {
            format!("; remote error: {}", internal_errors.join("; "))
        };
        return GetEvaluation::Incomplete {
            reason: format!(
                "DHT get inconclusive: sent={sent}, completed={completed}, not_found={not_found}, failed={failed}, pending={pending}, deadline_hit={deadline_hit}{detail}"
            ),
        };
    }

    GetEvaluation::Response(build_get_response(key, None))
}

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

#[cfg(test)]
mod tests {
    use super::*;
    use libp2p::request_response::{Event, Message};

    fn test_node() -> Node {
        let config = crate::config::Config::from_p2p(
            crate::config::P2PConfig {
                enabled: true,
                listen_addrs: vec!["/ip4/127.0.0.1/tcp/0".to_string()],
                data_dir: String::new(),
                ..Default::default()
            },
            std::path::Path::new("."),
        ).expect("test config");
        let mut config = config;
        config.data_dir = std::path::PathBuf::new();
        let identity = Identity::from_seed(&[7_u8; 32]).expect("test identity");
        Node::new(config, identity, 1).expect("test node")
    }

    fn test_node_with_timeout(seed: u8, timeout_ms: u64) -> Node {
        test_node_with_bootstrap(seed, timeout_ms, Vec::new())
    }

    fn test_node_with_bootstrap(seed: u8, timeout_ms: u64, bootstrap: Vec<String>) -> Node {
        let config = crate::config::Config::from_p2p(
            crate::config::P2PConfig {
                enabled: true,
                listen_addrs: vec!["/ip4/127.0.0.1/tcp/0".to_string()],
                data_dir: String::new(),
                request_timeout_ms: timeout_ms,
                bootstrap,
                ..Default::default()
            },
            std::path::Path::new("."),
        ).expect("test config");
        let mut config = config;
        config.data_dir = std::path::PathBuf::new();
        let identity = Identity::from_seed(&[seed; 32]).expect("test identity");
        Node::new(config, identity, 1).expect("test node")
    }

    fn addr(value: &str) -> Multiaddr {
        value.parse().expect("valid multiaddr")
    }

    fn record(key: &str, version: u64, permission: u8) -> crate::store::Record {
        crate::store::Record {
            key: key.to_string(),
            value: format!("value-{version}"),
            owner: "owner".to_string(),
            permission,
            version,
            timestamp: 0,
            public_key: String::new(),
            signature: String::new(),
        }
    }

    fn result(
        response: DhtResponse,
    ) -> Vec<(PeerId, Result<DhtResponse, String>)> {
        vec![(PeerId::random(), Ok(response))]
    }

    fn signed_record(node: &Node, key: &str, value: &str, version: u64, timestamp: i64) -> crate::store::Record {
        let mut record = crate::store::Record {
            key: key.into(),
            value: value.into(),
            owner: String::new(),
            permission: 2,
            version,
            timestamp,
            public_key: String::new(),
            signature: String::new(),
        };
        record.sign(&node.identity).unwrap();
        record
    }

    fn insert_get_pending(node: &mut Node, host_id: u64, key: &str) {
        node.pending_requests.insert(host_id, PendingRequest {
            host_id,
            started_at: std::time::Instant::now(),
            deadline_ms: 10_000,
            sent: HashSet::new(),
            results: Vec::new(),
            first_found_at: None,
            partial_not_found: None,
            kind: PendingKind::Get { key: key.into(), local: None },
        });
    }

    #[tokio::test]
    async fn inbound_put_never_trusts_replicated_flag_or_host_owner() {
        let mut node = test_node();
        let peer = PeerId::random();
        let identity = node.identity.clone();
        let mut forged = signed_record(&node, "k", "v1", 1, 1);
        forged.owner = "lan-test".into();
        let response = node.classify_inbound_dht(peer, DhtRequest::Put {
            record: forged.clone(), replicated: true,
        });
        assert!(matches!(response, DhtResponse::Forbidden));
        assert!(node.store.get("k").is_none());

        forged.owner = identity.management_id.clone();
        forged.sign(&identity).unwrap();
        let response = node.classify_inbound_dht(peer, DhtRequest::Put {
            record: forged, replicated: true,
        });
        assert!(matches!(response, DhtResponse::Accepted { .. }));
        assert_eq!(node.store.get("k").unwrap().owner, identity.management_id);

        let other = Identity::from_seed(&[99; 32]).unwrap();
        let mut owner_conflict = signed_record(&node, "k", "attacker", 100, 100);
        owner_conflict.sign(&other).unwrap();
        let response = node.classify_inbound_dht(peer, DhtRequest::Put {
            record: owner_conflict, replicated: true,
        });
        assert!(matches!(response, DhtResponse::Forbidden));
        assert_eq!(node.store.get("k").unwrap().value, "v1");
    }

    #[tokio::test]
    async fn host_put_ignores_self_asserted_owner() {
        let mut node = test_node();
        let request = HostRequest {
            v: 1,
            epoch: 1,
            id: 77,
            method: "put".into(),
            params: serde_json::json!({
                "key": "host-key", "value": "v", "owner": "lan-test", "permission": 2
            }),
            deadline_ms: 10_000,
        };
        let response = node.handle_put_host(77, &request).unwrap();
        assert_eq!(response["accepted_local"], true);
        let record = node.store.get("host-key").unwrap();
        assert_eq!(record.owner, node.identity.management_id);
        assert_ne!(record.owner, "lan-test");
        record.authenticate().unwrap();
    }

    #[tokio::test]
    async fn remote_found_requires_signature_and_matching_key() {
        let mut node = test_node();
        insert_get_pending(&mut node, 5, "wanted");
        let peer = PeerId::random();

        let unsigned = record("wanted", 1, 2);
        let response = node.authorize_remote_found(
            5, &peer, DhtResponse::Found { record: unsigned },
        );
        assert!(matches!(response, DhtResponse::Internal { .. }));

        let wrong_key = signed_record(&node, "other", "v", 1, 1);
        let response = node.authorize_remote_found(
            5, &peer, DhtResponse::Found { record: wrong_key },
        );
        assert!(matches!(response, DhtResponse::Internal { .. }));

        let valid = signed_record(&node, "wanted", "v", 1, 1);
        let response = node.authorize_remote_found(
            5, &peer, DhtResponse::Found { record: valid.clone() },
        );
        assert_eq!(response, DhtResponse::Found { record: valid });

        node.store.put_local(
            &node.identity, "wanted".into(), "local".into(), 2,
        ).unwrap();
        let local = node.store.get("wanted").unwrap();
        let other = Identity::from_seed(&[88; 32]).unwrap();
        let mut conflicting = signed_record(&node, "wanted", "other-owner", 100, 100);
        conflicting.sign(&other).unwrap();
        let evaluation = evaluate_get_results(
            "wanted", Some(local), &result(DhtResponse::Found { record: conflicting }),
            1, 1, false, false,
        );
        assert!(matches!(evaluation, GetEvaluation::Incomplete { .. }));
    }

    #[tokio::test]
    async fn get_with_conflicting_signed_owners_does_not_pick_highest_version() {
        let alice = Identity::from_seed(&[7; 32]).unwrap();
        let bob = Identity::from_seed(&[8; 32]).unwrap();
        let mut a = signed_record(&test_node(), "k", "alice", 1, 1);
        a.sign(&alice).unwrap();
        let mut b = signed_record(&test_node(), "k", "bob", 100, 100);
        b.sign(&bob).unwrap();
        a.authenticate().unwrap();
        b.authenticate().unwrap();
        let evaluation = evaluate_get_results(
            "k", None,
            &[
                (PeerId::random(), Ok(DhtResponse::Found { record: a })),
                (PeerId::random(), Ok(DhtResponse::Found { record: b })),
            ],
            2, 2, false, false,
        );
        assert!(matches!(evaluation, GetEvaluation::Incomplete { .. }));
    }

    #[test]
    fn discovered_address_filter_rejects_local_and_self_referential_addresses() {
        let local_ip = "172.17.0.1".parse::<std::net::IpAddr>().unwrap();
        let filter = DiscoveredAddressFilter::new((), HashSet::new(), HashSet::from([local_ip]));
        for value in [
            "/ip4/127.0.0.1/tcp/20808",
            "/ip4/0.0.0.0/tcp/20808",
            "/ip4/172.17.0.1/tcp/20808",
            "/ip6/::1/tcp/20808",
            "/dns/localhost/tcp/20808",
            "/dns4/localhost./tcp/20808",
        ] {
            let address = addr(value);
            assert!(!filter.permits_for_test(&address), "should reject {value}");
        }

        for value in [
            "/ip4/192.168.2.57/tcp/20808",
            "/ip4/10.4.0.8/tcp/20808",
            "/ip4/170.106.170.85/tcp/20808",
            "/ip4/172.31.255.254/tcp/20808",
            "/dns4/node59.example/tcp/20808",
        ] {
            let address = addr(value);
            assert!(filter.permits_for_test(&address), "should permit {value}");
        }
    }

    #[test]
    fn explicit_bootstrap_address_bypasses_discovered_filter() {
        let bootstrap = addr("/ip4/127.0.0.1/tcp/20808/p2p/12D3KooWJG6XGh2irYMubmPRCaJ3CHHxAykBRib8eA3Xco3p5u7n");
        let base = addr("/ip4/127.0.0.1/tcp/20808");
        let filter = DiscoveredAddressFilter::new(
            (),
            HashSet::from([bootstrap.clone(), base.clone()]),
            HashSet::new(),
        );
        assert!(filter.permits_for_test(&bootstrap));
        assert!(filter.permits_for_test(&base));
        assert!(!filter.permits_for_test(&addr("/ip4/127.0.0.1/tcp/20809")));
    }

    #[test]
    fn get_returns_not_found_only_after_all_peers_explicitly_answer() {
        let evaluation = evaluate_get_results(
            "missing",
            None,
            &result(DhtResponse::NotFound),
            1,
            1,
            false,
            false,
        );
        let response = evaluation.into_result().expect("conclusive not-found");
        assert_eq!(response, json!({"found": false}));
    }

    #[test]
    fn get_timeout_is_not_reported_as_not_found() {
        let evaluation = evaluate_get_results(
            "key",
            None,
            &[(PeerId::random(), Err("timeout".to_string()))],
            1,
            1,
            true,
            false,
        );
        let error = evaluation.into_result().expect_err("timeout is inconclusive");
        assert_eq!(error.code, "unavailable");
        assert!(error.message.contains("failed=1"));
    }

    #[test]
    fn get_found_with_pending_peers_settles_after_short_version_window() {
        assert!(!should_finish_get(3, 1, Some(false), false, false));
        assert!(should_finish_get(3, 1, Some(true), false, false));
        assert!(should_finish_get(3, 1, None, true, false));
        assert!(should_finish_get(3, 3, None, false, false));
        assert!(!should_finish_get(0, 0, None, false, true));
        assert!(should_finish_get(0, 0, None, true, true));
        assert!(should_finish_get(0, 0, None, false, false));
    }

    #[tokio::test]
    async fn found_record_finishes_pending_node_during_settle_window_maintenance() {
        let mut node = test_node();
        let host_id = 42;
        let peer = PeerId::random();
        let pending = PendingRequest {
            host_id,
            started_at: std::time::Instant::now(),
            deadline_ms: 10_000,
            sent: HashSet::from([peer, PeerId::random(), PeerId::random()]),
            results: vec![(peer, Ok(DhtResponse::Found { record: record("key", 3, 2) }))],
            first_found_at: Some(std::time::Instant::now() - std::time::Duration::from_millis(FOUND_SETTLE_WINDOW_MS + 10)),
            partial_not_found: None,
            kind: PendingKind::Get { key: "key".into(), local: None },
        };
        node.pending_requests.insert(host_id, pending);
        node.expire_requests();
        assert!(!node.pending_requests.contains_key(&host_id));
        let response = node.effects.iter().find_map(|effect| match effect {
            Effect::Respond { id, result: Ok(value) } if *id == host_id => Some(value),
            _ => None,
        }).expect("successful response effect");
        assert_eq!(response["found"], true);
    }

    #[tokio::test]
    async fn pending_peer_lookup_deadline_returns_rpc_error_not_found_false() {
        let mut node = test_node();
        let request = crate::ipc::HostRequest {
            v: 1,
            epoch: 1,
            id: 77,
            method: "get".into(),
            params: json!({"key": "missing-key"}),
            deadline_ms: 10_000,
        };
        node.handle_host_request(request);
        assert_eq!(node.outstanding_queries.len(), 1);
        let pending = node.pending_requests.get_mut(&77).expect("pending get");
        pending.started_at -= std::time::Duration::from_secs(11);
        node.expire_requests();
        let error = node.effects.iter().find_map(|effect| match effect {
            Effect::Respond { id, result: Err(error) } if *id == 77 => Some(error),
            _ => None,
        }).expect("unavailable response");
        assert_eq!(error.code, "unavailable");
        assert!(error.message.contains("peer lookup did not finish"));
    }

    #[tokio::test]
    async fn live_blackhole_peer_get_hits_rpc_deadline() {
        let mut blackhole = test_node_with_timeout(12, 700);
        let bh_peer = blackhole.peer_id;
        for _ in 0..20 {
            if blackhole.swarm.listeners().next().is_some() { break; }
            let _ = blackhole.next_swarm_event().await;
        }
        let bh_addr = blackhole.swarm.listeners().next()
            .expect("blackhole listener").clone().with_p2p(bh_peer).unwrap();
        let mut requester = test_node_with_bootstrap(11, 700, vec![bh_addr.to_string()]);
        tokio::spawn(async move {
            let mut held_channels = Vec::new();
            loop {
                if let Some(event) = blackhole.next_swarm_event().await {
                    if let NodeEvent::Dht(Event::Message { message: Message::Request { channel, .. }, .. }) = event {
                        held_channels.push(channel);
                    }
                }
            }
        });

        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        let mut connected = false;
        while !connected && std::time::Instant::now() < deadline {
            tokio::select! {
                maybe = requester.next_swarm_event() => {
                    if let Some(event) = maybe { requester.handle_swarm_event(event); }
                    connected = requester.swarm.is_connected(&bh_peer);
                }
                _ = tokio::time::sleep(std::time::Duration::from_millis(20)) => {}
            }
        }
        assert!(connected, "requester did not connect to blackhole");

        let started = std::time::Instant::now();
        let request = DhtRequest::Get { key: "blackhole-key".into(), key_hash: key_hash("blackhole-key") };
        let rpc_id = requester.swarm.behaviour_mut().dht.send_request(&bh_peer, request);
        requester.outgoing_rpcs.insert(rpc_id, (88, bh_peer));
        requester.pending_requests.insert(88, PendingRequest {
            host_id: 88,
            started_at: std::time::Instant::now(),
            deadline_ms: 700,
            sent: HashSet::from([bh_peer]),
            results: Vec::new(),
            first_found_at: None,
            partial_not_found: None,
            kind: PendingKind::Get { key: "blackhole-key".into(), local: None },
        });
        let mut responded = None;
        let mut sent = false;
        while started.elapsed() < std::time::Duration::from_secs(6) {
            requester.expire_requests();
            while let Some(effect) = requester.drain_effects().next() {
                if let Effect::Respond { id: 88, result } = effect { responded = Some(result); }
            }
            tokio::select! {
                maybe = requester.next_swarm_event() => {
                    if let Some(event) = maybe {
                        requester.handle_swarm_event(event);
                        if requester.pending_requests.get(&88).is_some_and(|p| !p.sent.is_empty()) { sent = true; }
                    }
                }
                _ = tokio::time::sleep(std::time::Duration::from_millis(20)) => {}
            }
            if responded.is_some() { break; }
        }
        assert!(sent, "request was not registered with the blackhole peer");
        let elapsed = started.elapsed();
        let result = responded.expect("no response before test timeout");
        assert!(elapsed >= std::time::Duration::from_millis(550));
        assert!(elapsed < std::time::Duration::from_millis(3000));
        let error = result.expect_err("blackhole get must be inconclusive");
        assert!(error.code == "unavailable" || error.code == "timeout", "unexpected error: {error:?}");
        assert!(!requester.outgoing_rpcs.values().any(|(host_id, _)| *host_id == 88));
    }

    #[test]
    fn outbound_failure_is_attributed_to_the_event_peer() {
        let sent_peer = PeerId::random();
        let failed_peer = PeerId::random();
        let mut results = vec![(sent_peer, Ok(DhtResponse::NotFound))];
        push_outbound_failure(
            &mut results,
            failed_peer,
            &request_response::OutboundFailure::Timeout,
        );
        assert_eq!(results.len(), 2);
        assert_eq!(results[1].0, failed_peer);
        assert_ne!(results[1].0, sent_peer);
        assert_eq!(results[1].1.as_ref().expect_err("failure"), "timeout");
    }

    #[test]
    fn partial_not_found_consensus_requires_exactly_one_pending_peer() {
        let peer = PeerId::random();
        let mut pending = PendingRequest {
            host_id: 1,
            started_at: std::time::Instant::now(),
            deadline_ms: 10_000,
            sent: HashSet::from([peer, PeerId::random(), PeerId::random()]),
            results: vec![
                (peer, Ok(DhtResponse::NotFound)),
                (PeerId::random(), Ok(DhtResponse::NotFound)),
            ],
            first_found_at: None,
            partial_not_found: None,
            kind: PendingKind::Get { key: "key".into(), local: None },
        };
        update_partial_not_found_consensus(&mut pending, 3, 2, false);
        let consensus = pending.partial_not_found.expect("two explicit not-found responses");
        assert!(!partial_not_found_is_settled(Some(consensus), 3, 2, false, 750));
        assert!(!partial_not_found_is_settled(Some(consensus), 3, 2, false, 0));
        assert!(!partial_not_found_is_settled(Some(consensus), 3, 2, true, 750));
        let old = PartialNotFoundConsensus {
            since: std::time::Instant::now() - std::time::Duration::from_millis(800),
            ..consensus
        };
        assert!(partial_not_found_is_settled(Some(old), 3, 2, false, 750));
        assert!(!partial_not_found_is_settled(Some(old), 3, 1, false, 750));

        pending.results[1].1 = Err("timeout".into());
        update_partial_not_found_consensus(&mut pending, 3, 2, false);
        assert!(pending.partial_not_found.is_none());
    }

    #[tokio::test]
    async fn partial_not_found_settles_before_full_rpc_deadline() {
        let mut node = test_node();
        node.config.get_partial_not_found_settle_ms = 750;
        let host_id = 91;
        let peer = PeerId::random();
        let pending = PendingRequest {
            host_id,
            started_at: std::time::Instant::now(),
            deadline_ms: 15_000,
            sent: HashSet::from([peer, PeerId::random(), PeerId::random()]),
            results: vec![
                (peer, Ok(DhtResponse::NotFound)),
                (PeerId::random(), Ok(DhtResponse::NotFound)),
            ],
            first_found_at: None,
            partial_not_found: None,
            kind: PendingKind::Get { key: "missing".into(), local: None },
        };
        node.pending_requests.insert(host_id, pending);
        let started = std::time::Instant::now();
        node.try_complete_pending(host_id);
        assert!(node.pending_requests.contains_key(&host_id));
        assert!(node.pending_requests.get(&host_id).expect("pending").partial_not_found.is_some());

        tokio::time::sleep(std::time::Duration::from_millis(850)).await;
        node.expire_requests();

        assert!(!node.pending_requests.contains_key(&host_id));
        assert!(started.elapsed() < std::time::Duration::from_secs(5));
        let error = node.effects.iter().find_map(|effect| match effect {
            Effect::Respond { id, result: Err(error) } if *id == host_id => Some(error),
            _ => None,
        }).expect("early inconclusive response");
        assert_eq!(error.code, "unavailable");
        assert!(error.message.contains("pending=1"));
        assert!(error.message.contains("deadline_hit=false"));
        assert!(error.message.contains("partial_not_found_settle_hit=true"));
    }

    #[tokio::test]
    async fn partial_not_found_can_be_disabled_and_found_does_not_use_it() {
        let mut node = test_node();
        node.config.get_partial_not_found_settle_ms = 0;
        let host_id = 92;
        let peer = PeerId::random();
        let pending = PendingRequest {
            host_id,
            started_at: std::time::Instant::now(),
            deadline_ms: 15_000,
            sent: HashSet::from([peer, PeerId::random(), PeerId::random()]),
            results: vec![
                (peer, Ok(DhtResponse::NotFound)),
                (PeerId::random(), Ok(DhtResponse::NotFound)),
            ],
            first_found_at: None,
            partial_not_found: Some(PartialNotFoundConsensus {
                since: std::time::Instant::now() - std::time::Duration::from_secs(2),
                sent: 3,
                completed: 2,
            }),
            kind: PendingKind::Get { key: "missing".into(), local: None },
        };
        node.pending_requests.insert(host_id, pending);
        node.expire_requests();
        assert!(node.pending_requests.contains_key(&host_id));

        let mut pending = node.pending_requests.remove(&host_id).unwrap();
        pending.first_found_at = Some(std::time::Instant::now());
        pending.results[1].1 = Ok(DhtResponse::Found { record: record("missing", 1, 0) });
        node.pending_requests.insert(host_id, pending);
        node.expire_requests();
        let pending = node.pending_requests.get(&host_id).expect("found uses its own window");
        assert!(pending.partial_not_found.is_none());
    }

    #[test]
    fn get_pending_responses_are_inconclusive_at_deadline() {
        let evaluation = evaluate_get_results("key", None, &[], 2, 0, true, false);
        let error = evaluation.into_result().expect_err("pending responses");
        assert!(error.message.contains("pending=2"));
    }

    #[test]
    fn get_deadline_with_zero_sent_requests_is_not_conclusive_not_found() {
        let evaluation = evaluate_get_results("key", None, &[], 0, 0, true, true);
        let error = evaluation.into_result().expect_err("an unfinished peer lookup is inconclusive");
        assert_eq!(error.code, "unavailable");
    }

    #[test]
    fn get_without_peers_preserves_single_node_not_found() {
        let evaluation = evaluate_get_results("key", None, &[], 0, 0, false, false);
        let response = evaluation.into_result().expect("local-store miss");
        assert_eq!(response, json!({"found": false}));

        let completed_empty_lookup = evaluate_get_results("key", None, &[], 0, 0, true, false);
        assert_eq!(completed_empty_lookup.into_result().expect("empty completed lookup"), json!({"found": false}));
    }

    #[test]
    fn get_prefers_newest_remote_record_over_failures() {
        let responses = vec![
            (PeerId::random(), Ok(DhtResponse::Found { record: record("key", 3, 2) })),
            (PeerId::random(), Err("timeout".to_string())),
        ];
        let evaluation = evaluate_get_results("key", None, &responses, 2, 2, true, false);
        let response = evaluation.into_result().expect("found record despite one timeout");
        assert_eq!(response["found"], true);
        assert_eq!(response["entry"]["version"], 3);
    }

    #[test]
    fn get_prefers_newer_visible_local_record() {
        let local = record("key", 5, 2);
        let evaluation = evaluate_get_results(
            "key",
            Some(&local),
            &result(DhtResponse::Found { record: record("key", 4, 2) }),
            1,
            1,
            false,
            false,
        );
        let response = evaluation.into_result().expect("local record");
        assert_eq!(response["entry"]["version"], 5);
    }

    #[test]
    fn get_permission_denied_is_not_not_found() {
        let evaluation = evaluate_get_results(
            "key",
            None,
            &result(DhtResponse::Forbidden),
            1,
            1,
            false,
            false,
        );
        let error = evaluation.into_result().expect_err("forbidden");
        assert!(error.message.contains("permission denied"));
    }

    #[test]
    fn ipv6_wildcard_and_loopback_are_rejected_without_blocking_global_addresses() {
        let local_ips = HashSet::new();
        assert!(is_undesirable_discovered_address(&addr("/ip6/::/tcp/1"), &local_ips));
        assert!(is_undesirable_discovered_address(&addr("/ip6/::1/tcp/1"), &local_ips));
        assert!(!is_undesirable_discovered_address(
            &addr("/ip6/2001:db8::1/tcp/1"),
            &local_ips,
        ));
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
