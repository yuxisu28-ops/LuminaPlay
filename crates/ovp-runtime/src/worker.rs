//! Dedicated per-plugin QuickJS worker thread with two-phase init budgets,
//! explicit interrupt-flag reset, scoped native bridges, and safe synchronous dispose.

use crate::codec;
use crate::crypto;
use crate::html::HtmlRegistry;
use crate::logs::{LogLevel, PluginLogs};
use ovp_model::{
    validate_capabilities, Endpoint, ErrorCode, HostEnv, OvpError, PluginMeta, Result, WireValue,
    KNOWN_METHODS,
};
use ovp_net::{CookieEntry, CredentialsMode, HttpRequestSpec, PluginNetwork, RedirectMode};
use ovp_store::PluginKvStore;
use rquickjs::{Context, Function, Module, Object, Persistent, Runtime};
use serde_json::{json, Value};
use std::cell::RefCell;
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicU8, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};
use tokio_util::sync::CancellationToken;
use url::Url;

const PRELUDE: &str = include_str!("prelude.js");

pub const DEFAULT_MEMORY_LIMIT_BYTES: usize = 64 * 1024 * 1024;
pub const DEFAULT_STACK_LIMIT_BYTES: usize = 1024 * 1024;
pub const SYNC_SLICE_LIMIT: Duration = Duration::from_secs(1);
pub const MODULE_INIT_BUDGET: Duration = Duration::from_secs(5);
pub const FACTORY_INIT_BUDGET: Duration = Duration::from_secs(5);
pub const DISPOSE_BUDGET: Duration = Duration::from_secs(1);

#[derive(Clone)]
pub struct WorkerConfig {
    pub code: String,
    pub env: HostEnv,
    pub settings: BTreeMap<String, Value>,
    pub endpoint: Option<Endpoint>,
    pub logs: PluginLogs,
    pub network: Option<Arc<PluginNetwork>>,
    pub kv: Option<Arc<PluginKvStore>>,
    pub tokio_handle: Option<tokio::runtime::Handle>,
}

impl std::fmt::Debug for WorkerConfig {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("WorkerConfig")
            .field("plugin_id", &self.env.plugin.id)
            .field("has_network", &self.network.is_some())
            .field("has_kv", &self.kv.is_some())
            .finish()
    }
}

const REASON_NONE: u8 = 0;
const REASON_SYNC_SLICE: u8 = 1;
const REASON_DEADLINE: u8 = 2;
const REASON_CANCELLED: u8 = 3;

struct SharedInterrupt {
    epoch: Instant,
    slice_start_ms: AtomicU64,
    deadline_ms: AtomicU64, // 0 = no deadline; otherwise elapsed_ms + 1
    has_cancel: AtomicBool,
    active_cancel: Mutex<Option<CancellationToken>>,
    interrupted: AtomicBool,
    interrupt_reason: AtomicU8,
    in_dispose: AtomicBool,
    in_io: AtomicBool,
}

impl SharedInterrupt {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            epoch: Instant::now(),
            slice_start_ms: AtomicU64::new(0),
            deadline_ms: AtomicU64::new(0),
            has_cancel: AtomicBool::new(false),
            active_cancel: Mutex::new(None),
            interrupted: AtomicBool::new(false),
            interrupt_reason: AtomicU8::new(REASON_NONE),
            in_dispose: AtomicBool::new(false),
            in_io: AtomicBool::new(false),
        })
    }

    #[inline]
    fn now_ms(&self) -> u64 {
        self.epoch.elapsed().as_millis() as u64
    }

    #[inline]
    fn instant_to_deadline_ms(&self, deadline: Instant) -> u64 {
        let now_i = Instant::now();
        let now = self.now_ms();
        let rel = if deadline > now_i {
            now.saturating_add(deadline.duration_since(now_i).as_millis() as u64)
        } else {
            now
        };
        rel.saturating_add(1)
    }

    fn pause_slice(&self, paused: bool) {
        self.in_io.store(paused, Ordering::Release);
    }

    fn begin_window(&self, budget: Duration, cancel: Option<CancellationToken>, dispose: bool) {
        let now = self.now_ms();
        self.slice_start_ms.store(now, Ordering::Release);
        self.deadline_ms
            .store(now.saturating_add(budget.as_millis() as u64).saturating_add(1), Ordering::Release);
        let has = cancel.is_some();
        *self.active_cancel.lock().unwrap() = cancel;
        self.has_cancel.store(has, Ordering::Release);
        self.in_dispose.store(dispose, Ordering::Release);
        // Always clear stale interrupt flags before entering JS.
        self.interrupted.store(false, Ordering::Release);
        self.interrupt_reason.store(REASON_NONE, Ordering::Release);
    }

    fn begin_slice(&self, deadline: Instant, cancel: Option<CancellationToken>) {
        self.slice_start_ms.store(self.now_ms(), Ordering::Release);
        self.deadline_ms
            .store(self.instant_to_deadline_ms(deadline), Ordering::Release);
        let has = cancel.is_some();
        *self.active_cancel.lock().unwrap() = cancel;
        self.has_cancel.store(has, Ordering::Release);
        self.in_dispose.store(false, Ordering::Release);
        self.interrupted.store(false, Ordering::Release);
        self.interrupt_reason.store(REASON_NONE, Ordering::Release);
    }

    #[inline]
    fn refresh_slice(&self) {
        self.slice_start_ms.store(self.now_ms(), Ordering::Release);
    }

    fn end_window(&self) -> bool {
        let was_interrupted = self.interrupted.swap(false, Ordering::AcqRel);
        self.interrupt_reason.store(REASON_NONE, Ordering::Release);
        self.deadline_ms.store(0, Ordering::Release);
        self.has_cancel.store(false, Ordering::Release);
        *self.active_cancel.lock().unwrap() = None;
        self.in_dispose.store(false, Ordering::Release);
        was_interrupted
    }

    fn format_interrupt_error(&self, budget: Duration) -> OvpError {
        match self.interrupt_reason.load(Ordering::Relaxed) {
            REASON_CANCELLED => OvpError::new(ErrorCode::Cancelled, "plugin call cancelled"),
            REASON_SYNC_SLICE => OvpError::new(
                ErrorCode::Timeout,
                "JS synchronous CPU slice exceeded 1s (possible infinite loop or heavy sync work)",
            ),
            _ => OvpError::new(
                ErrorCode::Timeout,
                format!("plugin call exceeded {}s time budget", budget.as_secs()),
            ),
        }
    }

    #[inline]
    fn should_interrupt(&self) -> bool {
        if self.in_io.load(Ordering::Relaxed) {
            return false;
        }
        let in_dispose = self.in_dispose.load(Ordering::Relaxed);
        if !in_dispose && self.has_cancel.load(Ordering::Relaxed) {
            let cancelled = self
                .active_cancel
                .lock()
                .unwrap()
                .as_ref()
                .is_some_and(CancellationToken::is_cancelled);
            if cancelled {
                self.interrupt_reason.store(REASON_CANCELLED, Ordering::Release);
                self.interrupted.store(true, Ordering::Release);
                return true;
            }
        }
        let now = self.now_ms();
        let deadline_encoded = self.deadline_ms.load(Ordering::Relaxed);
        if deadline_encoded != 0 && now >= deadline_encoded - 1 {
            self.interrupt_reason.store(REASON_DEADLINE, Ordering::Release);
            self.interrupted.store(true, Ordering::Release);
            return true;
        }
        let slice_limit_ms = if in_dispose {
            DISPOSE_BUDGET.as_millis() as u64
        } else {
            SYNC_SLICE_LIMIT.as_millis() as u64
        };
        let slice_start = self.slice_start_ms.load(Ordering::Relaxed);
        if now.saturating_sub(slice_start) > slice_limit_ms {
            self.interrupt_reason.store(REASON_SYNC_SLICE, Ordering::Release);
            self.interrupted.store(true, Ordering::Release);
            return true;
        }
        false
    }
}

fn envelope_ok(data: Value) -> String {
    json!({ "ok": true, "data": data }).to_string()
}

fn envelope_err(err: &OvpError) -> String {
    json!({
        "ok": false,
        "code": err.code,
        "message": err.message,
        "retryAfterSec": err.retry_after_sec,
        "retryable": err.retryable,
        "details": err.details,
    })
    .to_string()
}

fn log_http_400(logs: &PluginLogs, method: &str, url: &str, http: &ovp_net::HttpResult) {
    if http.status != 400 {
        return;
    }
    let redacted_url = Url::parse(url)
        .map(|u| {
            let host = u.host_str().unwrap_or("");
            format!("{}://{host}{}", u.scheme(), u.path())
        })
        .unwrap_or_else(|_| "<invalid-url>".to_string());
    let ct = http
        .headers
        .get("content-type")
        .map(String::as_str)
        .unwrap_or("-");
    let body_text = String::from_utf8_lossy(&http.body)
        .replace(['\r', '\n'], " ");
    let snippet: String = body_text.trim().chars().take(160).collect();
    logs.push(
        LogLevel::Warn,
        "http",
        format!("HTTP 400 {method} {redacted_url} ct={ct} body={snippet}"),
        None,
    );
}

fn parse_http_fetch_spec(p: &Value) -> Result<HttpRequestSpec> {
    let url = req_str(p, "url")?.to_string();
    let method = p["method"].as_str().unwrap_or("GET").to_string();
    let mut headers = BTreeMap::new();
    if let Some(obj) = p["headers"].as_object() {
        for (k, v) in obj {
            if let Some(s) = v.as_str() {
                headers.insert(k.clone(), s.to_string());
            }
        }
    }
    let body = opt_b64(p, "bodyB64")?;
    let timeout_ms = p["timeoutMs"].as_u64().unwrap_or(15_000).clamp(500, 60_000);
    let redirect = match p["redirect"].as_str().unwrap_or("follow") {
        "manual" => RedirectMode::Manual,
        _ => RedirectMode::Follow,
    };
    let credentials = match p["credentials"].as_str().unwrap_or("include") {
        "omit" => CredentialsMode::Omit,
        _ => CredentialsMode::Include,
    };
    let max_bytes = p["maxBytes"]
        .as_u64()
        .unwrap_or(8 * 1024 * 1024)
        .min(16 * 1024 * 1024) as usize;
    let cache_ttl_sec = p["cacheTtlSec"].as_u64();

    Ok(HttpRequestSpec {
        url,
        method,
        headers,
        body,
        timeout: Duration::from_millis(timeout_ms),
        redirect,
        credentials,
        max_bytes,
        cache_ttl_sec,
    })
}

struct NativeBridge {
    logs: PluginLogs,
    html: HtmlRegistry,
    network: Option<Arc<PluginNetwork>>,
    kv: Option<Arc<PluginKvStore>>,
    tokio_handle: Option<tokio::runtime::Handle>,
    interrupt: Arc<SharedInterrupt>,
    fallback_rt: Option<tokio::runtime::Runtime>,
}

impl NativeBridge {
    fn new(
        logs: PluginLogs,
        network: Option<Arc<PluginNetwork>>,
        kv: Option<Arc<PluginKvStore>>,
        tokio_handle: Option<tokio::runtime::Handle>,
        interrupt: Arc<SharedInterrupt>,
    ) -> Self {
        Self {
            logs,
            html: HtmlRegistry::default(),
            network,
            kv,
            tokio_handle,
            interrupt,
            fallback_rt: None,
        }
    }

    fn run_async<F: std::future::Future>(&mut self, fut: F) -> F::Output {
        if let Some(handle) = &self.tokio_handle {
            handle.block_on(fut)
        } else {
            let rt = self.fallback_rt.get_or_insert_with(|| {
                tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                    .expect("failed to build fallback tokio runtime")
            });
            rt.block_on(fut)
        }
    }

    fn dispatch(&mut self, op: &str, p: Value, call_id: &str) -> Result<Value> {
        let res = self.dispatch_inner(op, p, call_id);
        if op.starts_with("html.") || op.starts_with("crypto.") {
            self.interrupt.refresh_slice();
        }
        res
    }

    fn dispatch_inner(&mut self, op: &str, p: Value, call_id: &str) -> Result<Value> {
        match op {
            "http.fetch" => {
                let net = self
                    .network
                    .as_ref()
                    .cloned()
                    .ok_or_else(|| OvpError::unsupported("http.fetch is unavailable in this sandbox"))?;
                let spec = parse_http_fetch_spec(&p)?;
                let method = spec.method.clone();
                let url = spec.url.clone();

                let cancel = self
                    .interrupt
                    .active_cancel
                    .lock()
                    .unwrap()
                    .clone()
                    .unwrap_or_default();
                // Network I/O must not trip the 1-second JS synchronous CPU slice timer.
                self.interrupt.pause_slice(true);
                let res = self.run_async(net.fetch(spec, cancel));
                self.interrupt.pause_slice(false);
                self.interrupt.refresh_slice();

                let http = res?;
                log_http_400(&self.logs, &method, &url, &http);
                Ok(json!({
                    "status": http.status,
                    "ok": http.ok,
                    "url": http.url,
                    "headers": http.headers,
                    "setCookies": http.set_cookies,
                    "bodyB64": codec::base64_encode(&http.body, false, true),
                    "fromCache": http.from_cache,
                }))
            }
            "cookies.get" => {
                let net = self
                    .network
                    .as_ref()
                    .ok_or_else(|| OvpError::unsupported("cookies unavailable in this sandbox"))?;
                let parsed = Url::parse(req_str(&p, "url")?)
                    .map_err(|_| OvpError::invalid("invalid cookie URL"))?;
                Ok(json!(net.cookies.get_ordinary(&parsed)))
            }
            "cookies.set" => {
                let net = self
                    .network
                    .as_ref()
                    .ok_or_else(|| OvpError::unsupported("cookies unavailable in this sandbox"))?;
                let parsed = Url::parse(req_str(&p, "url")?)
                    .map_err(|_| OvpError::invalid("invalid cookie URL"))?;
                let c = &p["cookie"];
                let entry = CookieEntry {
                    name: req_str(c, "name")?.to_string(),
                    value: c["value"].as_str().unwrap_or("").to_string(),
                    domain: c["domain"].as_str().unwrap_or("").to_string(),
                    path: c["path"].as_str().unwrap_or("/").to_string(),
                    host_only: c["hostOnly"].as_bool().unwrap_or(true),
                    secure: c["secure"].as_bool().unwrap_or(parsed.scheme() == "https"),
                    http_only: c["httpOnly"].as_bool().unwrap_or(false),
                    expires_at: c["expiresAt"].as_u64(),
                };
                net.cookies.set_ordinary(&parsed, entry)?;
                Ok(Value::Null)
            }
            "cookies.clear" => {
                let net = self
                    .network
                    .as_ref()
                    .ok_or_else(|| OvpError::unsupported("cookies unavailable in this sandbox"))?;
                let target = match p["url"].as_str() {
                    Some(u) if !u.is_empty() => Some(
                        Url::parse(u).map_err(|_| OvpError::invalid("invalid cookie clear URL"))?,
                    ),
                    _ => None,
                };
                net.cookies.clear(target.as_ref())?;
                Ok(Value::Null)
            }
            "storage.get" => {
                let kv = self
                    .kv
                    .as_ref()
                    .ok_or_else(|| OvpError::unsupported("storage unavailable in this sandbox"))?;
                let key = req_str(&p, "key")?;
                match kv.get(key)? {
                    Some(val) => Ok(serde_json::to_value(val).unwrap_or(Value::Null)),
                    None => Ok(Value::Null),
                }
            }
            "storage.set" => {
                let kv = self
                    .kv
                    .as_ref()
                    .ok_or_else(|| OvpError::unsupported("storage unavailable in this sandbox"))?;
                let key = req_str(&p, "key")?;
                let value: WireValue = serde_json::from_value(p["value"].clone())
                    .map_err(|e| OvpError::invalid(format!("invalid storage value: {e}")))?;
                let ttl = p["ttlSec"].as_u64();
                kv.set(key, value, ttl)?;
                Ok(Value::Null)
            }
            "storage.delete" => {
                let kv = self
                    .kv
                    .as_ref()
                    .ok_or_else(|| OvpError::unsupported("storage unavailable in this sandbox"))?;
                kv.delete(req_str(&p, "key")?)?;
                Ok(Value::Null)
            }
            "storage.keys" => {
                let kv = self
                    .kv
                    .as_ref()
                    .ok_or_else(|| OvpError::unsupported("storage unavailable in this sandbox"))?;
                Ok(json!(kv.keys(p["prefix"].as_str())))
            }
            "storage.clear" => {
                let kv = self
                    .kv
                    .as_ref()
                    .ok_or_else(|| OvpError::unsupported("storage unavailable in this sandbox"))?;
                kv.clear()?;
                Ok(Value::Null)
            }
            "log.push" => {
                let level = match p["level"].as_str().unwrap_or("info") {
                    "debug" => LogLevel::Debug,
                    "warn" => LogLevel::Warn,
                    "error" => LogLevel::Error,
                    _ => LogLevel::Info,
                };
                let source = p["source"].as_str().unwrap_or("plugin");
                let message = p["message"].as_str().unwrap_or("");
                self.logs.push(level, source, message, None);
                Ok(Value::Null)
            }
            "codec.utf8ToBase64" => {
                let text = req_str(&p, "text")?;
                Ok(json!(codec::base64_encode(text.as_bytes(), false, true)))
            }
            "codec.latin1ToBase64" => {
                let latin1 = req_str(&p, "latin1")?;
                let bytes: Vec<u8> = latin1.chars().map(|c| c as u8).collect();
                Ok(json!(codec::base64_encode(&bytes, false, true)))
            }
            "codec.base64ToBytes" => {
                let text = req_str(&p, "text")?;
                let bytes = codec::base64_decode(text)?;
                Ok(json!(bytes))
            }
            "codec.utf8Encode" => {
                let text = req_str(&p, "text")?;
                Ok(json!(text.as_bytes()))
            }
            "codec.decodeText" => {
                let bytes = req_byte_array(&p, "bytes")?;
                let charset = req_str(&p, "charset")?;
                Ok(json!(codec::decode_text(&bytes, charset)?))
            }
            "codec.base64Encode" => {
                let bytes = codec::base64_decode(req_str(&p, "dataB64")?)?;
                let url_safe = p["urlSafe"].as_bool().unwrap_or(false);
                let pad = p["pad"].as_bool().unwrap_or(true);
                Ok(json!(codec::base64_encode(&bytes, url_safe, pad)))
            }
            "codec.base64DecodeToCanonical" => {
                let bytes = codec::base64_decode(req_str(&p, "text")?)?;
                Ok(json!(codec::base64_encode(&bytes, false, true)))
            }
            "codec.hexEncode" => {
                let bytes = codec::base64_decode(req_str(&p, "dataB64")?)?;
                Ok(json!(codec::hex_encode(&bytes)))
            }
            "codec.hexDecodeToBase64" => {
                let bytes = codec::hex_decode(req_str(&p, "text")?)?;
                Ok(json!(codec::base64_encode(&bytes, false, true)))
            }
            "crypto.digest" => {
                let algo = req_str(&p, "algorithm")?;
                let data = codec::base64_decode(req_str(&p, "dataB64")?)?;
                let out = crypto::digest(algo, &data)?;
                Ok(json!(codec::base64_encode(&out, false, true)))
            }
            "crypto.hmac" => {
                let algo = req_str(&p, "algorithm")?;
                let key = codec::base64_decode(req_str(&p, "keyB64")?)?;
                let data = codec::base64_decode(req_str(&p, "dataB64")?)?;
                let out = crypto::hmac_sign(algo, &key, &data)?;
                Ok(json!(codec::base64_encode(&out, false, true)))
            }
            "crypto.aesEncrypt" => {
                let mode = req_str(&p, "mode")?;
                let key = codec::base64_decode(req_str(&p, "keyB64")?)?;
                let iv = opt_b64(&p, "ivB64")?;
                let padding = p["padding"].as_str().unwrap_or("pkcs7");
                let aad = opt_b64(&p, "aadB64")?;
                let data = codec::base64_decode(req_str(&p, "dataB64")?)?;
                let out = crypto::aes_encrypt(
                    mode,
                    &key,
                    iv.as_deref(),
                    padding,
                    aad.as_deref(),
                    &data,
                )?;
                Ok(json!(codec::base64_encode(&out, false, true)))
            }
            "crypto.aesDecrypt" => {
                let mode = req_str(&p, "mode")?;
                let key = codec::base64_decode(req_str(&p, "keyB64")?)?;
                let iv = opt_b64(&p, "ivB64")?;
                let padding = p["padding"].as_str().unwrap_or("pkcs7");
                let aad = opt_b64(&p, "aadB64")?;
                let data = codec::base64_decode(req_str(&p, "dataB64")?)?;
                let out = crypto::aes_decrypt(
                    mode,
                    &key,
                    iv.as_deref(),
                    padding,
                    aad.as_deref(),
                    &data,
                )?;
                Ok(json!(codec::base64_encode(&out, false, true)))
            }
            "crypto.rsaEncrypt" => {
                let pem = req_str(&p, "publicKey")?;
                let padding = req_str(&p, "padding")?;
                let data = codec::base64_decode(req_str(&p, "dataB64")?)?;
                let out = crypto::rsa_encrypt(pem, padding, &data)?;
                Ok(json!(codec::base64_encode(&out, false, true)))
            }
            "crypto.randomBytes" => {
                let len = p["length"]
                    .as_u64()
                    .ok_or_else(|| OvpError::invalid("randomBytes requires integer length"))?
                    as usize;
                let out = crypto::random_bytes(len)?;
                Ok(json!(codec::base64_encode(&out, false, true)))
            }
            "crypto.randomUUID" => Ok(json!(crypto::random_uuid())),
            "url.parse" => {
                let input = req_str(&p, "input")?;
                let parsed = match p["base"].as_str() {
                    Some(base) => {
                        let base_url =
                            Url::parse(base).map_err(|_| OvpError::invalid("invalid base URL"))?;
                        base_url
                            .join(input)
                            .map_err(|_| OvpError::invalid("invalid relative URL"))?
                    }
                    None => Url::parse(input).map_err(|_| OvpError::invalid("invalid URL"))?,
                };
                Ok(url_to_json(&parsed))
            }
            "url.mutate" => {
                let href = req_str(&p, "href")?;
                let field = req_str(&p, "field")?;
                let value = req_str(&p, "value")?;
                let mut u = Url::parse(href).map_err(|_| OvpError::invalid("invalid URL"))?;
                mutate_url_whatwg(&mut u, field, value)?;
                Ok(url_to_json(&u))
            }
            "url.parseQuery" => {
                let q = req_str(&p, "query")?;
                let entries: Vec<[String; 2]> = url::form_urlencoded::parse(q.as_bytes())
                    .map(|(k, v)| [k.into_owned(), v.into_owned()])
                    .collect();
                Ok(json!(entries))
            }
            "url.formatQuery" => {
                let arr = p["entries"]
                    .as_array()
                    .ok_or_else(|| OvpError::invalid("entries must be array"))?;
                let mut ser = url::form_urlencoded::Serializer::new(String::new());
                for pair in arr {
                    if let (Some(k), Some(v)) = (pair[0].as_str(), pair[1].as_str()) {
                        ser.append_pair(k, v);
                    }
                }
                Ok(json!(ser.finish()))
            }
            "html.parse" => {
                let html = req_str(&p, "html")?;
                let (doc_id, node_id, tag) = self.html.parse(call_id, html)?;
                Ok(json!({ "docId": doc_id, "nodeId": node_id, "tag": tag }))
            }
            "html.select" => {
                let (doc_id, node_id) = req_html_ref(&p)?;
                let selector = req_str(&p, "selector")?;
                Ok(json!(self.html.select(doc_id, node_id, selector)?))
            }
            "html.text" => {
                let (doc_id, node_id) = req_html_ref(&p)?;
                Ok(json!(self.html.text(doc_id, node_id)?))
            }
            "html.ownText" => {
                let (doc_id, node_id) = req_html_ref(&p)?;
                Ok(json!(self.html.own_text(doc_id, node_id)?))
            }
            "html.attr" => {
                let (doc_id, node_id) = req_html_ref(&p)?;
                let name = req_str(&p, "name")?;
                Ok(json!(self.html.attr(doc_id, node_id, name)?))
            }
            "html.attrs" => {
                let (doc_id, node_id) = req_html_ref(&p)?;
                Ok(json!(self.html.attrs(doc_id, node_id)?))
            }
            "html.innerHtml" => {
                let (doc_id, node_id) = req_html_ref(&p)?;
                Ok(json!(self.html.inner_html(doc_id, node_id)?))
            }
            "html.outerHtml" => {
                let (doc_id, node_id) = req_html_ref(&p)?;
                Ok(json!(self.html.outer_html(doc_id, node_id)?))
            }
            "html.parent" => {
                let (doc_id, node_id) = req_html_ref(&p)?;
                Ok(json!(self.html.parent(doc_id, node_id)?))
            }
            "html.children" => {
                let (doc_id, node_id) = req_html_ref(&p)?;
                Ok(json!(self.html.children(doc_id, node_id)?))
            }
            _ => Err(OvpError::unsupported(format!("unknown native bridge op: {op}"))),
        }
    }
}

fn req_str<'a>(v: &'a Value, key: &str) -> Result<&'a str> {
    v[key]
        .as_str()
        .ok_or_else(|| OvpError::invalid(format!("missing string field '{key}'")))
}

fn req_byte_array(v: &Value, key: &str) -> Result<Vec<u8>> {
    let arr = v[key]
        .as_array()
        .ok_or_else(|| OvpError::invalid(format!("missing byte array '{key}'")))?;
    let mut out = Vec::with_capacity(arr.len());
    for item in arr {
        let n = item
            .as_u64()
            .filter(|n| *n <= 255)
            .ok_or_else(|| OvpError::invalid("byte array contains out-of-range value"))?;
        out.push(n as u8);
    }
    Ok(out)
}

fn opt_b64(v: &Value, key: &str) -> Result<Option<Vec<u8>>> {
    match v.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) => Ok(Some(codec::base64_decode(s)?)),
        _ => Err(OvpError::invalid(format!("field '{key}' must be base64 string or null"))),
    }
}

fn req_html_ref(v: &Value) -> Result<(u64, usize)> {
    let doc_id = v["docId"]
        .as_u64()
        .ok_or_else(|| OvpError::invalid("missing docId"))?;
    let node_id = v["nodeId"]
        .as_u64()
        .ok_or_else(|| OvpError::invalid("missing nodeId"))? as usize;
    Ok((doc_id, node_id))
}

fn url_to_json(u: &Url) -> Value {
    let host = match (u.host_str(), u.port()) {
        (Some(h), Some(p)) => format!("{h}:{p}"),
        (Some(h), None) => h.to_string(),
        _ => String::new(),
    };
    let search = match u.query() {
        Some(q) if !q.is_empty() => format!("?{q}"),
        _ => String::new(),
    };
    let hash = match u.fragment() {
        Some(f) if !f.is_empty() => format!("#{f}"),
        _ => String::new(),
    };
    json!({
        "href": u.as_str(),
        "origin": u.origin().ascii_serialization(),
        "protocol": format!("{}:", u.scheme()),
        "username": u.username(),
        "password": u.password().unwrap_or(""),
        "host": host,
        "hostname": u.host_str().unwrap_or(""),
        "port": u.port().map(|p| p.to_string()).unwrap_or_default(),
        "pathname": u.path(),
        "search": search,
        "hash": hash,
    })
}

/// Applies WHATWG URL setter semantics, including port reset/leading-digits parsing
/// and preserving existing port when setting `host` without a port suffix.
fn mutate_url_whatwg(u: &mut Url, field: &str, value: &str) -> Result<()> {
    match field {
        "protocol" => {
            let clean = value.trim_end_matches(':');
            let _ = u.set_scheme(clean);
        }
        "username" => {
            let _ = u.set_username(value);
        }
        "password" => {
            let _ = u.set_password(if value.is_empty() { None } else { Some(value) });
        }
        "hostname" => {
            let _ = u.set_host(if value.is_empty() { None } else { Some(value) });
        }
        "host" => {
            // Preserve current port when `host` omits a `:port` segment.
            if let Some((h, p)) = split_host_and_port(value) {
                let _ = u.set_host(Some(h));
                let _ = apply_whatwg_port(u, p);
            } else if !value.is_empty() {
                let _ = u.set_host(Some(value));
            }
        }
        "port" => {
            let _ = apply_whatwg_port(u, value);
        }
        "pathname" => {
            u.set_path(value);
        }
        "search" => {
            let stripped = value.strip_prefix('?').unwrap_or(value);
            u.set_query(if stripped.is_empty() {
                None
            } else {
                Some(stripped)
            });
        }
        "hash" => {
            let stripped = value.strip_prefix('#').unwrap_or(value);
            u.set_fragment(if stripped.is_empty() {
                None
            } else {
                Some(stripped)
            });
        }
        _ => return Err(OvpError::invalid(format!("unknown URL field: {field}"))),
    }
    Ok(())
}

fn split_host_and_port(input: &str) -> Option<(&str, &str)> {
    if input.starts_with('[') {
        let close = input.find(']')?;
        let rest = &input[close + 1..];
        rest.strip_prefix(':').map(|p| (&input[..=close], p))
    } else {
        input.rsplit_once(':')
    }
}

fn apply_whatwg_port(u: &mut Url, raw: &str) -> std::result::Result<(), ()> {
    if raw.is_empty() {
        return u.set_port(None);
    }
    // WHATWG parses leading ASCII digits up to the first non-digit.
    let digits: String = raw.chars().take_while(|c| c.is_ascii_digit()).collect();
    if digits.is_empty() {
        return Ok(());
    }
    if let Ok(port) = digits.parse::<u16>() {
        let default = default_scheme_port(u.scheme());
        if default == Some(port) {
            let _ = u.set_port(None);
        } else {
            let _ = u.set_port(Some(port));
        }
    }
    Ok(())
}

fn default_scheme_port(scheme: &str) -> Option<u16> {
    match scheme {
        "http" | "ws" => Some(80),
        "https" | "wss" => Some(443),
        "ftp" => Some(21),
        _ => None,
    }
}

type AsyncQueue = Rc<RefCell<Vec<(String, String, String)>>>;

fn setup_engine(
    logs: PluginLogs,
    network: Option<Arc<PluginNetwork>>,
    kv: Option<Arc<PluginKvStore>>,
    tokio_handle: Option<tokio::runtime::Handle>,
) -> Result<(
    Runtime,
    Context,
    Persistent<Object<'static>>,
    Rc<RefCell<NativeBridge>>,
    Arc<SharedInterrupt>,
    AsyncQueue,
)> {
    let runtime = Runtime::new().map_err(|e| OvpError::internal(e.to_string()))?;
    runtime.set_memory_limit(DEFAULT_MEMORY_LIMIT_BYTES);
    runtime.set_max_stack_size(DEFAULT_STACK_LIMIT_BYTES);

    let interrupt = SharedInterrupt::new();
    {
        let interrupt = Arc::clone(&interrupt);
        runtime.set_interrupt_handler(Some(Box::new(move || interrupt.should_interrupt())));
    }

    let context = Context::full(&runtime).map_err(|e| OvpError::internal(e.to_string()))?;
    let native = Rc::new(RefCell::new(NativeBridge::new(
        logs,
        network,
        kv,
        tokio_handle,
        Arc::clone(&interrupt),
    )));
    let outgoing_async: AsyncQueue = Rc::new(RefCell::new(Vec::new()));

    let controller = context
        .with(|ctx| -> rquickjs::Result<Persistent<Object<'static>>> {
            let native_ref = Rc::clone(&native);
            ctx.globals().set(
                "__ovpSync",
                Function::new(
                    ctx.clone(),
                    move |op: String, raw_params: String, call_id: String| -> String {
                        let res = serde_json::from_str::<Value>(&raw_params)
                            .map_err(|_| OvpError::invalid("invalid native bridge JSON"))
                            .and_then(|p| native_ref.borrow_mut().dispatch(&op, p, &call_id));
                        match res {
                            Ok(data) => envelope_ok(data),
                            Err(err) => envelope_err(&err),
                        }
                    },
                )?,
            )?;
            let async_ref = Rc::clone(&outgoing_async);
            ctx.globals().set(
                "__ovpAsync",
                Function::new(
                    ctx.clone(),
                    move |task_id: String, op: String, raw_params: String| {
                        async_ref.borrow_mut().push((task_id, op, raw_params));
                    },
                )?,
            )?;
            let ctrl: Object = ctx.eval(PRELUDE)?;
            Ok(Persistent::save(&ctx, ctrl))
        })
        .map_err(|e| OvpError::internal(format!("failed to initialize OVP JS prelude: {e}")))?;

    Ok((runtime, context, controller, native, interrupt, outgoing_async))
}

fn drain_jobs(
    ctx: &rquickjs::Ctx<'_>,
    interrupt: &SharedInterrupt,
    cancel: Option<&CancellationToken>,
    budget: Duration,
) -> Result<()> {
    while ctx.execute_pending_job() {
        if cancel.is_some_and(CancellationToken::is_cancelled) {
            return Err(OvpError::new(ErrorCode::Cancelled, "plugin call cancelled"));
        }
        if interrupt.should_interrupt() {
            return Err(interrupt.format_interrupt_error(budget));
        }
        interrupt.refresh_slice();
    }
    Ok(())
}

fn map_js_error(
    ctx: &rquickjs::Ctx<'_>,
    err: rquickjs::Error,
    interrupt: &SharedInterrupt,
    cancel: Option<&CancellationToken>,
    budget: Duration,
) -> OvpError {
    if cancel.is_some_and(CancellationToken::is_cancelled) {
        return OvpError::new(ErrorCode::Cancelled, "plugin call cancelled");
    }
    if interrupt.interrupted.load(Ordering::SeqCst) {
        return interrupt.format_interrupt_error(budget);
    }
    if let rquickjs::Error::Exception = err {
        let caught = ctx.catch();
        if let Some(obj) = caught.as_object() {
            let code_str: Option<String> = obj.get("code").ok();
            let message: String = obj
                .get::<_, String>("message")
                .unwrap_or_else(|_| "JS exception".to_string());
            if let Some(code_s) = code_str {
                if let Ok(code) = serde_json::from_value::<ErrorCode>(Value::String(code_s)) {
                    return OvpError::new(code, message);
                }
            }
            return OvpError::internal(message);
        }
    }
    OvpError::internal(format!("QuickJS runtime error: {err}"))
}

fn parse_serialized_error(raw: Option<String>) -> OvpError {
    let Some(text) = raw else {
        return OvpError::internal("unknown plugin error");
    };
    if let Ok(val) = serde_json::from_str::<Value>(&text) {
        let code = serde_json::from_value::<ErrorCode>(val["code"].clone())
            .unwrap_or(ErrorCode::Internal);
        let msg = val["message"]
            .as_str()
            .unwrap_or("plugin execution failed")
            .to_string();
        let mut err = OvpError::new(code, msg);
        err.retry_after_sec = val["retryAfterSec"].as_u64();
        err.retryable = val["retryable"].as_bool();
        if !val["details"].is_null() {
            err.details = Some(val["details"].clone());
        }
        return err;
    }
    OvpError::internal(text)
}

/// Phase 1 inspection: evaluates module top-level within a 5s budget and validates
/// exported `meta` WITHOUT executing the `create(host)` factory function.
pub fn inspect_module(code: &str) -> Result<PluginMeta> {
    let logs = PluginLogs::new();
    let (_rt, ctx_holder, ctrl_persist, _native, interrupt, outgoing_async) =
        setup_engine(logs, None, None, None)?;

    interrupt.begin_window(MODULE_INIT_BUDGET, None, false);
    let result: Result<PluginMeta> = ctx_holder.with(|ctx| {
        let (evaluated, eval_promise) = Module::declare(ctx.clone(), "plugin.js", code)
            .and_then(|m| m.eval())
            .map_err(|e| map_js_error(&ctx, e, &interrupt, None, MODULE_INIT_BUDGET))?;
        let _ = eval_promise;
        drain_jobs(&ctx, &interrupt, None, MODULE_INIT_BUDGET)?;
        outgoing_async.borrow_mut().clear();

        let ns = evaluated
            .namespace()
            .map_err(|e| map_js_error(&ctx, e, &interrupt, None, MODULE_INIT_BUDGET))?;
        let ctrl = ctrl_persist.clone().restore(&ctx).map_err(|e| OvpError::internal(e.to_string()))?;
        let extract: Function = ctrl.get("extractMeta").map_err(|e| OvpError::internal(e.to_string()))?;
        let meta_json: String = extract
            .call((ns,))
            .map_err(|e| map_js_error(&ctx, e, &interrupt, None, MODULE_INIT_BUDGET))?;

        let meta: PluginMeta = serde_json::from_str(&meta_json)
            .map_err(|e| OvpError::invalid(format!("invalid plugin meta: {e}")))?;
        meta.validate()?;
        Ok(meta)
    });
    let _ = interrupt.end_window();
    result
}

enum WorkerMsg {
    Call {
        method: String,
        args: Value,
        request_id: String,
        timeout: Duration,
        cancel: CancellationToken,
        reply: mpsc::Sender<Result<Value>>,
    },
    Shutdown {
        reply: mpsc::Sender<()>,
    },
}

/// Dedicated single-plugin sandbox worker running on its own OS thread.
pub struct PluginWorker {
    pub meta: PluginMeta,
    pub methods: BTreeSet<String>,
    pub logs: PluginLogs,
    tx: mpsc::Sender<WorkerMsg>,
    thread: Option<JoinHandle<()>>,
}

impl PluginWorker {
    pub fn spawn(config: WorkerConfig) -> Result<Self> {
        let (tx, rx) = mpsc::channel::<WorkerMsg>();
        let (init_tx, init_rx) = mpsc::channel::<Result<(PluginMeta, BTreeSet<String>)>>();
        let logs = config.logs.clone();
        let thread_name = format!("ovp-w-{}", config.env.plugin.id);

        let handle = std::thread::Builder::new()
            .name(thread_name)
            .spawn(move || worker_thread_main(config, rx, init_tx))
            .map_err(|e| OvpError::internal(format!("failed to spawn plugin worker thread: {e}")))?;

        let (meta, methods) = init_rx
            .recv()
            .map_err(|_| OvpError::internal("plugin worker terminated during initialization"))??;

        Ok(Self {
            meta,
            methods,
            logs,
            tx,
            thread: Some(handle),
        })
    }

    pub fn call(
        &self,
        method: impl Into<String>,
        args: Value,
        request_id: impl Into<String>,
        timeout: Duration,
        cancel: CancellationToken,
    ) -> Result<Value> {
        let (reply_tx, reply_rx) = mpsc::channel();
        self.tx
            .send(WorkerMsg::Call {
                method: method.into(),
                args,
                request_id: request_id.into(),
                timeout,
                cancel,
                reply: reply_tx,
            })
            .map_err(|_| OvpError::internal("plugin worker is no longer running"))?;

        reply_rx
            .recv()
            .map_err(|_| OvpError::internal("plugin worker exited before replying"))?
    }

    pub fn shutdown(mut self) {
        let (reply_tx, reply_rx) = mpsc::channel();
        if self.tx.send(WorkerMsg::Shutdown { reply: reply_tx }).is_ok() {
            let _ = reply_rx.recv_timeout(Duration::from_secs(2));
        }
        if let Some(handle) = self.thread.take() {
            let _ = handle.join();
        }
    }
}

impl Drop for PluginWorker {
    fn drop(&mut self) {
        let (reply_tx, reply_rx) = mpsc::channel();
        if self.tx.send(WorkerMsg::Shutdown { reply: reply_tx }).is_ok() {
            let _ = reply_rx.recv_timeout(Duration::from_secs(2));
        }
        if let Some(handle) = self.thread.take() {
            let _ = handle.join();
        }
    }
}

fn worker_thread_main(
    config: WorkerConfig,
    rx: mpsc::Receiver<WorkerMsg>,
    init_tx: mpsc::Sender<Result<(PluginMeta, BTreeSet<String>)>>,
) {
    let (_rt, ctx_holder, ctrl_persist, native, interrupt, outgoing_async) = match setup_engine(
        config.logs.clone(),
        config.network.clone(),
        config.kv.clone(),
        config.tokio_handle.clone(),
    ) {
        Ok(engine) => engine,
        Err(err) => {
            let _ = init_tx.send(Err(err));
            return;
        }
    };

    let network_opt = config.network.clone();
    let worker_logs = config.logs.clone();
    let mut fallback_rt: Option<tokio::runtime::Runtime> = None;
    let shared_tokio_handle = config.tokio_handle.clone();

    // Phase 1: Module top-level evaluation + meta validation (5s budget).
    interrupt.begin_window(MODULE_INIT_BUDGET, None, false);
    let init_res: Result<(PluginMeta, BTreeSet<String>)> = ctx_holder.with(|ctx| {
        let (evaluated, _promise) = Module::declare(ctx.clone(), "plugin.js", config.code.as_str())
            .and_then(|m| m.eval())
            .map_err(|e| map_js_error(&ctx, e, &interrupt, None, MODULE_INIT_BUDGET))?;
        drain_jobs(&ctx, &interrupt, None, MODULE_INIT_BUDGET)?;
        outgoing_async.borrow_mut().clear();

        let ns = evaluated
            .namespace()
            .map_err(|e| map_js_error(&ctx, e, &interrupt, None, MODULE_INIT_BUDGET))?;
        let ctrl = ctrl_persist.clone().restore(&ctx).map_err(|e| OvpError::internal(e.to_string()))?;
        let extract: Function = ctrl.get("extractMeta").map_err(|e| OvpError::internal(e.to_string()))?;
        let meta_json: String = extract
            .call((ns.clone(),))
            .map_err(|e| map_js_error(&ctx, e, &interrupt, None, MODULE_INIT_BUDGET))?;
        let meta: PluginMeta = serde_json::from_str(&meta_json)
            .map_err(|e| OvpError::invalid(format!("invalid plugin meta: {e}")))?;
        meta.validate()?;
        let _ = interrupt.end_window();

        // Phase 2: Factory initialization (5s separate budget).
        interrupt.begin_window(FACTORY_INIT_BUDGET, None, false);
        let init_factory: Function =
            ctrl.get("initFactory").map_err(|e| OvpError::internal(e.to_string()))?;
        let cfg_json = json!({
            "env": config.env,
            "settings": config.settings,
            "endpoint": config.endpoint,
        })
        .to_string();
        let known_json = serde_json::to_string(KNOWN_METHODS).unwrap();

        let result_box: Object = init_factory
            .call((ns, cfg_json, known_json))
            .map_err(|e| map_js_error(&ctx, e, &interrupt, None, FACTORY_INIT_BUDGET))?;
        drain_jobs(&ctx, &interrupt, None, FACTORY_INIT_BUDGET)?;
        outgoing_async.borrow_mut().clear();
        if let Ok(clear_fn) = ctrl.get::<_, Function>("clearPendingAsync") {
            let _ = clear_fn.call::<_, ()>(());
        }

        let done: bool = result_box.get("done").unwrap_or(false);
        if !done {
            return Err(OvpError::new(
                ErrorCode::Timeout,
                "plugin factory Promise never settled",
            ));
        }
        let ok: bool = result_box.get("ok").unwrap_or(false);
        if !ok {
            let err_json: Option<String> = result_box.get("errorJson").ok();
            return Err(parse_serialized_error(err_json));
        }
        let methods_json: String = result_box
            .get("methodsJson")
            .unwrap_or_else(|_| "[]".to_string());
        let methods_vec: Vec<String> = serde_json::from_str(&methods_json).unwrap_or_default();
        let methods: BTreeSet<String> = methods_vec.into_iter().collect();
        validate_capabilities(meta.kind, &methods)?;
        native.borrow_mut().html.release_call("__factory__");
        Ok((meta, methods))
    });
    let _ = interrupt.end_window();

    match init_res {
        Ok(ready) => {
            if init_tx.send(Ok(ready)).is_err() {
                return;
            }
        }
        Err(err) => {
            let _ = init_tx.send(Err(err));
            return;
        }
    }

    let mut poisoned = false;

    while let Ok(msg) = rx.recv() {
        match msg {
            WorkerMsg::Call {
                method,
                args,
                request_id,
                timeout,
                cancel,
                reply,
            } => {
                if poisoned {
                    let _ = reply.send(Err(OvpError::internal(
                        "plugin runtime is poisoned and requires restart",
                    )));
                    continue;
                }
                if cancel.is_cancelled() {
                    let _ = reply.send(Err(OvpError::new(
                        ErrorCode::Cancelled,
                        "plugin call cancelled",
                    )));
                    continue;
                }

                let call_deadline = Instant::now() + timeout;
                let call_cancel = cancel.child_token();
                let deadline_ms = std::time::SystemTime::now()
                    .checked_add(timeout)
                    .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                    .map(|d| d.as_millis() as u64);

                let (done_tx, done_rx) = mpsc::channel::<(String, String)>();
                let mut inflight: HashMap<String, CancellationToken> = HashMap::new();
                outgoing_async.borrow_mut().clear();

                // Kick off JS method invocation under initial sync slice.
                interrupt.begin_slice(call_deadline, Some(call_cancel.clone()));
                let box_res: Result<Persistent<Object<'static>>> = ctx_holder.with(|ctx| {
                    let ctrl = ctrl_persist
                        .clone()
                        .restore(&ctx)
                        .map_err(|e| OvpError::internal(e.to_string()))?;
                    let invoke: Function = ctrl
                        .get("invokeMethod")
                        .map_err(|e| OvpError::internal(e.to_string()))?;
                    let args_json = serde_json::to_string(&args)
                        .map_err(|e| OvpError::invalid(format!("invalid call args: {e}")))?;

                    let deadline_val: Option<f64> = deadline_ms.map(|ms| ms as f64);

                    let result_box: Object = invoke
                        .call((method, args_json, request_id.clone(), deadline_val))
                        .map_err(|e| {
                            map_js_error(&ctx, e, &interrupt, Some(&call_cancel), timeout)
                        })?;
                    Ok(Persistent::save(&ctx, result_box))
                });

                let mut box_persist: Option<Persistent<Object<'static>>> = None;
                let call_result: Result<Value> = match box_res {
                    Err(err) => Err(err),
                    Ok(saved_box) => {
                        box_persist = Some(saved_box);
                        loop {
                            // 1. Drain QuickJS microtasks and inspect completion/outgoing async ops.
                            interrupt.begin_slice(call_deadline, Some(call_cancel.clone()));
                            enum StepOutcome {
                                Done(Result<Value>),
                                Pending {
                                    queued: Vec<(String, String, String)>,
                                },
                                Error(OvpError),
                            }
                            let step = ctx_holder.with(|ctx| {
                                if let Err(err) =
                                    drain_jobs(&ctx, &interrupt, Some(&call_cancel), timeout)
                                {
                                    return StepOutcome::Error(err);
                                }
                                let queued = std::mem::take(&mut *outgoing_async.borrow_mut());
                                let rbox = match box_persist.as_ref().unwrap().clone().restore(&ctx)
                                {
                                    Ok(o) => o,
                                    Err(e) => {
                                        return StepOutcome::Error(OvpError::internal(
                                            e.to_string(),
                                        ));
                                    }
                                };
                                if rbox.get::<_, bool>("done").unwrap_or(false) {
                                    let ok: bool = rbox.get("ok").unwrap_or(false);
                                    let res = if !ok {
                                        let err_json: Option<String> = rbox.get("errorJson").ok();
                                        Err(parse_serialized_error(err_json))
                                    } else {
                                        let res_json: String = rbox
                                            .get("resultJson")
                                            .unwrap_or_else(|_| "null".to_string());
                                        serde_json::from_str(&res_json).map_err(|e| {
                                            OvpError::internal(format!(
                                                "invalid plugin JSON result: {e}"
                                            ))
                                        })
                                    };
                                    return StepOutcome::Done(res);
                                }
                                StepOutcome::Pending { queued }
                            });
                            let _ = interrupt.end_window();

                            let queued = match step {
                                StepOutcome::Done(res) => break res,
                                StepOutcome::Error(err) => break Err(err),
                                StepOutcome::Pending { queued } => queued,
                            };

                            // 2. Dispatch outgoing async operations concurrently on Tokio.
                            for (task_id, op, raw_params) in queued {
                                if op == "cancel" {
                                    if let Some(tok) = inflight.remove(&task_id) {
                                        tok.cancel();
                                    }
                                    continue;
                                }
                                let parsed = match serde_json::from_str::<Value>(&raw_params) {
                                    Ok(v) => v,
                                    Err(_) => {
                                        let _ = done_tx.send((
                                            task_id,
                                            envelope_err(&OvpError::invalid(
                                                "invalid async bridge JSON",
                                            )),
                                        ));
                                        continue;
                                    }
                                };
                                match op.as_str() {
                                    "http.fetch" => {
                                        let Some(net) = network_opt.clone() else {
                                            let _ = done_tx.send((
                                                task_id,
                                                envelope_err(&OvpError::unsupported(
                                                    "http.fetch is unavailable in this sandbox",
                                                )),
                                            ));
                                            continue;
                                        };
                                        let spec = match parse_http_fetch_spec(&parsed) {
                                            Ok(s) => s,
                                            Err(err) => {
                                                let _ = done_tx.send((task_id, envelope_err(&err)));
                                                continue;
                                            }
                                        };
                                        let rt_handle = match &shared_tokio_handle {
                                            Some(h) => h.clone(),
                                            None => fallback_rt
                                                .get_or_insert_with(|| {
                                                    tokio::runtime::Builder::new_multi_thread()
                                                        .worker_threads(2)
                                                        .enable_all()
                                                        .build()
                                                        .expect(
                                                            "failed to build fallback tokio runtime",
                                                        )
                                                })
                                                .handle()
                                                .clone(),
                                        };
                                        let task_cancel = call_cancel.child_token();
                                        inflight.insert(task_id.clone(), task_cancel.clone());
                                        let tx = done_tx.clone();
                                        let method = spec.method.clone();
                                        let url = spec.url.clone();
                                        let logs_for_task = worker_logs.clone();
                                        rt_handle.spawn(async move {
                                            let env = match net.fetch(spec, task_cancel).await {
                                                Ok(http) => {
                                                    log_http_400(&logs_for_task, &method, &url, &http);
                                                    envelope_ok(json!({
                                                        "status": http.status,
                                                        "ok": http.ok,
                                                        "url": http.url,
                                                        "headers": http.headers,
                                                        "setCookies": http.set_cookies,
                                                        "bodyB64": codec::base64_encode(&http.body, false, true),
                                                        "fromCache": http.from_cache,
                                                    }))
                                                }
                                                Err(err) => envelope_err(&err),
                                            };
                                            let _ = tx.send((task_id, env));
                                        });
                                    }
                                    "timer.sleep" => {
                                        let ms = parsed["ms"].as_u64().unwrap_or(0).min(60_000);
                                        let rt_handle = match &shared_tokio_handle {
                                            Some(h) => h.clone(),
                                            None => fallback_rt
                                                .get_or_insert_with(|| {
                                                    tokio::runtime::Builder::new_multi_thread()
                                                        .worker_threads(2)
                                                        .enable_all()
                                                        .build()
                                                        .expect(
                                                            "failed to build fallback tokio runtime",
                                                        )
                                                })
                                                .handle()
                                                .clone(),
                                        };
                                        let task_cancel = call_cancel.child_token();
                                        inflight.insert(task_id.clone(), task_cancel.clone());
                                        let tx = done_tx.clone();
                                        rt_handle.spawn(async move {
                                            let env = tokio::select! {
                                                _ = task_cancel.cancelled() => {
                                                    envelope_err(&OvpError::new(
                                                        ErrorCode::Cancelled,
                                                        "timer cancelled",
                                                    ))
                                                }
                                                _ = tokio::time::sleep(Duration::from_millis(ms)) => {
                                                    envelope_ok(Value::Null)
                                                }
                                            };
                                            let _ = tx.send((task_id, env));
                                        });
                                    }
                                    other => {
                                        let _ = done_tx.send((
                                            task_id,
                                            envelope_err(&OvpError::unsupported(format!(
                                                "unknown async bridge op: {other}"
                                            ))),
                                        ));
                                    }
                                }
                            }

                            // 3. Drain immediately ready completions before checking unsettled Promise.
                            let mut ready_batch = Vec::new();
                            while let Ok(item) = done_rx.try_recv() {
                                ready_batch.push(item);
                            }

                            if ready_batch.is_empty() {
                                if inflight.is_empty() {
                                    break Err(OvpError::new(
                                        ErrorCode::Timeout,
                                        "plugin method Promise did not settle",
                                    ));
                                }

                                // 4. Wait for the next async task completion while checking cancel/deadline.
                                let wait_err = loop {
                                    if call_cancel.is_cancelled() {
                                        break Some(OvpError::new(
                                            ErrorCode::Cancelled,
                                            "plugin call cancelled",
                                        ));
                                    }
                                    let now = Instant::now();
                                    if now >= call_deadline {
                                        break Some(OvpError::new(
                                            ErrorCode::Timeout,
                                            format!(
                                                "plugin call exceeded {}s time budget",
                                                timeout.as_secs()
                                            ),
                                        ));
                                    }
                                    let wait = (call_deadline - now).min(Duration::from_millis(50));
                                    match done_rx.recv_timeout(wait) {
                                        Ok(first) => {
                                            ready_batch.push(first);
                                            while let Ok(more) = done_rx.try_recv() {
                                                ready_batch.push(more);
                                            }
                                            break None;
                                        }
                                        Err(mpsc::RecvTimeoutError::Timeout) => continue,
                                        Err(mpsc::RecvTimeoutError::Disconnected) => {
                                            break Some(OvpError::internal(
                                                "async bridge channel disconnected",
                                            ));
                                        }
                                    }
                                };
                                if let Some(err) = wait_err {
                                    break Err(err);
                                }
                            }

                            // 5. Deliver settled async results back to JS Promises.
                            interrupt.begin_slice(call_deadline, Some(call_cancel.clone()));
                            let deliver_res: Result<()> = ctx_holder.with(|ctx| {
                                let ctrl = ctrl_persist
                                    .clone()
                                    .restore(&ctx)
                                    .map_err(|e| OvpError::internal(e.to_string()))?;
                                let settle: Function = ctrl
                                    .get("settleAsync")
                                    .map_err(|e| OvpError::internal(e.to_string()))?;
                                for (task_id, env_json) in ready_batch {
                                    inflight.remove(&task_id);
                                    settle
                                        .call::<_, ()>((task_id, env_json))
                                        .map_err(|e| {
                                            map_js_error(
                                                &ctx,
                                                e,
                                                &interrupt,
                                                Some(&call_cancel),
                                                timeout,
                                            )
                                        })?;
                                }
                                Ok(())
                            });
                            let _ = interrupt.end_window();
                            if let Err(err) = deliver_res {
                                break Err(err);
                            }
                        }
                    }
                };

                // Cancel all remaining in-flight async tasks immediately.
                call_cancel.cancel();
                inflight.clear();
                outgoing_async.borrow_mut().clear();

                interrupt.begin_window(DISPOSE_BUDGET, None, true);
                ctx_holder.with(|ctx| {
                    if call_result.is_err() {
                        if let Some(saved) = box_persist.take() {
                            if let Ok(rbox) = saved.restore(&ctx) {
                                if let Ok(abort_fn) = rbox.get::<_, Function>("abort") {
                                    let _ = abort_fn.call::<_, ()>(());
                                }
                            }
                        }
                    } else {
                        drop(box_persist.take());
                    }
                    if let Ok(ctrl) = ctrl_persist.clone().restore(&ctx) {
                        if let Ok(clear_fn) = ctrl.get::<_, Function>("clearPendingAsync") {
                            let _ = clear_fn.call::<_, ()>(());
                        }
                    }
                });
                let was_interrupted = interrupt.end_window();
                // Release all native HTML handles belonging to this callId immediately.
                native.borrow_mut().html.release_call(&request_id);

                if was_interrupted && matches!(call_result, Err(ref e) if e.code == ErrorCode::Timeout) {
                    // Explicit interrupt flag was already reset by `end_window()`.
                    // Runtime remains usable for subsequent calls unless OOM occurred.
                    let _ = &mut poisoned;
                }
                let _ = reply.send(call_result);
            }
            WorkerMsg::Shutdown { reply } => {
                if !poisoned {
                    interrupt.begin_window(DISPOSE_BUDGET, None, true);
                    ctx_holder.with(|ctx| {
                        if let Ok(ctrl) = ctrl_persist.clone().restore(&ctx) {
                            if let Ok(dispose_fn) = ctrl.get::<_, Function>("disposeSync") {
                                let _ = dispose_fn.call::<_, ()>(());
                            }
                        }
                    });
                    let _ = interrupt.end_window();
                }
                native.borrow_mut().html.clear();
                let _ = reply.send(());
                break;
            }
        }
    }
}
