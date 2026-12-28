//! Safe network layer for OVP: SSRF/mixed-DNS pinning, proxy management & probing,
//! dual-track cookie isolation, and layered rate-limiting / coalescing scheduler.

pub mod cookies;
pub mod policy;
pub mod proxy;
pub mod scheduler;

pub use cookies::{CookieEntry, DualCookieJar, WebLoginSession};
pub use policy::{
    filter_dns_answers, is_ip_allowed_strict, sanitize_request_headers,
    strip_cross_origin_credentials, NetworkSecurityPolicy, MAX_REDIRECTS,
};
pub use proxy::{normalize_proxy_url, ProxyConfig, ProxyManager, ProxyMode, ProxyProbeResult};
pub use scheduler::{
    is_tls_or_h2_retryable_error, CredentialsMode, HttpRequestSpec, HttpResult, NetworkHub,
    PluginNetwork, PolicyDnsResolver, RedirectMode,
};
