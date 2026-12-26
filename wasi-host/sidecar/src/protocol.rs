//! 自定义 DHT RPC 协议 — request-response over JSON。
//!
//! 包含两个独立的 request_response behaviour：
//! - DHT（`/wasi-host/dht/1.0.0`）：键值存储的 Get/Put
//! - Content（`/wasi-host/content/1.0`）：bin 分块拉取（替代过渡方案的 DHT Fetch）

use libp2p::request_response::json;
use libp2p::request_response::ProtocolSupport;
use libp2p::StreamProtocol;
use serde::{Deserialize, Serialize};

pub const PROTOCOL_NAME: &str = "/wasi-host/dht/1.0.0";
pub const CONTENT_PROTOCOL_NAME: &str = "/wasi-host/content/1.0";

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "method", content = "params")]
pub enum DhtRequest {
    /// 远程节点通过 Kademlia closest peers 发来的 Get 请求。
    ///
    /// `key` 是原始 key 字符串（Store 查找用），
    /// `key_hash` 是 SHA256(key) 作为 Kademlia 路由 key（冗余校验用）。
    Get {
        key: String,
        key_hash: [u8; 32],
    },
    Put {
        record: crate::store::Record,
        replicated: bool,
    },
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "status", content = "body")]
pub enum DhtResponse {
    Found { record: crate::store::Record },
    NotFound,
    Accepted { outcome: String, new_version: Option<u64> },
    Forbidden,
    Internal { message: String },
}

// ═══════════════════════════════════════════════════════════════
// Content protocol（独立于 DHT，专门用于 bin 分块拉取）
// ═══════════════════════════════════════════════════════════════

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "method", content = "params")]
pub enum ContentRequest {
    /// 拉取指定 hash 的 bin 分块。
    FetchChunk {
        hash: String,
        offset: u64,
        len: u64,
    },
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "status", content = "body")]
pub enum ContentResponse {
    /// 返回 base64 编码的 chunk 数据 + total size。
    Chunk { data: String, offset: u64, total: u64 },
    NotFound,
    Internal { message: String },
}

/// 构造 DHT JSON request-response behaviour。
pub fn request_response() -> json::Behaviour<DhtRequest, DhtResponse> {
    let protocol = StreamProtocol::try_from_owned(PROTOCOL_NAME.to_string())
        .expect("valid protocol name");
    json::Behaviour::new(
        [(protocol, ProtocolSupport::Full)],
        Default::default(),
    )
}

/// 构造 Content JSON request-response behaviour（独立通道）。
pub fn content_request_response() -> json::Behaviour<ContentRequest, ContentResponse> {
    let protocol = StreamProtocol::try_from_owned(CONTENT_PROTOCOL_NAME.to_string())
        .expect("valid content protocol name");
    json::Behaviour::new(
        [(protocol, ProtocolSupport::Full)],
        Default::default(),
    )
}

pub fn key_hash(key: &str) -> [u8; 32] {
    use sha2::{Digest, Sha256};
    let digest = Sha256::digest(key.as_bytes());
    let mut out = [0_u8; 32];
    out.copy_from_slice(&digest);
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn key_hash_is_stable() {
        let a = key_hash("hello");
        let b = key_hash("hello");
        assert_eq!(a, b);
        assert_ne!(a, key_hash("world"));
    }
    #[test]
    fn dht_request_json_roundtrip() {
        let hash = key_hash("hello");
        let req = DhtRequest::Get { key: "hello".into(), key_hash: hash };
        let bytes = serde_json::to_vec(&req).unwrap();
        let back: DhtRequest = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(req, back);
    }

    #[test]
    fn put_record_json_supports_legacy_and_preserves_signature_fields() {
        let legacy_json = serde_json::json!({
            "method": "Put",
            "params": {
                "record": {
                    "key": "old", "value": "v", "owner": "lan-test",
                    "permission": 2, "version": 1, "timestamp": 1
                },
                "replicated": true
            }
        });
        let request: DhtRequest = serde_json::from_value(legacy_json).unwrap();
        let DhtRequest::Put { record, .. } = request else {
            panic!("expected Put");
        };
        assert!(record.is_legacy());

        let identity = crate::identity::Identity::from_seed(&[7; 32]).unwrap();
        let mut signed = record;
        signed.key = "new".into();
        signed.sign(&identity).unwrap();
        let request = DhtRequest::Put { record: signed.clone(), replicated: true };
        let bytes = serde_json::to_vec(&request).unwrap();
        let back: DhtRequest = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(request, back);
        assert!(!back_record_signature(&back).is_empty());
    }

    fn back_record_signature(request: &DhtRequest) -> &str {
        match request {
            DhtRequest::Put { record, .. } => &record.signature,
            DhtRequest::Get { .. } => panic!("expected Put"),
        }
    }
}
