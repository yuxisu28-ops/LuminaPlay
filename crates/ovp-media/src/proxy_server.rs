//! Local loopback HTTP media proxy (`127.0.0.1:<random_port>`) powered by `axum`:
//! - Opaque session/version/resource tokens (no raw URLs/headers/keys in local URLs)
//! - Separate media (6) and image (2) semaphores with foreground preemption over prefetch
//! - Progressive streaming with Range/HEAD/206/416 and 10s upstream idle timeout
//! - Multi-level HLS rewriting, SRT -> UTF-8 WebVTT conversion, and bounded AES-CBC decryption
//! - Coalesced shared session refresh with atomic version swap (old URLs return 410 Gone)

use crate::hls::{rewrite_hls_playlist, HlsChildKind};
use crate::subtitles::{convert_srt_to_vtt, MAX_SUBTITLE_BYTES};
use crate::transform::{apply_native_transform, parse_byte_range, ByteRangeOutcome, MAX_TRANSFORM_BYTES};
use axum::body::Body;
use axum::extract::{Path, State};
use axum::http::{header, HeaderMap, HeaderValue, Method, Response, StatusCode};
use axum::routing::get;
use axum::{Json, Router};
use futures_util::StreamExt;
use ovp_model::{ErrorCode, OvpError, ResourceTransform, Result};
use ovp_net::{
    sanitize_request_headers, strip_cross_origin_credentials, NetworkSecurityPolicy,
    PolicyDnsResolver, ProxyManager, ProxyMode,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::future::Future;
use std::net::SocketAddr;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant};
use tokio::net::TcpListener;
use tokio::sync::{watch, OwnedSemaphorePermit, Semaphore};
use tokio_util::sync::CancellationToken;
use url::Url;
use uuid::Uuid;

pub const MEDIA_CONCURRENCY_LIMIT: usize = 6;
pub const IMAGE_CONCURRENCY_LIMIT: usize = 2;
pub const DEFAULT_UPSTREAM_IDLE_TIMEOUT: Duration = Duration::from_secs(10);
pub const MAX_SESSION_CACHE_BYTES: usize = 16 * 1024 * 1024;
pub const MAX_SINGLE_CACHE_ENTRY_BYTES: usize = 6 * 1024 * 1024;
pub const SESSION_CACHE_TTL: Duration = Duration::from_secs(120);
pub const HLS_PREFETCH_AHEAD: usize = 2;
pub const MAX_IMAGE_CACHE_BYTES: usize = 32 * 1024 * 1024;
pub const MAX_SINGLE_IMAGE_CACHE_BYTES: usize = 4 * 1024 * 1024;
pub const IMAGE_CACHE_TTL: Duration = Duration::from_secs(600);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ResourceKind {
    Progressive,
    HlsPlaylist,
    HlsSegment,
    HlsKey,
    Image,
    SubtitleVtt,
    SubtitleSrt,
}

#[derive(Debug, Clone)]
pub struct ResourceSpec {
    pub provider_id: String,
    pub url: String,
    pub kind: ResourceKind,
    pub headers: BTreeMap<String, String>,
    pub allow_insecure_http: bool,
    pub transform: Option<ResourceTransform>,
    pub segment_transform: Option<ResourceTransform>,
    pub key_transform: Option<ResourceTransform>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PreparedResource {
    pub session_id: String,
    pub version: u64,
    pub token: String,
    pub local_url: String,
    pub kind: ResourceKind,
}

#[derive(Clone)]
struct CachedSegment {
    bytes: Vec<u8>,
    content_type: String,
    cached_at: Instant,
}

#[derive(Default)]
struct SessionCache {
    entries: HashMap<String, CachedSegment>,
    order: VecDeque<String>,
    total_bytes: usize,
}

impl SessionCache {
    fn get(&mut self, token: &str) -> Option<CachedSegment> {
        let entry = self.entries.get(token)?;
        if entry.cached_at.elapsed() > SESSION_CACHE_TTL {
            let removed = self.entries.remove(token);
            if let Some(r) = removed {
                self.total_bytes = self.total_bytes.saturating_sub(r.bytes.len());
            }
            self.order.retain(|k| k != token);
            return None;
        }
        Some(entry.clone())
    }

    fn contains_fresh(&mut self, token: &str) -> bool {
        self.get(token).is_some()
    }

    fn insert(&mut self, token: String, entry: CachedSegment) {
        let sz = entry.bytes.len();
        if sz == 0 || sz > MAX_SINGLE_CACHE_ENTRY_BYTES {
            return;
        }
        if let Some(prev) = self.entries.remove(&token) {
            self.total_bytes = self.total_bytes.saturating_sub(prev.bytes.len());
            self.order.retain(|k| k != &token);
        }
        while self.total_bytes + sz > MAX_SESSION_CACHE_BYTES {
            let Some(oldest) = self.order.pop_front() else {
                break;
            };
            if let Some(removed) = self.entries.remove(&oldest) {
                self.total_bytes = self.total_bytes.saturating_sub(removed.bytes.len());
            }
        }
        self.total_bytes += sz;
        self.order.push_back(token.clone());
        self.entries.insert(token, entry);
    }

    fn clear(&mut self) {
        self.entries.clear();
        self.order.clear();
        self.total_bytes = 0;
    }
}

#[derive(Default)]
struct ImageByteCache {
    entries: HashMap<String, CachedSegment>,
    order: VecDeque<String>,
    total_bytes: usize,
}

impl ImageByteCache {
    fn get(&mut self, key: &str) -> Option<CachedSegment> {
        let expired = self
            .entries
            .get(key)
            .is_some_and(|e| e.cached_at.elapsed() > IMAGE_CACHE_TTL);
        if expired {
            if let Some(removed) = self.entries.remove(key) {
                self.total_bytes = self.total_bytes.saturating_sub(removed.bytes.len());
            }
            self.order.retain(|k| k != key);
            return None;
        }
        let entry = self.entries.get(key)?.clone();
        // Refresh LRU order on hit.
        if self.order.back().map(String::as_str) != Some(key) {
            self.order.retain(|k| k != key);
            self.order.push_back(key.to_string());
        }
        Some(entry)
    }

    fn insert(&mut self, key: String, entry: CachedSegment) {
        let sz = entry.bytes.len();
        if sz == 0 || sz > MAX_SINGLE_IMAGE_CACHE_BYTES {
            return;
        }
        if let Some(prev) = self.entries.remove(&key) {
            self.total_bytes = self.total_bytes.saturating_sub(prev.bytes.len());
            self.order.retain(|k| k != &key);
        }
        while self.total_bytes + sz > MAX_IMAGE_CACHE_BYTES {
            let Some(oldest) = self.order.pop_front() else {
                break;
            };
            if let Some(removed) = self.entries.remove(&oldest) {
                self.total_bytes = self.total_bytes.saturating_sub(removed.bytes.len());
            }
        }
        self.total_bytes += sz;
        self.order.push_back(key.clone());
        self.entries.insert(key, entry);
    }

    fn clear(&mut self) {
        self.entries.clear();
        self.order.clear();
        self.total_bytes = 0;
    }
}

fn image_cache_key(spec: &ResourceSpec) -> String {
    let headers_part = spec
        .headers
        .iter()
        .map(|(k, v)| format!("{}={}", k.to_ascii_lowercase(), v))
        .collect::<Vec<_>>()
        .join("\n");
    let transform_part = spec
        .transform
        .as_ref()
        .and_then(|t| serde_json::to_string(t).ok())
        .unwrap_or_default();
    format!(
        "{}\0{}\0{}\0{}",
        spec.provider_id, spec.url, headers_part, transform_part
    )
}

struct SessionState {
    version: u64,
    resources: HashMap<String, ResourceSpec>,
    hls_segments: Vec<String>,
    cache: Arc<Mutex<SessionCache>>,
    cancel: CancellationToken,
    prefetch_cancel: CancellationToken,
}

const DEFAULT_MEDIA_USER_AGENT: &str =
    "Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36";

fn ext_for_kind(kind: ResourceKind) -> &'static str {
    match kind {
        ResourceKind::HlsPlaylist => ".m3u8",
        ResourceKind::HlsSegment => ".ts",
        ResourceKind::HlsKey => ".key",
        ResourceKind::SubtitleVtt | ResourceKind::SubtitleSrt => ".vtt",
        ResourceKind::Progressive | ResourceKind::Image => "",
    }
}

fn format_local_url(
    base_url: &str,
    session_id: &str,
    version: u64,
    token: &str,
    kind: ResourceKind,
) -> String {
    format!(
        "{base_url}/s/{session_id}/{version}/{token}{}",
        ext_for_kind(kind)
    )
}

fn format_error_chain(err: &(dyn std::error::Error + 'static)) -> String {
    let mut parts = vec![err.to_string()];
    let mut current = err.source();
    let mut depth = 0;
    while let Some(source) = current {
        if depth >= 5 {
            break;
        }
        parts.push(source.to_string());
        current = source.source();
        depth += 1;
    }
    parts.join(" -> ")
}

struct ProxyInner {
    base_url: String,
    policy: Mutex<NetworkSecurityPolicy>,
    proxy_manager: Arc<ProxyManager>,
    clients: Mutex<HashMap<(u64, bool, bool, bool), reqwest::Client>>,
    active_hosts: Arc<RwLock<HashSet<String>>>,
    image_cache: Mutex<ImageByteCache>,
    idle_timeout: Duration,
    sessions: Mutex<HashMap<String, SessionState>>,
    refreshing: Mutex<HashMap<(String, u64), watch::Receiver<Option<Result<u64>>>>>,
    media_sem: Arc<Semaphore>,
    image_sem: Arc<Semaphore>,
    foreground_active: AtomicUsize,
}

impl ProxyInner {
    fn register_active_host(&self, host: &str) {
        let lower = host.trim_end_matches('.').to_ascii_lowercase();
        if lower.is_empty() {
            return;
        }
        let mut guard = self.active_hosts.write().unwrap();
        if guard.len() > 4096 {
            guard.clear();
        }
        guard.insert(lower);
    }

    fn client_for(&self, policy: NetworkSecurityPolicy, is_loopback: bool) -> Result<reqwest::Client> {
        self.client_for_inner(policy, is_loopback, false)
    }

    fn client_for_http1(&self, policy: NetworkSecurityPolicy, is_loopback: bool) -> Result<reqwest::Client> {
        self.client_for_inner(policy, is_loopback, true)
    }

    fn client_for_inner(
        &self,
        policy: NetworkSecurityPolicy,
        is_loopback: bool,
        http1_only: bool,
    ) -> Result<reqwest::Client> {
        let gen = self.proxy_manager.effective_generation();
        let key = (gen, policy.strict_private_block, is_loopback, http1_only);
        {
            let guard = self.clients.lock().unwrap();
            if let Some(client) = guard.get(&key) {
                return Ok(client.clone());
            }
        }

        let proxy_cfg = self.proxy_manager.get();
        let mut builder = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .referer(false)
            .connect_timeout(Duration::from_secs(10))
            .pool_idle_timeout(Duration::from_secs(90))
            .pool_max_idle_per_host(12)
            .tcp_nodelay(true);
        if http1_only {
            builder = builder.http1_only();
        } else {
            builder = builder.http2_adaptive_window(true);
        }
        if is_loopback {
            builder = builder.no_proxy();
        } else {
            let resolver = Arc::new(PolicyDnsResolver::new(
                policy.strict_private_block,
                proxy_cfg.mode,
                proxy_cfg.configured_proxy_host(),
                Arc::clone(&self.active_hosts),
            ));
            builder = proxy_cfg.apply_to_builder(builder)?.dns_resolver(resolver);
        }
        let built = builder
            .build()
            .map_err(|e| OvpError::new(ErrorCode::Network, format_error_chain(&e)))?;

        let mut guard = self.clients.lock().unwrap();
        guard.retain(|(g, _, _, _), _| *g == gen);
        let entry = guard.entry(key).or_insert_with(|| built.clone());
        Ok(entry.clone())
    }

    fn register_child(
        &self,
        session_id: &str,
        version: u64,
        spec: ResourceSpec,
    ) -> Result<String> {
        let mut sessions = self.sessions.lock().unwrap();
        let sess = sessions
            .get_mut(session_id)
            .ok_or_else(|| OvpError::new(ErrorCode::NotFound, "media session released"))?;
        if sess.version != version {
            return Err(OvpError::invalid("media session version superseded"));
        }
        let kind = spec.kind;
        let token = Uuid::new_v4().simple().to_string();
        if kind == ResourceKind::HlsSegment {
            sess.hls_segments.push(token.clone());
        }
        sess.resources.insert(token.clone(), spec);
        Ok(format_local_url(&self.base_url, session_id, version, &token, kind))
    }
}

pub struct MediaProxy {
    addr: SocketAddr,
    shutdown: CancellationToken,
    inner: Arc<ProxyInner>,
}

impl MediaProxy {
    pub async fn start(strict_security: bool) -> Result<Self> {
        Self::start_with_options(
            strict_security,
            DEFAULT_UPSTREAM_IDLE_TIMEOUT,
            Arc::new(ProxyManager::new()),
        )
        .await
    }

    pub async fn start_with_proxy(
        strict_security: bool,
        proxy_manager: Arc<ProxyManager>,
    ) -> Result<Self> {
        Self::start_with_options(strict_security, DEFAULT_UPSTREAM_IDLE_TIMEOUT, proxy_manager).await
    }

    pub async fn start_with_idle_timeout(
        strict_security: bool,
        idle_timeout: Duration,
    ) -> Result<Self> {
        Self::start_with_options(strict_security, idle_timeout, Arc::new(ProxyManager::new())).await
    }

    pub async fn start_with_options(
        strict_security: bool,
        idle_timeout: Duration,
        proxy_manager: Arc<ProxyManager>,
    ) -> Result<Self> {
        let listener = TcpListener::bind("127.0.0.1:0")
            .await
            .map_err(|e| OvpError::internal(format!("failed to bind media proxy: {e}")))?;
        let addr = listener
            .local_addr()
            .map_err(|e| OvpError::internal(e.to_string()))?;
        let base_url = format!("http://{addr}");
        let shutdown = CancellationToken::new();

        let inner = Arc::new(ProxyInner {
            base_url,
            policy: Mutex::new(NetworkSecurityPolicy {
                strict_private_block: strict_security,
            }),
            proxy_manager,
            clients: Mutex::new(HashMap::new()),
            active_hosts: Arc::new(RwLock::new(HashSet::new())),
            image_cache: Mutex::new(ImageByteCache::default()),
            idle_timeout,
            sessions: Mutex::new(HashMap::new()),
            refreshing: Mutex::new(HashMap::new()),
            media_sem: Arc::new(Semaphore::new(MEDIA_CONCURRENCY_LIMIT)),
            image_sem: Arc::new(Semaphore::new(IMAGE_CONCURRENCY_LIMIT)),
            foreground_active: AtomicUsize::new(0),
        });

        let app = Router::new()
            .route("/health", get(health_handler))
            .route("/smoke", get(smoke_handler))
            .route("/s/:session_id/:version/:token", get(serve_resource).head(serve_resource))
            .with_state(Arc::clone(&inner));

        let token = shutdown.clone();
        tokio::spawn(async move {
            let _ = axum::serve(listener, app)
                .with_graceful_shutdown(async move { token.cancelled().await })
                .await;
        });

        Ok(Self {
            addr,
            shutdown,
            inner,
        })
    }

    pub fn addr(&self) -> SocketAddr {
        self.addr
    }

    pub fn port(&self) -> u16 {
        self.addr.port()
    }

    pub fn base_url(&self) -> &str {
        &self.inner.base_url
    }

    pub fn set_strict_security(&self, strict: bool) {
        self.inner.policy.lock().unwrap().strict_private_block = strict;
    }

    pub fn available_media_permits(&self) -> usize {
        self.inner.media_sem.available_permits()
    }

    pub fn available_image_permits(&self) -> usize {
        self.inner.image_sem.available_permits()
    }

    /// Creates a new opaque playback/image session at version 1 and registers initial resources.
    pub fn create_session(&self, resources: Vec<ResourceSpec>) -> (String, u64, Vec<PreparedResource>) {
        let session_id = Uuid::new_v4().simple().to_string();
        let version = 1u64;
        let mut map = HashMap::new();
        let mut prepared = Vec::with_capacity(resources.len());

        for spec in resources {
            let token = Uuid::new_v4().simple().to_string();
            let local_url =
                format_local_url(&self.inner.base_url, &session_id, version, &token, spec.kind);
            prepared.push(PreparedResource {
                session_id: session_id.clone(),
                version,
                token: token.clone(),
                local_url,
                kind: spec.kind,
            });
            map.insert(token, spec);
        }

        self.inner.sessions.lock().unwrap().insert(
            session_id.clone(),
            SessionState {
                version,
                resources: map,
                hls_segments: Vec::new(),
                cache: Arc::new(Mutex::new(SessionCache::default())),
                cancel: CancellationToken::new(),
                prefetch_cancel: CancellationToken::new(),
            },
        );
        (session_id, version, prepared)
    }

    /// Warms an HLS session by fetching & rewriting its root playlist and
    /// prefetching the first `HLS_PREFETCH_AHEAD` segments into the bounded session cache.
    pub async fn preload_session(&self, session_id: &str) -> Result<bool> {
        let (version, playlist_spec, cancel) = {
            let sessions = self.inner.sessions.lock().unwrap();
            let Some(sess) = sessions.get(session_id) else {
                return Ok(false);
            };
            let Some(spec) = sess
                .resources
                .values()
                .find(|s| s.kind == ResourceKind::HlsPlaylist)
                .cloned()
            else {
                return Ok(false);
            };
            (sess.version, spec, sess.cancel.clone())
        };
        let policy = *self.inner.policy.lock().unwrap();
        let resp = proxy_hls_playlist(
            &self.inner,
            session_id,
            version,
            &playlist_spec,
            policy,
            false,
            cancel,
        )
        .await;
        if !resp.status().is_success() {
            return Ok(false);
        }
        let first_tokens = {
            let sessions = self.inner.sessions.lock().unwrap();
            sessions
                .get(session_id)
                .map(|s| s.hls_segments.iter().take(HLS_PREFETCH_AHEAD).cloned().collect::<Vec<_>>())
                .unwrap_or_default()
        };
        for tok in first_tokens {
            spawn_hls_prefetch(Arc::clone(&self.inner), session_id.to_string(), version, tok);
        }
        Ok(true)
    }

    /// Releases a session, cancelling all in-flight transfers and reclaiming its resource map.
    pub fn release_session(&self, session_id: &str) {
        if let Some(sess) = self.inner.sessions.lock().unwrap().remove(session_id) {
            sess.cancel.cancel();
            sess.prefetch_cancel.cancel();
        }
    }

    /// Coalesced shared refresh for `(session_id, expected_version)`:
    /// Multiple concurrent callers share ONE `refresh_fn` execution. On success,
    /// the session's version atomically increments (`v -> v + 1`) and all old-version URLs
    /// immediately return `410 Gone`.
    pub async fn refresh_session_shared<F, Fut>(
        &self,
        session_id: &str,
        expected_version: u64,
        refresh_fn: F,
    ) -> Result<(u64, Vec<PreparedResource>)>
    where
        F: FnOnce() -> Fut,
        Fut: Future<Output = Result<Vec<ResourceSpec>>>,
    {
        let key = (session_id.to_string(), expected_version);
        let (is_leader, mut rx, tx_opt) = {
            let mut inflight = self.inner.refreshing.lock().unwrap();
            if let Some(existing_rx) = inflight.get(&key) {
                (false, existing_rx.clone(), None)
            } else {
                let (tx, rx) = watch::channel(None);
                inflight.insert(key.clone(), rx.clone());
                (true, rx, Some(tx))
            }
        };

        if is_leader {
            let tx = tx_opt.unwrap();
            let outcome = match refresh_fn().await {
                Ok(new_resources) => {
                    let mut sessions = self.inner.sessions.lock().unwrap();
                    match sessions.get_mut(session_id) {
                        Some(sess) if sess.version == expected_version => {
                            let next_ver = expected_version + 1;
                            let mut map = HashMap::new();
                            let mut prepared = Vec::with_capacity(new_resources.len());
                            for spec in new_resources {
                                let token = Uuid::new_v4().simple().to_string();
                                let local_url = format_local_url(
                                    &self.inner.base_url,
                                    session_id,
                                    next_ver,
                                    &token,
                                    spec.kind,
                                );
                                prepared.push(PreparedResource {
                                    session_id: session_id.to_string(),
                                    version: next_ver,
                                    token: token.clone(),
                                    local_url,
                                    kind: spec.kind,
                                });
                                map.insert(token, spec);
                            }
                            sess.version = next_ver;
                            sess.resources = map;
                            sess.hls_segments.clear();
                            sess.cache.lock().unwrap().clear();
                            sess.prefetch_cancel.cancel();
                            sess.prefetch_cancel = CancellationToken::new();
                            let _ = tx.send(Some(Ok(next_ver)));
                            Ok((next_ver, prepared))
                        }
                        Some(_) => {
                            let err = OvpError::invalid("session version already refreshed");
                            let _ = tx.send(Some(Err(err.clone())));
                            Err(err)
                        }
                        None => {
                            let err = OvpError::new(ErrorCode::NotFound, "session released");
                            let _ = tx.send(Some(Err(err.clone())));
                            Err(err)
                        }
                    }
                }
                Err(err) => {
                    let _ = tx.send(Some(Err(err.clone())));
                    Err(err)
                }
            };
            self.inner.refreshing.lock().unwrap().remove(&key);
            return outcome;
        }

        // Waiter: await leader completion.
        loop {
            if let Some(done) = rx.borrow().clone() {
                let new_ver = done?;
                let sessions = self.inner.sessions.lock().unwrap();
                let sess = sessions
                    .get(session_id)
                    .ok_or_else(|| OvpError::new(ErrorCode::NotFound, "session released"))?;
                let prepared = sess
                    .resources
                    .iter()
                    .map(|(tok, spec)| PreparedResource {
                        session_id: session_id.to_string(),
                        version: new_ver,
                        token: tok.clone(),
                        local_url: format_local_url(
                            &self.inner.base_url,
                            session_id,
                            new_ver,
                            tok,
                            spec.kind,
                        ),
                        kind: spec.kind,
                    })
                    .collect();
                return Ok((new_ver, prepared));
            }
            if rx.changed().await.is_err() {
                return Err(OvpError::internal("shared session refresh aborted"));
            }
        }
    }

    pub fn clear_image_cache(&self) {
        self.inner.image_cache.lock().unwrap().clear();
    }

    pub fn stop(&self) {
        self.shutdown.cancel();
        let mut sessions = self.inner.sessions.lock().unwrap();
        for (_, sess) in sessions.drain() {
            sess.cancel.cancel();
            sess.prefetch_cancel.cancel();
        }
        self.inner.image_cache.lock().unwrap().clear();
    }
}

async fn health_handler() -> Json<Value> {
    Json(json!({ "status": "ok", "service": "ovp-media" }))
}

async fn smoke_handler() -> &'static str {
    "ovp-loopback-ok"
}

struct ForegroundGuard {
    counter: Arc<ProxyInner>,
}

impl Drop for ForegroundGuard {
    fn drop(&mut self) {
        self.counter.foreground_active.fetch_sub(1, Ordering::AcqRel);
    }
}

async fn serve_resource(
    State(inner): State<Arc<ProxyInner>>,
    method: Method,
    Path((session_id, version, token)): Path<(String, u64, String)>,
    req_headers: HeaderMap,
) -> Response<Body> {
    let (spec, session_cancel, session_cache, next_prefetch_tokens) = {
        let sessions = inner.sessions.lock().unwrap();
        let Some(sess) = sessions.get(&session_id) else {
            return plain_error(StatusCode::GONE, "media session released");
        };
        if sess.version != version {
            return plain_error(StatusCode::GONE, "media session version superseded");
        }
        let lookup_token = token.split('.').next().unwrap_or(&token);
        let Some(spec) = sess.resources.get(lookup_token).cloned() else {
            return plain_error(StatusCode::NOT_FOUND, "unknown resource token");
        };
        // Foreground non-segment requests cancel speculative prefetch.
        if spec.kind != ResourceKind::HlsSegment {
            sess.prefetch_cancel.cancel();
        }
        let next_tokens = if spec.kind == ResourceKind::HlsSegment {
            if let Some(pos) = sess.hls_segments.iter().position(|t| t == lookup_token) {
                sess.hls_segments
                    .iter()
                    .skip(pos + 1)
                    .take(HLS_PREFETCH_AHEAD)
                    .cloned()
                    .collect::<Vec<_>>()
            } else {
                Vec::new()
            }
        } else {
            Vec::new()
        };
        (
            spec,
            sess.cancel.clone(),
            Arc::clone(&sess.cache),
            next_tokens,
        )
    };

    let lookup_token = token.split('.').next().unwrap_or(&token).to_string();

    // Serve warmed HLS segment straight from bounded session cache when available.
    if spec.kind == ResourceKind::HlsSegment {
        let cached_hit = { session_cache.lock().unwrap().get(&lookup_token) };
        if let Some(hit) = cached_hit {
            for next_tok in next_prefetch_tokens {
                spawn_hls_prefetch(Arc::clone(&inner), session_id.clone(), version, next_tok);
            }
            return respond_with_byte_range(
                hit.bytes,
                &hit.content_type,
                method == Method::HEAD,
                req_headers.get(header::RANGE).and_then(|v| v.to_str().ok()),
            );
        }
        for next_tok in next_prefetch_tokens {
            spawn_hls_prefetch(Arc::clone(&inner), session_id.clone(), version, next_tok);
        }
    }

    let is_image = spec.kind == ResourceKind::Image;
    let is_head = method == Method::HEAD;
    let range_header = req_headers
        .get(header::RANGE)
        .and_then(|v| v.to_str().ok())
        .map(String::from);
    let if_range_header = req_headers
        .get(header::IF_RANGE)
        .and_then(|v| v.to_str().ok())
        .map(String::from);

    let img_cache_key = if is_image {
        let key = image_cache_key(&spec);
        let hit = { inner.image_cache.lock().unwrap().get(&key) };
        if let Some(hit) = hit {
            return respond_with_byte_range_cached(
                hit.bytes,
                &hit.content_type,
                is_head,
                range_header.as_deref(),
                Some("private, max-age=600"),
            );
        }
        Some(key)
    } else {
        None
    };

    let sem = if is_image {
        Arc::clone(&inner.image_sem)
    } else {
        Arc::clone(&inner.media_sem)
    };
    let permit = match sem.acquire_owned().await {
        Ok(p) => p,
        Err(_) => return plain_error(StatusCode::SERVICE_UNAVAILABLE, "semaphore closed"),
    };

    let _fg_guard = if !is_image {
        inner.foreground_active.fetch_add(1, Ordering::AcqRel);
        Some(ForegroundGuard {
            counter: Arc::clone(&inner),
        })
    } else {
        None
    };

    let policy = *inner.policy.lock().unwrap();

    match spec.kind {
        ResourceKind::Progressive | ResourceKind::HlsSegment if spec.transform.is_none() => {
            proxy_streaming(
                &spec,
                policy,
                &inner,
                is_head,
                range_header.as_deref(),
                if_range_header.as_deref(),
                inner.idle_timeout,
                session_cancel,
                permit,
            )
            .await
        }
        ResourceKind::HlsPlaylist => {
            proxy_hls_playlist(&inner, &session_id, version, &spec, policy, is_head, session_cancel)
                .await
        }
        ResourceKind::SubtitleSrt => {
            proxy_srt_as_vtt(
                &spec,
                policy,
                &inner,
                is_head,
                range_header.as_deref(),
                session_cancel,
            )
            .await
        }
        _ => {
            // Bounded media segment, key, image, VTT, or transformed progressive slice.
            proxy_bounded_resource(
                &spec,
                policy,
                &inner,
                is_head,
                range_header.as_deref(),
                session_cancel,
                img_cache_key,
            )
            .await
        }
    }
}

async fn send_upstream_with_redirects(
    spec: &ResourceSpec,
    policy: NetworkSecurityPolicy,
    inner: &ProxyInner,
    method: Method,
    extra_range: Option<&str>,
    extra_if_range: Option<&str>,
    cancel: &CancellationToken,
) -> Result<(reqwest::Response, Url)> {
    let mut current_url = policy.validate_url(&spec.url, spec.allow_insecure_http)?;
    let mut headers = sanitize_request_headers(&spec.headers);
    let proxy_cfg = inner.proxy_manager.get();

    for hop in 0..=ovp_net::MAX_REDIRECTS {
        current_url.set_fragment(None);
        let is_loopback = matches!(
            current_url.host_str(),
            Some("127.0.0.1" | "localhost" | "::1" | "[::1]")
        );
        if let Some(host) = current_url.host_str() {
            inner.register_active_host(host);
        }

        if is_loopback {
            let _ = policy.resolve_and_pin(&current_url).await?;
        } else if proxy_cfg.mode == ProxyMode::System && policy.strict_private_block {
            let _ = policy.resolve_and_pin(&current_url).await?;
        }

        let build_req = |c: &reqwest::Client| {
            let mut req = c.request(method.clone(), current_url.clone());
            let mut has_ua = false;
            for (k, v) in &headers {
                if k.eq_ignore_ascii_case("user-agent") {
                    has_ua = true;
                }
                req = req.header(k.as_str(), v.as_str());
            }
            if !has_ua {
                req = req.header(header::USER_AGENT, DEFAULT_MEDIA_USER_AGENT);
            }
            if let Some(r) = extra_range {
                req = req.header(header::RANGE, r);
            }
            if let Some(ir) = extra_if_range {
                req = req.header(header::IF_RANGE, ir);
            }
            req
        };

        let client = inner.client_for(policy, is_loopback)?;
        let first_attempt = tokio::select! {
            _ = cancel.cancelled() => return Err(OvpError::new(ErrorCode::Cancelled, "media request cancelled")),
            r = build_req(&client).send() => r,
        };
        let resp = match first_attempt {
            Ok(r) => r,
            Err(err)
                if ovp_net::is_tls_or_h2_retryable_error(&err) && !cancel.is_cancelled() =>
            {
                inner.proxy_manager.refresh_system_proxy();
                let h1_client = inner.client_for_http1(policy, is_loopback)?;
                tokio::select! {
                    _ = cancel.cancelled() => return Err(OvpError::new(ErrorCode::Cancelled, "media request cancelled")),
                    r = build_req(&h1_client).send() => r.map_err(|e| OvpError::new(ErrorCode::Network, format_error_chain(&e)))?,
                }
            }
            Err(e) => return Err(OvpError::new(ErrorCode::Network, format_error_chain(&e))),
        };

        if resp.status().is_redirection() {
            if let Some(loc) = resp.headers().get(header::LOCATION).and_then(|v| v.to_str().ok()) {
                if hop >= ovp_net::MAX_REDIRECTS {
                    return Err(OvpError::new(ErrorCode::Network, "too many redirects"));
                }
                let next_raw = current_url
                    .join(loc)
                    .map_err(|_| OvpError::invalid("invalid redirect location"))?;
                if current_url.scheme() == "https" && next_raw.scheme() == "http" {
                    return Err(OvpError::invalid("HTTPS -> HTTP redirect blocked"));
                }
                let next_url = policy.validate_url(next_raw.as_str(), spec.allow_insecure_http)?;
                if next_url.origin() != current_url.origin() {
                    strip_cross_origin_credentials(&mut headers);
                }
                current_url = next_url;
                continue;
            }
        }
        return Ok((resp, current_url));
    }

    Err(OvpError::new(ErrorCode::Network, "redirect loop exhausted"))
}

#[allow(clippy::too_many_arguments)]
async fn proxy_streaming(
    spec: &ResourceSpec,
    policy: NetworkSecurityPolicy,
    inner: &ProxyInner,
    is_head: bool,
    range_header: Option<&str>,
    if_range_header: Option<&str>,
    idle_timeout: Duration,
    cancel: CancellationToken,
    permit: OwnedSemaphorePermit,
) -> Response<Body> {
    let method = if is_head { Method::HEAD } else { Method::GET };
    let (resp, _final_url) = match send_upstream_with_redirects(
        spec,
        policy,
        inner,
        method,
        range_header,
        if_range_header,
        &cancel,
    )
    .await
    {
        Ok(r) => r,
        Err(e) => return plain_error(StatusCode::BAD_GATEWAY, &e.message),
    };

    let status = StatusCode::from_u16(resp.status().as_u16()).unwrap_or(StatusCode::BAD_GATEWAY);
    let mut builder = Response::builder().status(status);
    for hdr_name in [
        header::CONTENT_TYPE,
        header::CONTENT_LENGTH,
        header::CONTENT_RANGE,
        header::ACCEPT_RANGES,
        header::ETAG,
        header::LAST_MODIFIED,
    ] {
        if let Some(val) = resp.headers().get(&hdr_name) {
            builder = builder.header(hdr_name, val.clone());
        }
    }

    if is_head {
        drop(permit);
        return builder.body(Body::empty()).unwrap();
    }

    // Stream upstream chunks with bounded per-chunk idle timeout, releasing permit on finish/stall/cancel.
    let upstream_stream = resp.bytes_stream();
    let idle_guarded = futures_util::stream::unfold(
        (upstream_stream, cancel, idle_timeout, Some(permit)),
        |(mut stream, cancel, timeout, permit)| async move {
            let next_item = tokio::select! {
                _ = cancel.cancelled() => {
                    drop(permit);
                    return None;
                }
                res = tokio::time::timeout(timeout, stream.next()) => res,
            };
            match next_item {
                Ok(Some(Ok(chunk))) => Some((Ok::<_, std::io::Error>(chunk), (stream, cancel, timeout, permit))),
                Ok(Some(Err(e))) => {
                    drop(permit);
                    Some((
                        Err(std::io::Error::other(e.to_string())),
                        (stream, cancel, timeout, None),
                    ))
                }
                Ok(None) => {
                    drop(permit);
                    None
                }
                Err(_) => {
                    // Upstream went silent beyond idle_timeout: abort response and free permit!
                    drop(permit);
                    Some((
                        Err(std::io::Error::new(
                            std::io::ErrorKind::TimedOut,
                            "upstream media stream idle timeout",
                        )),
                        (stream, cancel, timeout, None),
                    ))
                }
            }
        },
    );

    builder.body(Body::from_stream(idle_guarded)).unwrap()
}

async fn read_bounded_bytes(
    resp: reqwest::Response,
    max_bytes: usize,
    cancel: &CancellationToken,
) -> Result<Vec<u8>> {
    let mut buf = Vec::new();
    let mut stream = resp.bytes_stream();
    while let Some(chunk_res) = tokio::select! {
        _ = cancel.cancelled() => return Err(OvpError::new(ErrorCode::Cancelled, "cancelled")),
        next = stream.next() => next,
    } {
        let chunk = chunk_res.map_err(|e| OvpError::new(ErrorCode::Network, e.to_string()))?;
        if buf.len() + chunk.len() > max_bytes {
            return Err(OvpError::invalid(format!(
                "resource exceeded {max_bytes} byte cap"
            )));
        }
        buf.extend_from_slice(&chunk);
    }
    Ok(buf)
}

async fn proxy_hls_playlist(
    inner: &ProxyInner,
    session_id: &str,
    version: u64,
    spec: &ResourceSpec,
    policy: NetworkSecurityPolicy,
    is_head: bool,
    cancel: CancellationToken,
) -> Response<Body> {
    let (resp, final_url) = match send_upstream_with_redirects(
        spec,
        policy,
        inner,
        Method::GET,
        None,
        None,
        &cancel,
    )
    .await {
            Ok(r) => r,
            Err(e) => return plain_error(StatusCode::BAD_GATEWAY, &e.message),
        };
    if !resp.status().is_success() {
        return plain_error(
            StatusCode::from_u16(resp.status().as_u16()).unwrap_or(StatusCode::BAD_GATEWAY),
            "upstream playlist request failed",
        );
    }
    let raw = match read_bounded_bytes(resp, MAX_TRANSFORM_BYTES, &cancel).await {
        Ok(b) => b,
        Err(e) => return plain_error(StatusCode::BAD_GATEWAY, &e.message),
    };
    let decoded_bytes = match &spec.transform {
        Some(tf) => match apply_native_transform(tf, &raw) {
            Ok(b) => b,
            Err(e) => return plain_error(StatusCode::BAD_GATEWAY, &e.message),
        },
        None => raw,
    };
    let text = match String::from_utf8(decoded_bytes) {
        Ok(s) => s,
        Err(_) => return plain_error(StatusCode::BAD_GATEWAY, "HLS playlist is not UTF-8"),
    };

    let rewritten = match rewrite_hls_playlist(
        &text,
        &final_url,
        spec.segment_transform.is_some(),
        |child_url, child_kind| {
            let child_parsed = Url::parse(&child_url)
                .map_err(|_| OvpError::invalid("invalid rewritten HLS child URL"))?;
            let mut child_headers = spec.headers.clone();
            if child_parsed.origin() != final_url.origin() {
                strip_cross_origin_credentials(&mut child_headers);
            }
            let (kind, transform) = match child_kind {
                HlsChildKind::Playlist => (ResourceKind::HlsPlaylist, spec.transform.clone()),
                HlsChildKind::Key => (ResourceKind::HlsKey, spec.key_transform.clone()),
                HlsChildKind::Segment | HlsChildKind::Map => {
                    (ResourceKind::HlsSegment, spec.segment_transform.clone())
                }
                HlsChildKind::Subtitle => (ResourceKind::SubtitleVtt, None),
            };
            inner.register_child(
                session_id,
                version,
                ResourceSpec {
                    provider_id: spec.provider_id.clone(),
                    url: child_url,
                    kind,
                    headers: child_headers,
                    allow_insecure_http: spec.allow_insecure_http,
                    transform,
                    segment_transform: spec.segment_transform.clone(),
                    key_transform: spec.key_transform.clone(),
                },
            )
        },
    ) {
        Ok(s) => s,
        Err(e) => return plain_error(StatusCode::UNPROCESSABLE_ENTITY, &e.message),
    };

    let bytes = rewritten.into_bytes();
    let builder = Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, "application/vnd.apple.mpegurl; charset=utf-8")
        .header(header::CONTENT_LENGTH, bytes.len().to_string());
    if is_head {
        builder.body(Body::empty()).unwrap()
    } else {
        builder.body(Body::from(bytes)).unwrap()
    }
}

async fn proxy_srt_as_vtt(
    spec: &ResourceSpec,
    policy: NetworkSecurityPolicy,
    inner: &ProxyInner,
    is_head: bool,
    range_header: Option<&str>,
    cancel: CancellationToken,
) -> Response<Body> {
    let (resp, _final_url) = match send_upstream_with_redirects(
        spec,
        policy,
        inner,
        Method::GET,
        None,
        None,
        &cancel,
    )
    .await {
            Ok(r) => r,
            Err(e) => return plain_error(StatusCode::BAD_GATEWAY, &e.message),
        };
    if !resp.status().is_success() {
        return plain_error(
            StatusCode::from_u16(resp.status().as_u16()).unwrap_or(StatusCode::BAD_GATEWAY),
            "upstream SRT subtitle failed",
        );
    }
    let charset = resp
        .headers()
        .get(header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .and_then(extract_charset);

    let raw = match read_bounded_bytes(resp, MAX_SUBTITLE_BYTES, &cancel).await {
        Ok(b) => b,
        Err(e) => return plain_error(StatusCode::BAD_GATEWAY, &e.message),
    };
    let vtt = match convert_srt_to_vtt(&raw, charset.as_deref()) {
        Ok(b) => b,
        Err(e) => return plain_error(StatusCode::UNPROCESSABLE_ENTITY, &e.message),
    };

    respond_with_byte_range(vtt, "text/vtt; charset=utf-8", is_head, range_header)
}

async fn proxy_bounded_resource(
    spec: &ResourceSpec,
    policy: NetworkSecurityPolicy,
    inner: &ProxyInner,
    is_head: bool,
    range_header: Option<&str>,
    cancel: CancellationToken,
    img_cache_key: Option<String>,
) -> Response<Body> {
    let (resp, _final_url) = match send_upstream_with_redirects(
        spec,
        policy,
        inner,
        Method::GET,
        None,
        None,
        &cancel,
    )
    .await {
            Ok(r) => r,
            Err(e) => return plain_error(StatusCode::BAD_GATEWAY, &e.message),
        };
    if !resp.status().is_success() {
        return plain_error(
            StatusCode::from_u16(resp.status().as_u16()).unwrap_or(StatusCode::BAD_GATEWAY),
            "upstream resource request failed",
        );
    }
    let content_type = resp
        .headers()
        .get(header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("application/octet-stream")
        .to_string();

    let raw = match read_bounded_bytes(resp, MAX_TRANSFORM_BYTES, &cancel).await {
        Ok(b) => b,
        Err(e) => return plain_error(StatusCode::BAD_GATEWAY, &e.message),
    };
    let final_bytes = match &spec.transform {
        Some(tf) => match apply_native_transform(tf, &raw) {
            Ok(b) => b,
            Err(e) => return plain_error(StatusCode::BAD_GATEWAY, &e.message),
        },
        None => raw,
    };

    let cache_control = if let Some(key) = img_cache_key {
        inner.image_cache.lock().unwrap().insert(
            key,
            CachedSegment {
                bytes: final_bytes.clone(),
                content_type: content_type.clone(),
                cached_at: Instant::now(),
            },
        );
        Some("private, max-age=600")
    } else {
        None
    };

    respond_with_byte_range_cached(final_bytes, &content_type, is_head, range_header, cache_control)
}

fn respond_with_byte_range(
    bytes: Vec<u8>,
    content_type: &str,
    is_head: bool,
    range_header: Option<&str>,
) -> Response<Body> {
    respond_with_byte_range_cached(bytes, content_type, is_head, range_header, None)
}

fn respond_with_byte_range_cached(
    bytes: Vec<u8>,
    content_type: &str,
    is_head: bool,
    range_header: Option<&str>,
    cache_control: Option<&str>,
) -> Response<Body> {
    let total = bytes.len();
    match parse_byte_range(range_header, total) {
        ByteRangeOutcome::Full => {
            let mut b = Response::builder()
                .status(StatusCode::OK)
                .header(header::CONTENT_TYPE, content_type)
                .header(header::ACCEPT_RANGES, "bytes")
                .header(header::CONTENT_LENGTH, total.to_string());
            if let Some(cc) = cache_control {
                b = b.header(header::CACHE_CONTROL, cc);
            }
            if is_head {
                b.body(Body::empty()).unwrap()
            } else {
                b.body(Body::from(bytes)).unwrap()
            }
        }
        ByteRangeOutcome::Partial {
            start,
            end_inclusive,
        } => {
            let slice = bytes[start..=end_inclusive].to_vec();
            let content_range = format!("bytes {start}-{end_inclusive}/{total}");
            let mut b = Response::builder()
                .status(StatusCode::PARTIAL_CONTENT)
                .header(header::CONTENT_TYPE, content_type)
                .header(header::ACCEPT_RANGES, "bytes")
                .header(header::CONTENT_RANGE, content_range)
                .header(header::CONTENT_LENGTH, slice.len().to_string());
            if let Some(cc) = cache_control {
                b = b.header(header::CACHE_CONTROL, cc);
            }
            if is_head {
                b.body(Body::empty()).unwrap()
            } else {
                b.body(Body::from(slice)).unwrap()
            }
        }
        ByteRangeOutcome::Unsatisfiable => Response::builder()
            .status(StatusCode::RANGE_NOT_SATISFIABLE)
            .header(header::CONTENT_RANGE, format!("bytes */{total}"))
            .body(Body::empty())
            .unwrap(),
    }
}

fn extract_charset(content_type: &str) -> Option<String> {
    for part in content_type.split(';').skip(1) {
        let trimmed = part.trim();
        if let Some(val) = trimmed
            .strip_prefix("charset=")
            .or_else(|| trimmed.strip_prefix("CHARSET="))
        {
            return Some(val.trim_matches('"').to_string());
        }
    }
    None
}

fn spawn_hls_prefetch(
    inner: Arc<ProxyInner>,
    session_id: String,
    version: u64,
    token: String,
) {
    // Never starve foreground playback requests.
    if inner.foreground_active.load(Ordering::Acquire) > 1 {
        return;
    }
    let Ok(permit) = Arc::clone(&inner.media_sem).try_acquire_owned() else {
        return;
    };
    let (spec, cache, cancel) = {
        let sessions = inner.sessions.lock().unwrap();
        let Some(sess) = sessions.get(&session_id) else {
            return;
        };
        if sess.version != version {
            return;
        }
        let Some(spec) = sess.resources.get(&token).cloned() else {
            return;
        };
        (
            spec,
            Arc::clone(&sess.cache),
            sess.prefetch_cancel.child_token(),
        )
    };
    if cache.lock().unwrap().contains_fresh(&token) {
        return;
    }
    let policy = *inner.policy.lock().unwrap();
    tokio::spawn(async move {
        let _permit = permit;
        let Ok((resp, _)) = send_upstream_with_redirects(
            &spec,
            policy,
            &inner,
            Method::GET,
            None,
            None,
            &cancel,
        )
        .await
        else {
            return;
        };
        if !resp.status().is_success() {
            return;
        }
        let content_type = resp
            .headers()
            .get(header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("video/mp2t")
            .to_string();
        let Ok(raw) = read_bounded_bytes(resp, MAX_SINGLE_CACHE_ENTRY_BYTES, &cancel).await else {
            return;
        };
        let bytes = match &spec.transform {
            Some(tf) => match apply_native_transform(tf, &raw) {
                Ok(b) => b,
                Err(_) => return,
            },
            None => raw,
        };
        cache.lock().unwrap().insert(
            token,
            CachedSegment {
                bytes,
                content_type,
                cached_at: Instant::now(),
            },
        );
    });
}

fn plain_error(status: StatusCode, msg: &str) -> Response<Body> {
    Response::builder()
        .status(status)
        .header(header::CONTENT_TYPE, HeaderValue::from_static("text/plain; charset=utf-8"))
        .body(Body::from(msg.to_string()))
        .unwrap()
}

#[cfg(test)]
mod tests {
    use super::*;
    use aes::cipher::{block_padding::Pkcs7, BlockEncryptMut, KeyIvInit};
    use aes::Aes128;

    #[tokio::test]
    async fn end_to_end_hls_srt_aes_range_idle_timeout_and_shared_refresh() {
        let upstream_app = Router::new()
            .route(
                "/master.m3u8",
                get(|headers: HeaderMap| async move {
                    if headers.get("referer").and_then(|v| v.to_str().ok()) != Some("https://site.test/") {
                        return (StatusCode::FORBIDDEN, "missing referer").into_response();
                    }
                    (
                        StatusCode::OK,
                        "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000\nsub/media.m3u8?k=1\n",
                    )
                        .into_response()
                }),
            )
            .route(
                "/sub/media.m3u8",
                get(|| async {
                    "#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"../enc.key\"\n#EXTINF:4.0,\nseg0.ts\n"
                }),
            )
            .route("/enc.key", get(|| async { "0123456789abcdef" }))
            .route("/sub/seg0.ts", get(|| async { "TS-SEGMENT-BYTES" }))
            .route(
                "/sub.srt",
                get(|| async {
                    (
                        StatusCode::OK,
                        [(header::CONTENT_TYPE, "text/plain; charset=utf-8")],
                        "1\n00:00:01,000 --> 00:00:02,500\nHello Subtitle\n",
                    )
                }),
            )
            .route(
                "/encrypted.bin",
                get(|| async {
                    let key = [0x11u8; 16];
                    let iv = [0x22u8; 16];
                    cbc::Encryptor::<Aes128>::new_from_slices(&key, &iv)
                        .unwrap()
                        .encrypt_padded_vec_mut::<Pkcs7>(b"DECRYPTED-SEGMENT-PAYLOAD")
                }),
            )
            .route(
                "/stall",
                get(|| async {
                    let body = Body::from_stream(futures_util::stream::unfold(0u8, |step| async move {
                        if step == 0 {
                            Some((Ok::<_, std::io::Error>(axum::body::Bytes::from_static(b"head-")), 1))
                        } else {
                            // Hang indefinitely after headers + first chunk.
                            tokio::time::sleep(Duration::from_secs(60)).await;
                            None
                        }
                    }));
                    Response::builder().status(StatusCode::OK).body(body).unwrap()
                }),
            );

        use axum::response::IntoResponse;

        let upstream_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let upstream_addr = upstream_listener.local_addr().unwrap();
        tokio::spawn(async move {
            let _ = axum::serve(upstream_listener, upstream_app).await;
        });

        // Use short 250ms idle timeout for fast test verification.
        let proxy = MediaProxy::start_with_idle_timeout(false, Duration::from_millis(250))
            .await
            .unwrap();

        let mut referer_hdr = BTreeMap::new();
        referer_hdr.insert("Referer".into(), "https://site.test/".into());

        let (sid, ver, prepared) = proxy.create_session(vec![
            ResourceSpec {
                provider_id: "src.a".into(),
                url: format!("http://{upstream_addr}/master.m3u8"),
                kind: ResourceKind::HlsPlaylist,
                headers: referer_hdr,
                allow_insecure_http: true,
                transform: None,
                segment_transform: None,
                key_transform: None,
            },
            ResourceSpec {
                provider_id: "src.a".into(),
                url: format!("http://{upstream_addr}/sub.srt"),
                kind: ResourceKind::SubtitleSrt,
                headers: BTreeMap::new(),
                allow_insecure_http: true,
                transform: None,
                segment_transform: None,
                key_transform: None,
            },
            ResourceSpec {
                provider_id: "src.a".into(),
                url: format!("http://{upstream_addr}/encrypted.bin"),
                kind: ResourceKind::HlsSegment,
                headers: BTreeMap::new(),
                allow_insecure_http: true,
                transform: Some(ResourceTransform::AesCbc {
                    key: "11".repeat(16),
                    iv: "22".repeat(16),
                    padding: None,
                }),
                segment_transform: None,
                key_transform: None,
            },
            ResourceSpec {
                provider_id: "src.a".into(),
                url: format!("http://{upstream_addr}/stall"),
                kind: ResourceKind::Progressive,
                headers: BTreeMap::new(),
                allow_insecure_http: true,
                transform: None,
                segment_transform: None,
                key_transform: None,
            },
        ]);

        let client = reqwest::Client::builder().no_proxy().build().unwrap();

        // 1. Fetch rewritten Master -> Child Media -> Segment & Key.
        assert!(prepared[0].local_url.ends_with(".m3u8"));
        assert!(prepared[1].local_url.ends_with(".vtt"));
        let master_text = client
            .get(&prepared[0].local_url)
            .send()
            .await
            .unwrap()
            .text()
            .await
            .unwrap();
        let child_url = master_text
            .lines()
            .find(|l| l.starts_with("http://127.0.0.1:"))
            .unwrap()
            .to_string();
        assert!(child_url.ends_with(".m3u8"));
        let media_text = client.get(&child_url).send().await.unwrap().text().await.unwrap();
        assert!(media_text.contains(".key\""));
        let seg_url = media_text
            .lines()
            .find(|l| l.starts_with("http://127.0.0.1:"))
            .unwrap()
            .to_string();
        assert!(seg_url.ends_with(".ts"));
        let seg_body = client.get(&seg_url).send().await.unwrap().text().await.unwrap();
        assert_eq!(seg_body, "TS-SEGMENT-BYTES");

        // 2. SRT -> UTF-8 WebVTT + partial Range on converted VTT.
        let vtt_resp = client
            .get(&prepared[1].local_url)
            .header("Range", "bytes=0-5")
            .send()
            .await
            .unwrap();
        assert_eq!(vtt_resp.status(), StatusCode::PARTIAL_CONTENT);
        assert_eq!(vtt_resp.text().await.unwrap(), "WEBVTT");

        // 3. AES-CBC transform + Range slicing.
        let dec_resp = client
            .get(&prepared[2].local_url)
            .header("Range", "bytes=0-8")
            .send()
            .await
            .unwrap();
        assert_eq!(dec_resp.status(), StatusCode::PARTIAL_CONTENT);
        assert_eq!(dec_resp.text().await.unwrap(), "DECRYPTED");

        // 4. Stalled progressive upstream aborts on idle timeout and releases permit!
        let stall_res = client.get(&prepared[3].local_url).send().await.unwrap().bytes().await;
        assert!(stall_res.is_err());
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert_eq!(proxy.available_media_permits(), MEDIA_CONCURRENCY_LIMIT);

        // 5. Shared concurrent refresh runs only once and invalidates v1 URLs (410 Gone).
        let refresh_calls = Arc::new(AtomicUsize::new(0));
        let make_refresh = || {
            let calls = Arc::clone(&refresh_calls);
            let url = format!("http://{upstream_addr}/sub/seg0.ts");
            async move {
                calls.fetch_add(1, Ordering::SeqCst);
                tokio::time::sleep(Duration::from_millis(80)).await;
                Ok(vec![ResourceSpec {
                    provider_id: "src.a".into(),
                    url,
                    kind: ResourceKind::HlsSegment,
                    headers: BTreeMap::new(),
                    allow_insecure_http: true,
                    transform: None,
                    segment_transform: None,
                    key_transform: None,
                }])
            }
        };

        let (ra, rb, rc) = tokio::join!(
            proxy.refresh_session_shared(&sid, ver, make_refresh),
            proxy.refresh_session_shared(&sid, ver, make_refresh),
            proxy.refresh_session_shared(&sid, ver, make_refresh),
        );
        assert_eq!(refresh_calls.load(Ordering::SeqCst), 1);
        let (v2, v2_resources) = ra.unwrap();
        assert_eq!(v2, 2);
        assert_eq!(rb.unwrap().0, 2);
        assert_eq!(rc.unwrap().0, 2);

        // Old v1 URL returns 410 Gone; new v2 URL returns 200 OK.
        let old_status = client.get(&prepared[0].local_url).send().await.unwrap().status();
        assert_eq!(old_status, StatusCode::GONE);
        let new_body = client
            .get(&v2_resources[0].local_url)
            .send()
            .await
            .unwrap()
            .text()
            .await
            .unwrap();
        assert_eq!(new_body, "TS-SEGMENT-BYTES");

        proxy.stop();
    }

    #[tokio::test]
    async fn hls_prefetch_and_preload_warm_session_cache() {
        let hits = Arc::new(AtomicUsize::new(0));
        let hits_seg0 = Arc::clone(&hits);
        let upstream_app = Router::new()
            .route(
                "/list.m3u8",
                get(|| async {
                    "#EXTM3U\n#EXTINF:4.0,\nseg0.ts\n#EXTINF:4.0,\nseg1.ts\n"
                }),
            )
            .route(
                "/seg0.ts",
                get(move || {
                    let h = Arc::clone(&hits_seg0);
                    async move {
                        h.fetch_add(1, Ordering::SeqCst);
                        "SEG0-WARM"
                    }
                }),
            )
            .route("/seg1.ts", get(|| async { "SEG1-WARM" }));

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let upstream_addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            let _ = axum::serve(listener, upstream_app).await;
        });

        let proxy = MediaProxy::start(false).await.unwrap();
        let (sid, ver, _prepared) = proxy.create_session(vec![ResourceSpec {
            provider_id: "src.p".into(),
            url: format!("http://{upstream_addr}/list.m3u8"),
            kind: ResourceKind::HlsPlaylist,
            headers: BTreeMap::new(),
            allow_insecure_http: true,
            transform: None,
            segment_transform: None,
            key_transform: None,
        }]);
        assert!(proxy.preload_session(&sid).await.unwrap());
        tokio::time::sleep(Duration::from_millis(120)).await;
        assert_eq!(hits.load(Ordering::SeqCst), 1);

        // Fetch seg0 through proxy: should hit cache and NOT increment upstream hits.
        let seg0_tok = {
            let sessions = proxy.inner.sessions.lock().unwrap();
            sessions.get(&sid).unwrap().hls_segments[0].clone()
        };
        let seg0_url = format!(
            "{}/s/{sid}/{ver}/{seg0_tok}.ts",
            proxy.base_url()
        );
        let client = reqwest::Client::builder().no_proxy().build().unwrap();
        let body = client.get(&seg0_url).send().await.unwrap().text().await.unwrap();
        assert_eq!(body, "SEG0-WARM");
        assert_eq!(hits.load(Ordering::SeqCst), 1);

        proxy.stop();
    }

    #[tokio::test]
    async fn pooled_client_reuses_and_rotates_on_proxy_change() {
        let pm = Arc::new(ProxyManager::new());
        let proxy = MediaProxy::start_with_proxy(true, Arc::clone(&pm))
            .await
            .unwrap();
        let policy = NetworkSecurityPolicy {
            strict_private_block: true,
        };

        let g1 = pm.generation();
        let _c1 = proxy.inner.client_for(policy, false).unwrap();
        let _c2 = proxy.inner.client_for(policy, false).unwrap();
        {
            let guard = proxy.inner.clients.lock().unwrap();
            assert_eq!(guard.len(), 1);
            assert!(guard.contains_key(&(g1, true, false, false)));
        }

        pm.set(ProxyMode::Off, "").unwrap();
        let g2 = pm.generation();
        assert!(g2 > g1);
        let _c3 = proxy.inner.client_for(policy, false).unwrap();
        {
            let guard = proxy.inner.clients.lock().unwrap();
            assert_eq!(guard.len(), 1);
            assert!(guard.contains_key(&(g2, true, false, false)));
        }

        proxy.stop();
    }

    #[tokio::test]
    async fn image_cache_serves_identical_image_across_sessions_without_refetch() {
        let hits = Arc::new(AtomicUsize::new(0));
        let hits_clone = Arc::clone(&hits);
        let upstream_app = Router::new().route(
            "/poster.jpg",
            get(move || {
                let h = Arc::clone(&hits_clone);
                async move {
                    h.fetch_add(1, Ordering::SeqCst);
                    (
                        [(header::CONTENT_TYPE, "image/jpeg")],
                        vec![0xFFu8, 0xD8, 0xFF, 0xE0, 1, 2, 3, 4],
                    )
                }
            }),
        );
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let upstream_addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            let _ = axum::serve(listener, upstream_app).await;
        });

        let proxy = MediaProxy::start(false).await.unwrap();
        let spec = ResourceSpec {
            provider_id: "src.img".into(),
            url: format!("http://{upstream_addr}/poster.jpg"),
            kind: ResourceKind::Image,
            headers: BTreeMap::new(),
            allow_insecure_http: true,
            transform: None,
            segment_transform: None,
            key_transform: None,
        };
        let (sid1, _v1, prep1) = proxy.create_session(vec![spec.clone()]);
        let (sid2, _v2, prep2) = proxy.create_session(vec![spec]);

        let client = reqwest::Client::builder().no_proxy().build().unwrap();
        let r1 = client.get(&prep1[0].local_url).send().await.unwrap();
        assert_eq!(r1.status(), StatusCode::OK);
        assert_eq!(
            r1.headers()
                .get(header::CACHE_CONTROL)
                .and_then(|v| v.to_str().ok()),
            Some("private, max-age=600")
        );
        let b1 = r1.bytes().await.unwrap();
        assert_eq!(hits.load(Ordering::SeqCst), 1);

        // Second session hits global image_cache; upstream hit count remains 1.
        let r2 = client.get(&prep2[0].local_url).send().await.unwrap();
        assert_eq!(r2.status(), StatusCode::OK);
        let b2 = r2.bytes().await.unwrap();
        assert_eq!(b1, b2);
        assert_eq!(hits.load(Ordering::SeqCst), 1);

        // Releasing session 1 still returns 410 Gone (token validation not bypassed).
        proxy.release_session(&sid1);
        let r_gone = client.get(&prep1[0].local_url).send().await.unwrap();
        assert_eq!(r_gone.status(), StatusCode::GONE);

        // Session 2 remains valid and still served from cache.
        let r3 = client.get(&prep2[0].local_url).send().await.unwrap();
        assert_eq!(r3.status(), StatusCode::OK);
        assert_eq!(hits.load(Ordering::SeqCst), 1);

        proxy.release_session(&sid2);
        proxy.stop();
    }
}
