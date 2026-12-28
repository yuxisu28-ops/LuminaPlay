//! Extended host-level management commands for the full OVP Player app:
//! plugin settings, endpoints, tags, resolver host preferences, library operations,
//! subscriptions, updates, logs export, and media session preparation.

use crate::manager::{PluginManager, PluginOrigin, PluginSummary};
use ovp_media::{
    build_external_confirmation, merge_resolver_playback, MediaProxy, ResourceKind, ResourceSpec,
};
use ovp_model::{
    validate_plugin_id, Endpoint, ErrorCode, ImageRef, OvpError, PlaybackInfo, PlaybackReason,
    PluginKind, Result, Stream, StreamKind, SubtitleFormat,
};
use ovp_net::{
    CredentialsMode, DualCookieJar, HttpRequestSpec, NetworkHub, NetworkSecurityPolicy,
    PluginNetwork, ProxyManager, ProxyMode,
};
use ovp_store::{EpisodeProgress, FavoriteRecord, MediaKey};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap};
use std::path::Path;
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant};
use tokio_util::sync::CancellationToken;

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ResolverRoutePrefs {
    pub hosts: BTreeMap<String, String>,
}

#[derive(Debug, Clone)]
struct PlaybackSessionMeta {
    plugin_id: String,
    method: String,
    args: Value,
    stream_index: usize,
    resolver_id: Option<String>,
    version: u64,
    expires_at: Option<i64>,
    duration_sec: Option<f64>,
    resume_sec: Option<f64>,
    skip: Option<ovp_model::PlaybackSkip>,
    source_servers: Vec<ovp_model::PlaybackServer>,
    resolver_servers: Vec<ovp_model::PlaybackServer>,
    streams: Vec<Value>,
}

pub struct AppHost {
    pub manager: Arc<PluginManager>,
    pub proxy_manager: Arc<ProxyManager>,
    pub network_hub: Arc<NetworkHub>,
    pub security: RwLock<NetworkSecurityPolicy>,
    pub media_proxy: tokio::sync::OnceCell<Arc<MediaProxy>>,
    resolver_prefs: Mutex<ResolverRoutePrefs>,
    resolver_prefs_path: std::path::PathBuf,
    playback_sessions: Mutex<HashMap<String, PlaybackSessionMeta>>,
}

impl AppHost {
    pub fn open(root: &Path, platform: ovp_model::HostPlatform) -> Result<Self> {
        std::fs::create_dir_all(root).map_err(|e| OvpError::internal(e.to_string()))?;
        let manager = Arc::new(PluginManager::open(root.to_path_buf(), platform)?);
        let proxy_manager = Arc::new(ProxyManager::new());
        let _ = proxy_manager.bind_dir(root);
        let network_hub = Arc::new(NetworkHub::new(Arc::clone(&proxy_manager)));
        manager.set_network_hub(Arc::clone(&network_hub));

        let resolver_prefs_path = root.join("resolver_prefs.json");
        let resolver_prefs: ResolverRoutePrefs = std::fs::read(&resolver_prefs_path)
            .ok()
            .and_then(|b| serde_json::from_slice(&b).ok())
            .unwrap_or_default();

        Ok(Self {
            manager,
            proxy_manager,
            network_hub,
            security: RwLock::new(NetworkSecurityPolicy::default()),
            media_proxy: tokio::sync::OnceCell::new(),
            resolver_prefs: Mutex::new(resolver_prefs),
            resolver_prefs_path,
            playback_sessions: Mutex::new(HashMap::new()),
        })
    }

    pub async fn ensure_media_proxy(&self) -> Result<Arc<MediaProxy>> {
        let strict = self.security.read().unwrap().strict_private_block;
        self.media_proxy
            .get_or_try_init(|| async {
                let p = MediaProxy::start_with_proxy(strict, Arc::clone(&self.proxy_manager)).await?;
                Ok(Arc::new(p))
            })
            .await
            .map(Arc::clone)
    }

    pub fn set_strict_security(&self, strict: bool) {
        self.security.write().unwrap().strict_private_block = strict;
        self.network_hub.set_strict_security(strict);
        if let Some(mp) = self.media_proxy.get() {
            mp.set_strict_security(strict);
        }
    }

    async fn fetch_remote_text(&self, raw_url: &str) -> Result<(String, String)> {
        let net = PluginNetwork::new(
            "host.importer",
            !self.strict_security(),
            Arc::clone(&self.network_hub),
            Arc::new(DualCookieJar::in_memory()),
        );
        let mut spec = HttpRequestSpec::get(raw_url.trim());
        spec.credentials = CredentialsMode::Omit;
        spec.max_bytes = 4 * 1024 * 1024;
        spec.timeout = Duration::from_secs(20);
        spec.headers
            .insert("User-Agent".into(), "OVP-Player/0.1".into());
        let res = net.fetch(spec, CancellationToken::new()).await?;
        if !res.ok {
            return Err(OvpError::new(
                ErrorCode::UpstreamError,
                format!("HTTP {} fetching {}", res.status, res.url),
            ));
        }
        let text = String::from_utf8(res.body)
            .map_err(|_| OvpError::invalid("remote resource is not valid UTF-8"))?;
        Ok((res.url, text))
    }

    pub fn strict_security(&self) -> bool {
        self.security.read().unwrap().strict_private_block
    }

    pub fn resolver_prefs(&self) -> BTreeMap<String, String> {
        self.resolver_prefs.lock().unwrap().hosts.clone()
    }

    pub fn set_resolver_pref(&self, host: &str, plugin_id: Option<&str>) -> Result<()> {
        let key = host.trim().to_ascii_lowercase();
        if key.is_empty() {
            return Err(OvpError::invalid("host cannot be empty"));
        }
        let mut guard = self.resolver_prefs.lock().unwrap();
        match plugin_id {
            Some(id) if !id.trim().is_empty() => {
                validate_plugin_id(id)?;
                guard.hosts.insert(key, id.to_string());
            }
            _ => {
                guard.hosts.remove(&key);
            }
        }
        let bytes =
            serde_json::to_vec(&*guard).map_err(|e| OvpError::internal(e.to_string()))?;
        ovp_store::atomic_write(&self.resolver_prefs_path, &bytes)
    }

    pub fn clear_resolver_prefs(&self) -> Result<()> {
        let mut guard = self.resolver_prefs.lock().unwrap();
        guard.hosts.clear();
        let bytes =
            serde_json::to_vec(&*guard).map_err(|e| OvpError::internal(e.to_string()))?;
        ovp_store::atomic_write(&self.resolver_prefs_path, &bytes)
    }

    /// Calls `media.resolvePlayback` or `live.resolve`, optionally merges a selected
    /// resolver plugin for `page` streams, and registers opaque local loopback proxy URLs.
    pub async fn prepare_playback(
        &self,
        plugin_id: &str,
        method: &str,
        args: Value,
        selected_stream_index: usize,
        selected_resolver_id: Option<&str>,
        reason: PlaybackReason,
    ) -> Result<Value> {
        let proxy = self.ensure_media_proxy().await?;
        let summary = self
            .manager
            .list()
            .into_iter()
            .find(|p| p.id == plugin_id)
            .ok_or_else(|| OvpError::new(ErrorCode::NotFound, format!("plugin '{plugin_id}' not found")))?;

        let raw_info = self.manager.call(
            plugin_id,
            method,
            args.clone(),
            &format!("play-{}", uuid::Uuid::new_v4().simple()),
            self.manager.budget_for(plugin_id, method),
            CancellationToken::new(),
        )?;
        let source_info: PlaybackInfo = serde_json::from_value(raw_info)
            .map_err(|e| OvpError::invalid(format!("invalid playback info: {e}")))?;

        if source_info.streams.is_empty() {
            return Err(OvpError::new(
                ErrorCode::NotFound,
                "plugin returned zero playable streams",
            ));
        }

        let stream_idx = selected_stream_index.min(source_info.streams.len() - 1);
        let chosen_source = &source_info.streams[stream_idx];

        // External stream confirmation branch (never creates a loopback proxy session).
        if chosen_source.kind == StreamKind::External {
            let ext = build_external_confirmation(chosen_source, reason, source_info.expires_at)?;
            return Ok(json!({
                "kind": "external",
                "external": ext,
                "providerId": plugin_id,
                "sourceServers": source_info.servers,
            }));
        }

        // Resolve `page` stream via matching/selected resolver plugin.
        let (final_provider, final_stream, final_subs, final_expires, final_dur, final_resume, final_skip, resolver_servers) =
            if chosen_source.kind == StreamKind::Page {
                let page_host = url::Url::parse(&chosen_source.url)
                    .ok()
                    .and_then(|u| u.host_str().map(|s| s.to_ascii_lowercase()))
                    .unwrap_or_default();
                let target_resolver = selected_resolver_id
                    .map(String::from)
                    .or_else(|| chosen_source.resolver_id.clone())
                    .or_else(|| self.resolver_prefs().get(&page_host).cloned());

                let resolvers: Vec<PluginSummary> = self
                    .manager
                    .list()
                    .into_iter()
                    .filter(|p| p.meta.kind == PluginKind::Resolver && p.enabled)
                    .collect();

                let Some(res_id) = target_resolver.or_else(|| {
                    if resolvers.len() == 1 {
                        Some(resolvers[0].id.clone())
                    } else {
                        None
                    }
                }) else {
                    return Ok(json!({
                        "kind": "needsResolver",
                        "pageUrl": chosen_source.url,
                        "pageHost": page_host,
                        "availableResolvers": resolvers.iter().map(|r| json!({ "id": r.id, "name": r.meta.name })).collect::<Vec<_>>(),
                    }));
                };

                // Strip Credential headers before passing to resolver.
                let mut safe_headers = chosen_source.headers.clone();
                ovp_net::strip_cross_origin_credentials(&mut safe_headers);

                let raw_res = self.manager.call(
                    &res_id,
                    "resolver.resolve",
                    json!({
                        "url": chosen_source.url,
                        "headers": safe_headers,
                        "reason": reason,
                        "codecs": ["h264", "hevc"],
                    }),
                    &format!("res-{}", uuid::Uuid::new_v4().simple()),
                    self.manager.budget_for(&res_id, "resolver.resolve"),
                    CancellationToken::new(),
                )?;
                let res_info: PlaybackInfo = serde_json::from_value(raw_res)
                    .map_err(|e| OvpError::invalid(format!("invalid resolver playback info: {e}")))?;
                let merged = merge_resolver_playback(
                    plugin_id,
                    &source_info,
                    stream_idx,
                    &res_id,
                    &res_info,
                )?;
                let first_owned = merged
                    .streams
                    .into_iter()
                    .find(|s| s.stream.kind == StreamKind::Media)
                    .ok_or_else(|| OvpError::new(ErrorCode::NotFound, "resolver returned no media stream"))?;
                (
                    first_owned.provider_id,
                    first_owned.stream,
                    merged.subtitles,
                    merged.expires_at,
                    merged.duration_sec,
                    merged.resume_sec,
                    merged.skip,
                    merged.resolver_servers,
                )
            } else {
                let subs = source_info
                    .subtitles
                    .iter()
                    .cloned()
                    .map(|track| ovp_media::OwnedSubtitle {
                        provider_id: plugin_id.to_string(),
                        track,
                    })
                    .collect::<Vec<_>>();
                (
                    plugin_id.to_string(),
                    chosen_source.clone(),
                    subs,
                    source_info.expires_at,
                    source_info.duration_sec,
                    source_info.resume_sec,
                    source_info.skip.clone(),
                    vec![],
                )
            };

        // Determine allow_insecure_http from the final stream provider plugin.
        let allow_http = self
            .manager
            .list()
            .into_iter()
            .find(|p| p.id == final_provider)
            .map(|p| p.meta.allow_insecure_http)
            .unwrap_or(summary.meta.allow_insecure_http);

        let is_hls_url = url::Url::parse(&final_stream.url)
            .ok()
            .is_some_and(|u| u.path().to_ascii_lowercase().ends_with(".m3u8"));
        let kind = if final_stream.format == Some(ovp_model::MediaFormat::Hls) || is_hls_url {
            ResourceKind::HlsPlaylist
        } else {
            ResourceKind::Progressive
        };

        let mut specs = Vec::new();
        specs.push(ResourceSpec {
            provider_id: final_provider.clone(),
            url: final_stream.url.clone(),
            kind,
            headers: final_stream.headers.clone(),
            allow_insecure_http: allow_http,
            transform: final_stream
                .transforms
                .as_ref()
                .and_then(|t| t.playlist.clone()),
            segment_transform: final_stream
                .transforms
                .as_ref()
                .and_then(|t| t.segment.clone()),
            key_transform: final_stream
                .transforms
                .as_ref()
                .and_then(|t| t.key.clone()),
        });

        let mut sub_meta = Vec::new();
        for s in &final_subs {
            if s.track.format == SubtitleFormat::Ass {
                continue;
            }
            let sub_kind = match s.track.format {
                SubtitleFormat::Srt => ResourceKind::SubtitleSrt,
                _ => ResourceKind::SubtitleVtt,
            };
            specs.push(ResourceSpec {
                provider_id: s.provider_id.clone(),
                url: s.track.url.clone(),
                kind: sub_kind,
                headers: s.track.headers.clone(),
                allow_insecure_http: allow_http,
                transform: None,
                segment_transform: None,
                key_transform: None,
            });
            sub_meta.push(s.clone());
        }

        let (session_id, version, prepared) = proxy.create_session(specs);
        self.playback_sessions.lock().unwrap().insert(
            session_id.clone(),
            PlaybackSessionMeta {
                plugin_id: plugin_id.to_string(),
                method: method.to_string(),
                args,
                stream_index: stream_idx,
                resolver_id: selected_resolver_id.map(String::from),
                version,
                expires_at: final_expires,
                duration_sec: final_dur,
                resume_sec: final_resume,
                skip: final_skip.clone(),
                source_servers: source_info.servers.clone(),
                resolver_servers: resolver_servers.clone(),
                streams: Vec::new(),
            },
        );
        let main_url = prepared[0].local_url.clone();
        let mut prepared_subs = Vec::new();
        for (idx, meta) in sub_meta.iter().enumerate() {
            if let Some(p) = prepared.get(idx + 1) {
                prepared_subs.push(json!({
                    "url": p.local_url,
                    "format": "vtt",
                    "language": meta.track.language,
                    "label": meta.track.label,
                    "default": meta.track.default,
                }));
            }
        }

        let choices: Vec<Value> = source_info
            .streams
            .iter()
            .enumerate()
            .map(|(i, s)| {
                json!({
                    "index": i,
                    "label": s.label.clone().unwrap_or_else(|| format!("Stream {}", i + 1)),
                    "kind": s.kind,
                    "format": s.format,
                    "height": s.height,
                    "codec": s.codec,
                    "serverId": s.server_id,
                })
            })
            .collect();

        if let Some(meta) = self.playback_sessions.lock().unwrap().get_mut(&session_id) {
            meta.streams = choices.clone();
        }
        Ok(json!({
            "kind": "media",
            "sessionId": session_id,
            "version": version,
            "url": main_url,
            "format": if kind == ResourceKind::HlsPlaylist { "hls" } else { "progressive" },
            "providerId": final_provider,
            "expiresAt": final_expires,
            "durationSec": final_dur,
            "resumeSec": final_resume,
            "skip": final_skip,
            "subtitles": prepared_subs,
            "streams": choices,
            "selectedStreamIndex": stream_idx,
            "sourceServers": source_info.servers,
            "resolverServers": resolver_servers,
        }))
    }

    /// Registers image URLs (with optional custom headers/AES-CBC transforms) under a proxy session.
    pub async fn prepare_assets(&self, plugin_id: &str, assets: Vec<ImageRef>) -> Result<(String, Vec<String>)> {
        let proxy = self.ensure_media_proxy().await?;
        let allow_http = self
            .manager
            .list()
            .into_iter()
            .find(|p| p.id == plugin_id)
            .map(|p| p.meta.allow_insecure_http)
            .unwrap_or(false);

        let specs: Vec<ResourceSpec> = assets
            .into_iter()
            .map(|img| match img {
                ImageRef::Url(url) => ResourceSpec {
                    provider_id: plugin_id.to_string(),
                    url,
                    kind: ResourceKind::Image,
                    headers: BTreeMap::new(),
                    allow_insecure_http: allow_http,
                    transform: None,
                    segment_transform: None,
                    key_transform: None,
                },
                ImageRef::Resource(r) => ResourceSpec {
                    provider_id: plugin_id.to_string(),
                    url: r.url,
                    kind: ResourceKind::Image,
                    headers: r.headers,
                    allow_insecure_http: allow_http,
                    transform: r.transform,
                    segment_transform: None,
                    key_transform: None,
                },
            })
            .collect();

        let (sid, _ver, prep) = proxy.create_session(specs);
        Ok((sid, prep.into_iter().map(|p| p.local_url).collect()))
    }

    /// Coalesced single-flight refresh for an existing playback session.
    /// Old version URLs immediately return `410 Gone` after atomic swap.
    pub async fn refresh_playback(&self, session_id: &str) -> Result<Value> {
        let meta = self
            .playback_sessions
            .lock()
            .unwrap()
            .get(session_id)
            .cloned()
            .ok_or_else(|| OvpError::new(ErrorCode::NotFound, "playback session not found"))?;
        let proxy = self.ensure_media_proxy().await?;

        let mut refresh_args = meta.args.clone();
        if let Some(obj) = refresh_args.as_object_mut() {
            obj.insert("reason".into(), json!("refresh"));
        }
        let captured = Arc::new(Mutex::new(None::<(
            Option<i64>,
            Option<f64>,
            Option<f64>,
            Option<ovp_model::PlaybackSkip>,
            Vec<ovp_media::OwnedSubtitle>,
            ResourceKind,
            String,
            Vec<Value>,
        )>));
        let captured_clone = Arc::clone(&captured);
        let meta_clone = meta.clone();
        let manager = Arc::clone(&self.manager);
        let resolver_prefs = self.resolver_prefs();

        let (next_ver, prepared) = proxy
            .refresh_session_shared(session_id, meta.version, || async move {
                let raw_info = manager.call(
                    &meta_clone.plugin_id,
                    &meta_clone.method,
                    refresh_args,
                    &format!("ref-{}", uuid::Uuid::new_v4().simple()),
                    manager.budget_for(&meta_clone.plugin_id, &meta_clone.method),
                    CancellationToken::new(),
                )?;
                let source_info: PlaybackInfo = serde_json::from_value(raw_info)
                    .map_err(|e| OvpError::invalid(format!("invalid playback info: {e}")))?;
                if source_info.streams.is_empty() {
                    return Err(OvpError::new(ErrorCode::NotFound, "plugin returned zero streams on refresh"));
                }
                let sidx = meta_clone.stream_index.min(source_info.streams.len() - 1);
                let chosen = &source_info.streams[sidx];
                let (provider_id, final_stream, final_subs, final_expires, final_dur, final_resume, final_skip) =
                    if chosen.kind == StreamKind::Page {
                        let page_host = url::Url::parse(&chosen.url)
                            .ok()
                            .and_then(|u| u.host_str().map(|s| s.to_ascii_lowercase()))
                            .unwrap_or_default();
                        let res_id = meta_clone
                            .resolver_id
                            .clone()
                            .or_else(|| chosen.resolver_id.clone())
                            .or_else(|| resolver_prefs.get(&page_host).cloned())
                            .ok_or_else(|| OvpError::new(ErrorCode::NotFound, "resolver missing for refresh"))?;
                        let mut safe_headers = chosen.headers.clone();
                        ovp_net::strip_cross_origin_credentials(&mut safe_headers);
                        let raw_res = manager.call(
                            &res_id,
                            "resolver.resolve",
                            json!({
                                "url": chosen.url,
                                "headers": safe_headers,
                                "reason": PlaybackReason::Refresh,
                                "codecs": ["h264", "hevc"],
                            }),
                            &format!("resref-{}", uuid::Uuid::new_v4().simple()),
                            manager.budget_for(&res_id, "resolver.resolve"),
                            CancellationToken::new(),
                        )?;
                        let res_info: PlaybackInfo = serde_json::from_value(raw_res)
                            .map_err(|e| OvpError::invalid(format!("invalid resolver playback info: {e}")))?;
                        let merged = merge_resolver_playback(
                            &meta_clone.plugin_id,
                            &source_info,
                            sidx,
                            &res_id,
                            &res_info,
                        )?;
                        let first_owned = merged
                            .streams
                            .into_iter()
                            .find(|s| s.stream.kind == StreamKind::Media)
                            .ok_or_else(|| OvpError::new(ErrorCode::NotFound, "resolver returned no media stream"))?;
                        (
                            first_owned.provider_id,
                            first_owned.stream,
                            merged.subtitles,
                            merged.expires_at,
                            merged.duration_sec,
                            merged.resume_sec,
                            merged.skip,
                        )
                    } else {
                        let subs = source_info
                            .subtitles
                            .iter()
                            .cloned()
                            .map(|track| ovp_media::OwnedSubtitle {
                                provider_id: meta_clone.plugin_id.clone(),
                                track,
                            })
                            .collect::<Vec<_>>();
                        (
                            meta_clone.plugin_id.clone(),
                            chosen.clone(),
                            subs,
                            source_info.expires_at,
                            source_info.duration_sec,
                            source_info.resume_sec,
                            source_info.skip.clone(),
                        )
                    };
                let allow_http = manager
                    .list()
                    .into_iter()
                    .find(|p| p.id == provider_id)
                    .map(|p| p.meta.allow_insecure_http)
                    .unwrap_or(false);
                let is_hls_url = url::Url::parse(&final_stream.url)
                    .ok()
                    .is_some_and(|u| u.path().to_ascii_lowercase().ends_with(".m3u8"));
                let kind = if final_stream.format == Some(ovp_model::MediaFormat::Hls) || is_hls_url {
                    ResourceKind::HlsPlaylist
                } else {
                    ResourceKind::Progressive
                };
                let mut specs = vec![ResourceSpec {
                    provider_id: provider_id.clone(),
                    url: final_stream.url.clone(),
                    kind,
                    headers: final_stream.headers.clone(),
                    allow_insecure_http: allow_http,
                    transform: final_stream.transforms.as_ref().and_then(|t| t.playlist.clone()),
                    segment_transform: final_stream.transforms.as_ref().and_then(|t| t.segment.clone()),
                    key_transform: final_stream.transforms.as_ref().and_then(|t| t.key.clone()),
                }];
                let mut kept_subs = Vec::new();
                for s in &final_subs {
                    if s.track.format == SubtitleFormat::Ass {
                        continue;
                    }
                    let skind = match s.track.format {
                        SubtitleFormat::Srt => ResourceKind::SubtitleSrt,
                        _ => ResourceKind::SubtitleVtt,
                    };
                    specs.push(ResourceSpec {
                        provider_id: s.provider_id.clone(),
                        url: s.track.url.clone(),
                        kind: skind,
                        headers: s.track.headers.clone(),
                        allow_insecure_http: allow_http,
                        transform: None,
                        segment_transform: None,
                        key_transform: None,
                    });
                    kept_subs.push(s.clone());
                }
                let choices: Vec<Value> = source_info
                    .streams
                    .iter()
                    .enumerate()
                    .map(|(i, s)| {
                        json!({
                            "index": i,
                            "label": s.label.clone().unwrap_or_else(|| format!("Stream {}", i + 1)),
                            "kind": s.kind,
                            "format": s.format,
                            "height": s.height,
                            "codec": s.codec,
                            "serverId": s.server_id,
                        })
                    })
                    .collect();
                *captured_clone.lock().unwrap() = Some((
                    final_expires,
                    final_dur,
                    final_resume,
                    final_skip,
                    kept_subs,
                    kind,
                    provider_id,
                    choices,
                ));
                Ok(specs)
            })
            .await?;

        let (expires_at, duration_sec, resume_sec, skip, kept_subs, kind, provider_id, streams) =
            captured.lock().unwrap().take().unwrap_or((
                meta.expires_at,
                meta.duration_sec,
                meta.resume_sec,
                meta.skip.clone(),
                Vec::new(),
                prepared
                    .first()
                    .map(|r| r.kind)
                    .unwrap_or(ResourceKind::Progressive),
                meta.plugin_id.clone(),
                meta.streams.clone(),
            ));

        if let Some(m) = self.playback_sessions.lock().unwrap().get_mut(session_id) {
            m.version = next_ver;
            m.expires_at = expires_at;
            m.duration_sec = duration_sec;
            m.resume_sec = resume_sec;
            m.skip = skip.clone();
            m.streams = streams.clone();
        }
        let main_url = prepared
            .first()
            .map(|r| r.local_url.clone())
            .unwrap_or_default();
        let mut prepared_subs = Vec::new();
        for (idx, s) in kept_subs.iter().enumerate() {
            if let Some(p) = prepared.get(idx + 1) {
                prepared_subs.push(json!({
                    "url": p.local_url,
                    "format": "vtt",
                    "language": s.track.language,
                    "label": s.track.label,
                    "default": s.track.default,
                }));
            }
        }
        Ok(json!({
            "kind": "media",
            "sessionId": session_id,
            "version": next_ver,
            "url": main_url,
            "format": if kind == ResourceKind::HlsPlaylist { "hls" } else { "progressive" },
            "providerId": provider_id,
            "expiresAt": expires_at,
            "durationSec": duration_sec,
            "resumeSec": resume_sec,
            "skip": skip,
            "subtitles": prepared_subs,
            "streams": streams,
            "selectedStreamIndex": meta.stream_index,
            "sourceServers": meta.source_servers,
            "resolverServers": meta.resolver_servers,
        }))
    }

    pub async fn release_media(&self, session_id: &str) {
        self.playback_sessions.lock().unwrap().remove(session_id);
        if let Some(proxy) = self.media_proxy.get() {
            proxy.release_session(session_id);
        }
    }

    /// Unified JSON IPC dispatch for the full Flutter OVP Player app.
    pub async fn dispatch(&self, action: &str, p: Value) -> Result<Value> {
        match action {
            "app.status" => Ok(json!({
                "strictSecurity": self.strict_security(),
                "proxy": self.proxy_manager.get(),
                "resolverPrefs": self.resolver_prefs(),
                "pluginCount": self.manager.list().len(),
            })),
            "security.set" => {
                let strict = p["strict"].as_bool().unwrap_or(true);
                self.set_strict_security(strict);
                Ok(json!({ "strictSecurity": strict }))
            }
            "proxy.get" => Ok(serde_json::to_value(self.proxy_manager.get()).unwrap()),
            "proxy.set" => {
                let mode = ProxyMode::parse(p["mode"].as_str().unwrap_or("system"))?;
                let url = p["url"].as_str().unwrap_or("");
                let cfg = self.proxy_manager.set(mode, url)?;
                Ok(serde_json::to_value(cfg).unwrap())
            }
            "proxy.probe" => {
                let mode = ProxyMode::parse(p["mode"].as_str().unwrap_or("system"))?;
                let url = p["url"].as_str().unwrap_or("");
                let target = p["target"]
                    .as_str()
                    .ok_or_else(|| OvpError::invalid("missing probe target"))?;
                let res = ProxyManager::probe(mode, url, target, *self.security.read().unwrap())
                    .await?;
                Ok(serde_json::to_value(res).unwrap())
            }
            "plugins.list" => Ok(serde_json::to_value(self.manager.list()).unwrap()),
            "plugins.import" => {
                let code = p["code"]
                    .as_str()
                    .ok_or_else(|| OvpError::invalid("missing code"))?;
                let source = p["source"].as_str().unwrap_or("paste");
                let kind = p["originKind"].as_str().unwrap_or("paste");
                let allow_downgrade = p["allowDowngrade"].as_bool().unwrap_or(false);
                let install_only = p["installOnly"].as_bool().unwrap_or(false);
                let summary = self.manager.import_code(
                    code,
                    Some(PluginOrigin {
                        kind: kind.into(),
                        location: source.into(),
                        manifest_name: p["manifestName"].as_str().map(String::from),
                    }),
                    allow_downgrade,
                    install_only,
                )?;
                Ok(serde_json::to_value(summary).unwrap())
            }
            "plugins.previewManifest" => {
                let raw = p["manifestJson"]
                    .as_str()
                    .ok_or_else(|| OvpError::invalid("missing manifestJson"))?;
                let name = p["name"].as_str().unwrap_or("插件列表");
                let base_url = p["baseUrl"].as_str();
                let preview = self.manager.preview_manifest_with_base(raw, base_url, name)?;
                Ok(serde_json::to_value(preview).unwrap())
            }
            "plugins.previewUrl" => {
                let raw_url = req_text(&p, "url")?;
                let (final_url, body) = self.fetch_remote_text(raw_url).await?;
                let trimmed = body.trim_start_matches('\u{feff}').trim_start();
                // Auto-detect JSON manifest vs single JS plugin regardless of URL extension.
                if trimmed.starts_with('{') {
                    let preview = self.manager.preview_manifest_with_base(
                        trimmed,
                        Some(&final_url),
                        "远程插件列表",
                    )?;
                    Ok(json!({
                        "kind": "manifest",
                        "finalUrl": final_url,
                        "preview": preview,
                    }))
                } else {
                    let meta = ovp_runtime::inspect_module(&body)?;
                    Ok(json!({
                        "kind": "plugin",
                        "finalUrl": final_url,
                        "meta": meta,
                        "code": body,
                    }))
                }
            }
            "plugins.importUrls" => {
                let urls: Vec<String> = serde_json::from_value(p["urls"].clone())
                    .map_err(|_| OvpError::invalid("urls must be a string array"))?;
                let manifest_name = p["manifestName"].as_str().map(String::from);
                let allow_downgrade = p["allowDowngrade"].as_bool().unwrap_or(false);
                let install_only = p["installOnly"].as_bool().unwrap_or(false);

                let mut results = Vec::new();
                let mut succeeded = 0usize;
                let mut failed = 0usize;

                for url in urls {
                    match self.fetch_remote_text(&url).await {
                        Ok((final_url, code)) => {
                            match self.manager.import_code(
                                &code,
                                Some(PluginOrigin {
                                    kind: "url".into(),
                                    location: final_url.clone(),
                                    manifest_name: manifest_name.clone(),
                                }),
                                allow_downgrade,
                                install_only,
                            ) {
                                Ok(summary) => {
                                    if summary.error.is_some() {
                                        failed += 1;
                                        results.push(json!({
                                            "url": final_url,
                                            "id": summary.id,
                                            "ok": false,
                                            "installed": true,
                                            "error": summary.error.as_ref().map(|e| e.to_string()),
                                        }));
                                    } else {
                                        succeeded += 1;
                                        results.push(json!({
                                            "url": final_url,
                                            "id": summary.id,
                                            "name": summary.meta.name,
                                            "version": summary.meta.version,
                                            "ok": true,
                                            "installed": true,
                                        }));
                                    }
                                }
                                Err(err) => {
                                    failed += 1;
                                    results.push(json!({
                                        "url": final_url,
                                        "ok": false,
                                        "installed": false,
                                        "error": err.to_string(),
                                    }));
                                }
                            }
                        }
                        Err(err) => {
                            failed += 1;
                            results.push(json!({
                                "url": url,
                                "ok": false,
                                "installed": false,
                                "error": err.to_string(),
                            }));
                        }
                    }
                }

                Ok(json!({
                    "succeeded": succeeded,
                    "failed": failed,
                    "results": results,
                }))
            }
            "subscriptions.refresh" => {
                let loc = req_text(&p, "location")?;
                let (final_url, body) = self.fetch_remote_text(loc).await?;
                let preview = self.manager.preview_manifest_with_base(
                    &body,
                    Some(&final_url),
                    "订阅插件列表",
                )?;
                Ok(json!({
                    "kind": "manifest",
                    "finalUrl": final_url,
                    "preview": preview,
                }))
            }
            "plugins.enable" => {
                let id = req_text(&p, "id")?;
                let enabled = p["enabled"]
                    .as_bool()
                    .ok_or_else(|| OvpError::invalid("missing enabled"))?;
                Ok(serde_json::to_value(self.manager.set_enabled(id, enabled)?).unwrap())
            }
            "plugins.remove" => {
                self.manager.remove(req_text(&p, "id")?)?;
                Ok(Value::Null)
            }
            "plugins.restore" => {
                Ok(serde_json::to_value(self.manager.restore_previous(req_text(&p, "id")?)?).unwrap())
            }
            "plugins.logs" => {
                let id = req_text(&p, "id")?;
                Ok(json!({ "id": id, "text": self.manager.export_logs(id)? }))
            }
            "plugins.webLoginCommit" => {
                let id = req_text(&p, "id")?;
                let initial_url = req_text(&p, "initialUrl")?;
                let final_url = req_text(&p, "finalUrl")?;
                let cookies: Vec<ovp_net::CookieEntry> = serde_json::from_value(p["cookies"].clone())
                    .map_err(|e| OvpError::invalid(format!("invalid cookies payload: {e}")))?;
                let generation =
                    self.manager
                        .commit_web_login(id, initial_url, final_url, cookies)?;
                Ok(json!({ "generation": generation }))
            }
            "plugins.selfCheck" => {
                let id = req_text(&p, "id")?;
                let sample = p["sampleMediaId"].as_str();
                Ok(serde_json::to_value(self.manager.self_check(id, sample)?).unwrap())
            }
            "plugins.kvUsage" => {
                let id = req_text(&p, "id")?;
                let kv = self.manager.kv_for(id)?;
                Ok(json!({ "bytes": kv.byte_usage(), "keys": kv.keys(None).len() }))
            }
            "plugins.kvClear" => {
                let id = req_text(&p, "id")?;
                self.manager.kv_for(id)?.clear()?;
                Ok(Value::Null)
            }
            "plugins.call" => {
                let id = req_text(&p, "id")?;
                let method = req_text(&p, "method")?;
                let args = p.get("args").cloned().unwrap_or_else(|| json!({}));
                let req_id = p["requestId"]
                    .as_str()
                    .map(String::from)
                    .unwrap_or_else(|| uuid::Uuid::new_v4().simple().to_string());
                self.manager.call(
                    id,
                    method,
                    args,
                    &req_id,
                    self.manager.budget_for(id, method),
                    CancellationToken::new(),
                )
            }
            "endpoints.probe" => {
                let url = req_text(&p, "url")?;
                let started = Instant::now();
                let res = ProxyManager::probe(
                    ProxyMode::Off,
                    "",
                    url,
                    *self.security.read().unwrap(),
                )
                .await?;
                Ok(json!({
                    "ok": res.ok,
                    "status": res.status,
                    "latencyMs": started.elapsed().as_millis() as u64,
                    "error": res.error,
                }))
            }
            "subscriptions.list" => {
                Ok(serde_json::to_value(self.manager.list_subscriptions()).unwrap())
            }
            "subscriptions.save" => {
                let name = p["name"].as_str().unwrap_or("");
                let loc = req_text(&p, "location")?;
                Ok(serde_json::to_value(self.manager.save_subscription(name, loc)?).unwrap())
            }
            "resolver.prefs.get" => Ok(serde_json::to_value(self.resolver_prefs()).unwrap()),
            "resolver.prefs.set" => {
                let host = req_text(&p, "host")?;
                let pid = p["pluginId"].as_str();
                self.set_resolver_pref(host, pid)?;
                Ok(serde_json::to_value(self.resolver_prefs()).unwrap())
            }
            "resolver.prefs.clear" => {
                self.clear_resolver_prefs()?;
                Ok(json!({}))
            }
            "media.prepare" | "live.prepare" => {
                let id = req_text(&p, "id")?;
                let method = if action == "live.prepare" {
                    "live.resolve"
                } else {
                    "media.resolvePlayback"
                };
                let args = p.get("args").cloned().unwrap_or_else(|| json!({}));
                let stream_idx = p["streamIndex"].as_u64().unwrap_or(0) as usize;
                let res_id = p["resolverId"].as_str();
                let reason = match p["reason"].as_str().unwrap_or("play") {
                    "preload" => PlaybackReason::Preload,
                    "refresh" => PlaybackReason::Refresh,
                    _ => PlaybackReason::Play,
                };
                self.prepare_playback(id, method, args, stream_idx, res_id, reason)
                    .await
            }
            "media.refresh" => {
                self.refresh_playback(req_text(&p, "sessionId")?).await
            }
            "media.preload" => {
                let sid = req_text(&p, "sessionId")?;
                let ok = self.ensure_media_proxy().await?.preload_session(sid).await?;
                Ok(json!({ "preloaded": ok }))
            }
            "media.release" => {
                if let Some(sid) = p["sessionId"].as_str() {
                    self.release_media(sid).await;
                }
                Ok(Value::Null)
            }
            "assets.prepare" => {
                let id = req_text(&p, "id")?;
                let assets: Vec<ImageRef> = serde_json::from_value(p["assets"].clone())
                    .map_err(|e| OvpError::invalid(format!("invalid assets array: {e}")))?;
                let (sid, urls) = self.prepare_assets(id, assets).await?;
                Ok(json!({ "sessionId": sid, "urls": urls }))
            }
            "library.snapshot" => {
                Ok(serde_json::to_value(self.manager.library.snapshot()).unwrap())
            }
            "library.favorite.upsert" => {
                let rec: FavoriteRecord = serde_json::from_value(p.clone())
                    .map_err(|e| OvpError::invalid(format!("invalid favorite record: {e}")))?;
                Ok(serde_json::to_value(self.manager.library.upsert_favorite(rec)?).unwrap())
            }
            "library.favorite.remove" => {
                let key = MediaKey::new(req_text(&p, "pluginId")?, req_text(&p, "mediaId")?);
                Ok(json!({ "removed": self.manager.library.remove_favorite(&key)? }))
            }
            "library.progress.save" => {
                let key = MediaKey::new(req_text(&p, "pluginId")?, req_text(&p, "mediaId")?);
                let title = p["title"].as_str().unwrap_or("");
                let cover = p["cover"].as_str().map(String::from);
                let progress: EpisodeProgress = serde_json::from_value(p["progress"].clone())
                    .map_err(|e| OvpError::invalid(format!("invalid progress: {e}")))?;
                Ok(serde_json::to_value(
                    self.manager
                        .library
                        .save_progress(&key, title, cover, progress)?,
                )
                .unwrap())
            }
            "library.history.remove" => {
                let items: Vec<MediaKey> = serde_json::from_value(p["items"].clone())
                    .map_err(|e| OvpError::invalid(format!("invalid items batch: {e}")))?;
                let count = self.manager.library.remove_history_batch(&items)?;
                Ok(json!({ "removed": count }))
            }
            "library.link.add" => {
                let from = MediaKey::new(req_text(&p, "fromPluginId")?, req_text(&p, "fromMediaId")?);
                let to = MediaKey::new(req_text(&p, "toPluginId")?, req_text(&p, "toMediaId")?);
                let title = p["title"].as_str().unwrap_or("");
                Ok(serde_json::to_value(self.manager.library.link_sources(&from, &to, title)?).unwrap())
            }
            "tags.create" => {
                let name = req_text(&p, "name")?;
                Ok(serde_json::to_value(self.manager.library.create_tag(name)?).unwrap())
            }
            "tags.delete" => {
                let id = req_text(&p, "id")?;
                Ok(json!({ "removed": self.manager.library.delete_tag(id)? }))
            }
            "tags.assign" => {
                let plugin_id = req_text(&p, "pluginId")?;
                let tag_ids: Vec<String> = serde_json::from_value(p["tagIds"].clone())
                    .map_err(|_| OvpError::invalid("tagIds must be string array"))?;
                self.manager.library.set_plugin_tags(plugin_id, tag_ids)?;
                Ok(Value::Null)
            }
            _ => Err(OvpError::unsupported(format!("unknown host action: {action}"))),
        }
    }
}

fn req_text<'a>(v: &'a Value, key: &str) -> Result<&'a str> {
    v[key]
        .as_str()
        .ok_or_else(|| OvpError::invalid(format!("missing string field '{key}'")))
}

// Keep unused imports clean for callers referencing Endpoint/Stream.
pub type _ReexportGuard = (Option<Endpoint>, Option<Stream>);
