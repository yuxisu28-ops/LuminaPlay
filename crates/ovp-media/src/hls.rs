//! Multi-level HLS playlist parser & URI rewriter preserving BYTERANGE,
//! MEDIA-SEQUENCE, DISCONTINUITY, and query signatures.

use ovp_model::{OvpError, Result};
use url::Url;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HlsChildKind {
    Playlist,
    Segment,
    Key,
    Map,
    Subtitle,
}

/// Rewrites all resource URIs in an HLS Master or Media playlist relative to `final_playlist_url`,
/// invoking `register(resolved_url, child_kind, has_byterange)` to obtain each opaque local proxy URL.
pub fn rewrite_hls_playlist<F>(
    raw_playlist: &str,
    final_playlist_url: &Url,
    has_segment_transform: bool,
    mut register: F,
) -> Result<String>
where
    F: FnMut(String, HlsChildKind) -> Result<String>,
{
    let normalized = raw_playlist.replace("\r\n", "\n");
    let mut out = String::with_capacity(normalized.len() + 256);
    let mut next_line_is_variant_playlist = false;
    let mut pending_byterange = false;

    for line in normalized.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            out.push('\n');
            continue;
        }

        if trimmed.starts_with('#') {
            if trimmed.starts_with("#EXT-X-STREAM-INF") {
                next_line_is_variant_playlist = true;
                out.push_str(line);
                out.push('\n');
                continue;
            }
            if trimmed.starts_with("#EXT-X-BYTERANGE") {
                pending_byterange = true;
                out.push_str(line);
                out.push('\n');
                continue;
            }

            let tag_kind = if trimmed.starts_with("#EXT-X-KEY")
                || trimmed.starts_with("#EXT-X-SESSION-KEY")
            {
                Some(HlsChildKind::Key)
            } else if trimmed.starts_with("#EXT-X-MAP") {
                Some(HlsChildKind::Map)
            } else if trimmed.starts_with("#EXT-X-MEDIA") {
                if trimmed.contains("TYPE=SUBTITLES") {
                    Some(HlsChildKind::Subtitle)
                } else {
                    Some(HlsChildKind::Playlist)
                }
            } else if trimmed.starts_with("#EXT-X-I-FRAME-STREAM-INF") {
                Some(HlsChildKind::Playlist)
            } else if trimmed.starts_with("#EXT-X-PART:")
                || trimmed.starts_with("#EXT-X-PRELOAD-HINT:")
            {
                Some(HlsChildKind::Segment)
            } else {
                None
            };

            if let Some(kind) = tag_kind {
                if kind == HlsChildKind::Map && has_segment_transform && trimmed.contains("BYTERANGE=") {
                    return Err(OvpError::unsupported(
                        "transformed HLS MAP BYTERANGE is unsupported",
                    ));
                }
                let rewritten = rewrite_uri_attribute(line, final_playlist_url, kind, &mut register)?;
                out.push_str(&rewritten);
                out.push('\n');
            } else {
                out.push_str(line);
                out.push('\n');
            }
            continue;
        }

        // Plain URI line (either child variant playlist or media segment).
        if pending_byterange && has_segment_transform {
            return Err(OvpError::unsupported(
                "transformed HLS BYTERANGE segments are unsupported",
            ));
        }
        let child_kind = if next_line_is_variant_playlist {
            HlsChildKind::Playlist
        } else {
            HlsChildKind::Segment
        };
        next_line_is_variant_playlist = false;
        pending_byterange = false;

        let resolved = resolve_uri(final_playlist_url, trimmed)?;
        let proxied = register(resolved, child_kind)?;
        out.push_str(&proxied);
        out.push('\n');
    }

    Ok(out)
}

fn rewrite_uri_attribute<F>(
    line: &str,
    base_url: &Url,
    kind: HlsChildKind,
    register: &mut F,
) -> Result<String>
where
    F: FnMut(String, HlsChildKind) -> Result<String>,
{
    let Some(uri_pos) = line.find("URI=\"") else {
        return Ok(line.to_string());
    };
    let start = uri_pos + 5;
    let rest = &line[start..];
    let Some(end_rel) = rest.find('"') else {
        return Err(OvpError::invalid("malformed HLS URI attribute"));
    };
    let raw_uri = &rest[..end_rel];
    if raw_uri.is_empty() {
        return Ok(line.to_string());
    }
    let resolved = resolve_uri(base_url, raw_uri)?;
    let proxied = register(resolved, kind)?;

    let mut rebuilt = String::with_capacity(line.len() + proxied.len());
    rebuilt.push_str(&line[..start]);
    rebuilt.push_str(&proxied);
    rebuilt.push_str(&rest[end_rel..]);
    Ok(rebuilt)
}

fn resolve_uri(base: &Url, relative: &str) -> Result<String> {
    base.join(relative)
        .map(|u| u.to_string())
        .map_err(|_| OvpError::invalid(format!("invalid HLS URI: {relative}")))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rewrites_master_and_media_playlists_preserving_query_and_tags() {
        let base = Url::parse("https://cdn.example/live/master.m3u8?token=abc").unwrap();
        let master = "#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"a1\",NAME=\"CN\",URI=\"audio/index.m3u8?s=1\"\n#EXT-X-STREAM-INF:BANDWIDTH=2000000\n720p/index.m3u8?sig=xyz\n";
        let mut seen = Vec::new();
        let out = rewrite_hls_playlist(master, &base, false, |url, kind| {
            seen.push((url, kind));
            Ok(format!("http://127.0.0.1:9999/r/{}", seen.len()))
        })
        .unwrap();

        assert_eq!(seen.len(), 2);
        assert_eq!(seen[0], ("https://cdn.example/live/audio/index.m3u8?s=1".into(), HlsChildKind::Playlist));
        assert_eq!(seen[1], ("https://cdn.example/live/720p/index.m3u8?sig=xyz".into(), HlsChildKind::Playlist));
        assert!(out.contains("URI=\"http://127.0.0.1:9999/r/1\""));
        assert!(out.contains("\nhttp://127.0.0.1:9999/r/2\n"));

        // Media playlist with KEY + MAP + segment
        let m_base = Url::parse("https://cdn.example/live/720p/index.m3u8").unwrap();
        let media = "#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"../enc.key\"\n#EXT-X-MAP:URI=\"init.mp4\"\n#EXTINF:4.0,\nseg0.m4s\n";
        let mut media_seen = Vec::new();
        let m_out = rewrite_hls_playlist(media, &m_base, false, |url, kind| {
            media_seen.push((url, kind));
            Ok(format!("http://127.0.0.1:9999/m/{}", media_seen.len()))
        })
        .unwrap();
        assert_eq!(media_seen[0], ("https://cdn.example/live/enc.key".into(), HlsChildKind::Key));
        assert_eq!(media_seen[1], ("https://cdn.example/live/720p/init.mp4".into(), HlsChildKind::Map));
        assert_eq!(media_seen[2], ("https://cdn.example/live/720p/seg0.m4s".into(), HlsChildKind::Segment));
        assert!(m_out.contains("URI=\"http://127.0.0.1:9999/m/1\""));
    }

    #[test]
    fn rejects_transformed_hls_byterange() {
        let base = Url::parse("https://cdn.example/v/index.m3u8").unwrap();
        let media = "#EXTM3U\n#EXT-X-BYTERANGE:1024@0\nseg.ts\n";
        let err = rewrite_hls_playlist(media, &base, true, |u, _| Ok(u)).unwrap_err();
        assert_eq!(err.code, ovp_model::ErrorCode::Unsupported);
    }
}
