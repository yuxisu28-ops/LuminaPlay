//! Plugin-independent local personal media library:
//! favorites, update tracking, episode-level watch progress & completion badges,
//! cross-source associations, source tags, and atomic batch history deletion.

use crate::{atomic_write, atomic_write_relaxed, now_ms};
use ovp_model::{validate_plugin_id, OvpError, Result};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::{self, JoinHandle};
use std::time::Duration;
use uuid::Uuid;

pub const MAX_HISTORY_BATCH_REMOVE: usize = 500;
const PROGRESS_FLUSH_DEBOUNCE: Duration = Duration::from_millis(1500);

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MediaKey {
    pub plugin_id: String,
    pub media_id: String,
}

impl MediaKey {
    pub fn new(plugin_id: impl Into<String>, media_id: impl Into<String>) -> Self {
        Self {
            plugin_id: plugin_id.into(),
            media_id: media_id.into(),
        }
    }

    pub fn validate(&self) -> Result<()> {
        validate_plugin_id(&self.plugin_id)?;
        if self.media_id.trim().is_empty() || self.media_id.len() > 256 {
            return Err(OvpError::invalid("mediaId must be 1..=256 non-blank chars"));
        }
        Ok(())
    }

    fn storage_key(&self) -> String {
        format!("{}::{}", self.plugin_id, self.media_id)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FavoriteRecord {
    pub plugin_id: String,
    pub media_id: String,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cover: Option<String>,
    pub added_at_ms: u64,
    #[serde(default)]
    pub track_updates: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub episode_count: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub latest_label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at_ms: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EpisodeProgress {
    pub playlist_id: String,
    pub episode_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub episode_label: Option<String>,
    pub position_sec: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_sec: Option<f64>,
    #[serde(default)]
    pub completed: bool,
    pub updated_at_ms: u64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MediaHistoryRecord {
    pub plugin_id: String,
    pub media_id: String,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cover: Option<String>,
    pub last_progress: EpisodeProgress,
    #[serde(default)]
    pub episodes: BTreeMap<String, EpisodeProgress>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SourceLink {
    pub from_plugin_id: String,
    pub from_media_id: String,
    pub to_plugin_id: String,
    pub to_media_id: String,
    pub title: String,
    pub linked_at_ms: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SourceTag {
    pub id: String,
    pub name: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LibrarySnapshot {
    #[serde(default)]
    pub favorites: BTreeMap<String, FavoriteRecord>,
    #[serde(default)]
    pub history: BTreeMap<String, MediaHistoryRecord>,
    #[serde(default)]
    pub source_links: Vec<SourceLink>,
    #[serde(default)]
    pub source_tags: Vec<SourceTag>,
    #[serde(default)]
    pub plugin_tags: BTreeMap<String, Vec<String>>,
}

struct LibraryFlushState {
    dirty: AtomicBool,
    shutdown: AtomicBool,
    cv: Condvar,
    cv_lock: Mutex<()>,
}

pub struct LocalLibrary {
    inner: Arc<Mutex<LibrarySnapshot>>,
    path: PathBuf,
    flush_state: Arc<LibraryFlushState>,
    flush_handle: Mutex<Option<JoinHandle<()>>>,
}

impl LocalLibrary {
    pub fn open(path: &Path) -> Self {
        let loaded = std::fs::read(path)
            .ok()
            .and_then(|b| serde_json::from_slice::<LibrarySnapshot>(&b).ok())
            .unwrap_or_default();
        let inner = Arc::new(Mutex::new(loaded));
        let path_buf = path.to_path_buf();
        let flush_state = Arc::new(LibraryFlushState {
            dirty: AtomicBool::new(false),
            shutdown: AtomicBool::new(false),
            cv: Condvar::new(),
            cv_lock: Mutex::new(()),
        });

        let bg_inner = Arc::clone(&inner);
        let bg_path = path_buf.clone();
        let bg_state = Arc::clone(&flush_state);
        let handle = thread::Builder::new()
            .name("ovp-lib-flush".to_string())
            .spawn(move || {
                loop {
                    let guard = bg_state.cv_lock.lock().unwrap();
                    if bg_state.shutdown.load(Ordering::Acquire) {
                        break;
                    }
                    if !bg_state.dirty.load(Ordering::Acquire) {
                        drop(bg_state.cv.wait(guard).unwrap());
                        continue;
                    }
                    drop(guard);

                    // Coalesce burst progress saves before writing once.
                    let guard = bg_state.cv_lock.lock().unwrap();
                    drop(
                        bg_state
                            .cv
                            .wait_timeout_while(guard, PROGRESS_FLUSH_DEBOUNCE, |_| {
                                !bg_state.shutdown.load(Ordering::Acquire)
                            })
                            .unwrap(),
                    );

                    if bg_state.dirty.swap(false, Ordering::AcqRel) {
                        let bytes = {
                            let snap = bg_inner.lock().unwrap();
                            serde_json::to_vec(&*snap).ok()
                        };
                        if let Some(bytes) = bytes {
                            let _ = atomic_write_relaxed(&bg_path, &bytes);
                        }
                    }

                    if bg_state.shutdown.load(Ordering::Acquire) {
                        break;
                    }
                }
            })
            .ok();

        Self {
            inner,
            path: path_buf,
            flush_state,
            flush_handle: Mutex::new(handle),
        }
    }

    pub fn snapshot(&self) -> LibrarySnapshot {
        self.inner.lock().unwrap().clone()
    }

    /// Flushes any pending debounced progress writes to disk immediately.
    pub fn flush(&self) -> Result<()> {
        if !self.flush_state.dirty.swap(false, Ordering::AcqRel) {
            return Ok(());
        }
        let bytes = {
            let guard = self.inner.lock().unwrap();
            serde_json::to_vec(&*guard).map_err(|e| OvpError::internal(e.to_string()))?
        };
        if let Err(err) = atomic_write_relaxed(&self.path, &bytes) {
            self.flush_state.dirty.store(true, Ordering::Release);
            return Err(err);
        }
        Ok(())
    }

    pub fn upsert_favorite(&self, mut record: FavoriteRecord) -> Result<FavoriteRecord> {
        let key = MediaKey::new(&record.plugin_id, &record.media_id);
        key.validate()?;
        if record.added_at_ms == 0 {
            record.added_at_ms = now_ms();
        }
        let mut guard = self.inner.lock().unwrap();
        let skey = key.storage_key();
        let prev = guard.favorites.insert(skey.clone(), record.clone());
        if let Err(err) = self.persist(&guard) {
            match prev {
                Some(old) => {
                    guard.favorites.insert(skey, old);
                }
                None => {
                    guard.favorites.remove(&skey);
                }
            }
            return Err(err);
        }
        self.flush_state.dirty.store(false, Ordering::Release);
        Ok(record)
    }

    pub fn remove_favorite(&self, key: &MediaKey) -> Result<bool> {
        key.validate()?;
        let mut guard = self.inner.lock().unwrap();
        let skey = key.storage_key();
        let Some(prev) = guard.favorites.remove(&skey) else {
            return Ok(false);
        };
        if let Err(err) = self.persist(&guard) {
            guard.favorites.insert(skey, prev);
            return Err(err);
        }
        self.flush_state.dirty.store(false, Ordering::Release);
        Ok(true)
    }

    pub fn save_progress(
        &self,
        key: &MediaKey,
        title: impl Into<String>,
        cover: Option<String>,
        mut progress: EpisodeProgress,
    ) -> Result<MediaHistoryRecord> {
        key.validate()?;
        if progress.episode_id.trim().is_empty() {
            return Err(OvpError::invalid("episodeId cannot be empty"));
        }
        if !progress.position_sec.is_finite() || progress.position_sec < 0.0 {
            return Err(OvpError::invalid("positionSec must be finite and >= 0"));
        }
        if progress.updated_at_ms == 0 {
            progress.updated_at_ms = now_ms();
        }
        if let Some(dur) = progress.duration_sec {
            if dur.is_finite() && dur > 0.0 && progress.position_sec >= dur * 0.92 {
                progress.completed = true;
            }
        }

        let skey = key.storage_key();
        let is_completed = progress.completed;
        let cloned = {
            let mut guard = self.inner.lock().unwrap();
            let entry = guard
                .history
                .entry(skey)
                .or_insert_with(|| MediaHistoryRecord {
                    plugin_id: key.plugin_id.clone(),
                    media_id: key.media_id.clone(),
                    title: title.into(),
                    cover: cover.clone(),
                    last_progress: progress.clone(),
                    episodes: BTreeMap::new(),
                });
            if cover.is_some() {
                entry.cover = cover;
            }
            entry.last_progress = progress.clone();
            entry
                .episodes
                .insert(progress.episode_id.clone(), progress);
            entry.clone()
        };

        if is_completed {
            self.flush_state.dirty.store(true, Ordering::Release);
            self.flush()?;
        } else {
            let _notify_guard = self.flush_state.cv_lock.lock().unwrap();
            self.flush_state.dirty.store(true, Ordering::Release);
            self.flush_state.cv.notify_one();
        }
        Ok(cloned)
    }

    /// Atomically removes all watch history and per-episode progress for 1..=500 items.
    /// Validates the entire batch first (no partial deletion on error) and strictly
    /// preserves favorites, update tracking, and cross-source links.
    pub fn remove_history_batch(&self, items: &[MediaKey]) -> Result<usize> {
        if items.is_empty() || items.len() > MAX_HISTORY_BATCH_REMOVE {
            return Err(OvpError::invalid(format!(
                "history removal batch must contain 1..={MAX_HISTORY_BATCH_REMOVE} items"
            )));
        }
        for key in items {
            key.validate()?;
        }

        let mut guard = self.inner.lock().unwrap();
        let unique: BTreeSet<String> = items.iter().map(MediaKey::storage_key).collect();
        let mut removed_entries = Vec::new();
        for skey in unique {
            if let Some(old) = guard.history.remove(&skey) {
                removed_entries.push((skey, old));
            }
        }
        let removed = removed_entries.len();
        if let Err(err) = self.persist(&guard) {
            for (k, v) in removed_entries {
                guard.history.insert(k, v);
            }
            return Err(err);
        }
        self.flush_state.dirty.store(false, Ordering::Release);
        Ok(removed)
    }

    pub fn link_sources(
        &self,
        from: &MediaKey,
        to: &MediaKey,
        title: impl Into<String>,
    ) -> Result<SourceLink> {
        from.validate()?;
        to.validate()?;
        let link = SourceLink {
            from_plugin_id: from.plugin_id.clone(),
            from_media_id: from.media_id.clone(),
            to_plugin_id: to.plugin_id.clone(),
            to_media_id: to.media_id.clone(),
            title: title.into(),
            linked_at_ms: now_ms(),
        };
        let mut guard = self.inner.lock().unwrap();
        let prev_links = guard.source_links.clone();
        guard.source_links.retain(|l| {
            !(l.from_plugin_id == link.from_plugin_id
                && l.from_media_id == link.from_media_id
                && l.to_plugin_id == link.to_plugin_id
                && l.to_media_id == link.to_media_id)
        });
        guard.source_links.push(link.clone());
        if let Err(err) = self.persist(&guard) {
            guard.source_links = prev_links;
            return Err(err);
        }
        self.flush_state.dirty.store(false, Ordering::Release);
        Ok(link)
    }

    pub fn create_tag(&self, name: &str) -> Result<SourceTag> {
        let trimmed = name.trim();
        if trimmed.is_empty() || trimmed.chars().count() > 40 {
            return Err(OvpError::invalid("tag name must be 1..=40 chars"));
        }
        let mut guard = self.inner.lock().unwrap();
        if guard.source_tags.iter().any(|t| t.name == trimmed) {
            return Err(OvpError::invalid(format!("tag '{trimmed}' already exists")));
        }
        let tag = SourceTag {
            id: Uuid::new_v4().to_string(),
            name: trimmed.to_string(),
        };
        guard.source_tags.push(tag.clone());
        if let Err(err) = self.persist(&guard) {
            guard.source_tags.pop();
            return Err(err);
        }
        self.flush_state.dirty.store(false, Ordering::Release);
        Ok(tag)
    }

    pub fn set_plugin_tags(&self, plugin_id: &str, tag_ids: Vec<String>) -> Result<()> {
        validate_plugin_id(plugin_id)?;
        let mut guard = self.inner.lock().unwrap();
        let valid_ids: BTreeSet<&str> = guard.source_tags.iter().map(|t| t.id.as_str()).collect();
        let filtered: Vec<String> = tag_ids
            .into_iter()
            .filter(|id| valid_ids.contains(id.as_str()))
            .collect();
        let prev = guard.plugin_tags.insert(plugin_id.to_string(), filtered);
        if let Err(err) = self.persist(&guard) {
            match prev {
                Some(old) => {
                    guard.plugin_tags.insert(plugin_id.to_string(), old);
                }
                None => {
                    guard.plugin_tags.remove(plugin_id);
                }
            }
            return Err(err);
        }
        self.flush_state.dirty.store(false, Ordering::Release);
        Ok(())
    }

    pub fn delete_tag(&self, tag_id: &str) -> Result<bool> {
        let mut guard = self.inner.lock().unwrap();
        let before = guard.source_tags.len();
        if !guard.source_tags.iter().any(|t| t.id == tag_id) {
            return Ok(false);
        }
        let prev_tags = guard.source_tags.clone();
        let prev_plugin_tags = guard.plugin_tags.clone();
        guard.source_tags.retain(|t| t.id != tag_id);
        let removed = guard.source_tags.len() != before;
        if removed {
            for ids in guard.plugin_tags.values_mut() {
                ids.retain(|id| id != tag_id);
            }
            if let Err(err) = self.persist(&guard) {
                guard.source_tags = prev_tags;
                guard.plugin_tags = prev_plugin_tags;
                return Err(err);
            }
            self.flush_state.dirty.store(false, Ordering::Release);
        }
        Ok(removed)
    }

    fn persist(&self, state: &LibrarySnapshot) -> Result<()> {
        let bytes = serde_json::to_vec(state).map_err(|e| OvpError::internal(e.to_string()))?;
        atomic_write(&self.path, &bytes)
    }
}

impl Drop for LocalLibrary {
    fn drop(&mut self) {
        {
            let _notify_guard = self.flush_state.cv_lock.lock().unwrap();
            self.flush_state.shutdown.store(true, Ordering::Release);
            self.flush_state.cv.notify_all();
        }
        if let Some(handle) = self.flush_handle.lock().unwrap().take() {
            let _ = handle.join();
        }
        let _ = self.flush();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn batch_history_delete_is_atomic_and_preserves_favorites_and_links() {
        let dir = std::env::temp_dir().join(format!("ovp-lib-test-{}", Uuid::new_v4()));
        let lib = LocalLibrary::open(&dir.join("library.json"));

        let k1 = MediaKey::new("src.a", "m1");
        let k2 = MediaKey::new("src.b", "m2");

        lib.upsert_favorite(FavoriteRecord {
            plugin_id: "src.a".into(),
            media_id: "m1".into(),
            title: "Sci-Fi".into(),
            cover: None,
            added_at_ms: 0,
            track_updates: true,
            episode_count: Some(12),
            latest_label: Some("第12集".into()),
            updated_at_ms: None,
        })
        .unwrap();

        lib.save_progress(
            &k1,
            "Sci-Fi",
            None,
            EpisodeProgress {
                playlist_id: "main".into(),
                episode_id: "ep-1".into(),
                episode_label: Some("第1集".into()),
                position_sec: 950.0,
                duration_sec: Some(1000.0),
                completed: false,
                updated_at_ms: 0,
            },
        )
        .unwrap();

        lib.link_sources(&k1, &k2, "Sci-Fi Mirror").unwrap();

        // Batch containing an invalid entry must reject atomically without deleting k1.
        let bad_batch = lib.remove_history_batch(&[k1.clone(), MediaKey::new("../bad", "x")]);
        assert!(bad_batch.is_err());
        assert_eq!(lib.snapshot().history.len(), 1);

        // Valid batch clears history while preserving favorites & cross-source links.
        let removed = lib.remove_history_batch(&[k1]).unwrap();
        assert_eq!(removed, 1);

        let snap = lib.snapshot();
        assert!(snap.history.is_empty());
        assert_eq!(snap.favorites.len(), 1);
        assert_eq!(snap.source_links.len(), 1);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn save_progress_coalesces_and_flushes_on_explicit_flush_and_drop() {
        let dir = std::env::temp_dir().join(format!("ovp-lib-flush-{}", Uuid::new_v4()));
        let path = dir.join("library.json");
        let k1 = MediaKey::new("src.a", "m1");

        {
            let lib = LocalLibrary::open(&path);
            lib.save_progress(
                &k1,
                "Flush Test",
                None,
                EpisodeProgress {
                    playlist_id: "main".into(),
                    episode_id: "ep-1".into(),
                    episode_label: Some("第1集".into()),
                    position_sec: 12.0,
                    duration_sec: Some(600.0),
                    completed: false,
                    updated_at_ms: 0,
                },
            )
            .unwrap();
            // Immediately visible in memory.
            assert_eq!(
                lib.snapshot().history["src.a::m1"]
                    .last_progress
                    .position_sec,
                12.0
            );
            lib.flush().unwrap();
            let reopened = LocalLibrary::open(&path);
            assert_eq!(
                reopened.snapshot().history["src.a::m1"]
                    .last_progress
                    .position_sec,
                12.0
            );

            // Second update persisted via Drop.
            lib.save_progress(
                &k1,
                "Flush Test",
                None,
                EpisodeProgress {
                    playlist_id: "main".into(),
                    episode_id: "ep-1".into(),
                    episode_label: Some("第1集".into()),
                    position_sec: 48.0,
                    duration_sec: Some(600.0),
                    completed: false,
                    updated_at_ms: 0,
                },
            )
            .unwrap();
        }

        let after_drop = LocalLibrary::open(&path);
        assert_eq!(
            after_drop.snapshot().history["src.a::m1"]
                .last_progress
                .position_sec,
            48.0
        );
        let _ = std::fs::remove_dir_all(&dir);
    }
}
