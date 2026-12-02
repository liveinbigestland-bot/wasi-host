use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{BufWriter, Write};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64;
use libp2p::identity::PeerId;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use thiserror::Error;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Record {
    pub key: String,
    pub value: String,
    pub owner: String,
    pub permission: u8,
    pub version: u64,
    pub timestamp: i64,
}

impl Record {
    pub fn normalized(mut self) -> Self {
        self.permission = normalize_permission(self.permission);
        self
    }

    pub fn visible_to_host(&self) -> bool {
        self.permission != 0
    }

    pub fn visible_to_peer(&self, requester: &PeerId) -> bool {
        self.permission != 0 || self.owner == requester.to_string()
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
    #[error("record exceeds configured size limit")]
    RecordTooLarge,
    #[error("replicated record must have a nonzero version")]
    InvalidVersion,
    #[error("invalid plugin key, Base64 value, or SHA256 digest")]
    InvalidPluginRecord,
    #[error("persistent store I/O failed: {0}")]
    Io(#[from] std::io::Error),
    #[error("persistent store JSON failed: {0}")]
    Json(#[from] serde_json::Error),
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
    records: HashMap<String, Record>,
    data_dir: PathBuf,
    max_record_bytes: usize,
    next_version: u64,
}

impl Store {
    pub fn load(data_dir: impl Into<PathBuf>, max_record_bytes: usize) -> Result<Self, StoreError> {
        let data_dir = data_dir.into();
        let mut store = Self {
            records: HashMap::new(),
            data_dir,
            max_record_bytes,
            next_version: 1,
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
        for record in snapshot.entries {
            let record = record.normalized();
            store.validate(&record)?;
            if record.version == 0 {
                return Err(StoreError::InvalidVersion);
            }
            store.next_version = store.next_version.max(record.version.saturating_add(1));
            match store.records.get(&record.key) {
                Some(existing) if is_newer(existing, &record) => {}
                _ => {
                    store.records.insert(record.key.clone(), record);
                }
            }
        }
        Ok(store)
    }

    pub fn in_memory(max_record_bytes: usize) -> Self {
        Self {
            records: HashMap::new(),
            data_dir: PathBuf::new(),
            max_record_bytes,
            next_version: 1,
        }
    }

    pub fn put_local(
        &mut self,
        key: String,
        value: String,
        owner: String,
        permission: u8,
    ) -> Result<Record, StoreError> {
        let record = Record {
            key,
            value,
            owner,
            permission: normalize_permission(permission),
            version: self.next_version,
            timestamp: now_millis(),
        };
        self.validate(&record)?;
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
        let record = record.normalized();
        if record.version == 0 {
            return Err(StoreError::InvalidVersion);
        }
        self.validate(&record)?;
        if let Some(existing) = self.records.get(&record.key) {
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

    pub fn get(&self, key: &str) -> Option<&Record> {
        self.records.get(key)
    }

    pub fn count(&self) -> usize {
        self.records.len()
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
        let temp = self.data_dir.join(format!(
            "dht_store.json.{}.tmp",
            std::process::id()
        ));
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

    fn validate(&self, record: &Record) -> Result<(), StoreError> {
        if record.key.is_empty() {
            return Err(StoreError::EmptyKey);
        }
        if record.owner.is_empty() || serde_json::to_vec(record)?.len() > self.max_record_bytes {
            return Err(StoreError::RecordTooLarge);
        }
        validate_plugin_record(record)?;
        Ok(())
    }

    fn snapshot_path(&self) -> PathBuf {
        self.data_dir.join("dht_store.json")
    }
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

    fn replica(key: &str, value: &str, version: u64, timestamp: i64) -> Record {
        Record {
            key: key.into(),
            value: value.into(),
            owner: "owner".into(),
            permission: 2,
            version,
            timestamp,
        }
    }

    #[test]
    fn permissions_match_host_and_remote_read_rules() {
        let requester = PeerId::random();
        let mut record = replica("k", "v", 1, 1);
        record.permission = 0;
        assert!(!record.visible_to_host());
        assert!(!record.visible_to_peer(&requester));
        record.owner = requester.to_string();
        assert!(record.visible_to_peer(&requester));

        record.permission = 1;
        assert!(record.visible_to_host());
        assert!(record.visible_to_peer(&PeerId::random()));
        record.permission = 2;
        assert!(record.visible_to_host());
        assert_eq!(normalize_permission(99), 0);
    }

    #[test]
    fn replication_is_versioned_and_idempotent() {
        let mut store = Store::in_memory(1024 * 1024);
        let v1 = replica("k", "v1", 4, 100);
        assert_eq!(store.apply_replica(v1.clone()).unwrap(), ApplyOutcome::Inserted);
        assert_eq!(store.apply_replica(v1).unwrap(), ApplyOutcome::Duplicate);
        assert_eq!(
            store.apply_replica(replica("k", "old", 3, 999)).unwrap(),
            ApplyOutcome::Stale
        );
        assert_eq!(
            store.apply_replica(replica("k", "v2", 5, 50)).unwrap(),
            ApplyOutcome::Updated
        );
        assert_eq!(store.get("k").unwrap().value, "v2");
        let local = store
            .put_local("k".into(), "v3".into(), "owner".into(), 9)
            .unwrap();
        assert_eq!(local.version, 6);
        assert_eq!(local.permission, 0);
    }

    #[test]
    fn persists_and_restores_records_and_version() {
        let directory = tempfile::tempdir().unwrap();
        {
            let mut store = Store::load(directory.path(), 1024 * 1024).unwrap();
            store
                .put_local("a".into(), "one".into(), "owner".into(), 2)
                .unwrap();
            store.apply_replica(replica("b", "two", 8, 123)).unwrap();
        }
        {
            let mut store = Store::load(directory.path(), 1024 * 1024).unwrap();
            assert_eq!(store.count(), 2);
            assert_eq!(store.get("a").unwrap().value, "one");
            assert_eq!(store.get("b").unwrap().version, 8);
            assert_eq!(
                store
                    .put_local("c".into(), "three".into(), "owner".into(), 1)
                    .unwrap()
                    .version,
                9
            );
        }
        assert!(!directory.path().join(format!("dht_store.json.{}.tmp", std::process::id())).exists());
    }

    #[test]
    fn validates_plugin_base64_and_hash() {
        let encoded = BASE64.encode(b"hello");
        let hash = hex::encode(Sha256::digest(b"hello"));
        let valid = replica(&format!("wasm/v1/{hash}"), &encoded, 1, 1);
        assert!(validate_plugin_record(&valid).is_ok());

        let mut wrong_hash = valid.clone();
        wrong_hash.key = format!("wasm/v1/{}", "0".repeat(64));
        assert!(validate_plugin_record(&wrong_hash).is_err());
        let mut wrong_base64 = valid;
        wrong_base64.value = "not base64!".into();
        assert!(validate_plugin_record(&wrong_base64).is_err());
    }
}
