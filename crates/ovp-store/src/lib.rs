//! Atomic persistence helpers, plugin-isolated KV storage, and local personal media library.

pub mod kv;
pub mod library;

pub use kv::{PluginKvStore, DEFAULT_KV_QUOTA_BYTES, MAX_KV_KEYS};
pub use library::{
    EpisodeProgress, FavoriteRecord, LibrarySnapshot, LocalLibrary, MediaHistoryRecord, MediaKey,
    SourceLink, SourceTag, MAX_HISTORY_BATCH_REMOVE,
};

use ovp_model::{OvpError, Result};
use std::fs::{self, File};
use std::io::Write;
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};
use uuid::Uuid;

pub fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

pub fn now_sec() -> u64 {
    now_ms() / 1000
}

/// Writes bytes atomically via a sibling temporary file, fsync, and rename.
pub fn atomic_write(target: &Path, bytes: &[u8]) -> Result<()> {
    atomic_write_impl(target, bytes, true)
}

/// Writes bytes atomically via a sibling temporary file, flush, and rename
/// without blocking on hardware `fsync`. Suitable for high-frequency state
/// such as playback progress heartbeats and plugin KV updates.
pub fn atomic_write_relaxed(target: &Path, bytes: &[u8]) -> Result<()> {
    atomic_write_impl(target, bytes, false)
}

fn atomic_write_impl(target: &Path, bytes: &[u8], sync: bool) -> Result<()> {
    let parent = target
        .parent()
        .ok_or_else(|| OvpError::internal("target path has no parent directory"))?;
    fs::create_dir_all(parent).map_err(|e| OvpError::internal(e.to_string()))?;

    let tmp_name = format!(
        ".{}.{}.tmp",
        target
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("ovp"),
        Uuid::new_v4()
    );
    let tmp_path = parent.join(tmp_name);

    {
        let mut file = File::create(&tmp_path).map_err(|e| OvpError::internal(e.to_string()))?;
        file.write_all(bytes)
            .map_err(|e| OvpError::internal(e.to_string()))?;
        if sync {
            file.sync_all()
                .map_err(|e| OvpError::internal(e.to_string()))?;
        } else {
            file.flush()
                .map_err(|e| OvpError::internal(e.to_string()))?;
        }
    }

    fs::rename(&tmp_path, target).map_err(|e| {
        let _ = fs::remove_file(&tmp_path);
        OvpError::internal(e.to_string())
    })
}
