//! Plugin metadata, settings schema, capability requirements, and version comparison.

use crate::error::{OvpError, Result};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::cmp::Ordering;
use std::collections::{BTreeMap, BTreeSet};

pub const PROTOCOL_VERSION: u32 = 1;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PluginKind {
    Source,
    Resolver,
}

fn default_plugin_kind() -> PluginKind {
    PluginKind::Source
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SettingType {
    Text,
    Password,
    Switch,
    Number,
    Select,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SelectOption {
    pub value: String,
    pub label: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SettingSchema {
    pub key: String,
    #[serde(rename = "type")]
    pub kind: SettingType,
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub placeholder: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub min: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub options: Option<Vec<SelectOption>>,
}

impl SettingSchema {
    pub fn validate(&self) -> Result<()> {
        if self.key.trim().is_empty()
            || !self
                .key
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.'))
        {
            return Err(OvpError::invalid(format!("invalid setting key: {}", self.key)));
        }
        if self.label.trim().is_empty() {
            return Err(OvpError::invalid(format!(
                "setting '{}' requires non-empty label",
                self.key
            )));
        }
        if let (Some(min), Some(max)) = (self.min, self.max) {
            if !min.is_finite() || !max.is_finite() || min > max {
                return Err(OvpError::invalid(format!(
                    "setting '{}' has invalid min/max bounds",
                    self.key
                )));
            }
        }
        if self.kind == SettingType::Select {
            let opts = self.options.as_deref().unwrap_or(&[]);
            if opts.is_empty() {
                return Err(OvpError::invalid(format!(
                    "select setting '{}' must define at least one option",
                    self.key
                )));
            }
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum RequirementKind {
    Feature,
    Api,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PluginRequirement {
    #[serde(rename = "type")]
    pub kind: RequirementKind,
    pub name: String,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TimeoutBudget {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub read: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub playback: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub login: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub transform: Option<f64>,
}

impl TimeoutBudget {
    pub fn validate(&self) -> Result<()> {
        for (name, val) in [
            ("read", self.read),
            ("playback", self.playback),
            ("login", self.login),
            ("transform", self.transform),
        ] {
            if let Some(v) = val {
                if !v.is_finite() || v <= 0.0 || v > 600_000.0 {
                    return Err(OvpError::invalid(format!(
                        "timeout '{name}' must be finite and within (0, 600000]"
                    )));
                }
            }
        }
        Ok(())
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PluginMeta {
    pub id: String,
    pub name: String,
    pub version: String,
    #[serde(alias = "protocol")]
    pub api_version: u32,
    #[serde(default = "default_plugin_kind")]
    pub kind: PluginKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub author: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub homepage: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub update_url: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub matches: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub link_domains: Vec<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub default_headers: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timeouts: Option<TimeoutBudget>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub features: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub requires: Vec<PluginRequirement>,
    #[serde(default)]
    pub allow_insecure_http: bool,
    #[serde(default)]
    pub mature: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub settings: Vec<SettingSchema>,
}

impl PluginMeta {
    pub fn validate(&self) -> Result<()> {
        if self.api_version != PROTOCOL_VERSION {
            return Err(OvpError::invalid(format!(
                "unsupported apiVersion {}, expected {}",
                self.api_version, PROTOCOL_VERSION
            )));
        }
        validate_plugin_id(&self.id)?;
        if self.name.trim().is_empty() || self.name.chars().count() > 80 {
            return Err(OvpError::invalid("plugin name must be 1..=80 characters"));
        }
        parse_version(&self.version)?;
        if let Some(timeouts) = &self.timeouts {
            timeouts.validate()?;
        }
        let mut seen_keys = BTreeSet::new();
        for setting in &self.settings {
            setting.validate()?;
            if !seen_keys.insert(setting.key.as_str()) {
                return Err(OvpError::invalid(format!(
                    "duplicate setting key: {}",
                    setting.key
                )));
            }
        }
        for req in &self.requires {
            if req.name.trim().is_empty() {
                return Err(OvpError::invalid("requirement name cannot be empty"));
            }
        }
        Ok(())
    }

    /// Computes the per-method total execution budget from `meta.timeouts`,
    /// accepting either seconds (HPP convention, e.g. `20`) or milliseconds
    /// (values > 600 are divided by 1000), clamped to sensible per-category bounds.
    pub fn budget_for_method(&self, method: &str) -> std::time::Duration {
        let (raw, default_secs, max_secs) = if method == "transformResource" {
            (self.timeouts.as_ref().and_then(|t| t.transform), 5.0_f64, 10.0_f64)
        } else if matches!(
            method,
            "media.resolvePlayback" | "resolver.resolve" | "live.resolve"
        ) {
            (self.timeouts.as_ref().and_then(|t| t.playback), 20.0_f64, 60.0_f64)
        } else if matches!(method, "auth.submit" | "auth.login") {
            (self.timeouts.as_ref().and_then(|t| t.login), 30.0_f64, 60.0_f64)
        } else {
            (self.timeouts.as_ref().and_then(|t| t.read), 15.0_f64, 30.0_f64)
        };
        let secs = match raw {
            Some(v) if v.is_finite() && v > 0.0 => {
                if v > 600.0 {
                    v / 1000.0
                } else {
                    v
                }
            }
            _ => default_secs,
        };
        std::time::Duration::from_secs_f64(secs.clamp(5.0, max_secs))
    }
}

pub fn validate_plugin_id(id: &str) -> Result<()> {
    if id.is_empty() || id.len() > 80 {
        return Err(OvpError::invalid("plugin id must be 1..=80 bytes"));
    }
    if id.starts_with('.') || id.ends_with('.') || id.contains("..") {
        return Err(OvpError::invalid("plugin id cannot contain path-like dots"));
    }
    if !id
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_'))
    {
        return Err(OvpError::invalid(
            "plugin id must contain only ASCII letters, digits, '.', '-', '_'",
        ));
    }
    Ok(())
}

/// Parsed numeric semantic version with optional prerelease tag (e.g. `1.2.3-beta.1`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedVersion {
    pub core: Vec<u64>,
    pub prerelease: Option<String>,
}

pub fn parse_version(raw: &str) -> Result<ParsedVersion> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.len() > 64 {
        return Err(OvpError::invalid("plugin version must be 1..=64 chars"));
    }
    let without_build = trimmed.split('+').next().unwrap_or(trimmed);
    let mut parts = without_build.splitn(2, '-');
    let core_str = parts.next().unwrap_or("");
    let prerelease = parts
        .next()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from);

    let mut core = Vec::new();
    for seg in core_str.split('.') {
        if seg.is_empty() || !seg.bytes().all(|b| b.is_ascii_digit()) {
            return Err(OvpError::invalid(format!(
                "invalid numeric version segment in '{raw}'"
            )));
        }
        let num = seg
            .parse::<u64>()
            .map_err(|_| OvpError::invalid(format!("version number overflow in '{raw}'")))?;
        core.push(num);
    }
    if core.is_empty() || core.len() > 4 {
        return Err(OvpError::invalid(format!(
            "version '{raw}' must have 1..=4 numeric segments"
        )));
    }
    Ok(ParsedVersion { core, prerelease })
}

/// Compares two version strings numerically (e.g. `1.10.0 > 1.2.0`; release > prerelease).
pub fn compare_versions(a: &str, b: &str) -> Result<Ordering> {
    let va = parse_version(a)?;
    let vb = parse_version(b)?;
    let max_len = va.core.len().max(vb.core.len());
    for i in 0..max_len {
        let na = va.core.get(i).copied().unwrap_or(0);
        let nb = vb.core.get(i).copied().unwrap_or(0);
        match na.cmp(&nb) {
            Ordering::Equal => continue,
            non_eq => return Ok(non_eq),
        }
    }
    Ok(match (&va.prerelease, &vb.prerelease) {
        (None, None) => Ordering::Equal,
        (None, Some(_)) => Ordering::Greater,
        (Some(_), None) => Ordering::Less,
        (Some(pa), Some(pb)) => compare_prerelease(pa, pb),
    })
}

fn compare_prerelease(a: &str, b: &str) -> Ordering {
    let mut ia = a.split('.');
    let mut ib = b.split('.');
    loop {
        match (ia.next(), ib.next()) {
            (None, None) => return Ordering::Equal,
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (Some(sa), Some(sb)) => {
                let ord = match (sa.parse::<u64>(), sb.parse::<u64>()) {
                    (Ok(na), Ok(nb)) => na.cmp(&nb),
                    (Ok(_), Err(_)) => Ordering::Less,
                    (Err(_), Ok(_)) => Ordering::Greater,
                    (Err(_), Err(_)) => sa.cmp(sb),
                };
                if ord != Ordering::Equal {
                    return ord;
                }
            }
        }
    }
}
