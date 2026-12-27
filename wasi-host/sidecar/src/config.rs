use std::fs;
use std::net::IpAddr;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, bail};
use libp2p::identity::PeerId;
use libp2p::multiaddr::{Multiaddr, Protocol};
use serde::Deserialize;

pub const MAX_IPC_FRAME_BYTES: usize = 16 * 1024 * 1024;

#[derive(Clone, Debug, Deserialize)]
#[serde(default)]
pub struct RelayConfig {
    pub client: bool,
    pub server: bool,
    pub addresses: Vec<String>,
    pub max_reservations: u32,
    pub max_circuits_per_peer: u32,
    pub max_circuit_duration_s: u64,
    pub max_circuit_bytes: u64,
}

impl Default for RelayConfig {
    fn default() -> Self {
        Self {
            client: false,
            server: false,
            addresses: Vec::new(),
            max_reservations: 128,
            max_circuits_per_peer: 8,
            max_circuit_duration_s: 3600,
            max_circuit_bytes: 64 * 1024 * 1024,
        }
    }
}

#[derive(Clone, Debug, Deserialize)]
#[serde(default)]
pub struct P2PConfig {
    pub enabled: bool,
    pub key_file: String,
    pub data_dir: String,
    pub run_duration_s: u64,
    pub listen_addrs: Vec<String>,
    pub external_addrs: Vec<String>,
    pub bootstrap: Vec<String>,
    pub control_host: String,
    pub control_port: u16,
    pub sidecar_path: String,
    pub request_timeout_ms: u64,
    pub get_partial_not_found_settle_ms: u64,
    pub max_frame_bytes: u32,
    pub max_record_bytes: u32,
    pub relay: RelayConfig,
    /// SOCKS5 proxy for outbound libp2p connections (dial).
    /// Example: "socks5://127.0.0.1:1080"
    /// None = direct TCP (default). Inbound listen_on is NOT affected.
    #[serde(default)]
    pub proxy_url: Option<String>,
    /// fetch_parallel 的 chunk 大小（字节），默认 256KB。
    #[serde(default = "default_fetch_chunk_size")]
    pub fetch_chunk_size: u64,
    /// fetch_parallel 的并行度，默认 4。
    #[serde(default = "default_fetch_parallelism")]
    pub fetch_parallelism: usize,
}

fn default_fetch_chunk_size() -> u64 { 262_144 }
fn default_fetch_parallelism() -> usize { 4 }

impl Default for P2PConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            key_file: "p2p_key.bin".into(),
            data_dir: "p2p_data".into(),
            run_duration_s: 15,
            listen_addrs: Vec::new(),
            external_addrs: Vec::new(),
            bootstrap: Vec::new(),
            control_host: "127.0.0.1".into(),
            control_port: 20810,
            sidecar_path: String::new(),
            request_timeout_ms: 10_000,
            get_partial_not_found_settle_ms: 750,
            max_frame_bytes: MAX_IPC_FRAME_BYTES as u32,
            max_record_bytes: MAX_IPC_FRAME_BYTES as u32,
            relay: RelayConfig::default(),
            proxy_url: None,
            fetch_chunk_size: default_fetch_chunk_size(),
            fetch_parallelism: default_fetch_parallelism(),
        }
    }
}

#[derive(Deserialize)]
struct RootConfig {
    p2p: Option<P2PConfig>,
}

#[derive(Clone, Debug)]
pub struct Config {
    pub key_file: PathBuf,
    pub data_dir: PathBuf,
    pub run_duration_s: u64,
    pub listen_addrs: Vec<Multiaddr>,
    pub external_addrs: Vec<Multiaddr>,
    pub bootstrap: Vec<PeerAddress>,
    pub request_timeout_ms: u64,
    pub max_frame_bytes: usize,
    pub max_record_bytes: usize,
    pub relay: RelayConfig,
    pub relay_addresses: Vec<PeerAddress>,
    pub get_partial_not_found_settle_ms: u64,
    pub proxy_url: Option<String>,
    pub fetch_chunk_size: u64,
    pub fetch_parallelism: usize,
}

#[derive(Clone, Debug)]
pub struct PeerAddress {
    pub peer_id: PeerId,
    pub address: Multiaddr,
    pub full_address: Multiaddr,
}

impl Config {
    pub fn load(path: impl AsRef<Path>) -> Result<Self> {
        let path = path.as_ref();
        let bytes = fs::read(path)
            .with_context(|| format!("read configuration {}", path.display()))?;
        let root: RootConfig = serde_json::from_slice(&bytes)
            .with_context(|| format!("parse configuration {}", path.display()))?;
        let raw = root.p2p.context("configuration has no p2p object")?;
        Self::from_p2p(raw, path.parent().unwrap_or_else(|| Path::new(".")))
    }

    pub fn from_p2p(raw: P2PConfig, base: &Path) -> Result<Self> {
        if !raw.enabled {
            bail!("p2p.enabled is false");
        }
        if raw.listen_addrs.is_empty() {
            bail!("p2p.listen_addrs must not be empty");
        }
        if raw.request_timeout_ms == 0 || raw.run_duration_s == 0 {
            bail!("request_timeout_ms and run_duration_s must be positive");
        }
        let max_frame_bytes = raw.max_frame_bytes as usize;
        let max_record_bytes = raw.max_record_bytes as usize;
        if max_frame_bytes == 0 || max_frame_bytes > MAX_IPC_FRAME_BYTES {
            bail!("p2p.max_frame_bytes must be in 1..={}", MAX_IPC_FRAME_BYTES);
        }
        if max_record_bytes == 0 || max_record_bytes > max_frame_bytes {
            bail!("p2p.max_record_bytes must be in 1..=max_frame_bytes");
        }

        let listen_addrs = parse_addresses(&raw.listen_addrs, "listen_addrs")?;
        let external_addrs = parse_addresses(&raw.external_addrs, "external_addrs")?;
        for address in &external_addrs {
            if !is_public_external(address) {
                bail!("external address is loopback, private, or unspecified: {address}");
            }
        }
        let bootstrap = raw
            .bootstrap
            .iter()
            .map(|value| parse_peer_address(value))
            .collect::<Result<Vec<_>>>()?;
        let relay_addresses = raw
            .relay
            .addresses
            .iter()
            .map(|value| parse_peer_address(value))
            .collect::<Result<Vec<_>>>()?;

        Ok(Self {
            key_file: resolve_path(base, &raw.key_file),
            data_dir: resolve_path(base, &raw.data_dir),
            run_duration_s: raw.run_duration_s,
            listen_addrs,
            external_addrs,
            bootstrap,
            request_timeout_ms: raw.request_timeout_ms,
            max_frame_bytes,
            max_record_bytes,
            relay: raw.relay,
            relay_addresses,
            get_partial_not_found_settle_ms: raw.get_partial_not_found_settle_ms,
            proxy_url: raw.proxy_url,
            fetch_chunk_size: raw.fetch_chunk_size,
            fetch_parallelism: raw.fetch_parallelism,
        })
    }
}

fn resolve_path(base: &Path, value: &str) -> PathBuf {
    let path = PathBuf::from(value);
    if path.is_absolute() {
        path
    } else {
        base.join(path)
    }
}

fn parse_addresses(values: &[String], field: &str) -> Result<Vec<Multiaddr>> {
    values
        .iter()
        .map(|value| {
            value
                .parse::<Multiaddr>()
                .with_context(|| format!("invalid p2p.{field} multiaddr: {value}"))
        })
        .collect()
}

pub fn parse_peer_address(value: &str) -> Result<PeerAddress> {
    let mut full_address: Multiaddr = value
        .parse()
        .with_context(|| format!("invalid bootstrap/relay multiaddr: {value}"))?;
    let peer_id = match full_address.pop() {
        Some(Protocol::P2p(peer_id)) => peer_id,
        _ => bail!("peer address must end in /p2p/<PeerId>: {value}"),
    };
    if full_address.iter().any(|p| matches!(p, Protocol::P2pCircuit)) {
        bail!("bootstrap/relay base address must not contain /p2p-circuit: {value}");
    }
    Ok(PeerAddress {
        peer_id,
        address: full_address.clone(),
        full_address,
    })
}

fn is_public_external(address: &Multiaddr) -> bool {
    for component in address.iter() {
        match component {
            Protocol::Ip4(ip) => {
                let ip = IpAddr::V4(ip);
                if ip.is_loopback()
                    || ip.is_unspecified()
                    || matches!(ip, IpAddr::V4(v4) if v4.is_private() || v4.is_link_local())
                {
                    return false;
                }
            }
            Protocol::Ip6(ip) => {
                if ip.is_loopback()
                    || ip.is_unspecified()
                    || ip.is_unique_local()
                    || ip.is_unicast_link_local()
                {
                    return false;
                }
            }
            _ => {}
        }
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_only_p2p_and_requires_peer_ids() {
        let raw = P2PConfig {
            enabled: true,
            listen_addrs: vec!["/ip4/127.0.0.1/tcp/0".into()],
            ..P2PConfig::default()
        };
        let config = Config::from_p2p(raw, Path::new("base")).unwrap();
        assert_eq!(config.key_file, Path::new("base/p2p_key.bin"));
        assert_eq!(config.request_timeout_ms, 10_000);
        assert_eq!(config.get_partial_not_found_settle_ms, 750);

        let error = parse_peer_address("/ip4/127.0.0.1/tcp/1").unwrap_err();
        assert!(error.to_string().contains("/p2p/"));
    }

    #[test]
    fn rejects_private_external_addresses() {
        let raw = P2PConfig {
            enabled: true,
            listen_addrs: vec!["/ip4/0.0.0.0/tcp/0".into()],
            external_addrs: vec!["/ip4/192.168.1.2/tcp/10".into()],
            ..P2PConfig::default()
        };
        assert!(Config::from_p2p(raw, Path::new(".")).is_err());
    }
}
