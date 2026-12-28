//! Application-level upstream proxy preferences (system / custom / off) and
//! isolated connectivity probe that does not mutate active preferences.

use crate::policy::NetworkSecurityPolicy;
use ovp_model::{ErrorCode, OvpError, Result};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, RwLock};
use std::time::{Duration, Instant};
use url::Url;

const SYSTEM_PROXY_CHECK_INTERVAL: Duration = Duration::from_secs(2);

#[cfg(target_os = "macos")]
fn read_macos_proxy_tuple(
    map: &system_configuration::core_foundation::dictionary::CFDictionary<
        system_configuration::core_foundation::string::CFString,
        system_configuration::core_foundation::base::CFType,
    >,
    enable_key: system_configuration::core_foundation::string::CFStringRef,
    host_key: system_configuration::core_foundation::string::CFStringRef,
    port_key: system_configuration::core_foundation::string::CFStringRef,
) -> (bool, String, Option<i32>) {
    use system_configuration::core_foundation::number::CFNumber;
    use system_configuration::core_foundation::string::CFString;

    let enabled = map
        .find(enable_key)
        .and_then(|v| v.downcast::<CFNumber>())
        .and_then(|n| n.to_i32())
        .unwrap_or(0)
        == 1;
    let host = map
        .find(host_key)
        .and_then(|v| v.downcast::<CFString>())
        .map(|s| s.to_string())
        .unwrap_or_default();
    let port = map
        .find(port_key)
        .and_then(|v| v.downcast::<CFNumber>())
        .and_then(|n| n.to_i32());
    (enabled, host, port)
}

#[cfg(target_os = "macos")]
fn macos_socks_only_fallback() -> Option<String> {
    use system_configuration::dynamic_store::SCDynamicStoreBuilder;
    use system_configuration::sys::schema_definitions::{
        kSCPropNetProxiesHTTPEnable, kSCPropNetProxiesHTTPPort, kSCPropNetProxiesHTTPProxy,
        kSCPropNetProxiesHTTPSEnable, kSCPropNetProxiesHTTPSPort, kSCPropNetProxiesHTTPSProxy,
        kSCPropNetProxiesSOCKSEnable, kSCPropNetProxiesSOCKSPort, kSCPropNetProxiesSOCKSProxy,
    };

    let store = SCDynamicStoreBuilder::new("ovp-net").build()?;
    let map = store.get_proxies()?;
    let (http_on, _, _) = read_macos_proxy_tuple(
        &map,
        unsafe { kSCPropNetProxiesHTTPEnable },
        unsafe { kSCPropNetProxiesHTTPProxy },
        unsafe { kSCPropNetProxiesHTTPPort },
    );
    let (https_on, _, _) = read_macos_proxy_tuple(
        &map,
        unsafe { kSCPropNetProxiesHTTPSEnable },
        unsafe { kSCPropNetProxiesHTTPSProxy },
        unsafe { kSCPropNetProxiesHTTPSPort },
    );
    if http_on || https_on {
        return None;
    }
    let (socks_on, host, port) = read_macos_proxy_tuple(
        &map,
        unsafe { kSCPropNetProxiesSOCKSEnable },
        unsafe { kSCPropNetProxiesSOCKSProxy },
        unsafe { kSCPropNetProxiesSOCKSPort },
    );
    if socks_on && !host.is_empty() {
        if let Some(p) = port {
            return Some(format!("socks5h://{host}:{p}"));
        }
    }
    None
}

#[allow(dead_code)]
fn parse_windows_proxy_server(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }

    let (chosen_scheme, chosen_endpoint) = if trimmed.contains('=') {
        let mut https_ep: Option<&str> = None;
        let mut http_ep: Option<&str> = None;
        let mut socks_ep: Option<&str> = None;
        for part in trimmed.split(';') {
            let entry = part.trim();
            if entry.is_empty() {
                continue;
            }
            if let Some((k, v)) = entry.split_once('=') {
                let key = k.trim().to_ascii_lowercase();
                let val = v.trim();
                if val.is_empty() {
                    continue;
                }
                match key.as_str() {
                    "https" => https_ep = Some(val),
                    "http" => http_ep = Some(val),
                    "socks" | "socks5" => socks_ep = Some(val),
                    _ => {}
                }
            }
        }
        if let Some(ep) = https_ep {
            ("https", ep)
        } else if let Some(ep) = http_ep {
            ("http", ep)
        } else if let Some(ep) = socks_ep {
            ("socks5h", ep)
        } else {
            return None;
        }
    } else {
        ("http", trimmed)
    };

    let lower = chosen_endpoint.to_ascii_lowercase();
    let candidate = if lower.starts_with("http://")
        || lower.starts_with("https://")
        || lower.starts_with("socks5://")
        || lower.starts_with("socks5h://")
    {
        chosen_endpoint.to_string()
    } else if chosen_scheme == "socks5h" {
        format!("socks5h://{chosen_endpoint}")
    } else {
        format!("http://{chosen_endpoint}")
    };

    let parsed = Url::parse(&candidate).ok()?;
    if parsed.host_str().is_none() || parsed.port().is_none() {
        return None;
    }
    Some(candidate)
}

#[cfg(target_os = "windows")]
fn read_windows_registry_proxy() -> Option<(bool, String)> {
    use std::ffi::c_void;
    use std::ptr;

    const HKEY_CURRENT_USER: *mut c_void = 0x8000_0001usize as *mut c_void;
    const RRF_RT_REG_DWORD: u32 = 0x0000_0010;
    const RRF_RT_REG_SZ: u32 = 0x0000_0002;
    const ERROR_SUCCESS: i32 = 0;

    #[link(name = "advapi32")]
    extern "system" {
        fn RegGetValueW(
            hkey: *mut c_void,
            lp_sub_key: *const u16,
            lp_value: *const u16,
            dw_flags: u32,
            pdw_type: *mut u32,
            pv_data: *mut c_void,
            pcb_data: *mut u32,
        ) -> i32;
    }

    fn wide_z(s: &str) -> Vec<u16> {
        s.encode_utf16().chain(std::iter::once(0)).collect()
    }

    let sub_key = wide_z("Software\\Microsoft\\Windows\\CurrentVersion\\Internet Settings");
    let enable_name = wide_z("ProxyEnable");
    let mut enable_val: u32 = 0;
    let mut enable_size: u32 = std::mem::size_of::<u32>() as u32;
    let rc_enable = unsafe {
        RegGetValueW(
            HKEY_CURRENT_USER,
            sub_key.as_ptr(),
            enable_name.as_ptr(),
            RRF_RT_REG_DWORD,
            ptr::null_mut(),
            (&mut enable_val as *mut u32).cast::<c_void>(),
            &mut enable_size,
        )
    };
    if rc_enable != ERROR_SUCCESS {
        return None;
    }

    let server_name = wide_z("ProxyServer");
    let mut server_size: u32 = 0;
    let rc_query = unsafe {
        RegGetValueW(
            HKEY_CURRENT_USER,
            sub_key.as_ptr(),
            server_name.as_ptr(),
            RRF_RT_REG_SZ,
            ptr::null_mut(),
            ptr::null_mut(),
            &mut server_size,
        )
    };
    let mut server = String::new();
    if rc_query == ERROR_SUCCESS && server_size >= 2 {
        let mut buf = vec![0u16; (server_size as usize).div_ceil(2)];
        let rc_read = unsafe {
            RegGetValueW(
                HKEY_CURRENT_USER,
                sub_key.as_ptr(),
                server_name.as_ptr(),
                RRF_RT_REG_SZ,
                ptr::null_mut(),
                buf.as_mut_ptr().cast::<c_void>(),
                &mut server_size,
            )
        };
        if rc_read == ERROR_SUCCESS {
            let end = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
            server = String::from_utf16_lossy(&buf[..end]);
        }
    }

    Some((enable_val != 0, server))
}

#[cfg(target_os = "windows")]
fn windows_system_proxy_url() -> Option<String> {
    let (enabled, server) = read_windows_registry_proxy()?;
    if !enabled {
        return None;
    }
    parse_windows_proxy_server(&server)
}

#[cfg(target_os = "windows")]
fn has_proxy_env_var() -> bool {
    [
        "HTTP_PROXY",
        "http_proxy",
        "HTTPS_PROXY",
        "https_proxy",
        "ALL_PROXY",
        "all_proxy",
    ]
    .iter()
    .any(|k| std::env::var(k).map(|v| !v.trim().is_empty()).unwrap_or(false))
}

fn system_proxy_signature() -> String {
    let mut parts = Vec::new();
    for key in [
        "HTTP_PROXY",
        "http_proxy",
        "HTTPS_PROXY",
        "https_proxy",
        "ALL_PROXY",
        "all_proxy",
        "NO_PROXY",
        "no_proxy",
    ] {
        if let Ok(v) = std::env::var(key) {
            parts.push(format!("{key}={v}"));
        }
    }
    #[cfg(target_os = "macos")]
    {
        use system_configuration::dynamic_store::SCDynamicStoreBuilder;
        use system_configuration::sys::schema_definitions::{
            kSCPropNetProxiesHTTPEnable, kSCPropNetProxiesHTTPPort, kSCPropNetProxiesHTTPProxy,
            kSCPropNetProxiesHTTPSEnable, kSCPropNetProxiesHTTPSPort, kSCPropNetProxiesHTTPSProxy,
            kSCPropNetProxiesSOCKSEnable, kSCPropNetProxiesSOCKSPort, kSCPropNetProxiesSOCKSProxy,
        };
        if let Some(map) = SCDynamicStoreBuilder::new("ovp-net")
            .build()
            .and_then(|s| s.get_proxies())
        {
            let h = read_macos_proxy_tuple(
                &map,
                unsafe { kSCPropNetProxiesHTTPEnable },
                unsafe { kSCPropNetProxiesHTTPProxy },
                unsafe { kSCPropNetProxiesHTTPPort },
            );
            let hs = read_macos_proxy_tuple(
                &map,
                unsafe { kSCPropNetProxiesHTTPSEnable },
                unsafe { kSCPropNetProxiesHTTPSProxy },
                unsafe { kSCPropNetProxiesHTTPSPort },
            );
            let sk = read_macos_proxy_tuple(
                &map,
                unsafe { kSCPropNetProxiesSOCKSEnable },
                unsafe { kSCPropNetProxiesSOCKSProxy },
                unsafe { kSCPropNetProxiesSOCKSPort },
            );
            parts.push(format!("mac:h={h:?};hs={hs:?};sk={sk:?}"));
        }
    }
    #[cfg(target_os = "windows")]
    {
        if let Some((enabled, server)) = read_windows_registry_proxy() {
            parts.push(format!("win:en={enabled};srv={server}"));
        }
    }
    parts.join("|")
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum ProxyMode {
    #[default]
    System,
    Custom,
    Off,
}

impl ProxyMode {
    pub fn parse(raw: &str) -> Result<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "" | "system" | "auto" => Ok(Self::System),
            "custom" | "manual" => Ok(Self::Custom),
            "off" | "none" | "direct" => Ok(Self::Off),
            _ => Err(OvpError::invalid(format!("invalid proxy mode: {raw}"))),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct ProxyConfig {
    pub mode: ProxyMode,
    #[serde(default)]
    pub url: String,
}

impl ProxyConfig {
    pub fn validated(mode: ProxyMode, raw_url: &str) -> Result<Self> {
        match mode {
            ProxyMode::System | ProxyMode::Off => Ok(Self {
                mode,
                url: String::new(),
            }),
            ProxyMode::Custom => {
                let normalized = normalize_proxy_url(raw_url)?;
                Ok(Self {
                    mode,
                    url: normalized,
                })
            }
        }
    }

    pub fn configured_proxy_host(&self) -> Option<String> {
        if self.mode != ProxyMode::Custom {
            return None;
        }
        Url::parse(&self.url)
            .ok()
            .and_then(|u| u.host_str().map(|s| s.to_ascii_lowercase()))
    }

    pub fn apply_to_builder(&self, builder: reqwest::ClientBuilder) -> Result<reqwest::ClientBuilder> {
        match self.mode {
            ProxyMode::System => {
                #[cfg(target_os = "macos")]
                if let Some(socks_url) = macos_socks_only_fallback() {
                    if let Ok(proxy) = reqwest::Proxy::all(&socks_url) {
                        return Ok(builder.no_proxy().proxy(proxy));
                    }
                }
                #[cfg(target_os = "windows")]
                if !has_proxy_env_var() {
                    if let Some(win_url) = windows_system_proxy_url() {
                        if let Ok(proxy) = reqwest::Proxy::all(&win_url) {
                            return Ok(builder.no_proxy().proxy(proxy));
                        }
                    }
                }
                Ok(builder)
            }
            ProxyMode::Off => Ok(builder.no_proxy()),
            ProxyMode::Custom => {
                let proxy = reqwest::Proxy::all(&self.url)
                    .map_err(|e| OvpError::invalid(format!("invalid proxy URL: {e}")))?;
                Ok(builder.no_proxy().proxy(proxy))
            }
        }
    }
}

pub fn normalize_proxy_url(raw: &str) -> Result<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(OvpError::invalid("custom proxy mode requires a proxy URL"));
    }
    let parsed = Url::parse(trimmed).map_err(|_| OvpError::invalid("invalid proxy URL"))?;
    match parsed.scheme() {
        "http" | "https" | "socks5" | "socks5h" => {}
        other => {
            return Err(OvpError::invalid(format!(
                "unsupported proxy scheme '{other}' (expected http/https/socks5/socks5h)"
            )));
        }
    }
    if parsed.host_str().is_none() || parsed.port().is_none() {
        return Err(OvpError::invalid("proxy URL must include both host and port"));
    }
    Ok(parsed.to_string())
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProxyProbeResult {
    pub ok: bool,
    pub mode: ProxyMode,
    pub target: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub status: Option<u16>,
    pub latency_ms: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

pub struct ProxyManager {
    state: RwLock<ProxyConfig>,
    persist_path: RwLock<Option<PathBuf>>,
    generation: AtomicU64,
    last_sys_check: Mutex<(Instant, String)>,
}

impl Default for ProxyManager {
    fn default() -> Self {
        Self::new()
    }
}

impl ProxyManager {
    pub fn new() -> Self {
        Self {
            state: RwLock::new(ProxyConfig::default()),
            persist_path: RwLock::new(None),
            generation: AtomicU64::new(1),
            last_sys_check: Mutex::new((Instant::now(), system_proxy_signature())),
        }
    }

    pub fn generation(&self) -> u64 {
        self.generation.load(Ordering::Acquire)
    }

    /// Returns the active proxy generation, polling OS proxy settings (at most
    /// once per 2s) when in `ProxyMode::System` so toggling a system proxy while
    /// the app is open rotates pooled HTTP clients automatically.
    pub fn effective_generation(&self) -> u64 {
        if self.state.read().unwrap().mode == ProxyMode::System {
            let mut guard = self.last_sys_check.lock().unwrap();
            if guard.0.elapsed() >= SYSTEM_PROXY_CHECK_INTERVAL {
                let sig = system_proxy_signature();
                guard.0 = Instant::now();
                if sig != guard.1 {
                    guard.1 = sig;
                    self.generation.fetch_add(1, Ordering::AcqRel);
                }
            }
        }
        self.generation.load(Ordering::Acquire)
    }

    /// Forces an immediate system proxy signature refresh when in `ProxyMode::System`.
    pub fn refresh_system_proxy(&self) -> u64 {
        if self.state.read().unwrap().mode == ProxyMode::System {
            let mut guard = self.last_sys_check.lock().unwrap();
            let sig = system_proxy_signature();
            guard.0 = Instant::now();
            if sig != guard.1 {
                guard.1 = sig;
                self.generation.fetch_add(1, Ordering::AcqRel);
            }
        }
        self.generation.load(Ordering::Acquire)
    }

    pub fn bind_dir(&self, dir: &Path) -> Result<()> {
        let path = dir.join("proxy.json");
        if path.exists() {
            if let Ok(bytes) = std::fs::read(&path) {
                if let Ok(cfg) = serde_json::from_slice::<ProxyConfig>(&bytes) {
                    if let Ok(valid) = ProxyConfig::validated(cfg.mode, &cfg.url) {
                        *self.state.write().unwrap() = valid;
                        self.generation.fetch_add(1, Ordering::AcqRel);
                    }
                }
            }
        }
        *self.persist_path.write().unwrap() = Some(path);
        Ok(())
    }

    pub fn get(&self) -> ProxyConfig {
        self.state.read().unwrap().clone()
    }

    pub fn set(&self, mode: ProxyMode, raw_url: &str) -> Result<ProxyConfig> {
        let next = ProxyConfig::validated(mode, raw_url)?;
        if let Some(path) = self.persist_path.read().unwrap().as_ref() {
            let bytes =
                serde_json::to_vec_pretty(&next).map_err(|e| OvpError::internal(e.to_string()))?;
            ovp_store::atomic_write(path, &bytes)?;
        }
        *self.state.write().unwrap() = next.clone();
        self.generation.fetch_add(1, Ordering::AcqRel);
        Ok(next)
    }

    /// Probes connectivity to `target_url` with an isolated one-shot client without
    /// altering the currently saved proxy configuration.
    pub async fn probe(
        mode: ProxyMode,
        raw_url: &str,
        target_url: &str,
        policy: NetworkSecurityPolicy,
    ) -> Result<ProxyProbeResult> {
        let cfg = ProxyConfig::validated(mode, raw_url)?;
        let target = policy.validate_url(target_url, !policy.strict_private_block)?;

        let mut builder = reqwest::Client::builder()
            .timeout(Duration::from_secs(8))
            .redirect(reqwest::redirect::Policy::none());
        builder = cfg.apply_to_builder(builder)?;

        if cfg.mode == ProxyMode::Off {
            let pinned = policy.resolve_and_pin(&target).await?;
            if let Some(host) = target.host_str() {
                builder = builder.resolve_to_addrs(host, &pinned);
            }
        }

        let client = builder
            .build()
            .map_err(|e| OvpError::new(ErrorCode::Network, format!("failed to build probe client: {e}")))?;

        let started = Instant::now();
        match client.head(target.clone()).send().await {
            Ok(resp) => Ok(ProxyProbeResult {
                ok: true,
                mode: cfg.mode,
                target: target.to_string(),
                status: Some(resp.status().as_u16()),
                latency_ms: started.elapsed().as_millis() as u64,
                error: None,
            }),
            Err(err) => Ok(ProxyProbeResult {
                ok: false,
                mode: cfg.mode,
                target: target.to_string(),
                status: None,
                latency_ms: started.elapsed().as_millis() as u64,
                error: Some(err.to_string()),
            }),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_and_normalizes_proxy_configs() {
        assert!(ProxyConfig::validated(ProxyMode::Custom, "socks5://127.0.0.1:1080").is_ok());
        assert!(ProxyConfig::validated(ProxyMode::Custom, "http://127.0.0.1:7890").is_ok());
        assert!(ProxyConfig::validated(ProxyMode::Custom, "ftp://127.0.0.1:21").is_err());
        assert!(ProxyConfig::validated(ProxyMode::Custom, "http://127.0.0.1").is_err());
        assert!(ProxyConfig::validated(ProxyMode::Off, "").is_ok());
    }

    #[test]
    fn parses_windows_proxy_server_formats() {
        assert_eq!(
            parse_windows_proxy_server("127.0.0.1:7890").as_deref(),
            Some("http://127.0.0.1:7890")
        );
        assert_eq!(
            parse_windows_proxy_server(
                "http=127.0.0.1:7890;https=127.0.0.1:7891;socks=127.0.0.1:7892"
            )
            .as_deref(),
            Some("http://127.0.0.1:7891")
        );
        assert_eq!(
            parse_windows_proxy_server("socks=127.0.0.1:10808").as_deref(),
            Some("socks5h://127.0.0.1:10808")
        );
        assert_eq!(
            parse_windows_proxy_server("http=http://127.0.0.1:7890").as_deref(),
            Some("http://127.0.0.1:7890")
        );
        assert_eq!(parse_windows_proxy_server(""), None);
        assert_eq!(parse_windows_proxy_server("invalid-no-port"), None);
    }
}
