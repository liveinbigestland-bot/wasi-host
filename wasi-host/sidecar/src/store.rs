use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{BufWriter, Write};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64;
use libp2p::PeerId;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use thiserror::Error;

use crate::identity::{Identity, management_id_from_public_bytes};

const SIGNATURE_DOMAIN: &str = "wasi-host-dht-record-v1";

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Record {
    pub key: String,
    pub value: String,
    pub owner: String,
    pub permission: u8,
    pub version: u64,
    pub timestamp: i64,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub public_key: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub signature: String,
}

impl Record {
    pub fn normalized(mut self) -> Self {
        self.permission = normalize_permission(self.permission);
        self
    }

    /// Legacy snapshots have neither field. Partially populated authentication
    /// material is malformed and must never be treated as an unsigned record.
    pub fn is_legacy(&self) -> bool {
        self.public_key.is_empty() && self.signature.is_empty()
    }

    pub fn has_partial_auth(&self) -> bool {
        self.public_key.is_empty() ^ self.signature.is_empty()
    }

    pub fn visible_to_host(&self) -> bool {
        self.permission != 0
    }

    pub fn visible_to_peer(&self, requester: &PeerId) -> bool {
        self.permission != 0
            || self
                .owner_peer_id()
                .is_some_and(|owner| owner == *requester)
    }

    pub fn owner_peer_id(&self) -> Option<PeerId> {
        let bytes = decode_hex_array::<32>(&self.public_key).ok()?;
        let ed25519_key = libp2p::identity::ed25519::PublicKey::try_from_bytes(&bytes).ok()?;
        Some(libp2p::identity::PublicKey::from(ed25519_key).to_peer_id())
    }

    pub fn sign(&mut self, identity: &Identity) -> Result<(), StoreError> {
        self.owner = identity.management_id.clone();
        self.public_key = identity.public_key_hex.clone();
        self.signature.clear();
        let message = self.signing_bytes()?;
        let signature = identity
            .keypair
            .sign(&message)
            .map_err(|_| StoreError::SigningFailed)?;
        self.signature = hex::encode(signature);
        Ok(())
    }

    fn signing_bytes(&self) -> Result<Vec<u8>, StoreError> {
        Ok(serde_json::to_vec(&(
            SIGNATURE_DOMAIN,
            &self.key,
            &self.value,
            &self.owner,
            self.permission,
            self.version,
            self.timestamp,
            &self.public_key,
        ))?)
    }

    pub(crate) fn authenticate(&self) -> Result<(), StoreError> {
        if self.has_partial_auth() || self.public_key.is_empty() || self.signature.is_empty() {
            return Err(StoreError::InvalidSignature);
        }
        if !matches!(self.permission, 0..=2) {
            return Err(StoreError::InvalidPermission);
        }
        let public_bytes =
            decode_hex_array::<32>(&self.public_key).map_err(|_| StoreError::InvalidPublicKey)?;
        let ed25519_key = libp2p::identity::ed25519::PublicKey::try_from_bytes(&public_bytes)
            .map_err(|_| StoreError::InvalidPublicKey)?;
        let public_key = libp2p::identity::PublicKey::from(ed25519_key);
        let signature = hex::decode(&self.signature).map_err(|_| StoreError::InvalidSignature)?;
        let message = self.signing_bytes()?;
        if !public_key.verify(&message, &signature) {
            return Err(StoreError::InvalidSignature);
        }
        let expected_owner = management_id_from_public_bytes(&public_bytes);
        if self.owner != expected_owner {
            return Err(StoreError::OwnerMismatch);
        }
        Ok(())
    }
}

pub fn normalize_permission(permission: u8) -> u8 {
    match permission {
        1 | 2 => permission,
        _ => 0,
    }
}

#[derive(Debug, Error)]
pub enum StoreError {
    #[error("key must not be empty")]
    EmptyKey,
    #[error("owner must not be empty")]
    EmptyOwner,
    #[error("record exceeds configured size limit")]
    RecordTooLarge,
    #[error("replicated record must have a nonzero version")]
    InvalidVersion,
    #[error("invalid plugin key, Base64 value, or SHA256 digest")]
    InvalidPluginRecord,
    #[error("invalid record permission")]
    InvalidPermission,
    #[error("invalid record public key")]
    InvalidPublicKey,
    #[error("record signature is missing or invalid")]
    InvalidSignature,
    #[error("record signing failed")]
    SigningFailed,
    #[error("record owner does not match its public key")]
    OwnerMismatch,
    #[error("found record key does not match the requested key")]
    KeyMismatch,
    #[error("an existing key cannot change owner")]
    OwnerConflict,
    #[error("unsigned legacy records are immutable and not readable")]
    LegacyRecord,
    #[error("a signed record cannot replace an unsigned legacy record")]
    LegacyConflict,
    #[error("persistent store I/O failed: {0}")]
    Io(#[from] std::io::Error),
    #[error("persistent store JSON failed: {0}")]
    Json(#[from] serde_json::Error),
    #[error("store quota exceeded: {0}")]
    QuotaExceeded(String),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ApplyOutcome {
    Inserted,
    Updated,
    Duplicate,
    Stale,
}

#[derive(Serialize, Deserialize)]
struct Snapshot {
    entries: Vec<Record>,
}

pub struct Store {
    // Legacy records remain here for lossless snapshot persistence, but get()
    // hides them and no new signed record may replace their key.
    records: HashMap<String, Record>,
    data_dir: PathBuf,
    max_record_bytes: usize,
    next_version: u64,
    /// 过渡方案：本地注册的 bin 文件路径（hash → path）。
    /// 供 Fetch 请求分块读取，不走 DHT record 大小限制。
    provided_bins: HashMap<String, String>,
}

impl Store {
    /// 最大记录条数（签名不可变记录，拒绝自动驱逐）
    pub const MAX_RECORDS: usize = 1024;
    /// 所有记录 key+value+owner+public_key 总字节数上限
    pub const MAX_TOTAL_BYTES: usize = 64 * 1024 * 1024; // 64 MiB
    pub fn load(data_dir: impl Into<PathBuf>, max_record_bytes: usize) -> Result<Self, StoreError> {
        let data_dir = data_dir.into();
        let mut store = Self {
            records: HashMap::new(),
            data_dir,
            max_record_bytes,
            next_version: 1,
            provided_bins: HashMap::new(),
        };
        let path = store.snapshot_path();
        let bytes = match fs::read(&path) {
            Ok(bytes) => bytes,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(store),
            Err(error) => return Err(error.into()),
        };
        if bytes.is_empty() {
            return Ok(store);
        }
        let snapshot: Snapshot = serde_json::from_slice(&bytes)?;
        for mut record in snapshot.entries {
            let legacy = record.is_legacy();
            if legacy {
                record = record.normalized();
            }
            store.validate_basic(&record)?;
            if record.version == 0 {
                return Err(StoreError::InvalidVersion);
            }
            if !legacy {
                record.authenticate()?;
            }
            store.next_version = store.next_version.max(record.version.saturating_add(1));
            if let Some(existing) = store.records.get(&record.key) {
                if existing.is_legacy() || legacy {
                    if !(existing.is_legacy() && legacy) {
                        return Err(StoreError::LegacyConflict);
                    }
                } else if existing.owner != record.owner {
                    return Err(StoreError::OwnerConflict);
                }
                if existing.is_legacy() && legacy {
                    if is_newer(existing, &record) {
                        continue;
                    }
                } else if !legacy && is_newer(existing, &record) {
                    continue;
                }
            }
            if legacy {
                tracing::warn!(
                    key = %record.key,
                    "loaded unsigned legacy DHT record; it is retained but hidden and immutable"
                );
            }
            store.records.insert(record.key.clone(), record);
        }
        Ok(store)
    }

    pub fn in_memory(max_record_bytes: usize) -> Self {
        Self {
            records: HashMap::new(),
            data_dir: PathBuf::new(),
            max_record_bytes,
            next_version: 1,
            provided_bins: HashMap::new(),
        }
    }

    /// 注册本地能提供的 bin 文件（hash → path）。
    pub fn provide_bin(&mut self, hash: String, path: String) {
        self.provided_bins.insert(hash, path);
    }

    /// 读取已注册 bin 的分块。返回 (data, total_size)。
    pub fn read_bin_chunk(&self, hash: &str, offset: u64, len: u64) -> Option<(Vec<u8>, u64)> {
        let path = self.provided_bins.get(hash)?;
        let mut file = std::fs::File::open(path).ok()?;
        let total = file.metadata().ok()?.len();
        use std::io::{Seek, SeekFrom, Read};
        file.seek(SeekFrom::Start(offset)).ok()?;
        let end = std::cmp::min(offset + len, total);
        let read_len = (end - offset) as usize;
        let mut buf = vec![0u8; read_len];
        file.read_exact(&mut buf).ok()?;
        Some((buf, total))
    }

    pub fn put_local(
        &mut self,
        identity: &Identity,
        key: String,
        value: String,
        permission: u8,
    ) -> Result<Record, StoreError> {
        // 配额检查（仅对新增记录；同 key 更新不额外占配额）
        let is_new = !self.records.contains_key(&key);
        if is_new {
            if self.records.len() >= Self::MAX_RECORDS {
                return Err(StoreError::QuotaExceeded(format!(
                    "store at {} records (limit {})", self.records.len(), Self::MAX_RECORDS
                )));
            }
        }
        let new_bytes = key.len() + value.len() + identity.management_id.len() + identity.public_key_hex.len();
        let current_total: usize = self.records.values()
            .map(|r| r.key.len() + r.value.len() + r.owner.len() + r.public_key.len())
            .sum();
        let existing_bytes = self.records.get(&key)
            .map(|r| r.key.len() + r.value.len() + r.owner.len() + r.public_key.len())
            .unwrap_or(0);
        if current_total - existing_bytes + new_bytes > Self::MAX_TOTAL_BYTES {
            return Err(StoreError::QuotaExceeded(format!(
                "store at {} bytes (limit {})",
                current_total - existing_bytes + new_bytes,
                Self::MAX_TOTAL_BYTES
            )));
        }
        if let Some(existing) = self.records.get(&key) {
            if existing.is_legacy() {
                return Err(StoreError::LegacyConflict);
            }
            if existing.owner != identity.management_id {
                return Err(StoreError::OwnerConflict);
            }
        }
        let mut record = Record {
            key,
            value,
            owner: identity.management_id.clone(),
            permission: normalize_permission(permission),
            version: self.next_version,
            timestamp: now_millis(),
            public_key: identity.public_key_hex.clone(),
            signature: String::new(),
        };
        record.sign(identity)?;
        self.validate_basic(&record)?;
        record.authenticate()?;
        let old_next = self.next_version;
        let previous = self.records.insert(record.key.clone(), record.clone());
        self.next_version = self.next_version.saturating_add(1);
        if let Err(error) = self.flush() {
            self.next_version = old_next;
            match previous {
                Some(previous) => {
                    self.records.insert(record.key.clone(), previous);
                }
                None => {
                    self.records.remove(&record.key);
                }
            }
            return Err(error);
        }
        Ok(record)
    }

    pub fn apply_replica(&mut self, record: Record) -> Result<ApplyOutcome, StoreError> {
        if record.is_legacy() {
            return Err(StoreError::LegacyRecord);
        }
        if record.version == 0 {
            return Err(StoreError::InvalidVersion);
        }
        self.validate_basic(&record)?;
        record.authenticate()?;
        if let Some(existing) = self.records.get(&record.key) {
            if existing.is_legacy() {
                return Err(StoreError::LegacyConflict);
            }
            if existing.owner != record.owner {
                return Err(StoreError::OwnerConflict);
            }
            if existing == &record {
                self.next_version = self.next_version.max(record.version.saturating_add(1));
                return Ok(ApplyOutcome::Duplicate);
            }
            if is_newer(existing, &record) {
                self.next_version = self.next_version.max(record.version.saturating_add(1));
                return Ok(ApplyOutcome::Stale);
            }
        }

        let old_next = self.next_version;
        let had_previous = self.records.contains_key(&record.key);
        // 配额检查
        if !had_previous && self.records.len() >= Self::MAX_RECORDS {
            return Err(StoreError::QuotaExceeded(format!(
                "store at {} records (limit {})", self.records.len(), Self::MAX_RECORDS
            )));
        }
        let new_bytes = record.key.len() + record.value.len() + record.owner.len() + record.public_key.len();
        let current_total: usize = self.records.values()
            .map(|r| r.key.len() + r.value.len() + r.owner.len() + r.public_key.len())
            .sum();
        let existing_bytes = self.records.get(&record.key)
            .map(|r| r.key.len() + r.value.len() + r.owner.len() + r.public_key.len())
            .unwrap_or(0);
        if current_total - existing_bytes + new_bytes > Self::MAX_TOTAL_BYTES {
            return Err(StoreError::QuotaExceeded(format!(
                "store at {} bytes (limit {})",
                current_total - existing_bytes + new_bytes,
                Self::MAX_TOTAL_BYTES
            )));
        }
        let previous = self.records.insert(record.key.clone(), record.clone());
        self.next_version = self.next_version.max(record.version.saturating_add(1));
        if let Err(error) = self.flush() {
            self.next_version = old_next;
            match previous {
                Some(previous) => {
                    self.records.insert(record.key.clone(), previous);
                }
                None => {
                    self.records.remove(&record.key);
                }
            }
            return Err(error);
        }
        Ok(if had_previous {
            ApplyOutcome::Updated
        } else {
            ApplyOutcome::Inserted
        })
    }

    pub fn validate_found(&self, record: &Record, expected_key: &str) -> Result<(), StoreError> {
        if record.key != expected_key {
            return Err(StoreError::KeyMismatch);
        }
        self.validate_basic(record)?;
        record.authenticate()
    }

    /// Returns only authenticated, non-legacy records.
    pub fn get(&self, key: &str) -> Option<&Record> {
        self.records.get(key).filter(|record| !record.is_legacy())
    }

    pub fn count(&self) -> usize {
        self.records.len()
    }

    pub fn max_record_bytes(&self) -> usize {
        self.max_record_bytes
    }

    pub fn total_bytes(&self) -> u64 {
        self.records.values()
            .map(|r| r.key.len() + r.value.len() + r.owner.len() + r.public_key.len() + r.signature.len())
            .sum::<usize>() as u64
    }

    pub fn entries(&self) -> Vec<Record> {
        self.records.values().cloned().collect()
    }

    pub fn flush(&self) -> Result<(), StoreError> {
        if self.data_dir.as_os_str().is_empty() {
            return Ok(());
        }
        fs::create_dir_all(&self.data_dir)?;
        let path = self.snapshot_path();
        let temp = self
            .data_dir
            .join(format!("dht_store.json.{}.tmp", std::process::id()));
        let mut entries: Vec<_> = self.records.values().cloned().collect();
        entries.sort_by(|a, b| a.key.cmp(&b.key));
        let bytes = serde_json::to_vec(&Snapshot { entries })?;

        let result = (|| -> Result<(), StoreError> {
            let file = File::create(&temp)?;
            let mut writer = BufWriter::new(file);
            writer.write_all(&bytes)?;
            writer.flush()?;
            writer.get_ref().sync_all()?;
            drop(writer);
            fs::rename(&temp, &path)?;
            sync_parent(&self.data_dir);
            Ok(())
        })();
        if result.is_err() {
            let _ = fs::remove_file(&temp);
        }
        result
    }

    fn validate_basic(&self, record: &Record) -> Result<(), StoreError> {
        if record.key.is_empty() {
            return Err(StoreError::EmptyKey);
        }
        if record.owner.is_empty() {
            return Err(StoreError::EmptyOwner);
        }
        if serde_json::to_vec(record)?.len() > self.max_record_bytes {
            return Err(StoreError::RecordTooLarge);
        }
        validate_plugin_record(record)?;
        Ok(())
    }

    fn snapshot_path(&self) -> PathBuf {
        self.data_dir.join("dht_store.json")
    }
}

fn decode_hex_array<const N: usize>(value: &str) -> Result<[u8; N], ()> {
    let bytes = hex::decode(value).map_err(|_| ())?;
    bytes.try_into().map_err(|_| ())
}

fn is_newer(existing: &Record, candidate: &Record) -> bool {
    (existing.version, existing.timestamp) >= (candidate.version, candidate.timestamp)
}

fn now_millis() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_millis().min(i64::MAX as u128) as i64)
        .unwrap_or(0)
}

#[cfg(unix)]
fn sync_parent(path: &Path) {
    if let Ok(directory) = File::open(path) {
        let _ = directory.sync_all();
    }
}

#[cfg(not(unix))]
fn sync_parent(_: &Path) {}

pub fn validate_plugin_record(record: &Record) -> Result<(), StoreError> {
    let Some(hash) = record.key.strip_prefix("wasm/v1/") else {
        return Ok(());
    };
    if hash.len() != 64
        || !hash.bytes().all(|b| b.is_ascii_hexdigit())
        || hash.bytes().any(|b| b.is_ascii_uppercase())
    {
        return Err(StoreError::InvalidPluginRecord);
    }
    let bytes = BASE64
        .decode(record.value.trim())
        .map_err(|_| StoreError::InvalidPluginRecord)?;
    if bytes.is_empty() || hex::encode(Sha256::digest(&bytes)) != hash {
        return Err(StoreError::InvalidPluginRecord);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn identity(seed: u8) -> Identity {
        Identity::from_seed(&[seed; 32]).unwrap()
    }

    fn signed_record(
        identity: &Identity,
        key: &str,
        value: &str,
        version: u64,
        timestamp: i64,
        permission: u8,
    ) -> Record {
        let mut record = Record {
            key: key.into(),
            value: value.into(),
            owner: String::new(),
            permission,
            version,
            timestamp,
            public_key: String::new(),
            signature: String::new(),
        };
        record.sign(identity).unwrap();
        record
    }

    fn legacy(key: &str, value: &str, version: u64) -> Record {
        Record {
            key: key.into(),
            value: value.into(),
            owner: "lan-test".into(),
            permission: 2,
            version,
            timestamp: 1,
            public_key: String::new(),
            signature: String::new(),
        }
    }

    #[test]
    fn signed_record_binds_owner_and_peer_identity() {
        let identity = identity(7);
        let record = signed_record(&identity, "k", "v", 1, 100, 2);
        record.authenticate().unwrap();
        assert_eq!(record.owner, identity.management_id);
        assert_eq!(record.public_key, identity.public_key_hex);
        assert_eq!(
            record.owner_peer_id(),
            Some(identity.keypair.public().to_peer_id())
        );
    }

    #[test]
    fn rejects_every_signed_field_tamper() {
        let identity = identity(7);
        let original = signed_record(&identity, "k", "v", 1, 100, 2);
        let mut changes: Vec<Box<dyn FnOnce(&mut Record)>> = vec![
            Box::new(|r| r.key = "other".into()),
            Box::new(|r| r.value = "other".into()),
            Box::new(|r| r.owner = "other".into()),
            Box::new(|r| r.permission = 0),
            Box::new(|r| r.version = 99),
            Box::new(|r| r.timestamp = 101),
            Box::new(|r| r.public_key = "00".repeat(32)),
            Box::new(|r| r.signature = "00".repeat(64)),
        ];
        for change in changes.drain(..) {
            let mut tampered = original.clone();
            change(&mut tampered);
            assert!(
                tampered.authenticate().is_err(),
                "tamper was accepted: {tampered:?}"
            );
        }
    }

    #[test]
    fn permissions_match_host_and_owner_peer_read_rules() {
        let identity = identity(7);
        let requester = identity.keypair.public().to_peer_id();
        let other = PeerId::random();
        let mut record = signed_record(&identity, "k", "v", 1, 1, 0);
        assert!(!record.visible_to_host());
        assert!(record.visible_to_peer(&requester));
        assert!(!record.visible_to_peer(&other));

        record.permission = 1;
        assert!(record.visible_to_host());
        assert!(record.visible_to_peer(&other));
        record.permission = 2;
        assert!(record.visible_to_host());
        assert_eq!(normalize_permission(99), 0);
    }

    #[test]
    fn replication_requires_signature_and_stable_owner() {
        let alice = identity(7);
        let bob = identity(8);
        let mut store = Store::in_memory(1024 * 1024);
        let v1 = signed_record(&alice, "k", "v1", 4, 100, 2);
        assert_eq!(
            store.apply_replica(v1.clone()).unwrap(),
            ApplyOutcome::Inserted
        );
        assert_eq!(store.apply_replica(v1).unwrap(), ApplyOutcome::Duplicate);
        assert_eq!(
            store
                .apply_replica(signed_record(&alice, "k", "old", 3, 999, 2))
                .unwrap(),
            ApplyOutcome::Stale
        );
        assert_eq!(
            store
                .apply_replica(signed_record(&alice, "k", "v2", 5, 50, 2))
                .unwrap(),
            ApplyOutcome::Updated
        );
        assert_eq!(store.get("k").unwrap().value, "v2");

        let mut forged = signed_record(&bob, "k", "bob", 100, 9999, 2);
        assert!(matches!(
            store.apply_replica(forged.clone()),
            Err(StoreError::OwnerConflict)
        ));
        forged.signature = hex::encode([0_u8; 64]);
        assert!(store.apply_replica(forged).is_err());

        let unsigned = legacy("k", "unsigned-high-version", 1000);
        assert!(matches!(
            store.apply_replica(unsigned),
            Err(StoreError::LegacyRecord)
        ));
        assert_eq!(store.get("k").unwrap().value, "v2");
    }

    #[test]
    fn local_put_uses_identity_and_preserves_version_rules() {
        let alice = identity(7);
        let bob = identity(8);
        let mut store = Store::in_memory(1024 * 1024);
        let first = store.put_local(&alice, "k".into(), "v1".into(), 2).unwrap();
        assert_eq!(first.owner, alice.management_id);
        assert!(!first.signature.is_empty());
        let second = store.put_local(&alice, "k".into(), "v2".into(), 9).unwrap();
        assert!(second.version > first.version);
        assert_eq!(second.permission, 0);
        assert!(matches!(
            store.put_local(&bob, "k".into(), "bob".into(), 2),
            Err(StoreError::OwnerConflict)
        ));
    }

    #[test]
    fn legacy_snapshot_loads_hidden_and_immutable() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("dht_store.json");
        let snapshot = serde_json::json!({
            "entries": [legacy("old", "value", 3)]
        });
        std::fs::write(&path, serde_json::to_vec(&snapshot).unwrap()).unwrap();

        let alice = identity(7);
        let mut store = Store::load(directory.path(), 1024 * 1024).unwrap();
        assert_eq!(store.count(), 1);
        assert!(store.get("old").is_none());
        assert!(matches!(
            store.put_local(&alice, "old".into(), "new".into(), 2),
            Err(StoreError::LegacyConflict)
        ));
        assert!(matches!(
            store.apply_replica(signed_record(&alice, "old", "replica", 99, 1, 2)),
            Err(StoreError::LegacyConflict)
        ));
        store.flush().unwrap();
        let bytes = std::fs::read(path).unwrap();
        let persisted: Snapshot = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(persisted.entries.len(), 1);
        assert!(persisted.entries[0].is_legacy());
    }

    #[test]
    fn partial_or_invalid_signed_snapshot_fails_closed() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("dht_store.json");
        let mut broken = signed_record(&identity(7), "k", "v", 1, 1, 2);
        broken.signature.clear();
        std::fs::write(
            &path,
            serde_json::to_vec(&Snapshot {
                entries: vec![broken],
            })
            .unwrap(),
        )
        .unwrap();
        assert!(Store::load(directory.path(), 1024 * 1024).is_err());
    }

    #[test]
    fn persists_and_restores_signed_records_and_version() {
        let directory = tempfile::tempdir().unwrap();
        let alice = identity(7);
        {
            let mut store = Store::load(directory.path(), 1024 * 1024).unwrap();
            store
                .put_local(&alice, "a".into(), "one".into(), 2)
                .unwrap();
            store
                .apply_replica(signed_record(&alice, "b", "two", 8, 123, 2))
                .unwrap();
        }
        {
            let mut store = Store::load(directory.path(), 1024 * 1024).unwrap();
            assert_eq!(store.count(), 2);
            assert_eq!(store.get("a").unwrap().value, "one");
            assert_eq!(store.get("b").unwrap().version, 8);
            assert_eq!(
                store
                    .put_local(&alice, "c".into(), "three".into(), 1)
                    .unwrap()
                    .version,
                9
            );
        }
        assert!(
            !directory
                .path()
                .join(format!("dht_store.json.{}.tmp", std::process::id()))
                .exists()
        );
    }

    #[test]
    fn validates_plugin_base64_and_hash() {
        let encoded = BASE64.encode(b"hello");
        let hash = hex::encode(Sha256::digest(b"hello"));
        let valid = signed_record(&identity(7), &format!("wasm/v1/{hash}"), &encoded, 1, 1, 2);
        assert!(validate_plugin_record(&valid).is_ok());

        let mut wrong_hash = valid.clone();
        wrong_hash.key = format!("wasm/v1/{}", "0".repeat(64));
        assert!(validate_plugin_record(&wrong_hash).is_err());
        let mut wrong_base64 = valid;
        wrong_base64.value = "not base64!".into();
        assert!(validate_plugin_record(&wrong_base64).is_err());
    }
}
