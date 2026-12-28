//! Two-stage Source -> Resolver playback merging (preserving provider ownership &
//! separate server namespaces) and External Stream confirmation validation.

use ovp_model::{
    OvpError, PlaybackInfo, PlaybackReason, PlaybackServer, PlaybackSkip, Result, Stream,
    StreamKind, SubtitleTrack,
};
use serde::{Deserialize, Serialize};
use url::Url;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct OwnedStream {
    pub provider_id: String,
    pub stream: Stream,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct OwnedSubtitle {
    pub provider_id: String,
    pub track: SubtitleTrack,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MergedPlayback {
    pub streams: Vec<OwnedStream>,
    pub source_servers: Vec<PlaybackServer>,
    pub resolver_servers: Vec<PlaybackServer>,
    pub subtitles: Vec<OwnedSubtitle>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub duration_sec: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub resume_sec: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub skip: Option<PlaybackSkip>,
}

/// Merges source playback output with a resolver's output for a selected `page` stream:
/// - Rejects nested `page` streams returned by resolvers
/// - Keeps provider attribution strictly separate for streams, servers, and subtitles
/// - Deduplicates identical `(provider, url, headers)` subtitles
/// - Resolver's first `default` subtitle takes priority over source's default
/// - Computes earliest `expiresAt` across both stages
pub fn merge_resolver_playback(
    source_plugin_id: &str,
    source_info: &PlaybackInfo,
    selected_page_index: usize,
    resolver_plugin_id: &str,
    resolver_info: &PlaybackInfo,
) -> Result<MergedPlayback> {
    if resolver_info
        .streams
        .iter()
        .any(|s| s.kind == StreamKind::Page)
    {
        return Err(OvpError::invalid(
            "resolver plugin must not return chained page streams",
        ));
    }

    let mut streams = Vec::new();
    for (i, s) in source_info.streams.iter().enumerate() {
        if i == selected_page_index {
            for rs in &resolver_info.streams {
                rs.validate()?;
                streams.push(OwnedStream {
                    provider_id: resolver_plugin_id.to_string(),
                    stream: rs.clone(),
                });
            }
        } else {
            streams.push(OwnedStream {
                provider_id: source_plugin_id.to_string(),
                stream: s.clone(),
            });
        }
    }

    // Merge subtitles keeping ownership; resolver's first default wins.
    let mut merged_subs: Vec<OwnedSubtitle> = Vec::new();
    let resolver_has_default = resolver_info.subtitles.iter().any(|s| s.default);
    let mut default_assigned = false;

    for sub in &resolver_info.subtitles {
        let mut t = sub.clone();
        if t.default && !default_assigned {
            default_assigned = true;
        } else {
            t.default = false;
        }
        push_unique_subtitle(&mut merged_subs, resolver_plugin_id, t);
    }
    for sub in &source_info.subtitles {
        let mut t = sub.clone();
        if !resolver_has_default && t.default && !default_assigned {
            default_assigned = true;
        } else {
            t.default = false;
        }
        push_unique_subtitle(&mut merged_subs, source_plugin_id, t);
    }

    let expires_at = match (source_info.expires_at, resolver_info.expires_at) {
        (Some(a), Some(b)) => Some(a.min(b)),
        (Some(a), None) => Some(a),
        (None, Some(b)) => Some(b),
        (None, None) => None,
    };

    Ok(MergedPlayback {
        streams,
        source_servers: source_info.servers.clone(),
        resolver_servers: resolver_info.servers.clone(),
        subtitles: merged_subs,
        expires_at,
        duration_sec: resolver_info.duration_sec.or(source_info.duration_sec),
        resume_sec: resolver_info.resume_sec.or(source_info.resume_sec),
        skip: resolver_info.skip.clone().or_else(|| source_info.skip.clone()),
    })
}

fn push_unique_subtitle(list: &mut Vec<OwnedSubtitle>, provider_id: &str, track: SubtitleTrack) {
    let duplicate = list.iter().any(|existing| {
        existing.provider_id == provider_id
            && existing.track.url == track.url
            && existing.track.headers == track.headers
    });
    if !duplicate {
        list.push(OwnedSubtitle {
            provider_id: provider_id.to_string(),
            track,
        });
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExternalConfirmation {
    pub url: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub app: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mime: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<i64>,
}

/// Validates an external stream (`http`/`https`/`magnet`/`ed2k`/`rtsp`/`rtmp`) for
/// explicit user confirmation. Returns `Ok(None)` during `preload` so background prep
/// never launches external system handlers.
pub fn build_external_confirmation(
    stream: &Stream,
    reason: PlaybackReason,
    expires_at: Option<i64>,
) -> Result<Option<ExternalConfirmation>> {
    if stream.kind != StreamKind::External {
        return Err(OvpError::invalid("expected external stream"));
    }
    if reason == PlaybackReason::Preload {
        return Ok(None);
    }
    let parsed = Url::parse(stream.url.trim())
        .map_err(|_| OvpError::invalid("invalid external stream URL"))?;
    if !matches!(
        parsed.scheme(),
        "http" | "https" | "magnet" | "ed2k" | "rtsp" | "rtmp"
    ) {
        return Err(OvpError::invalid(format!(
            "disallowed external stream scheme: {}",
            parsed.scheme()
        )));
    }
    Ok(Some(ExternalConfirmation {
        url: stream.url.clone(),
        app: stream.external.as_ref().and_then(|e| e.app.clone()),
        mime: stream.external.as_ref().and_then(|e| e.mime.clone()),
        expires_at,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use ovp_model::{MediaFormat, SubtitleFormat};
    use serde_json::json;

    #[test]
    fn merges_resolver_streams_subtitles_and_earliest_expiry() {
        let src: PlaybackInfo = serde_json::from_value(json!({
            "streams": [{ "url": "https://host/p", "kind": "page" }],
            "servers": [{ "id": "s1", "label": "源线路1" }],
            "subtitles": [{ "url": "https://src/zh.vtt", "format": "vtt", "default": true }],
            "expiresAt": 2000
        }))
        .unwrap();
        let res: PlaybackInfo = serde_json::from_value(json!({
            "streams": [{ "url": "https://cdn/v.m3u8", "format": "hls" }],
            "servers": [{ "id": "r1", "label": "解析线路1" }],
            "subtitles": [{ "url": "https://res/en.srt", "format": "srt", "default": true }],
            "expiresAt": 1500
        }))
        .unwrap();

        let merged = merge_resolver_playback("src.a", &src, 0, "res.b", &res).unwrap();
        assert_eq!(merged.streams.len(), 1);
        assert_eq!(merged.streams[0].provider_id, "res.b");
        assert_eq!(merged.streams[0].stream.format, Some(MediaFormat::Hls));
        assert_eq!(merged.expires_at, Some(1500));
        // Resolver's default subtitle takes priority.
        assert_eq!(merged.subtitles.len(), 2);
        assert_eq!(merged.subtitles[0].provider_id, "res.b");
        assert_eq!(merged.subtitles[0].track.format, SubtitleFormat::Srt);
        assert!(merged.subtitles[0].track.default);
        assert!(!merged.subtitles[1].track.default);
    }

    #[test]
    fn external_confirmation_allows_safe_schemes_and_skips_preload() {
        let mag: Stream = serde_json::from_value(json!({
            "url": "magnet:?xt=urn:btih:0123456789abcdef",
            "kind": "external"
        }))
        .unwrap();
        assert!(build_external_confirmation(&mag, PlaybackReason::Preload, None)
            .unwrap()
            .is_none());
        assert!(build_external_confirmation(&mag, PlaybackReason::Play, None)
            .unwrap()
            .is_some());

        let js: Stream = serde_json::from_value(json!({
            "url": "javascript:alert(1)",
            "kind": "external"
        }))
        .unwrap();
        assert!(build_external_confirmation(&js, PlaybackReason::Play, None).is_err());
    }
}
