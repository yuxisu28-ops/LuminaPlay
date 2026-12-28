//! Fault-tolerant plugin manager:
//! - Per-entry tolerant index loading (one corrupted plugin never breaks others)
//! - 4-way import & manifest preview, version/downgrade guard, `plugin.prev.js` rollback
//! - Active QuickJS worker pool (LRU cap = 8)
//! - Subscriptions, 24h auto-check cooldown, playback-deferred auto-install
//! - Built-in capability self-check diagnostics

use ovp_model::{
    compare_versions, Codec, Endpoint, ErrorCode, HostEnv, HostPlatform, MediaCapabilities,
    MediaFormat, NamedVersion, OvpError, PluginIdentity, PluginKind, PluginMeta, Result,
    PROTOCOL_VERSION,
};
use ovp_net::{DualCookieJar, NetworkHub, PluginNetwork};
use ovp_runtime::{inspect_module, PluginLogs, PluginWorker, WorkerConfig};
use ovp_store::{atomic_write, now_ms, LocalLibrary, PluginKvStore};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::cmp::Ordering;
use std::collections::{BTreeMap, BTreeSet};
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering as AtomicOrdering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

pub const MAX_ACTIVE_WORKERS: usize = 8;
pub const AUTO_UPDATE_COOLDOWN_MS: u64 = 24 * 60 * 60 * 1000;

fn sha256_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let mut out = String::with_capacity(64);
    for b in digest {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PluginOrigin {
    pub kind: String,
    pub location: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub manifest_name: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PluginStatus {
    Ready,
    Unloaded,
    Failed,
    Disabled,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct IndexEntry {
    meta: PluginMeta,
    enabled: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    origin: Option<PluginOrigin>,
    #[serde(default)]
    settings: BTreeMap<String, Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    endpoint: Option<Endpoint>,
    #[serde(default)]
    code_sha256: String,
    #[serde(default)]
    methods: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PluginSummary {
    pub id: String,
    pub meta: PluginMeta,
    pub enabled: bool,
    pub status: PluginStatus,
    pub methods: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub origin: Option<PluginOrigin>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub endpoint: Option<Endpoint>,
    pub revision: String,
    pub can_restore: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<OvpError>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Subscription {
    pub id: String,
    pub name: String,
    pub location: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_checked_ms: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdatePolicy {
    pub check_on_startup: bool,
    pub auto_install: bool,
}

impl Default for UpdatePolicy {
    fn default() -> Self {
        Self {
            check_on_startup: true,
            auto_install: false,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ManifestPreviewItem {
    pub id: String,
    pub name: String,
    pub version: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    pub location: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub installed_version: Option<String>,
    pub action: String, // "install" | "upgrade" | "downgrade" | "same"
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ManifestPreview {
    pub token: String,
    pub name: String,
    pub items: Vec<ManifestPreviewItem>,
    pub warnings: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum CheckStatus {
    Passed,
    Failed,
    Skipped,
    NeedsInput,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SelfCheckStep {
    pub step: String,
    pub status: CheckStatus,
    pub elapsed_ms: u64,
    pub detail: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SelfCheckReport {
    pub plugin_id: String,
    pub version: String,
    pub passed: usize,
    pub failed: usize,
    pub skipped: usize,
    pub steps: Vec<SelfCheckStep>,
}

struct InstalledPlugin {
    entry: IndexEntry,
    worker: Option<PluginWorker>,
    logs: PluginLogs,
    kv: Arc<PluginKvStore>,
    cookies: Arc<DualCookieJar>,
    error: Option<OvpError>,
    last_used: Instant,
    corrupted_raw: bool,
}

struct PendingUpdate {
    code: String,
    origin: Option<PluginOrigin>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PendingApplyResult {
    pub deferred: bool,
    pub active_playbacks: usize,
    pub applied: Vec<String>,
    pub failed: BTreeMap<String, String>,
    pub remaining_pending: Vec<String>,
}

pub struct PluginManager {
    root: PathBuf,
    platform: HostPlatform,
    network_hub: Mutex<Arc<NetworkHub>>,
    capabilities: Mutex<MediaCapabilities>,
    plugins: Mutex<BTreeMap<String, InstalledPlugin>>,
    subscriptions: Mutex<Vec<Subscription>>,
    update_policy: Mutex<UpdatePolicy>,
    pending_updates: Mutex<BTreeMap<String, PendingUpdate>>,
    active_playbacks: AtomicUsize,
    pub library: Arc<LocalLibrary>,
}

impl PluginManager {
    pub fn set_network_hub(&self, hub: Arc<NetworkHub>) {
        *self.network_hub.lock().unwrap() = hub;
    }

    pub fn network_hub(&self) -> Arc<NetworkHub> {
        Arc::clone(&self.network_hub.lock().unwrap())
    }
    pub fn open(root: PathBuf, platform: HostPlatform) -> Result<Self> {
        std::fs::create_dir_all(&root).map_err(|e| OvpError::internal(e.to_string()))?;
        let library = Arc::new(LocalLibrary::open(&root.join("library.json")));

        let mut plugins = BTreeMap::new();
        let index_path = root.join("index.json");
        if index_path.exists() {
            let raw_bytes = std::fs::read(&index_path).unwrap_or_default();
            if let Ok(Value::Array(raw_entries)) = serde_json::from_slice::<Value>(&raw_bytes) {
                // Fault-tolerant per-entry loading: one bad entry never blocks healthy plugins.
                for (idx, raw) in raw_entries.into_iter().enumerate() {
                    match serde_json::from_value::<IndexEntry>(raw.clone()) {
                        Ok(entry) => {
                            let id = entry.meta.id.clone();
                            let code_path = plugin_code_path(&root, &id);
                            let kv = Arc::new(PluginKvStore::open(&plugin_kv_path(&root, &id)));
                            let cookies = Arc::new(DualCookieJar::open(
                                &plugin_dir(&root, &id).join("cookies.json"),
                            ));
                            let mut err = None;
                            if let Err(v_err) = entry.meta.validate() {
                                err = Some(v_err);
                            } else if !code_path.exists() {
                                err = Some(OvpError::new(
                                    ErrorCode::NotFound,
                                    "plugin.js file is missing on disk",
                                ));
                            }
                            plugins.insert(
                                id,
                                InstalledPlugin {
                                    entry,
                                    worker: None,
                                    logs: PluginLogs::new(),
                                    kv,
                                    cookies,
                                    error: err,
                                    last_used: Instant::now(),
                                    corrupted_raw: false,
                                },
                            );
                        }
                        Err(parse_err) => {
                            let fallback_id = raw["meta"]["id"]
                                .as_str()
                                .filter(|s| !s.trim().is_empty())
                                .map(String::from)
                                .unwrap_or_else(|| format!("corrupted.entry.{idx}"));
                            let placeholder = PluginMeta {
                                id: fallback_id.clone(),
                                name: format!("损坏条目 ({fallback_id})"),
                                version: "0.0.0".into(),
                                api_version: PROTOCOL_VERSION,
                                kind: PluginKind::Source,
                                description: None,
                                author: None,
                                homepage: None,
                                update_url: None,
                                matches: vec![],
                                link_domains: vec![],
                                default_headers: BTreeMap::new(),
                                timeouts: None,
                                features: vec![],
                                requires: vec![],
                                allow_insecure_http: false,
                                mature: false,
                                settings: vec![],
                            };
                            let kv = Arc::new(PluginKvStore::open(&plugin_kv_path(
                                &root,
                                &fallback_id,
                            )));
                            let cookies = Arc::new(DualCookieJar::open(
                                &plugin_dir(&root, &fallback_id).join("cookies.json"),
                            ));
                            plugins.insert(
                                fallback_id,
                                InstalledPlugin {
                                    entry: IndexEntry {
                                        meta: placeholder,
                                        enabled: false,
                                        origin: None,
                                        settings: BTreeMap::new(),
                                        endpoint: None,
                                        code_sha256: String::new(),
                                        methods: vec![],
                                    },
                                    worker: None,
                                    logs: PluginLogs::new(),
                                    kv,
                                    cookies,
                                    error: Some(OvpError::internal(format!(
                                        "索引条目已损坏并隔离: {parse_err}"
                                    ))),
                                    last_used: Instant::now(),
                                    corrupted_raw: true,
                                },
                            );
                        }
                    }
                }
            }
        }

        let subs_path = root.join("subscriptions.json");
        let subscriptions: Vec<Subscription> = std::fs::read(&subs_path)
            .ok()
            .and_then(|b| serde_json::from_slice(&b).ok())
            .unwrap_or_default();

        let policy_path = root.join("update_policy.json");
        let update_policy: UpdatePolicy = std::fs::read(&policy_path)
            .ok()
            .and_then(|b| serde_json::from_slice(&b).ok())
            .unwrap_or_default();

        Ok(Self {
            root,
            platform,
            network_hub: Mutex::new(Arc::new(NetworkHub::default())),
            capabilities: Mutex::new(MediaCapabilities {
                codecs: vec![Codec::H264, Codec::Hevc],
                formats: vec![MediaFormat::Hls, MediaFormat::Progressive],
            }),
            plugins: Mutex::new(plugins),
            subscriptions: Mutex::new(subscriptions),
            update_policy: Mutex::new(update_policy),
            pending_updates: Mutex::new(BTreeMap::new()),
            active_playbacks: AtomicUsize::new(0),
            library,
        })
    }

    pub fn root(&self) -> &PathBuf {
        &self.root
    }

    pub fn configure_media(&self, caps: MediaCapabilities) -> Result<()> {
        caps.validate()?;
        *self.capabilities.lock().unwrap() = caps;
        Ok(())
    }

    pub fn list(&self) -> Vec<PluginSummary> {
        let guard = self.plugins.lock().unwrap();
        guard
            .values()
            .map(|inst| self.summarize(inst))
            .collect()
    }

    pub fn kv_for(&self, plugin_id: &str) -> Result<Arc<PluginKvStore>> {
        let guard = self.plugins.lock().unwrap();
        if let Some(inst) = guard.get(plugin_id) {
            return Ok(Arc::clone(&inst.kv));
        }
        ovp_model::validate_plugin_id(plugin_id)?;
        Ok(Arc::new(PluginKvStore::open(&plugin_kv_path(
            &self.root, plugin_id,
        ))))
    }

    /// Imports or updates a single JS plugin file/source with version/downgrade checks,
    /// previous-version rollback backup, and optional immediate initialization.
    pub fn import_code(
        &self,
        code: &str,
        origin: Option<PluginOrigin>,
        allow_downgrade: bool,
        install_only: bool,
    ) -> Result<PluginSummary> {
        let meta = inspect_module(code)?;
        let id = meta.id.clone();
        let hash = sha256_hex(code.as_bytes());
        let code_path = plugin_code_path(&self.root, &id);
        let prev_path = plugin_prev_code_path(&self.root, &id);

        {
            let guard = self.plugins.lock().unwrap();
            if let Some(existing) = guard.get(&id) {
                if !existing.corrupted_raw && !allow_downgrade {
                    if compare_versions(&meta.version, &existing.entry.meta.version)?
                        == Ordering::Less
                    {
                        return Err(OvpError::invalid(format!(
                            "refusing downgrade for '{}' ({} -> {}) without allowDowngrade",
                            id, existing.entry.meta.version, meta.version
                        )));
                    }
                }
            }
        }

        // Back up previous working code before overwriting so failed updates can roll back.
        if code_path.exists() {
            if let Ok(prev_bytes) = std::fs::read(&code_path) {
                let _ = atomic_write(&prev_path, &prev_bytes);
            }
        }
        atomic_write(&code_path, code.as_bytes())?;

        {
            let mut guard = self.plugins.lock().unwrap();
            let (prev_settings, prev_endpoint, kv, cookies, logs) = if let Some(old) = guard.remove(&id) {
                if let Some(w) = old.worker {
                    w.shutdown();
                }
                (old.entry.settings, old.entry.endpoint, old.kv, old.cookies, old.logs)
            } else {
                (
                    BTreeMap::new(),
                    None,
                    Arc::new(PluginKvStore::open(&plugin_kv_path(&self.root, &id))),
                    Arc::new(DualCookieJar::open(&plugin_dir(&self.root, &id).join("cookies.json"))),
                    PluginLogs::new(),
                )
            };

            guard.insert(
                id.clone(),
                InstalledPlugin {
                    entry: IndexEntry {
                        meta,
                        enabled: !install_only,
                        origin,
                        settings: prev_settings,
                        endpoint: prev_endpoint,
                        code_sha256: hash,
                        methods: vec![],
                    },
                    worker: None,
                    logs,
                    kv,
                    cookies,
                    error: None,
                    last_used: Instant::now(),
                    corrupted_raw: false,
                },
            );
            self.save_index_locked(&guard)?;
        }

        if !install_only {
            // Keep installed file even if runtime initialization fails; expose failure cleanly.
            let _ = self.ensure_worker_activated(&id);
        }

        let guard = self.plugins.lock().unwrap();
        let inst = guard
            .get(&id)
            .ok_or_else(|| OvpError::new(ErrorCode::NotFound, "plugin missing after import"))?;
        Ok(self.summarize(inst))
    }

    /// Restores `plugin.prev.js` back into `plugin.js` while keeping user settings and KV storage.
    pub fn restore_previous(&self, id: &str) -> Result<PluginSummary> {
        let prev_path = plugin_prev_code_path(&self.root, id);
        if !prev_path.exists() {
            return Err(OvpError::new(
                ErrorCode::NotFound,
                format!("no previous backup snapshot available for '{id}'"),
            ));
        }
        let prev_bytes =
            std::fs::read(&prev_path).map_err(|e| OvpError::internal(e.to_string()))?;
        let prev_code =
            String::from_utf8(prev_bytes).map_err(|_| OvpError::invalid("backup is not UTF-8"))?;
        let prev_meta = inspect_module(&prev_code)?;
        if prev_meta.id != id {
            return Err(OvpError::invalid("backup snapshot plugin ID mismatch"));
        }

        let code_path = plugin_code_path(&self.root, id);
        atomic_write(&code_path, prev_code.as_bytes())?;
        let _ = std::fs::remove_file(&prev_path);

        {
            let mut guard = self.plugins.lock().unwrap();
            let inst = guard
                .get_mut(id)
                .ok_or_else(|| OvpError::new(ErrorCode::NotFound, format!("plugin '{id}' not found")))?;
            if let Some(w) = inst.worker.take() {
                w.shutdown();
            }
            inst.entry.meta = prev_meta;
            inst.entry.enabled = true;
            inst.entry.code_sha256 = sha256_hex(prev_code.as_bytes());
            inst.entry.methods.clear();
            inst.error = None;
            inst.corrupted_raw = false;
            self.save_index_locked(&guard)?;
        }

        let _ = self.ensure_worker_activated(id);
        let guard = self.plugins.lock().unwrap();
        Ok(self.summarize(guard.get(id).unwrap()))
    }

    pub fn set_enabled(&self, id: &str, enabled: bool) -> Result<PluginSummary> {
        {
            let mut guard = self.plugins.lock().unwrap();
            let inst = guard
                .get_mut(id)
                .ok_or_else(|| OvpError::new(ErrorCode::NotFound, format!("plugin '{id}' not found")))?;
            inst.entry.enabled = enabled;
            if !enabled {
                if let Some(w) = inst.worker.take() {
                    w.shutdown();
                }
            }
            self.save_index_locked(&guard)?;
        }
        if enabled {
            let _ = self.ensure_worker_activated(id);
        }
        let guard = self.plugins.lock().unwrap();
        Ok(self.summarize(guard.get(id).unwrap()))
    }

    /// Removes plugin files and KV store; local personal media library records remain preserved.
    pub fn remove(&self, id: &str) -> Result<()> {
        let mut guard = self.plugins.lock().unwrap();
        if let Some(old) = guard.remove(id) {
            if let Some(w) = old.worker {
                w.shutdown();
            }
        }
        let dir = plugin_dir(&self.root, id);
        if dir.exists() {
            let _ = std::fs::remove_dir_all(&dir);
        }
        self.save_index_locked(&guard)
    }

    pub fn budget_for(&self, id: &str, method: &str) -> Duration {
        let guard = self.plugins.lock().unwrap();
        if let Some(inst) = guard.get(id) {
            return inst.entry.meta.budget_for_method(method);
        }
        if matches!(
            method,
            "media.resolvePlayback" | "resolver.resolve" | "live.resolve"
        ) {
            Duration::from_secs(20)
        } else {
            Duration::from_secs(15)
        }
    }

    pub fn call(
        &self,
        id: &str,
        method: &str,
        args: Value,
        request_id: &str,
        timeout: Duration,
        cancel: CancellationToken,
    ) -> Result<Value> {
        self.ensure_worker_activated(id)?;
        let mut guard = self.plugins.lock().unwrap();
        let inst = guard
            .get_mut(id)
            .ok_or_else(|| OvpError::new(ErrorCode::NotFound, format!("plugin '{id}' not found")))?;
        inst.last_used = Instant::now();
        let worker = inst
            .worker
            .as_ref()
            .ok_or_else(|| OvpError::internal("plugin worker unavailable"))?;
        worker.call(method, args, request_id, timeout, cancel)
    }

    pub fn export_logs(&self, id: &str) -> Result<String> {
        let guard = self.plugins.lock().unwrap();
        let inst = guard
            .get(id)
            .ok_or_else(|| OvpError::new(ErrorCode::NotFound, format!("plugin '{id}' not found")))?;
        Ok(inst.logs.export_text(id))
    }

    pub fn commit_web_login(
        &self,
        id: &str,
        initial_url: &str,
        final_url: &str,
        cookies: Vec<ovp_net::CookieEntry>,
    ) -> Result<String> {
        let init_u = url::Url::parse(initial_url.trim())
            .map_err(|_| OvpError::invalid("invalid initialUrl for web login"))?;
        let final_u = url::Url::parse(final_url.trim())
            .map_err(|_| OvpError::invalid("invalid finalUrl for web login"))?;
        let jar = {
            let guard = self.plugins.lock().unwrap();
            let inst = guard
                .get(id)
                .ok_or_else(|| OvpError::new(ErrorCode::NotFound, format!("plugin '{id}' not found")))?;
            Arc::clone(&inst.cookies)
        };
        jar.replace_web_login(&init_u, &final_u, cookies)
    }

    /// Two-stage manifest preview: validates entries individually, resolves relative
    /// URLs against `base_url` (e.g. `../plugins/a.js`), and computes actions.
    pub fn preview_manifest(&self, manifest_raw: &str, fallback_name: &str) -> Result<ManifestPreview> {
        self.preview_manifest_with_base(manifest_raw, None, fallback_name)
    }

    pub fn preview_manifest_with_base(
        &self,
        manifest_raw: &str,
        base_url: Option<&str>,
        fallback_name: &str,
    ) -> Result<ManifestPreview> {
        let parsed: Value = serde_json::from_str(manifest_raw)
            .map_err(|e| OvpError::invalid(format!("invalid manifest JSON: {e}")))?;
        let name = parsed["name"]
            .as_str()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(fallback_name)
            .to_string();
        let raw_plugins = parsed["plugins"]
            .as_array()
            .ok_or_else(|| OvpError::invalid("manifest missing 'plugins' array"))?;
        let parsed_base = base_url.and_then(|u| url::Url::parse(u).ok());

        let guard = self.plugins.lock().unwrap();
        let mut items = Vec::new();
        let mut warnings = Vec::new();

        for (i, entry) in raw_plugins.iter().enumerate() {
            let id = match entry["id"].as_str() {
                Some(s) if ovp_model::validate_plugin_id(s).is_ok() => s.to_string(),
                _ => {
                    warnings.push(format!("plugins[{i}]: invalid or missing id"));
                    continue;
                }
            };
            let title = match entry["name"].as_str().filter(|s| !s.trim().is_empty()) {
                Some(s) => s.to_string(),
                None => {
                    warnings.push(format!("plugins[{i}] ({id}): missing name"));
                    continue;
                }
            };
            let version = match entry["version"].as_str() {
                Some(s) if ovp_model::parse_version(s).is_ok() => s.to_string(),
                _ => {
                    warnings.push(format!("plugins[{i}] ({id}): invalid version"));
                    continue;
                }
            };
            let raw_loc = match entry["url"]
                .as_str()
                .or_else(|| entry["file"].as_str())
                .filter(|s| !s.trim().is_empty())
            {
                Some(s) => s.to_string(),
                None => {
                    warnings.push(format!("plugins[{i}] ({id}): missing url/file"));
                    continue;
                }
            };
            let location = match &parsed_base {
                Some(base) => match base.join(&raw_loc) {
                    Ok(joined) => joined.to_string(),
                    Err(_) => {
                        warnings.push(format!("plugins[{i}] ({id}): invalid relative url '{raw_loc}'"));
                        continue;
                    }
                },
                None => raw_loc,
            };

            let installed_version = guard
                .get(&id)
                .filter(|p| !p.corrupted_raw)
                .map(|p| p.entry.meta.version.clone());
            let action = match &installed_version {
                None => "install",
                Some(cur) => match compare_versions(&version, cur).unwrap_or(Ordering::Equal) {
                    Ordering::Greater => "upgrade",
                    Ordering::Less => "downgrade",
                    Ordering::Equal => "same",
                },
            };

            items.push(ManifestPreviewItem {
                id,
                name: title,
                version,
                description: entry["description"].as_str().map(String::from),
                location,
                installed_version,
                action: action.to_string(),
            });
        }

        Ok(ManifestPreview {
            token: Uuid::new_v4().to_string(),
            name,
            items,
            warnings,
        })
    }

    pub fn save_subscription(&self, name: &str, location: &str) -> Result<Subscription> {
        if location.trim().is_empty() {
            return Err(OvpError::invalid("subscription location cannot be empty"));
        }
        let sub = Subscription {
            id: Uuid::new_v4().to_string(),
            name: if name.trim().is_empty() {
                location.to_string()
            } else {
                name.trim().to_string()
            },
            location: location.trim().to_string(),
            last_checked_ms: Some(now_ms()),
        };
        let mut guard = self.subscriptions.lock().unwrap();
        guard.retain(|s| s.location != sub.location);
        guard.push(sub.clone());
        let bytes = serde_json::to_vec_pretty(&*guard).map_err(|e| OvpError::internal(e.to_string()))?;
        atomic_write(&self.root.join("subscriptions.json"), &bytes)?;
        Ok(sub)
    }

    pub fn list_subscriptions(&self) -> Vec<Subscription> {
        self.subscriptions.lock().unwrap().clone()
    }

    pub fn set_update_policy(&self, policy: UpdatePolicy) -> Result<UpdatePolicy> {
        let bytes = serde_json::to_vec_pretty(&policy).map_err(|e| OvpError::internal(e.to_string()))?;
        atomic_write(&self.root.join("update_policy.json"), &bytes)?;
        *self.update_policy.lock().unwrap() = policy.clone();
        Ok(policy)
    }

    pub fn set_active_playbacks(&self, count: usize) {
        self.active_playbacks.store(count, AtomicOrdering::SeqCst);
    }

    pub fn queue_pending_update(&self, id: &str, code: String, origin: Option<PluginOrigin>) {
        self.pending_updates
            .lock()
            .unwrap()
            .insert(id.to_string(), PendingUpdate { code, origin });
    }

    /// Applies queued auto-updates ONLY when no active playback session is running.
    pub fn apply_pending_updates(&self) -> PendingApplyResult {
        let active = self.active_playbacks.load(AtomicOrdering::SeqCst);
        if active > 0 {
            let remaining: Vec<String> = self.pending_updates.lock().unwrap().keys().cloned().collect();
            return PendingApplyResult {
                deferred: true,
                active_playbacks: active,
                applied: vec![],
                failed: BTreeMap::new(),
                remaining_pending: remaining,
            };
        }

        let pending: BTreeMap<String, PendingUpdate> = {
            let mut guard = self.pending_updates.lock().unwrap();
            std::mem::take(&mut *guard)
        };

        let mut applied = Vec::new();
        let mut failed = BTreeMap::new();
        for (id, upd) in pending {
            match self.import_code(&upd.code, upd.origin, false, false) {
                Ok(_) => applied.push(id),
                Err(err) => {
                    failed.insert(id, err.to_string());
                }
            }
        }
        PendingApplyResult {
            deferred: false,
            active_playbacks: 0,
            applied,
            failed,
            remaining_pending: vec![],
        }
    }

    /// Built-in capability self-check runner (closes HGhub's missing diagnostic feature).
    pub fn self_check(&self, id: &str, sample_media_id: Option<&str>) -> Result<SelfCheckReport> {
        let mut steps = Vec::new();

        // 1. Activate worker and discover methods.
        let t0 = Instant::now();
        let (version, methods): (String, BTreeSet<String>) = match self.ensure_worker_activated(id) {
            Ok(()) => {
                let guard = self.plugins.lock().unwrap();
                let inst = guard.get(id).unwrap();
                let methods: BTreeSet<String> = inst.entry.methods.iter().cloned().collect();
                steps.push(SelfCheckStep {
                    step: "worker.init".into(),
                    status: CheckStatus::Passed,
                    elapsed_ms: t0.elapsed().as_millis() as u64,
                    detail: format!("discovered {} methods", methods.len()),
                });
                (inst.entry.meta.version.clone(), methods)
            }
            Err(err) => {
                steps.push(SelfCheckStep {
                    step: "worker.init".into(),
                    status: CheckStatus::Failed,
                    elapsed_ms: t0.elapsed().as_millis() as u64,
                    detail: err.to_string(),
                });
                return Ok(SelfCheckReport {
                    plugin_id: id.to_string(),
                    version: "unknown".into(),
                    passed: 0,
                    failed: 1,
                    skipped: 0,
                    steps,
                });
            }
        };

        let mut discovered_media_id = sample_media_id.map(String::from);

        // 2. home.getSections
        if methods.contains("home.getSections") {
            let t = Instant::now();
            match self.call(
                id,
                "home.getSections",
                json!({}),
                "selfcheck-home",
                self.budget_for(id, "home.getSections"),
                CancellationToken::new(),
            ) {
                Ok(val) => {
                    if discovered_media_id.is_none() {
                        discovered_media_id = val["items"]
                            .as_array()
                            .and_then(|secs| secs.first())
                            .and_then(|s| s["items"].as_array())
                            .and_then(|items| items.first())
                            .and_then(|m| m["id"].as_str())
                            .map(String::from);
                    }
                    steps.push(SelfCheckStep {
                        step: "home.getSections".into(),
                        status: CheckStatus::Passed,
                        elapsed_ms: t.elapsed().as_millis() as u64,
                        detail: format!(
                            "returned {} sections",
                            val["items"].as_array().map(|a| a.len()).unwrap_or(0)
                        ),
                    });
                }
                Err(err) => steps.push(SelfCheckStep {
                    step: "home.getSections".into(),
                    status: CheckStatus::Failed,
                    elapsed_ms: t.elapsed().as_millis() as u64,
                    detail: err.to_string(),
                }),
            }
        } else {
            steps.push(SelfCheckStep {
                step: "home.getSections".into(),
                status: CheckStatus::Skipped,
                elapsed_ms: 0,
                detail: "capability not implemented".into(),
            });
        }

        // 3. media.getDetail + media.resolvePlayback
        if methods.contains("media.getDetail") {
            if let Some(mid) = &discovered_media_id {
                let t = Instant::now();
                match self.call(
                    id,
                    "media.getDetail",
                    json!({ "id": mid }),
                    "selfcheck-detail",
                    self.budget_for(id, "media.getDetail"),
                    CancellationToken::new(),
                ) {
                    Ok(detail) => {
                        let first_ep = detail["playlists"]
                            .as_array()
                            .and_then(|pls| pls.first())
                            .and_then(|p| p["episodes"].as_array())
                            .and_then(|eps| eps.first())
                            .and_then(|e| e["id"].as_str())
                            .map(String::from);
                        steps.push(SelfCheckStep {
                            step: "media.getDetail".into(),
                            status: CheckStatus::Passed,
                            elapsed_ms: t.elapsed().as_millis() as u64,
                            detail: format!("title={}", detail["title"].as_str().unwrap_or("")),
                        });

                        if let Some(ep_id) = first_ep {
                            let tp = Instant::now();
                            match self.call(
                                id,
                                "media.resolvePlayback",
                                json!({
                                    "mediaId": mid,
                                    "episodeId": ep_id,
                                    "reason": "play",
                                    "codecs": ["h264"]
                                }),
                                "selfcheck-play",
                                self.budget_for(id, "media.resolvePlayback"),
                                CancellationToken::new(),
                            ) {
                                Ok(pb) => steps.push(SelfCheckStep {
                                    step: "media.resolvePlayback".into(),
                                    status: CheckStatus::Passed,
                                    elapsed_ms: tp.elapsed().as_millis() as u64,
                                    detail: format!(
                                        "resolved {} streams",
                                        pb["streams"].as_array().map(|a| a.len()).unwrap_or(0)
                                    ),
                                }),
                                Err(err) => steps.push(SelfCheckStep {
                                    step: "media.resolvePlayback".into(),
                                    status: CheckStatus::Failed,
                                    elapsed_ms: tp.elapsed().as_millis() as u64,
                                    detail: err.to_string(),
                                }),
                            }
                        } else {
                            steps.push(SelfCheckStep {
                                step: "media.resolvePlayback".into(),
                                status: CheckStatus::NeedsInput,
                                elapsed_ms: 0,
                                detail: "detail returned no episodes to resolve".into(),
                            });
                        }
                    }
                    Err(err) => steps.push(SelfCheckStep {
                        step: "media.getDetail".into(),
                        status: CheckStatus::Failed,
                        elapsed_ms: t.elapsed().as_millis() as u64,
                        detail: err.to_string(),
                    }),
                }
            } else {
                steps.push(SelfCheckStep {
                    step: "media.getDetail".into(),
                    status: CheckStatus::NeedsInput,
                    elapsed_ms: 0,
                    detail: "provide sampleMediaId or implement home.getSections".into(),
                });
            }
        }

        // 4. live.getGroups (if implemented)
        if methods.contains("live.getGroups") {
            let t = Instant::now();
            match self.call(
                id,
                "live.getGroups",
                json!({}),
                "selfcheck-live",
                self.budget_for(id, "live.getGroups"),
                CancellationToken::new(),
            ) {
                Ok(groups) => steps.push(SelfCheckStep {
                    step: "live.getGroups".into(),
                    status: CheckStatus::Passed,
                    elapsed_ms: t.elapsed().as_millis() as u64,
                    detail: format!(
                        "returned {} groups",
                        groups.as_array().map(|a| a.len()).unwrap_or(0)
                    ),
                }),
                Err(err) => steps.push(SelfCheckStep {
                    step: "live.getGroups".into(),
                    status: CheckStatus::Failed,
                    elapsed_ms: t.elapsed().as_millis() as u64,
                    detail: err.to_string(),
                }),
            }
        }

        let passed = steps.iter().filter(|s| s.status == CheckStatus::Passed).count();
        let failed = steps.iter().filter(|s| s.status == CheckStatus::Failed).count();
        let skipped = steps.iter().filter(|s| s.status == CheckStatus::Skipped).count();

        Ok(SelfCheckReport {
            plugin_id: id.to_string(),
            version,
            passed,
            failed,
            skipped,
            steps,
        })
    }

    fn ensure_worker_activated(&self, id: &str) -> Result<()> {
        let (code, env, settings, endpoint, logs, kv, cookie_jar, allow_http) = {
            let mut guard = self.plugins.lock().unwrap();
            let inst = guard
                .get_mut(id)
                .ok_or_else(|| OvpError::new(ErrorCode::NotFound, format!("plugin '{id}' not found")))?;
            if inst.corrupted_raw {
                return Err(inst
                    .error
                    .clone()
                    .unwrap_or_else(|| OvpError::internal("corrupted plugin entry")));
            }
            if !inst.entry.enabled {
                return Err(OvpError::invalid(format!("plugin '{id}' is disabled")));
            }
            if inst.worker.is_some() {
                inst.last_used = Instant::now();
                return Ok(());
            }

            // Evict least-recently-used worker if pool is at capacity.
            let active_count = guard.values().filter(|p| p.worker.is_some()).count();
            if active_count >= MAX_ACTIVE_WORKERS {
                if let Some(lru_id) = guard
                    .iter()
                    .filter(|(k, p)| k.as_str() != id && p.worker.is_some())
                    .min_by_key(|(_, p)| p.last_used)
                    .map(|(k, _)| k.clone())
                {
                    if let Some(evict) = guard.get_mut(&lru_id) {
                        if let Some(w) = evict.worker.take() {
                            w.shutdown();
                        }
                    }
                }
            }

            let inst = guard.get(id).unwrap();
            let code_path = plugin_code_path(&self.root, id);
            let code = std::fs::read_to_string(&code_path)
                .map_err(|_| OvpError::new(ErrorCode::NotFound, "plugin.js not found"))?;
            let env = HostEnv {
                protocol: format!("{PROTOCOL_VERSION}.0.0"),
                app: NamedVersion {
                    name: "ovp-player".into(),
                    version: env!("CARGO_PKG_VERSION").into(),
                },
                plugin: PluginIdentity {
                    id: inst.entry.meta.id.clone(),
                    version: inst.entry.meta.version.clone(),
                },
                platform: self.platform,
                locale: "zh-CN".into(),
                features: vec![],
                media: self.capabilities.lock().unwrap().clone(),
            };
            (
                code,
                env,
                inst.entry.settings.clone(),
                inst.entry.endpoint.clone(),
                inst.logs.clone(),
                Arc::clone(&inst.kv),
                Arc::clone(&inst.cookies),
                inst.entry.meta.allow_insecure_http,
            )
        };

        let network = PluginNetwork::new(id, allow_http, self.network_hub(), cookie_jar);
        let spawned = PluginWorker::spawn(WorkerConfig {
            code,
            env,
            settings,
            endpoint,
            logs,
            network: Some(network),
            kv: Some(kv),
            tokio_handle: tokio::runtime::Handle::try_current().ok(),
        });

        let mut guard = self.plugins.lock().unwrap();
        let inst = guard
            .get_mut(id)
            .ok_or_else(|| OvpError::new(ErrorCode::NotFound, format!("plugin '{id}' not found")))?;
        match spawned {
            Ok(worker) => {
                inst.entry.methods = worker.methods.iter().cloned().collect();
                inst.worker = Some(worker);
                inst.error = None;
                inst.last_used = Instant::now();
                let _ = self.save_index_locked(&guard);
                Ok(())
            }
            Err(err) => {
                inst.error = Some(err.clone());
                Err(err)
            }
        }
    }

    fn summarize(&self, inst: &InstalledPlugin) -> PluginSummary {
        let status = if inst.error.is_some() {
            PluginStatus::Failed
        } else if !inst.entry.enabled {
            PluginStatus::Disabled
        } else if inst.worker.is_some() {
            PluginStatus::Ready
        } else {
            PluginStatus::Unloaded
        };
        PluginSummary {
            id: inst.entry.meta.id.clone(),
            meta: inst.entry.meta.clone(),
            enabled: inst.entry.enabled,
            status,
            methods: inst.entry.methods.clone(),
            origin: inst.entry.origin.clone(),
            endpoint: inst.entry.endpoint.clone(),
            revision: inst.entry.code_sha256.clone(),
            can_restore: plugin_prev_code_path(&self.root, &inst.entry.meta.id).exists(),
            error: inst.error.clone(),
        }
    }

    fn save_index_locked(&self, map: &BTreeMap<String, InstalledPlugin>) -> Result<()> {
        let entries: Vec<&IndexEntry> = map
            .values()
            .filter(|inst| !inst.corrupted_raw)
            .map(|inst| &inst.entry)
            .collect();
        let bytes =
            serde_json::to_vec_pretty(&entries).map_err(|e| OvpError::internal(e.to_string()))?;
        atomic_write(&self.root.join("index.json"), &bytes)
    }
}

fn plugin_dir(root: &PathBuf, id: &str) -> PathBuf {
    root.join("plugins").join(id)
}

fn plugin_code_path(root: &PathBuf, id: &str) -> PathBuf {
    plugin_dir(root, id).join("plugin.js")
}

fn plugin_prev_code_path(root: &PathBuf, id: &str) -> PathBuf {
    plugin_dir(root, id).join("plugin.prev.js")
}

fn plugin_kv_path(root: &PathBuf, id: &str) -> PathBuf {
    plugin_dir(root, id).join("kv.json")
}

#[cfg(test)]
mod tests {
    use super::*;

    const PLUGIN_V1: &str = r#"
        export const meta = {
            id: "demo.managed",
            name: "Managed Source",
            version: "1.0.0",
            apiVersion: 1,
            kind: "source"
        };
        export function create(host) {
            return {
                home: {
                    async getSections() {
                        return { items: [{ id: "hot", layout: "grid", items: [{ id: "m-1", title: "Alpha" }] }] };
                    }
                },
                media: {
                    async getDetail({ id }) {
                        return { id, title: "Alpha", playlists: [{ id: "main", episodes: [{ id: "ep-1", index: 0 }] }] };
                    },
                    async resolvePlayback({ episodeId }) {
                        return { streams: [{ url: "https://cdn.example/" + episodeId + ".m3u8", format: "hls" }] };
                    }
                }
            };
        }
    "#;

    const PLUGIN_V2_BROKEN: &str = r#"
        export const meta = {
            id: "demo.managed",
            name: "Managed Source",
            version: "2.0.0",
            apiVersion: 1,
            kind: "source"
        };
        export function create() {
            throw new Error("v2 broken factory");
        }
    "#;

    #[test]
    fn import_rollback_corrupt_index_isolation_deferral_and_self_check() {
        let dir = std::env::temp_dir().join(format!("ovp-mgr-test-{}", Uuid::new_v4()));
        let mgr = PluginManager::open(dir.clone(), HostPlatform::Android).unwrap();

        // 1. Import v1 -> ready + self-check passes all 4 steps!
        let s1 = mgr.import_code(PLUGIN_V1, None, false, false).unwrap();
        assert_eq!(s1.status, PluginStatus::Ready);
        let report = mgr.self_check("demo.managed", None).unwrap();
        assert_eq!(report.passed, 4);
        assert_eq!(report.failed, 0);

        // 2. Broken v2 update fails init but keeps rollback snapshot (`can_restore == true`).
        let s2 = mgr.import_code(PLUGIN_V2_BROKEN, None, false, false).unwrap();
        assert_eq!(s2.status, PluginStatus::Failed);
        assert!(s2.can_restore);

        // 3. Rollback restores v1 cleanly!
        let restored = mgr.restore_previous("demo.managed").unwrap();
        assert_eq!(restored.status, PluginStatus::Ready);
        assert_eq!(restored.meta.version, "1.0.0");

        // 4. Playback deferral blocks pending update while playing, applies once idle.
        mgr.set_active_playbacks(1);
        let v1_1 = PLUGIN_V1.replace("1.0.0", "1.1.0");
        mgr.queue_pending_update("demo.managed", v1_1, None);
        let deferred = mgr.apply_pending_updates();
        assert!(deferred.deferred);
        assert_eq!(deferred.remaining_pending, vec!["demo.managed"]);

        mgr.set_active_playbacks(0);
        let applied = mgr.apply_pending_updates();
        assert!(!applied.deferred);
        assert_eq!(applied.applied, vec!["demo.managed"]);

        // 5. Inject a corrupted entry into index.json and reload -> healthy plugin still loads!
        let idx_path = dir.join("index.json");
        let mut arr: Vec<Value> =
            serde_json::from_slice(&std::fs::read(&idx_path).unwrap()).unwrap();
        arr.push(json!({ "meta": { "id": "broken.corrupt" }, "badField": 123 }));
        atomic_write(&idx_path, &serde_json::to_vec(&arr).unwrap()).unwrap();

        let reloaded = PluginManager::open(dir.clone(), HostPlatform::Android).unwrap();
        let list = reloaded.list();
        assert_eq!(list.len(), 2);
        let healthy = list.iter().find(|p| p.id == "demo.managed").unwrap();
        let broken = list.iter().find(|p| p.id == "broken.corrupt").unwrap();
        assert_eq!(healthy.status, PluginStatus::Unloaded);
        assert_eq!(broken.status, PluginStatus::Failed);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn preview_manifest_with_base_resolves_relative_urls() {
        let dir = std::env::temp_dir().join(format!("ovp-mgr-manifest-{}", Uuid::new_v4()));
        let mgr = PluginManager::open(dir.clone(), HostPlatform::Android).unwrap();
        let manifest = r#"{
            "name": "Remote List",
            "plugins": [
                { "id": "sample.one", "name": "Sample One", "version": "1.0.1", "url": "../plugins/sample.one.js" },
                { "id": "bad id!", "name": "Bad", "version": "1.0.0", "url": "../plugins/bad.js" }
            ]
        }"#;
        let preview = mgr
            .preview_manifest_with_base(
                manifest,
                Some("https://raw.githubusercontent.com/poisonhs/HGhub-Plugin/main/manifest/manifest.json"),
                "fallback",
            )
            .unwrap();
        assert_eq!(preview.items.len(), 1);
        assert_eq!(
            preview.items[0].location,
            "https://raw.githubusercontent.com/poisonhs/HGhub-Plugin/main/plugins/sample.one.js"
        );
        assert_eq!(preview.items[0].action, "install");
        assert_eq!(preview.warnings.len(), 1);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn app_host_previews_and_batch_imports_relative_manifest_over_http() {
        use axum::routing::get;
        use axum::Router;
        use tokio::net::TcpListener;

        let js_plugin = r#"
            export const meta = {
                id: "remote.hpp",
                name: "Remote HPP",
                version: "1.0.0",
                protocol: 1,
                kind: "source"
            };
            export default function (hg) {
                return {
                    home: {
                        async getSections() { return { items: [] }; }
                    },
                    media: {
                        async getDetail({ id }) { return { id, title: "Demo", playlists: [] }; },
                        async resolvePlayback() { return { streams: [] }; }
                    }
                };
            }
        "#;
        let manifest = r#"{
            "name": "Mock HPP Repo",
            "plugins": [
                { "id": "remote.hpp", "name": "Remote HPP", "version": "1.0.0", "url": "../plugins/remote.hpp.js" }
            ]
        }"#;

        let app = Router::new()
            .route(
                "/manifest/manifest.json",
                get(move || async move { format!("\u{feff}{manifest}") }),
            )
            .route(
                "/plugins/remote.hpp.js",
                get(move || async move { js_plugin }),
            );

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });

        let dir = std::env::temp_dir().join(format!("ovp-host-import-{}", Uuid::new_v4()));
        let host = crate::AppHost::open(&dir, HostPlatform::Android).unwrap();
        host.set_strict_security(false);

        let manifest_url = format!("http://{addr}/manifest/manifest.json");
        let preview_res = host
            .dispatch("plugins.previewUrl", json!({ "url": manifest_url }))
            .await
            .unwrap();
        assert_eq!(preview_res["kind"], "manifest");
        let resolved_url = preview_res["preview"]["items"][0]["location"]
            .as_str()
            .unwrap()
            .to_string();
        assert_eq!(resolved_url, format!("http://{addr}/plugins/remote.hpp.js"));

        let import_res = host
            .dispatch(
                "plugins.importUrls",
                json!({ "urls": [resolved_url], "manifestName": "Mock HPP Repo" }),
            )
            .await
            .unwrap();
        assert_eq!(import_res["succeeded"], 1, "import_res={import_res}");
        assert_eq!(import_res["failed"], 0, "import_res={import_res}");
        let list = host.manager.list();
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].id, "remote.hpp");
        assert_eq!(list[0].status, PluginStatus::Ready);

        server.abort();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn commit_web_login_requires_same_origin_https() {
        let dir = std::env::temp_dir().join(format!("ovp-weblogin-{}", Uuid::new_v4()));
        let manager = PluginManager::open(dir.clone(), HostPlatform::Android).unwrap();
        let code = r#"
            export const meta = { id: "auth.test", name: "Auth Test", version: "1.0.0", apiVersion: 1, kind: "source" };
            export function create() { return {}; }
        "#;
        manager.import_code(code, None, false, true).unwrap();

        let cookie = ovp_net::CookieEntry {
            name: "sid".into(),
            value: "tok123".into(),
            domain: "site.example".into(),
            path: "/".into(),
            host_only: true,
            secure: true,
            http_only: true,
            expires_at: None,
        };
        let gen = manager
            .commit_web_login(
                "auth.test",
                "https://site.example/login",
                "https://site.example/home",
                vec![cookie.clone()],
            )
            .unwrap();
        assert!(!gen.is_empty());

        // Reject HTTP downgrade and cross-origin completion.
        assert!(manager
            .commit_web_login(
                "auth.test",
                "http://site.example/login",
                "http://site.example/home",
                vec![cookie.clone()],
            )
            .is_err());
        assert!(manager
            .commit_web_login(
                "auth.test",
                "https://site.example/login",
                "https://evil.example/home",
                vec![cookie],
            )
            .is_err());

        let _ = std::fs::remove_dir_all(&dir);
    }
}
