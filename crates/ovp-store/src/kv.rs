//! Plugin-isolated KV store supporting JSON + binary `WireValue`, optional TTL,
//! per-plugin quota enforcement, and atomic disk persistence.

use crate::{atomic_write_relaxed, now_sec};
use ovp_model::{ErrorCode, OvpError, Result, WireValue};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

pub const DEFAULT_KV_QUOTA_BYTES: usize = 4 * 1024 * 1024;
pub const MAX_KV_KEYS: usize = 2000;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct KvRecord {
    value: WireValue,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    expires_at: Option<u64>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct PersistedKv {
    entries: BTreeMap<String, KvRecord>,
}

pub struct PluginKvStore {
    inner: Mutex<PersistedKv>,
    path: PathBuf,
    quota_bytes: usize,
}

impl PluginKvStore {
    pub fn open(path: &Path) -> Self {
        Self::open_with_quota(path, DEFAULT_KV_QUOTA_BYTES)
    }

    pub fn open_with_quota(path: &Path, quota_bytes: usize) -> Self {
        let loaded = std::fs::read(path)
            .ok()
            .and_then(|bytes| serde_json::from_slice::<PersistedKv>(&bytes).ok())
            .unwrap_or_default();
        Self {
            inner: Mutex::new(loaded),
            path: path.to_path_buf(),
            quota_bytes,
        }
    }

    pub fn get(&self, key: &str) -> Result<Option<WireValue>> {
        validate_key(key)?;
        let now = now_sec();
        let mut guard = self.inner.lock().unwrap();
        if let Some(rec) = guard.entries.get(key) {
            if rec.expires_at.is_some_and(|exp| exp <= now) {
                guard.entries.remove(key);
                let _ = self.persist(&guard);
                return Ok(None);
            }
            return Ok(Some(rec.value.clone()));
        }
        Ok(None)
    }

    pub fn set(&self, key: &str, value: WireValue, ttl_sec: Option<u64>) -> Result<()> {
        validate_key(key)?;
        value.validate(ovp_model::MAX_WIRE_BYTES)?;
        let now = now_sec();
        let mut guard = self.inner.lock().unwrap();
        guard
            .entries
            .retain(|_, rec| rec.expires_at.is_none_or(|exp| exp > now));

        if !guard.entries.contains_key(key) && guard.entries.len() >= MAX_KV_KEYS {
            return Err(OvpError::new(
                ErrorCode::StorageFull,
                format!("KV store key limit ({MAX_KV_KEYS}) reached"),
            ));
        }

        let expires_at = ttl_sec.map(|ttl| now.saturating_add(ttl));
        let prev = guard
            .entries
            .insert(key.to_string(), KvRecord { value, expires_at });

        let serialized = match serde_json::to_vec(&*guard) {
            Ok(b) => b,
            Err(e) => {
                match prev {
                    Some(old) => {
                        guard.entries.insert(key.to_string(), old);
                    }
                    None => {
                        guard.entries.remove(key);
                    }
                }
                return Err(OvpError::internal(e.to_string()));
            }
        };
        if serialized.len() > self.quota_bytes {
            let sz = serialized.len();
            match prev {
                Some(old) => {
                    guard.entries.insert(key.to_string(), old);
                }
                None => {
                    guard.entries.remove(key);
                }
            }
            return Err(OvpError::new(
                ErrorCode::StorageFull,
                format!(
                    "plugin storage quota exceeded ({} > {} bytes)",
                    sz, self.quota_bytes
                ),
            ));
        }
        if let Err(err) = atomic_write_relaxed(&self.path, &serialized) {
            match prev {
                Some(old) => {
                    guard.entries.insert(key.to_string(), old);
                }
                None => {
                    guard.entries.remove(key);
                }
            }
            return Err(err);
        }
        Ok(())
    }

    pub fn delete(&self, key: &str) -> Result<bool> {
        validate_key(key)?;
        let mut guard = self.inner.lock().unwrap();
        let existed = guard.entries.remove(key).is_some();
        if existed {
            self.persist(&guard)?;
        }
        Ok(existed)
    }

    pub fn keys(&self, prefix: Option<&str>) -> Vec<String> {
        let now = now_sec();
        let mut guard = self.inner.lock().unwrap();
        let before = guard.entries.len();
        guard
            .entries
            .retain(|_, rec| rec.expires_at.is_none_or(|exp| exp > now));
        if guard.entries.len() != before {
            let _ = self.persist(&guard);
        }
        guard
            .entries
            .keys()
            .filter(|k| prefix.is_none_or(|p| k.starts_with(p)))
            .cloned()
            .collect()
    }

    pub fn clear(&self) -> Result<()> {
        let mut guard = self.inner.lock().unwrap();
        guard.entries.clear();
        self.persist(&guard)
    }

    pub fn byte_usage(&self) -> usize {
        let guard = self.inner.lock().unwrap();
        serde_json::to_vec(&*guard).map(|b| b.len()).unwrap_or(0)
    }

    fn persist(&self, state: &PersistedKv) -> Result<()> {
        let bytes = serde_json::to_vec(state).map_err(|e| OvpError::internal(e.to_string()))?;
        atomic_write_relaxed(&self.path, &bytes)
    }
}

fn validate_key(key: &str) -> Result<()> {
    if key.is_empty() || key.len() > 256 || key.chars().any(|c| c.is_control()) {
        return Err(OvpError::invalid("KV key must be 1..=256 non-control bytes"));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use uuid::Uuid;

    #[test]
    fn kv_store_persists_binary_enforces_quota_and_filters_prefix() {
        let dir = std::env::temp_dir().join(format!("ovp-kv-test-{}", Uuid::new_v4()));
        let path = dir.join("kv.json");

        let kv = PluginKvStore::open_with_quota(&path, 256);
        kv.set("auth:token", WireValue::String("abc".into()), Some(3600))
            .unwrap();
        kv.set("bin:key", WireValue::Bytes(vec![1, 2, 3, 4]), None)
            .unwrap();

        assert_eq!(kv.keys(Some("auth:")), vec!["auth:token".to_string()]);
        assert_eq!(
            kv.get("bin:key").unwrap(),
            Some(WireValue::Bytes(vec![1, 2, 3, 4]))
        );

        // Exceed quota -> STORAGE_FULL
        let err = kv
            .set("big", WireValue::String("x".repeat(400)), None)
            .unwrap_err();
        assert_eq!(err.code, ErrorCode::StorageFull);

        // Reload from disk verifies atomic persistence.
        let reloaded = PluginKvStore::open_with_quota(&path, 256);
        assert_eq!(
            reloaded.get("auth:token").unwrap(),
            Some(WireValue::String("abc".into()))
        );

        let _ = std::fs::remove_dir_all(&dir);
    }
}
