//! Layered HTTP transport with:
//! - Manual 5-hop redirect loop (SSRF + DNS pinning + cross-origin credential stripping per hop)
//! - Per-plugin token bucket (5 rps, burst 15) + concurrency semaphore (6) + per-host semaphore (4)
//!   held across full response body transfer
//! - Cross-queue shared host `Retry-After` cooldown (capped at 600s)
//! - Bounded response cache (for explicit `credentials: "omit"` GETs)
//! - Generation-bound in-flight anonymous GET coalescing with independent per-waiter cancellation

use crate::cookies::DualCookieJar;
use crate::policy::{
    sanitize_request_headers, strip_cross_origin_credentials, NetworkSecurityPolicy, MAX_REDIRECTS,
};
use crate::proxy::{ProxyManager, ProxyMode};
use futures_util::StreamExt;
use ovp_model::{ErrorCode, OvpError, Result};
use reqwest::Method;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::net::{IpAddr, SocketAddr};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant};
use tokio::sync::{watch, Semaphore};
use tokio_util::sync::CancellationToken;

pub const DEFAULT_API_RATE_PER_SEC: f64 = 5.0;
pub const DEFAULT_API_BURST: f64 = 15.0;
pub const MAX_PLUGIN_API_CONCURRENCY: usize = 6;
pub const MAX_HOST_API_CONCURRENCY: usize = 4;
pub const MAX_COOLDOWN_SECS: u64 = 600;
pub const DEFAULT_MAX_RESPONSE_BYTES: usize = 8 * 1024 * 1024;
pub const MAX_CACHE_ENTRIES: usize = 128;
const DEFAULT_USER_AGENT: &str =
    "Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum RedirectMode {
    #[default]
    Follow,
    Manual,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum CredentialsMode {
    #[default]
    Include,
    Omit,
}

#[derive(Debug, Clone)]
pub struct HttpRequestSpec {
    pub url: String,
    pub method: String,
    pub headers: BTreeMap<String, String>,
    pub body: Option<Vec<u8>>,
    pub timeout: Duration,
    pub redirect: RedirectMode,
    pub credentials: CredentialsMode,
    pub max_bytes: usize,
    pub cache_ttl_sec: Option<u64>,
}

impl HttpRequestSpec {
    pub fn get(url: impl Into<String>) -> Self {
        Self {
            url: url.into(),
            method: "GET".to_string(),
            headers: BTreeMap::new(),
            body: None,
            timeout: Duration::from_secs(15),
            redirect: RedirectMode::Follow,
            credentials: CredentialsMode::Include,
            max_bytes: DEFAULT_MAX_RESPONSE_BYTES,
            cache_ttl_sec: None,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HttpResult {
    pub status: u16,
    pub ok: bool,
    pub url: String,
    pub headers: BTreeMap<String, String>,
    pub set_cookies: Vec<String>,
    pub body: Vec<u8>,
    pub from_cache: bool,
    pub coalesced: bool,
}

/// Shared host-level network hub (security policy, proxy, per-host semaphores,
/// pooled HTTP clients, and shared cooldowns).
pub struct NetworkHub {
    security: RwLock<NetworkSecurityPolicy>,
    proxy: Arc<ProxyManager>,
    host_semaphores: Mutex<HashMap<String, Arc<Semaphore>>>,
    cooldowns: Mutex<HashMap<String, Instant>>,
    clients: Mutex<HashMap<(u64, bool, bool), reqwest::Client>>,
    active_hosts: Arc<RwLock<HashSet<String>>>,
}

impl Default for NetworkHub {
    fn default() -> Self {
        Self::new(Arc::new(ProxyManager::new()))
    }
}

impl NetworkHub {
    pub fn new(proxy: Arc<ProxyManager>) -> Self {
        Self {
            security: RwLock::new(NetworkSecurityPolicy::default()),
            proxy,
            host_semaphores: Mutex::new(HashMap::new()),
            cooldowns: Mutex::new(HashMap::new()),
            clients: Mutex::new(HashMap::new()),
            active_hosts: Arc::new(RwLock::new(HashSet::new())),
        }
    }

    pub fn register_active_host(&self, host: &str) {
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

    pub fn shared_client(&self) -> Result<reqwest::Client> {
        self.shared_client_inner(false)
    }

    pub fn shared_client_http1(&self) -> Result<reqwest::Client> {
        self.shared_client_inner(true)
    }

    fn shared_client_inner(&self, http1_only: bool) -> Result<reqwest::Client> {
        let gen = self.proxy.effective_generation();
        let strict = self.security_policy().strict_private_block;
        let key = (gen, strict, http1_only);
        {
            let guard = self.clients.lock().unwrap();
            if let Some(client) = guard.get(&key) {
                return Ok(client.clone());
            }
        }

        let proxy_cfg = self.proxy.get();
        let proxy_host = proxy_cfg.configured_proxy_host();
        let resolver = Arc::new(PolicyDnsResolver {
            strict,
            proxy_mode: proxy_cfg.mode,
            proxy_host,
            active_hosts: Arc::clone(&self.active_hosts),
        });

        let mut builder = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .referer(false)
            .connect_timeout(Duration::from_secs(10))
            .pool_idle_timeout(Duration::from_secs(120))
            .pool_max_idle_per_host(16)
            .tcp_nodelay(true)
            .dns_resolver(resolver);
        if http1_only {
            builder = builder.http1_only();
        } else {
            builder = builder
                .http2_adaptive_window(true)
                .http2_keep_alive_interval(Some(Duration::from_secs(30)))
                .http2_keep_alive_while_idle(true);
        }
        builder = proxy_cfg.apply_to_builder(builder)?;
        let built = builder
            .build()
            .map_err(|e| OvpError::new(ErrorCode::Network, format!("failed to build HTTP client: {e}")))?;

        let mut guard = self.clients.lock().unwrap();
        guard.retain(|(g, _, _), _| *g == gen);
        let entry = guard.entry(key).or_insert_with(|| built.clone());
        Ok(entry.clone())
    }

    pub fn security_policy(&self) -> NetworkSecurityPolicy {
        *self.security.read().unwrap()
    }

    pub fn set_strict_security(&self, strict: bool) {
        self.security.write().unwrap().strict_private_block = strict;
    }

    pub fn proxy_manager(&self) -> &Arc<ProxyManager> {
        &self.proxy
    }

    pub fn host_semaphore(&self, host: &str) -> Arc<Semaphore> {
        let key = host.to_ascii_lowercase();
        let mut map = self.host_semaphores.lock().unwrap();
        map.entry(key)
            .or_insert_with(|| Arc::new(Semaphore::new(MAX_HOST_API_CONCURRENCY)))
            .clone()
    }

    pub fn check_cooldown(&self, host: &str) -> Result<()> {
        let key = host.to_ascii_lowercase();
        let mut map = self.cooldowns.lock().unwrap();
        if let Some(&until) = map.get(&key) {
            let now = Instant::now();
            if until > now {
                let remaining = (until - now).as_secs().max(1);
                return Err(
                    OvpError::new(
                        ErrorCode::RateLimited,
                        format!("host '{key}' is cooling down for {remaining}s"),
                    )
                    .with_retry_after(remaining),
                );
            }
            map.remove(&key);
        }
        Ok(())
    }

    pub fn record_cooldown(&self, host: &str, secs: u64) {
        let clamped = secs.clamp(1, MAX_COOLDOWN_SECS);
        let until = Instant::now() + Duration::from_secs(clamped);
        let key = host.to_ascii_lowercase();
        let mut map = self.cooldowns.lock().unwrap();
        map.entry(key)
            .and_modify(|existing| {
                if until > *existing {
                    *existing = until;
                }
            })
            .or_insert(until);
    }

    pub fn clear_cooldowns(&self) {
        self.cooldowns.lock().unwrap().clear();
    }
}

struct TokenBucket {
    tokens: f64,
    last_refill: Instant,
    rate: f64,
    burst: f64,
}

impl TokenBucket {
    fn new(rate: f64, burst: f64) -> Self {
        Self {
            tokens: burst,
            last_refill: Instant::now(),
            rate,
            burst,
        }
    }

    fn take_or_wait_duration(&mut self) -> Duration {
        let now = Instant::now();
        let elapsed = now.duration_since(self.last_refill).as_secs_f64();
        self.tokens = (self.tokens + elapsed * self.rate).min(self.burst);
        self.last_refill = now;
        if self.tokens >= 1.0 {
            self.tokens -= 1.0;
            Duration::ZERO
        } else {
            let needed = 1.0 - self.tokens;
            Duration::from_secs_f64(needed / self.rate)
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct CoalesceKey {
    url: String,
    headers: Vec<(String, String)>,
    redirect: RedirectMode,
    max_bytes: usize,
    cookie_generation: String,
}

struct CachedEntry {
    expires_at: Instant,
    result: HttpResult,
}

struct InflightEntry {
    waiters: AtomicUsize,
    upstream_cancel: CancellationToken,
    rx: watch::Receiver<Option<Result<HttpResult>>>,
}

struct WaiterGuard {
    key: CoalesceKey,
    entry: Arc<InflightEntry>,
    table: Arc<Mutex<HashMap<CoalesceKey, Arc<InflightEntry>>>>,
}

impl Drop for WaiterGuard {
    fn drop(&mut self) {
        let remaining = self.entry.waiters.fetch_sub(1, Ordering::AcqRel) - 1;
        if remaining == 0 {
            self.entry.upstream_cancel.cancel();
            let mut map = self.table.lock().unwrap();
            if map
                .get(&self.key)
                .is_some_and(|cur| Arc::ptr_eq(cur, &self.entry))
            {
                map.remove(&self.key);
            }
        }
    }
}

/// Per-plugin network client with isolated cookie jar, rate limit, concurrency semaphore,
/// response cache, and in-flight anonymous GET coalescing.
pub struct PluginNetwork {
    pub plugin_id: String,
    pub allow_insecure_http: bool,
    pub hub: Arc<NetworkHub>,
    pub cookies: Arc<DualCookieJar>,
    plugin_semaphore: Arc<Semaphore>,
    rate_bucket: Mutex<TokenBucket>,
    cache: Mutex<HashMap<CoalesceKey, CachedEntry>>,
    inflight: Arc<Mutex<HashMap<CoalesceKey, Arc<InflightEntry>>>>,
}

impl PluginNetwork {
    pub fn new(
        plugin_id: impl Into<String>,
        allow_insecure_http: bool,
        hub: Arc<NetworkHub>,
        cookies: Arc<DualCookieJar>,
    ) -> Arc<Self> {
        Arc::new(Self {
            plugin_id: plugin_id.into(),
            allow_insecure_http,
            hub,
            cookies,
            plugin_semaphore: Arc::new(Semaphore::new(MAX_PLUGIN_API_CONCURRENCY)),
            rate_bucket: Mutex::new(TokenBucket::new(DEFAULT_API_RATE_PER_SEC, DEFAULT_API_BURST)),
            cache: Mutex::new(HashMap::new()),
            inflight: Arc::new(Mutex::new(HashMap::new())),
        })
    }

    pub async fn fetch(
        self: &Arc<Self>,
        spec: HttpRequestSpec,
        cancel: CancellationToken,
    ) -> Result<HttpResult> {
        if cancel.is_cancelled() {
            return Err(OvpError::new(ErrorCode::Cancelled, "HTTP request cancelled"));
        }

        let policy = self.hub.security_policy();
        let initial_url = policy.validate_url(&spec.url, self.allow_insecure_http)?;
        let clean_headers = sanitize_request_headers(&spec.headers);
        let method_upper = spec.method.trim().to_ascii_uppercase();

        let has_explicit_auth = clean_headers.keys().any(|k| {
            let l = k.to_ascii_lowercase();
            l == "authorization" || l == "cookie"
        });
        let include_cookies = spec.credentials == CredentialsMode::Include;
        let has_jar_cookie = self
            .cookies
            .build_request_header(&initial_url, include_cookies)
            .is_some();

        let is_anonymous_get =
            method_upper == "GET" && spec.body.is_none() && !has_explicit_auth && !has_jar_cookie;

        let coalesce_key = if is_anonymous_get {
            let mut hdr_vec: Vec<(String, String)> = clean_headers
                .iter()
                .map(|(k, v)| (k.to_ascii_lowercase(), v.clone()))
                .collect();
            hdr_vec.sort();
            Some(CoalesceKey {
                url: initial_url.as_str().to_string(),
                headers: hdr_vec,
                redirect: spec.redirect,
                max_bytes: spec.max_bytes,
                cookie_generation: self.cookies.origin_generation(&initial_url),
            })
        } else {
            None
        };

        // 1. Response cache lookup (only for explicit credentials:"omit" anonymous GETs).
        if spec.credentials == CredentialsMode::Omit {
            if let Some(key) = &coalesce_key {
                if let Some(hit) = self.lookup_cache(key) {
                    return Ok(hit);
                }
            }
        }

        // 2. Generation-bound in-flight anonymous GET coalescing.
        if let Some(key) = coalesce_key {
            let (entry, is_leader) = {
                let mut map = self.inflight.lock().unwrap();
                if let Some(existing) = map.get(&key) {
                    existing.waiters.fetch_add(1, Ordering::AcqRel);
                    (Arc::clone(existing), false)
                } else {
                    let (tx, rx) = watch::channel(None);
                    let upstream_cancel = CancellationToken::new();
                    let created = Arc::new(InflightEntry {
                        waiters: AtomicUsize::new(1),
                        upstream_cancel: upstream_cancel.clone(),
                        rx,
                    });
                    map.insert(key.clone(), Arc::clone(&created));

                    // Spawn shared upstream fetch so any single waiter cancelling won't abort others.
                    let net = Arc::clone(self);
                    let task_key = key.clone();
                    let task_spec = spec.clone();
                    let task_entry = Arc::clone(&created);
                    tokio::spawn(async move {
                        let res = net
                            .execute_uncached(task_spec, upstream_cancel)
                            .await;
                        if let Ok(ref ok_res) = res {
                            if spec.credentials == CredentialsMode::Omit {
                                if let Some(ttl) = spec.cache_ttl_sec.filter(|t| *t > 0) {
                                    net.insert_cache(task_key.clone(), ok_res.clone(), ttl);
                                }
                            }
                        }
                        let _ = tx.send(Some(res));
                        let mut map = net.inflight.lock().unwrap();
                        if map
                            .get(&task_key)
                            .is_some_and(|cur| Arc::ptr_eq(cur, &task_entry))
                        {
                            map.remove(&task_key);
                        }
                    });
                    (created, true)
                }
            };

            let _guard = WaiterGuard {
                key,
                entry: Arc::clone(&entry),
                table: Arc::clone(&self.inflight),
            };
            let mut rx = entry.rx.clone();
            let timeout_sleep = tokio::time::sleep(spec.timeout);
            tokio::pin!(timeout_sleep);

            loop {
                if let Some(done) = rx.borrow().clone() {
                    return done.map(|mut r| {
                        r.coalesced = !is_leader;
                        r
                    });
                }
                tokio::select! {
                    biased;
                    _ = cancel.cancelled() => {
                        return Err(OvpError::new(ErrorCode::Cancelled, "HTTP request cancelled"));
                    }
                    _ = &mut timeout_sleep => {
                        return Err(OvpError::new(ErrorCode::Timeout, "HTTP request timed out"));
                    }
                    changed = rx.changed() => {
                        if changed.is_err() {
                            return Err(OvpError::new(ErrorCode::Network, "in-flight request aborted"));
                        }
                    }
                }
            }
        }

        // 3. Non-coalesced direct request.
        tokio::select! {
            biased;
            _ = cancel.cancelled() => Err(OvpError::new(ErrorCode::Cancelled, "HTTP request cancelled")),
            res = tokio::time::timeout(spec.timeout, self.execute_uncached(spec, cancel.clone())) => {
                match res {
                    Ok(inner) => inner,
                    Err(_) => Err(OvpError::new(ErrorCode::Timeout, "HTTP request timed out")),
                }
            }
        }
    }

    async fn acquire_rate_limit(&self, cancel: &CancellationToken) -> Result<()> {
        loop {
            let wait = self.rate_bucket.lock().unwrap().take_or_wait_duration();
            if wait.is_zero() {
                return Ok(());
            }
            tokio::select! {
                _ = cancel.cancelled() => return Err(OvpError::new(ErrorCode::Cancelled, "HTTP request cancelled")),
                _ = tokio::time::sleep(wait) => {}
            }
        }
    }

    async fn execute_uncached(
        &self,
        spec: HttpRequestSpec,
        cancel: CancellationToken,
    ) -> Result<HttpResult> {
        let method = Method::from_bytes(spec.method.trim().as_bytes())
            .map_err(|_| OvpError::invalid(format!("invalid HTTP method: {}", spec.method)))?;
        let policy = self.hub.security_policy();
        let mut current_url = policy.validate_url(&spec.url, self.allow_insecure_http)?;
        let mut current_headers = sanitize_request_headers(&spec.headers);
        let mut current_method = method;
        let mut current_body = spec.body;

        self.acquire_rate_limit(&cancel).await?;

        // Hold per-plugin concurrency permit across the full response body read.
        let _plugin_permit = tokio::select! {
            _ = cancel.cancelled() => return Err(OvpError::new(ErrorCode::Cancelled, "HTTP request cancelled")),
            p = self.plugin_semaphore.acquire() => p.map_err(|_| OvpError::internal("plugin semaphore closed"))?,
        };

        let mut all_set_cookies = Vec::new();

        for hop in 0..=MAX_REDIRECTS {
            current_url.set_fragment(None);
            let host = current_url
                .host_str()
                .ok_or_else(|| OvpError::invalid("URL missing host"))?
                .to_string();

            self.hub.check_cooldown(&host)?;

            let host_sem = self.hub.host_semaphore(&host);
            let _host_permit = tokio::select! {
                _ = cancel.cancelled() => return Err(OvpError::new(ErrorCode::Cancelled, "HTTP request cancelled")),
                p = host_sem.acquire() => p.map_err(|_| OvpError::internal("host semaphore closed"))?,
            };

            self.hub.register_active_host(&host);
            let cookie_hdr = if !explicit_cookie_flag(&current_headers) {
                self.cookies
                    .build_request_header(&current_url, spec.credentials == CredentialsMode::Include)
            } else {
                None
            };
            let build_req = |c: &reqwest::Client| {
                let mut req_builder = c.request(current_method.clone(), current_url.clone());
                let mut has_ua = false;
                for (k, v) in &current_headers {
                    if k.eq_ignore_ascii_case("user-agent") {
                        has_ua = true;
                    }
                    req_builder = req_builder.header(k.as_str(), v.as_str());
                }
                if !has_ua {
                    req_builder =
                        req_builder.header(reqwest::header::USER_AGENT, DEFAULT_USER_AGENT);
                }
                if let Some(jar_hdr) = &cookie_hdr {
                    req_builder = req_builder.header("Cookie", jar_hdr.as_str());
                }
                if let Some(body) = &current_body {
                    req_builder = req_builder.body(body.clone());
                }
                req_builder
            };

            let client = self.hub.shared_client()?;
            let first_attempt = tokio::select! {
                _ = cancel.cancelled() => return Err(OvpError::new(ErrorCode::Cancelled, "HTTP request cancelled")),
                resp = build_req(&client).send() => resp,
            };
            let response = match first_attempt {
                Ok(resp) => resp,
                Err(err) if is_tls_or_h2_retryable_error(&err) && !cancel.is_cancelled() => {
                    self.hub.proxy_manager().refresh_system_proxy();
                    let h1_client = self.hub.shared_client_http1()?;
                    tokio::select! {
                        _ = cancel.cancelled() => return Err(OvpError::new(ErrorCode::Cancelled, "HTTP request cancelled")),
                        resp = build_req(&h1_client).send() => resp.map_err(map_reqwest_error)?,
                    }
                }
                Err(err) => return Err(map_reqwest_error(err)),
            };

            let status = response.status();
            let status_code = status.as_u16();

            let hop_set_cookies: Vec<String> = response
                .headers()
                .get_all(reqwest::header::SET_COOKIE)
                .iter()
                .filter_map(|v| v.to_str().ok().map(String::from))
                .collect();
            if spec.credentials == CredentialsMode::Include && !hop_set_cookies.is_empty() {
                let _ = self.cookies.ingest_set_cookies(&current_url, &hop_set_cookies);
            }
            all_set_cookies.extend(hop_set_cookies);

            if status_code == 429 || status_code == 503 {
                if let Some(secs) = parse_retry_after(response.headers().get(reqwest::header::RETRY_AFTER))
                    .or(if status_code == 429 { Some(5) } else { None })
                {
                    self.hub.record_cooldown(&host, secs);
                    return Err(
                        OvpError::new(
                            ErrorCode::RateLimited,
                            format!("upstream returned {status_code}; cooling down for {secs}s"),
                        )
                        .with_retry_after(secs),
                    );
                }
            }

            if spec.redirect == RedirectMode::Follow && status.is_redirection() {
                if let Some(loc) = response
                    .headers()
                    .get(reqwest::header::LOCATION)
                    .and_then(|v| v.to_str().ok())
                {
                    if hop >= MAX_REDIRECTS {
                        return Err(OvpError::new(
                            ErrorCode::Network,
                            format!("exceeded maximum redirects ({MAX_REDIRECTS})"),
                        ));
                    }
                    let next_raw = current_url
                        .join(loc)
                        .map_err(|_| OvpError::invalid("invalid redirect Location header"))?;
                    // Forbid HTTPS -> HTTP downgrade.
                    if current_url.scheme() == "https" && next_raw.scheme() == "http" {
                        return Err(OvpError::invalid(
                            "redirect downgraded HTTPS to insecure HTTP",
                        ));
                    }
                    let next_url =
                        policy.validate_url(next_raw.as_str(), self.allow_insecure_http)?;
                    if next_url.origin() != current_url.origin() {
                        strip_cross_origin_credentials(&mut current_headers);
                    }
                    if matches!(status_code, 301..=303)
                        && current_method != Method::GET
                        && current_method != Method::HEAD
                    {
                        current_method = Method::GET;
                        current_body = None;
                    }
                    current_url = next_url;
                    continue;
                }
            }

            // Read full body while still holding both plugin & host concurrency permits.
            let mut resp_headers = BTreeMap::new();
            for (k, v) in response.headers() {
                if k == reqwest::header::SET_COOKIE {
                    continue;
                }
                if let Ok(val) = v.to_str() {
                    resp_headers.insert(k.as_str().to_ascii_lowercase(), val.to_string());
                }
            }

            let mut body_buf = Vec::new();
            let mut stream = response.bytes_stream();
            while let Some(chunk_res) = tokio::select! {
                _ = cancel.cancelled() => return Err(OvpError::new(ErrorCode::Cancelled, "HTTP request cancelled")),
                next = stream.next() => next,
            } {
                let chunk = chunk_res.map_err(map_reqwest_error)?;
                if body_buf.len() + chunk.len() > spec.max_bytes {
                    return Err(OvpError::invalid(format!(
                        "response body exceeded {} byte limit",
                        spec.max_bytes
                    )));
                }
                body_buf.extend_from_slice(&chunk);
            }

            return Ok(HttpResult {
                status: status_code,
                ok: status.is_success(),
                url: current_url.to_string(),
                headers: resp_headers,
                set_cookies: all_set_cookies,
                body: body_buf,
                from_cache: false,
                coalesced: false,
            });
        }

        Err(OvpError::new(ErrorCode::Network, "redirect loop exhausted"))
    }

    fn lookup_cache(&self, key: &CoalesceKey) -> Option<HttpResult> {
        let mut cache = self.cache.lock().unwrap();
        let now = Instant::now();
        if let Some(entry) = cache.get(key) {
            if entry.expires_at > now {
                let mut res = entry.result.clone();
                res.from_cache = true;
                return Some(res);
            }
        }
        cache.remove(key);
        None
    }

    fn insert_cache(&self, key: CoalesceKey, result: HttpResult, ttl_sec: u64) {
        let mut cache = self.cache.lock().unwrap();
        let now = Instant::now();
        cache.retain(|_, v| v.expires_at > now);
        if cache.len() >= MAX_CACHE_ENTRIES {
            if let Some(oldest_key) = cache
                .iter()
                .min_by_key(|(_, v)| v.expires_at)
                .map(|(k, _)| k.clone())
            {
                cache.remove(&oldest_key);
            }
        }
        cache.insert(
            key,
            CachedEntry {
                expires_at: now + Duration::from_secs(ttl_sec.min(3600)),
                result,
            },
        );
    }
}

pub struct PolicyDnsResolver {
    strict: bool,
    proxy_mode: ProxyMode,
    proxy_host: Option<String>,
    active_hosts: Arc<RwLock<HashSet<String>>>,
}

impl PolicyDnsResolver {
    pub fn new(
        strict: bool,
        proxy_mode: ProxyMode,
        proxy_host: Option<String>,
        active_hosts: Arc<RwLock<HashSet<String>>>,
    ) -> Self {
        Self {
            strict,
            proxy_mode,
            proxy_host,
            active_hosts,
        }
    }

    fn should_enforce_strict(&self, host: &str) -> bool {
        if !self.strict {
            return false;
        }
        if self.proxy_mode == ProxyMode::Custom && self.proxy_host.as_deref() == Some(host) {
            return false;
        }
        if self.proxy_mode == ProxyMode::System && !self.active_hosts.read().unwrap().contains(host) {
            return false;
        }
        true
    }
}

impl reqwest::dns::Resolve for PolicyDnsResolver {
    fn resolve(&self, name: reqwest::dns::Name) -> reqwest::dns::Resolving {
        let host = name.as_str().trim_end_matches('.').to_ascii_lowercase();
        let enforce_strict = self.should_enforce_strict(&host);
        Box::pin(async move {
            let resolved: Vec<SocketAddr> = tokio::net::lookup_host((host.as_str(), 0))
                .await
                .map_err(|e| Box::new(e) as Box<dyn std::error::Error + Send + Sync>)?
                .collect();
            let mut ips: Vec<IpAddr> = Vec::new();
            for addr in resolved {
                let ip = addr.ip();
                if !ips.contains(&ip) {
                    ips.push(ip);
                }
            }
            let allowed = crate::policy::filter_dns_answers(&ips, enforce_strict)
                .map_err(|e| Box::new(e) as Box<dyn std::error::Error + Send + Sync>)?;
            let addrs = allowed.into_iter().map(|ip| SocketAddr::new(ip, 0));
            Ok(Box::new(addrs) as reqwest::dns::Addrs)
        })
    }
}

fn parse_retry_after(val: Option<&reqwest::header::HeaderValue>) -> Option<u64> {
    let s = val?.to_str().ok()?.trim();
    s.parse::<u64>().ok().map(|n| n.clamp(1, MAX_COOLDOWN_SECS))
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

fn explicit_cookie_flag(headers: &BTreeMap<String, String>) -> bool {
    headers.keys().any(|k| k.eq_ignore_ascii_case("cookie"))
}

/// Returns `true` when a transport error indicates a TLS handshake EOF, abrupt
/// connection reset, or HTTP/2 protocol issue that is worth retrying once with
/// a refreshed system proxy snapshot and HTTP/1.1 only.
pub fn is_tls_or_h2_retryable_error(err: &reqwest::Error) -> bool {
    is_tls_or_h2_retryable_message(&format_error_chain(err))
}

fn is_tls_or_h2_retryable_message(msg: &str) -> bool {
    let lower = msg.to_ascii_lowercase();
    lower.contains("tls handshake eof")
        || lower.contains("unexpected eof")
        || lower.contains("connection reset")
        || lower.contains("broken pipe")
        || lower.contains("http2")
        || lower.contains("goaway")
        || lower.contains("h2")
}

fn map_reqwest_error(err: reqwest::Error) -> OvpError {
    let detail = format_error_chain(&err);
    if err.is_timeout() {
        OvpError::new(ErrorCode::Timeout, format!("HTTP timeout: {detail}"))
    } else {
        OvpError::new(ErrorCode::Network, format!("HTTP transport error: {detail}"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::http::StatusCode;
    use axum::response::IntoResponse;
    use axum::routing::get;
    use axum::Router;
    use tokio::net::TcpListener;

    #[tokio::test]
    async fn coalesces_anonymous_gets_and_respects_cooldown() {
        let hits = Arc::new(AtomicUsize::new(0));
        let hits_slow = Arc::clone(&hits);

        let app = Router::new()
            .route(
                "/slow",
                get(move || {
                    let h = Arc::clone(&hits_slow);
                    async move {
                        h.fetch_add(1, Ordering::SeqCst);
                        tokio::time::sleep(Duration::from_millis(120)).await;
                        "coalesced-body"
                    }
                }),
            )
            .route(
                "/limit",
                get(|| async {
                    (
                        StatusCode::TOO_MANY_REQUESTS,
                        [("retry-after", "2")],
                        "slow down",
                    )
                        .into_response()
                }),
            );

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });

        let proxy = Arc::new(ProxyManager::new());
        proxy.set(ProxyMode::Off, "").unwrap();
        let hub = Arc::new(NetworkHub::new(proxy));
        hub.set_strict_security(false);
        let net = PluginNetwork::new("test.plugin", true, Arc::clone(&hub), Arc::new(DualCookieJar::in_memory()));

        let slow_url = format!("http://{addr}/slow");
        let cancel_one = CancellationToken::new();
        let cancel_one_clone = cancel_one.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(20)).await;
            cancel_one_clone.cancel();
        });

        let (r1, r2, r3, r4) = tokio::join!(
            net.fetch(HttpRequestSpec::get(&slow_url), cancel_one),
            net.fetch(HttpRequestSpec::get(&slow_url), CancellationToken::new()),
            net.fetch(HttpRequestSpec::get(&slow_url), CancellationToken::new()),
            net.fetch(HttpRequestSpec::get(&slow_url), CancellationToken::new()),
        );

        assert_eq!(r1.unwrap_err().code, ErrorCode::Cancelled);
        assert_eq!(r2.unwrap().body, b"coalesced-body");
        assert_eq!(r3.unwrap().body, b"coalesced-body");
        assert_eq!(r4.unwrap().body, b"coalesced-body");
        // All 4 concurrent GETs hit upstream only ONCE, and cancelling 1 did not break the other 3!
        assert_eq!(hits.load(Ordering::SeqCst), 1);

        // Cooldown test: first 429 records cooldown; second request immediately fails locally.
        let limit_url = format!("http://{addr}/limit");
        let e1 = net
            .fetch(HttpRequestSpec::get(&limit_url), CancellationToken::new())
            .await
            .unwrap_err();
        assert_eq!(e1.code, ErrorCode::RateLimited);
        assert_eq!(e1.retry_after_sec, Some(2));

        let e2 = net
            .fetch(HttpRequestSpec::get(&limit_url), CancellationToken::new())
            .await
            .unwrap_err();
        assert_eq!(e2.code, ErrorCode::RateLimited);
    }

    #[tokio::test]
    async fn injects_default_user_agent_when_absent_and_preserves_custom() {
        let app = Router::new().route(
            "/ua",
            get(|headers: axum::http::HeaderMap| async move {
                headers
                    .get("user-agent")
                    .and_then(|v| v.to_str().ok())
                    .unwrap_or("")
                    .to_string()
            }),
        );
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });

        let hub = Arc::new(NetworkHub::new(Arc::new(ProxyManager::new())));
        hub.set_strict_security(false);
        let net = PluginNetwork::new(
            "ua.test",
            true,
            hub,
            Arc::new(DualCookieJar::in_memory()),
        );
        let ua_url = format!("http://{addr}/ua");

        let default_res = net
            .fetch(HttpRequestSpec::get(&ua_url), CancellationToken::new())
            .await
            .unwrap();
        assert_eq!(
            std::str::from_utf8(&default_res.body).unwrap(),
            DEFAULT_USER_AGENT
        );

        let mut custom_spec = HttpRequestSpec::get(&ua_url);
        custom_spec
            .headers
            .insert("user-agent".into(), "CustomAgent/2.0".into());
        let custom_res = net
            .fetch(custom_spec, CancellationToken::new())
            .await
            .unwrap();
        assert_eq!(
            std::str::from_utf8(&custom_res.body).unwrap(),
            "CustomAgent/2.0"
        );
    }

    #[tokio::test]
    async fn shared_client_reuses_pool_and_rotates_on_proxy_change() {
        let proxy = Arc::new(ProxyManager::new());
        let hub = Arc::new(NetworkHub::new(Arc::clone(&proxy)));
        hub.set_strict_security(true);

        let g1 = proxy.generation();
        let _c1 = hub.shared_client().unwrap();
        let _c2 = hub.shared_client().unwrap();
        {
            let guard = hub.clients.lock().unwrap();
            assert_eq!(guard.len(), 1);
            assert!(guard.contains_key(&(g1, true, false)));
        }
        let _h1 = hub.shared_client_http1().unwrap();
        {
            let guard = hub.clients.lock().unwrap();
            assert_eq!(guard.len(), 2);
            assert!(guard.contains_key(&(g1, true, true)));
        }

        // Changing proxy rotates generation and evicts stale pool entries.
        proxy.set(ProxyMode::Off, "").unwrap();
        let g2 = proxy.generation();
        assert!(g2 > g1);
        let _c3 = hub.shared_client().unwrap();
        {
            let guard = hub.clients.lock().unwrap();
            assert_eq!(guard.len(), 1);
            assert!(guard.contains_key(&(g2, true, false)));
            assert!(!guard.contains_key(&(g1, true, false)));
            assert!(!guard.contains_key(&(g1, true, true)));
        }

        assert!(is_tls_or_h2_retryable_message(
            "error sending request -> client error (Connect) -> tls handshake eof"
        ));
        assert!(is_tls_or_h2_retryable_message("received GOAWAY frame"));
        assert!(!is_tls_or_h2_retryable_message("DNS resolution failed"));
    }
}
