//! SSRF protection, mixed-DNS IPv4/IPv6 filtering, DNS pinning, and header sanitization.

use ovp_model::{ErrorCode, OvpError, Result};
use std::collections::BTreeMap;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use url::Url;

pub const MAX_REDIRECTS: usize = 5;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct NetworkSecurityPolicy {
    pub strict_private_block: bool,
}

impl Default for NetworkSecurityPolicy {
    fn default() -> Self {
        Self {
            strict_private_block: true,
        }
    }
}

impl NetworkSecurityPolicy {
    /// Validates scheme, absence of embedded credentials/control chars, and hostname rules.
    pub fn validate_url(&self, raw: &str, allow_insecure_http: bool) -> Result<Url> {
        if raw.chars().any(|c| c.is_control()) {
            return Err(OvpError::invalid("URL contains disallowed control characters"));
        }
        let parsed = Url::parse(raw.trim()).map_err(|_| OvpError::invalid("invalid target URL"))?;
        if !parsed.username().is_empty() || parsed.password().is_some() {
            return Err(OvpError::invalid("URL embedded credentials are not permitted"));
        }
        match parsed.scheme() {
            "https" => {}
            "http" if allow_insecure_http => {}
            other => {
                return Err(OvpError::invalid(format!(
                    "disallowed URL scheme '{other}' (allowInsecureHttp={allow_insecure_http})"
                )));
            }
        }
        let host = parsed
            .host_str()
            .ok_or_else(|| OvpError::invalid("URL must contain a host"))?;

        if self.strict_private_block {
            validate_hostname_strict(host)?;
            if let Ok(ip) = host.trim_matches(|c| c == '[' || c == ']').parse::<IpAddr>() {
                if !is_ip_allowed_strict(ip) {
                    return Err(OvpError::invalid(format!(
                        "strict security policy blocked private/reserved IP: {ip}"
                    )));
                }
            }
        }
        Ok(parsed)
    }

    /// Resolves a URL host via system DNS and returns pinned socket addresses after
    /// applying mixed-DNS IPv4/IPv6 filtering.
    pub async fn resolve_and_pin(&self, url: &Url) -> Result<Vec<SocketAddr>> {
        let host = url
            .host_str()
            .ok_or_else(|| OvpError::invalid("URL missing host"))?;
        let port = url
            .port_or_known_default()
            .ok_or_else(|| OvpError::invalid("URL missing known port"))?;

        if let Ok(ip) = host.trim_matches(|c| c == '[' || c == ']').parse::<IpAddr>() {
            let allowed = filter_dns_answers(&[ip], self.strict_private_block)?;
            return Ok(allowed.into_iter().map(|a| SocketAddr::new(a, port)).collect());
        }

        let resolved: Vec<SocketAddr> = tokio::net::lookup_host((host, port))
            .await
            .map_err(|e| OvpError::new(ErrorCode::Network, format!("DNS resolution failed: {e}")))?
            .collect();

        if resolved.is_empty() {
            return Err(OvpError::new(ErrorCode::Network, "DNS returned no addresses"));
        }
        let ips: Vec<IpAddr> = resolved.iter().map(SocketAddr::ip).collect();
        let allowed = filter_dns_answers(&ips, self.strict_private_block)?;
        Ok(allowed.into_iter().map(|ip| SocketAddr::new(ip, port)).collect())
    }
}

fn validate_hostname_strict(host: &str) -> Result<()> {
    let lower = host.trim_end_matches('.').to_ascii_lowercase();
    if lower == "localhost"
        || lower.ends_with(".localhost")
        || lower.ends_with(".local")
        || lower.ends_with(".internal")
        || lower.ends_with(".localdomain")
    {
        return Err(OvpError::invalid(format!(
            "strict security policy blocked local hostname: {host}"
        )));
    }
    Ok(())
}

/// Checks whether an IP is permitted under strict security mode.
/// Explicitly permits proxy FakeIP range `198.18.0.0/15` (RFC 2544 benchmark space used by TUN proxies).
pub fn is_ip_allowed_strict(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => is_ipv4_allowed_strict(v4),
        IpAddr::V6(v6) => {
            if let Some(mapped) = v6.to_ipv4_mapped() {
                return is_ipv4_allowed_strict(mapped);
            }
            is_ipv6_allowed_strict(v6)
        }
    }
}

fn is_ipv4_allowed_strict(v4: Ipv4Addr) -> bool {
    let [a, b, _, _] = v4.octets();
    // Allow proxy FakeIP range 198.18.0.0/15 (198.18.0.0 ..= 198.19.255.255).
    if a == 198 && (b == 18 || b == 19) {
        return true;
    }
    if v4.is_private()
        || v4.is_loopback()
        || v4.is_link_local()
        || v4.is_broadcast()
        || v4.is_documentation()
        || v4.is_unspecified()
        || v4.is_multicast()
    {
        return false;
    }
    // Block CGNAT 100.64.0.0/10, 0.0.0.0/8, and reserved 240.0.0.0/4.
    if a == 0 || (a == 100 && (64..=127).contains(&b)) || a >= 240 {
        return false;
    }
    true
}

fn is_ipv6_allowed_strict(v6: Ipv6Addr) -> bool {
    if v6.is_loopback() || v6.is_unspecified() || v6.is_multicast() {
        return false;
    }
    let seg0 = v6.segments()[0];
    // Unique local fc00::/7, link-local fe80::/10, site-local fec0::/10.
    if (seg0 & 0xfe00) == 0xfc00 || (seg0 & 0xffc0) == 0xfe80 || (seg0 & 0xffc0) == 0xfec0 {
        return false;
    }
    // Documentation 2001:db8::/32.
    if seg0 == 0x2001 && v6.segments()[1] == 0x0db8 {
        return false;
    }
    true
}

/// Filters a DNS answer set under strict security rules:
/// - If `strict == false`, returns all addresses unchanged.
/// - If any IPv4 answer is blocked, rejects the whole answer set.
/// - If permitted IPv4 answers exist alongside blocked IPv6 answers (common in dual-stack
///   or local-proxy setups), discards the blocked IPv6 entries and pins to permitted addresses.
/// - Rejects if zero permitted addresses remain.
pub fn filter_dns_answers(ips: &[IpAddr], strict: bool) -> Result<Vec<IpAddr>> {
    if ips.is_empty() {
        return Err(OvpError::new(ErrorCode::Network, "empty DNS answer set"));
    }
    if !strict {
        return Ok(ips.to_vec());
    }

    let mut allowed_v4 = Vec::new();
    let mut allowed_v6 = Vec::new();
    for &ip in ips {
        match ip {
            IpAddr::V4(v4) => {
                if !is_ipv4_allowed_strict(v4) {
                    return Err(OvpError::invalid(format!(
                        "DNS returned blocked IPv4 address: {v4}"
                    )));
                }
                allowed_v4.push(ip);
            }
            IpAddr::V6(v6) => {
                if let Some(mapped) = v6.to_ipv4_mapped() {
                    if !is_ipv4_allowed_strict(mapped) {
                        return Err(OvpError::invalid(format!(
                            "DNS returned blocked IPv4-mapped address: {v6}"
                        )));
                    }
                    allowed_v6.push(ip);
                } else if is_ipv6_allowed_strict(v6) {
                    allowed_v6.push(ip);
                }
                // Blocked native IPv6 is skipped here; accepted only if permitted IPv4/IPv6 exist.
            }
        }
    }

    let mut combined = allowed_v4;
    combined.extend(allowed_v6);
    if combined.is_empty() {
        return Err(OvpError::invalid(
            "DNS resolved exclusively to blocked private/reserved addresses",
        ));
    }
    Ok(combined)
}

/// Drops transport-managed headers that plugins must not override.
pub fn sanitize_request_headers(headers: &BTreeMap<String, String>) -> BTreeMap<String, String> {
    let mut out = BTreeMap::new();
    for (k, v) in headers {
        let lower = k.trim().to_ascii_lowercase();
        if matches!(
            lower.as_str(),
            "" | "host"
                | "content-length"
                | "connection"
                | "transfer-encoding"
                | "accept-encoding"
                | "keep-alive"
                | "proxy-connection"
                | "upgrade"
        ) {
            continue;
        }
        if k.chars().any(|c| c.is_control()) || v.chars().any(|c| c.is_control()) {
            continue;
        }
        out.insert(k.trim().to_string(), v.trim().to_string());
    }
    out
}

/// Removes `Authorization` and `Cookie` headers when crossing origins on redirect.
pub fn strip_cross_origin_credentials(headers: &mut BTreeMap<String, String>) {
    headers.retain(|k, _| {
        let lower = k.to_ascii_lowercase();
        lower != "authorization" && lower != "cookie"
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn strict_policy_blocks_private_and_allows_fakeip() {
        let policy = NetworkSecurityPolicy::default();
        assert!(policy.validate_url("https://198.18.0.1/test", false).is_ok());
        assert!(policy.validate_url("https://127.0.0.1/test", false).is_err());
        assert!(policy.validate_url("https://localhost/test", false).is_err());
        assert!(policy.validate_url("https://nas.local/test", false).is_err());
        assert!(policy.validate_url("http://example.com/a", false).is_err());
        assert!(policy.validate_url("http://example.com/a", true).is_ok());
        assert!(policy.validate_url("https://user:pass@example.com/", false).is_err());
    }

    #[test]
    fn mixed_dns_ignores_blocked_ipv6_when_permitted_ipv4_present() {
        let mixed = vec![
            "1.1.1.1".parse().unwrap(),
            "fe80::1".parse().unwrap(),
            "::1".parse().unwrap(),
        ];
        let filtered = filter_dns_answers(&mixed, true).unwrap();
        assert_eq!(filtered, vec!["1.1.1.1".parse::<IpAddr>().unwrap()]);

        // Any blocked IPv4 rejects the whole set.
        let bad_v4 = vec!["1.1.1.1".parse().unwrap(), "192.168.1.5".parse().unwrap()];
        assert!(filter_dns_answers(&bad_v4, true).is_err());

        // Only blocked IPv6 rejects.
        let only_bad_v6 = vec!["fc00::1".parse().unwrap()];
        assert!(filter_dns_answers(&only_bad_v6, true).is_err());
    }
}
