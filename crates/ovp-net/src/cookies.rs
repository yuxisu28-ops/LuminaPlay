//! Dual-track cookie jar:
//! 1. `ordinary`: standard plugin-accessible cookies + `Set-Cookie` responses.
//! 2. `web_logins`: host-managed HTTPS first-party login sessions keyed by origin
//!    with monotonic `generation` identifiers (bound into GET coalescing keys).

use ovp_model::{OvpError, Result};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};
use url::Url;
use uuid::Uuid;

pub const MAX_COOKIES_PER_JAR: usize = 3000;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CookieEntry {
    pub name: String,
    pub value: String,
    pub domain: String,
    pub path: String,
    #[serde(default)]
    pub host_only: bool,
    #[serde(default)]
    pub secure: bool,
    #[serde(default)]
    pub http_only: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WebLoginSession {
    pub generation: String,
    pub cookies: Vec<CookieEntry>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PersistedJar {
    #[serde(default = "new_generation")]
    ordinary_generation: String,
    #[serde(default)]
    ordinary: Vec<CookieEntry>,
    #[serde(default)]
    web_logins: BTreeMap<String, WebLoginSession>,
}

impl Default for PersistedJar {
    fn default() -> Self {
        Self {
            ordinary_generation: new_generation(),
            ordinary: Vec::new(),
            web_logins: BTreeMap::new(),
        }
    }
}

fn new_generation() -> String {
    Uuid::new_v4().to_string()
}

fn now_sec() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

pub struct DualCookieJar {
    inner: Mutex<PersistedJar>,
    persist_path: Option<PathBuf>,
}

impl Default for DualCookieJar {
    fn default() -> Self {
        Self::in_memory()
    }
}

impl DualCookieJar {
    pub fn in_memory() -> Self {
        Self {
            inner: Mutex::new(PersistedJar::default()),
            persist_path: None,
        }
    }

    pub fn open(path: &Path) -> Self {
        let loaded = std::fs::read(path)
            .ok()
            .and_then(|b| serde_json::from_slice::<PersistedJar>(&b).ok())
            .unwrap_or_default();
        Self {
            inner: Mutex::new(loaded),
            persist_path: Some(path.to_path_buf()),
        }
    }

    fn persist(&self, state: &PersistedJar) -> Result<()> {
        if let Some(path) = &self.persist_path {
            let bytes =
                serde_json::to_vec(state).map_err(|e| OvpError::internal(e.to_string()))?;
            ovp_store::atomic_write(path, &bytes)?;
        }
        Ok(())
    }

    /// Returns a composite generation token for `url`'s origin combining the ordinary jar
    /// and any managed web-login session, used as part of GET coalescing keys.
    pub fn origin_generation(&self, url: &Url) -> String {
        let guard = self.inner.lock().unwrap();
        let origin = url.origin().ascii_serialization();
        let login_gen = guard
            .web_logins
            .get(&origin)
            .map(|s| s.generation.as_str())
            .unwrap_or("none");
        format!("{}:{login_gen}", guard.ordinary_generation)
    }

    /// Returns ordinary cookies matching `url` (host-managed web-login cookies stay hidden
    /// from plugin scripts).
    pub fn get_ordinary(&self, url: &Url) -> Vec<CookieEntry> {
        let guard = self.inner.lock().unwrap();
        let now = now_sec();
        guard
            .ordinary
            .iter()
            .filter(|c| !is_expired(c, now) && cookie_matches(c, url))
            .cloned()
            .collect()
    }

    pub fn set_ordinary(&self, url: &Url, mut entry: CookieEntry) -> Result<()> {
        normalize_cookie(url, &mut entry)?;
        let mut guard = self.inner.lock().unwrap();
        let mut next = guard.clone();
        upsert_cookie(&mut next.ordinary, entry, now_sec())?;
        next.ordinary_generation = new_generation();
        self.persist(&next)?;
        *guard = next;
        Ok(())
    }

    /// Ingests raw `Set-Cookie` headers returned by an HTTP response.
    pub fn ingest_set_cookies(&self, url: &Url, raw_headers: &[String]) -> Result<()> {
        if raw_headers.is_empty() {
            return Ok(());
        }
        let now = now_sec();
        let mut guard = self.inner.lock().unwrap();
        let mut next = guard.clone();
        let mut changed = false;

        for raw in raw_headers {
            if let Ok(parsed) = cookie::Cookie::parse(raw) {
                let host = url.host_str().unwrap_or("").to_ascii_lowercase();
                let (domain, host_only) = match parsed.domain() {
                    Some(d) => (d.trim_start_matches('.').to_ascii_lowercase(), false),
                    None => (host, true),
                };
                let path = parsed
                    .path()
                    .map(String::from)
                    .unwrap_or_else(|| default_cookie_path(url.path()));
                let expires_at = parsed
                    .max_age()
                    .map(|d| {
                        let secs = d.whole_seconds();
                        if secs <= 0 {
                            0
                        } else {
                            now.saturating_add(secs as u64)
                        }
                    })
                    .or_else(|| {
                        parsed
                            .expires_datetime()
                            .map(|dt| dt.unix_timestamp().max(0) as u64)
                    });
                let entry = CookieEntry {
                    name: parsed.name().to_string(),
                    value: parsed.value().to_string(),
                    domain,
                    path,
                    host_only,
                    secure: parsed.secure().unwrap_or(false),
                    http_only: parsed.http_only().unwrap_or(false),
                    expires_at,
                };
                if cookie_matches(&entry, url) || entry.expires_at == Some(0) {
                    upsert_cookie(&mut next.ordinary, entry, now)?;
                    changed = true;
                }
            }
        }
        if changed {
            next.ordinary_generation = new_generation();
            self.persist(&next)?;
            *guard = next;
        }
        Ok(())
    }

    /// Commits a host-managed first-party web login session for an HTTPS origin.
    pub fn replace_web_login(
        &self,
        initial_url: &Url,
        final_url: &Url,
        cookies: Vec<CookieEntry>,
    ) -> Result<String> {
        if initial_url.scheme() != "https" || initial_url.origin() != final_url.origin() {
            return Err(OvpError::invalid(
                "web login must complete on the initial HTTPS origin",
            ));
        }
        if cookies.len() > MAX_COOKIES_PER_JAR {
            return Err(OvpError::invalid("web login cookie count exceeds limit"));
        }
        let now = now_sec();
        let mut sanitized = Vec::new();
        for mut c in cookies {
            normalize_cookie(final_url, &mut c)?;
            if !cookie_matches(&c, final_url) {
                return Err(OvpError::invalid(format!(
                    "web login cookie '{}' does not match completion URL",
                    c.name
                )));
            }
            upsert_cookie(&mut sanitized, c, now)?;
        }

        let origin = initial_url.origin().ascii_serialization();
        let generation = new_generation();
        let mut guard = self.inner.lock().unwrap();
        let mut next = guard.clone();
        next.web_logins.insert(
            origin,
            WebLoginSession {
                generation: generation.clone(),
                cookies: sanitized,
            },
        );
        self.persist(&next)?;
        *guard = next;
        Ok(generation)
    }

    /// Clears matching ordinary cookies AND terminates managed web-login session(s).
    pub fn clear(&self, url: Option<&Url>) -> Result<()> {
        let mut guard = self.inner.lock().unwrap();
        let mut next = guard.clone();
        match url {
            Some(target) => {
                next.ordinary.retain(|c| !cookie_matches(c, target));
                next.web_logins
                    .remove(&target.origin().ascii_serialization());
            }
            None => {
                next.ordinary.clear();
                next.web_logins.clear();
            }
        }
        next.ordinary_generation = new_generation();
        self.persist(&next)?;
        *guard = next;
        Ok(())
    }

    /// Builds the outbound `Cookie` request header for `url` (combining same-origin
    /// host-managed web login cookies and matching ordinary cookies).
    pub fn build_request_header(&self, url: &Url, include_credentials: bool) -> Option<String> {
        if !include_credentials {
            return None;
        }
        let guard = self.inner.lock().unwrap();
        let now = now_sec();
        let origin = url.origin().ascii_serialization();

        // Managed web-login cookies take precedence by name on the same HTTPS origin.
        let mut pairs: BTreeMap<String, String> = BTreeMap::new();
        for c in &guard.ordinary {
            if !is_expired(c, now) && cookie_matches(c, url) {
                pairs.insert(c.name.clone(), c.value.clone());
            }
        }
        if let Some(session) = guard.web_logins.get(&origin) {
            for c in &session.cookies {
                if !is_expired(c, now) && cookie_matches(c, url) {
                    pairs.insert(c.name.clone(), c.value.clone());
                }
            }
        }
        if pairs.is_empty() {
            None
        } else {
            let joined = pairs
                .into_iter()
                .map(|(k, v)| format!("{k}={v}"))
                .collect::<Vec<_>>()
                .join("; ");
            Some(joined)
        }
    }
}

fn is_expired(c: &CookieEntry, now: u64) -> bool {
    c.expires_at.is_some_and(|exp| exp <= now)
}

fn default_cookie_path(req_path: &str) -> String {
    if !req_path.starts_with('/') {
        return "/".to_string();
    }
    match req_path.rfind('/') {
        Some(0) | None => "/".to_string(),
        Some(idx) => req_path[..idx].to_string(),
    }
}

fn normalize_cookie(url: &Url, c: &mut CookieEntry) -> Result<()> {
    if c.name.trim().is_empty()
        || c.name.chars().any(|ch| ch.is_control() || ";= ".contains(ch))
    {
        return Err(OvpError::invalid("invalid cookie name"));
    }
    if c.value.chars().any(|ch| ch.is_control()) {
        return Err(OvpError::invalid("invalid cookie value"));
    }
    let host = url
        .host_str()
        .ok_or_else(|| OvpError::invalid("cookie URL missing host"))?
        .to_ascii_lowercase();
    if c.domain.trim().is_empty() {
        c.domain = host;
        c.host_only = true;
    } else {
        c.domain = c.domain.trim().trim_start_matches('.').to_ascii_lowercase();
    }
    if c.path.trim().is_empty() {
        c.path = "/".to_string();
    }
    if !c.path.starts_with('/') {
        return Err(OvpError::invalid("cookie path must start with '/'"));
    }
    Ok(())
}

fn cookie_matches(c: &CookieEntry, url: &Url) -> bool {
    if c.secure && url.scheme() != "https" {
        return false;
    }
    let Some(host) = url.host_str().map(|h| h.to_ascii_lowercase()) else {
        return false;
    };
    let domain_ok = if c.host_only {
        host == c.domain
    } else {
        host == c.domain || host.ends_with(&format!(".{}", c.domain))
    };
    if !domain_ok {
        return false;
    }
    let req_path = url.path();
    req_path == c.path
        || req_path
            .strip_prefix(&c.path)
            .is_some_and(|tail| c.path.ends_with('/') || tail.starts_with('/'))
}

fn upsert_cookie(list: &mut Vec<CookieEntry>, entry: CookieEntry, now: u64) -> Result<()> {
    list.retain(|existing| {
        !(existing.name == entry.name
            && existing.domain == entry.domain
            && existing.path == entry.path)
    });
    if !is_expired(&entry, now) {
        if list.len() >= MAX_COOKIES_PER_JAR {
            return Err(OvpError::new(
                ovp_model::ErrorCode::StorageFull,
                "cookie jar capacity exceeded",
            ));
        }
        list.push(entry);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dual_track_hides_web_login_from_ordinary_and_rotates_generation() {
        let jar = DualCookieJar::in_memory();
        let site = Url::parse("https://auth.example.com/account").unwrap();
        let other = Url::parse("https://other.example.com/").unwrap();

        let gen0 = jar.origin_generation(&site);
        jar.set_ordinary(
            &site,
            CookieEntry {
                name: "theme".into(),
                value: "dark".into(),
                domain: String::new(),
                path: "/".into(),
                host_only: true,
                secure: true,
                http_only: false,
                expires_at: None,
            },
        )
        .unwrap();
        let gen1 = jar.origin_generation(&site);
        assert_ne!(gen0, gen1);

        jar.replace_web_login(
            &site,
            &site,
            vec![CookieEntry {
                name: "sid".into(),
                value: "secret-session".into(),
                domain: "auth.example.com".into(),
                path: "/".into(),
                host_only: true,
                secure: true,
                http_only: true,
                expires_at: None,
            }],
        )
        .unwrap();
        let gen2 = jar.origin_generation(&site);
        assert_ne!(gen1, gen2);

        // Plugin ordinary read does NOT expose host-managed web login sid.
        let ordinary = jar.get_ordinary(&site);
        assert_eq!(ordinary.len(), 1);
        assert_eq!(ordinary[0].name, "theme");

        // Same-origin outbound header gets both; cross-origin gets none.
        let hdr = jar.build_request_header(&site, true).unwrap();
        assert!(hdr.contains("sid=secret-session"));
        assert!(hdr.contains("theme=dark"));
        assert!(jar.build_request_header(&other, true).is_none());

        // Clear terminates web login too.
        jar.clear(Some(&site)).unwrap();
        assert!(jar.build_request_header(&site, true).is_none());
    }
}
