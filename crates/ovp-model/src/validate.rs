//! Tolerant list normalization ("宽进严出") and plugin capability completeness validation.

use crate::error::{OvpError, Result};
use crate::meta::PluginKind;
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeSet;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ValidationWarning {
    pub path: String,
    pub reason: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TolerantBatch<T> {
    pub items: Vec<T>,
    pub warnings: Vec<ValidationWarning>,
}

/// Parses an array of heterogeneous plugin output items one-by-one.
/// Invalid items are dropped with structured path+reason warnings (never logging raw values),
/// while valid items in the same page are preserved.
pub fn validate_list_tolerant<T, F>(
    field_prefix: &str,
    raw_items: Vec<Value>,
    extra_check: F,
) -> TolerantBatch<T>
where
    T: DeserializeOwned,
    F: Fn(&T) -> Result<()>,
{
    let mut items = Vec::with_capacity(raw_items.len());
    let mut warnings = Vec::new();
    for (idx, raw) in raw_items.into_iter().enumerate() {
        let path = format!("{field_prefix}[{idx}]");
        match serde_json::from_value::<T>(raw) {
            Ok(parsed) => match extra_check(&parsed) {
                Ok(()) => items.push(parsed),
                Err(err) => warnings.push(ValidationWarning {
                    path,
                    reason: err.message,
                }),
            },
            Err(err) => warnings.push(ValidationWarning {
                path,
                reason: format!("invalid shape: {err}"),
            }),
        }
    }
    TolerantBatch { items, warnings }
}

/// All recognized method names that a plugin instance may expose.
pub const KNOWN_METHODS: &[&str] = &[
    "media.getDetail",
    "media.resolvePlayback",
    "media.listEpisodes",
    "media.matchUrl",
    "resolver.resolve",
    "search.search",
    "search.getFilters",
    "search.suggest",
    "search.trending",
    "home.getSections",
    "home.listSection",
    "feed.list",
    "catalog.getCategories",
    "catalog.list",
    "catalog.getFilters",
    "live.getGroups",
    "live.listChannels",
    "live.resolve",
    "live.getProgrammes",
    "articles.list",
    "articles.getDetail",
    "comments.list",
    "comments.send",
    "comments.like",
    "interact.like",
    "interact.favorite",
    "interact.follow",
    "auth.getMethods",
    "auth.submit",
    "auth.getProfile",
    "auth.logout",
    "library.listMedia",
    "library.listFolders",
    "library.listFollowing",
    "progress.report",
    "updates.check",
    "endpoints.list",
    "ui.getActions",
    "ui.submit",
    "transformResource",
    "dispose",
];

/// Validates namespace completeness for discovered plugin methods before enabling.
pub fn validate_capabilities(kind: PluginKind, methods: &BTreeSet<String>) -> Result<()> {
    let has = |m: &str| methods.contains(m);
    let has_any_prefix = |prefix: &str| methods.iter().any(|m| m.starts_with(prefix));

    // Auth namespace must be complete if declared at all.
    if has_any_prefix("auth.") {
        for req in ["auth.getMethods", "auth.submit", "auth.getProfile", "auth.logout"] {
            if !has(req) {
                return Err(OvpError::invalid(format!(
                    "incomplete auth namespace: missing {req}"
                )));
            }
        }
    }

    // UI actions namespace must be complete if declared at all.
    if has_any_prefix("ui.") {
        for req in ["ui.getActions", "ui.submit"] {
            if !has(req) {
                return Err(OvpError::invalid(format!(
                    "incomplete ui namespace: missing {req}"
                )));
            }
        }
    }

    // Articles namespace requires both list and getDetail.
    if has_any_prefix("articles.") && !(has("articles.list") && has("articles.getDetail")) {
        return Err(OvpError::invalid(
            "incomplete articles namespace: requires both articles.list and articles.getDetail",
        ));
    }

    match kind {
        PluginKind::Resolver => {
            if !has("resolver.resolve") {
                return Err(OvpError::invalid(
                    "resolver plugin must implement resolver.resolve",
                ));
            }
            Ok(())
        }
        PluginKind::Source => {
            let has_media_any = has_any_prefix("media.");
            let has_media_complete = has("media.getDetail") && has("media.resolvePlayback");
            if has_media_any && !has_media_complete {
                return Err(OvpError::invalid(
                    "incomplete media namespace: requires media.getDetail and media.resolvePlayback",
                ));
            }

            let has_live_any = has_any_prefix("live.");
            let has_live_complete =
                has("live.getGroups") && has("live.listChannels") && has("live.resolve");
            if has_live_any && !has_live_complete {
                return Err(OvpError::invalid(
                    "incomplete live namespace: requires live.getGroups, live.listChannels, and live.resolve",
                ));
            }

            if !has_media_complete && !has_live_complete {
                return Err(OvpError::invalid(
                    "source plugin must implement complete media or live capability",
                ));
            }

            // Pure-live plugins must not declare VOD MediaItem discovery endpoints without media.
            let declares_vod_browse = has_any_prefix("home.")
                || has_any_prefix("catalog.")
                || has_any_prefix("search.")
                || has_any_prefix("feed.")
                || has_any_prefix("library.");
            if declares_vod_browse && !has_media_complete {
                return Err(OvpError::invalid(
                    "pure-live source cannot declare VOD browse capabilities without media",
                ));
            }

            Ok(())
        }
    }
}
