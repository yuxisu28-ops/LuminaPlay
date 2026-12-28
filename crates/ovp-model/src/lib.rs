//! Core protocol contracts, data models, binary bridge values, and validators
//! for OVP (Open Video Plugin Protocol v1).

pub mod content;
pub mod error;
pub mod meta;
pub mod validate;
pub mod wire;

pub use content::{
    ArticleDetail, ArticleItem, Author, Category, Channel, Codec, Comment, CommentAuthor,
    CommentTarget, ContentStats, Endpoint, Episode, ExternalTargetHint, Filter, FilterOption, Form,
    FormField, FormFieldType, HostEnv, HostPlatform, ImageAspect, ImageRef, InteractionState,
    MediaCapabilities, MediaDetail, MediaFormat, MediaItem, MediaType, NamedVersion, Page,
    PageParams, PersonCredit, PlaybackInfo, PlaybackParams, PlaybackReason, PlaybackServer,
    PlaybackSkip, Playlist, PlaylistKind, PluginIdentity, Programme, ReleaseStatus, ResourceRef,
    ResourceTransform, SeasonInfo, Section, SectionLayout, Stream, StreamKind, StreamTransforms,
    SubtitleFormat, SubtitleTrack, UiAction, UiActionResult, UserProfile, AuthMethod, AuthResult,
};
pub use error::{ErrorCode, OvpError, Result};
pub use meta::{
    compare_versions, parse_version, validate_plugin_id, ParsedVersion, PluginKind, PluginMeta,
    PluginRequirement, RequirementKind, SelectOption, SettingSchema, SettingType, TimeoutBudget,
    PROTOCOL_VERSION,
};
pub use validate::{
    validate_capabilities, validate_list_tolerant, TolerantBatch, ValidationWarning, KNOWN_METHODS,
};
pub use wire::{WireValue, MAX_WIRE_BYTES, MAX_WIRE_DEPTH};

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::cmp::Ordering;
    use std::collections::BTreeSet;

    fn minimal_meta(id: &str, version: &str) -> PluginMeta {
        serde_json::from_value(json!({
            "id": id,
            "name": "Demo Source",
            "version": version,
            "apiVersion": PROTOCOL_VERSION,
            "kind": "source"
        }))
        .unwrap()
    }

    #[test]
    fn validates_meta_and_rejects_path_traversal_ids() {
        assert!(minimal_meta("demo.source-1", "1.2.0").validate().is_ok());
        assert!(minimal_meta("../escape", "1.0.0").validate().is_err());
        assert!(minimal_meta(".hidden", "1.0.0").validate().is_err());
        assert!(minimal_meta("demo", "not-a-ver").validate().is_err());
    }

    #[test]
    fn accepts_hpp_protocol_alias_in_meta() {
        let meta: PluginMeta = serde_json::from_value(json!({
            "id": "compat.source",
            "name": "HPP Compat Source",
            "version": "1.0.1",
            "protocol": 1,
            "kind": "source"
        }))
        .expect("protocol alias should deserialize");
        assert_eq!(meta.api_version, PROTOCOL_VERSION);
        assert!(meta.validate().is_ok());
    }

    #[test]
    fn computes_per_method_timeout_budgets_from_seconds_and_ms() {
        use std::time::Duration;

        let default_meta = minimal_meta("demo.default", "1.0.0");
        assert_eq!(default_meta.budget_for_method("home.getSections"), Duration::from_secs(15));
        assert_eq!(
            default_meta.budget_for_method("media.resolvePlayback"),
            Duration::from_secs(20)
        );
        assert_eq!(default_meta.budget_for_method("auth.submit"), Duration::from_secs(30));
        assert_eq!(
            default_meta.budget_for_method("transformResource"),
            Duration::from_secs(5)
        );

        let secs_meta: PluginMeta = serde_json::from_value(json!({
            "id": "demo.secs",
            "name": "Secs Source",
            "version": "1.0.0",
            "protocol": 1,
            "timeouts": { "read": 25, "playback": 45, "login": 120, "transform": 2 }
        }))
        .unwrap();
        assert!(secs_meta.validate().is_ok());
        assert_eq!(secs_meta.budget_for_method("catalog.list"), Duration::from_secs(25));
        assert_eq!(
            secs_meta.budget_for_method("media.resolvePlayback"),
            Duration::from_secs(45)
        );
        // Clamped to max 60s for login and min 5s for transform.
        assert_eq!(secs_meta.budget_for_method("auth.login"), Duration::from_secs(60));
        assert_eq!(
            secs_meta.budget_for_method("transformResource"),
            Duration::from_secs(5)
        );

        let ms_meta: PluginMeta = serde_json::from_value(json!({
            "id": "demo.ms",
            "name": "Ms Source",
            "version": "1.0.0",
            "apiVersion": 1,
            "timeouts": { "read": 20000, "playback": 35000 }
        }))
        .unwrap();
        assert!(ms_meta.validate().is_ok());
        assert_eq!(ms_meta.budget_for_method("home.getSections"), Duration::from_secs(20));
        assert_eq!(
            ms_meta.budget_for_method("live.resolve"),
            Duration::from_secs(35)
        );
    }

    #[test]
    fn compares_versions_numerically_and_handles_prereleases() {
        assert_eq!(compare_versions("1.10.0", "1.2.0").unwrap(), Ordering::Greater);
        assert_eq!(compare_versions("1.0", "1.0.0").unwrap(), Ordering::Equal);
        assert_eq!(compare_versions("1.0.0", "1.0.0-beta.1").unwrap(), Ordering::Greater);
        assert_eq!(
            compare_versions("1.0.0-beta.2", "1.0.0-beta.10").unwrap(),
            Ordering::Less
        );
    }

    #[test]
    fn validates_media_capabilities_duplicates_and_constraints() {
        let valid = MediaCapabilities {
            codecs: vec![Codec::H264, Codec::Hevc],
            formats: vec![MediaFormat::Hls, MediaFormat::Progressive],
        };
        assert!(valid.validate().is_ok());

        let dup = MediaCapabilities {
            codecs: vec![Codec::H264, Codec::H264],
            formats: vec![MediaFormat::Hls],
        };
        assert!(dup.validate().is_err());

        let no_fmt = MediaCapabilities {
            codecs: vec![Codec::H264],
            formats: vec![],
        };
        assert!(no_fmt.validate().is_err());
    }

    #[test]
    fn tolerant_list_preserves_good_entries_and_reports_bad_ones() {
        let batch = validate_list_tolerant::<MediaItem, _>(
            "items",
            vec![
                json!({ "id": "m1", "title": "Good Movie" }),
                json!({ "id": "m2" }), // missing required title
                json!({ "id": "   ", "title": "Blank ID" }),
            ],
            |item| {
                if item.id.trim().is_empty() {
                    Err(OvpError::invalid("media id cannot be empty"))
                } else {
                    Ok(())
                }
            },
        );
        assert_eq!(batch.items.len(), 1);
        assert_eq!(batch.items[0].id, "m1");
        assert_eq!(batch.warnings.len(), 2);
        assert_eq!(batch.warnings[0].path, "items[1]");
        assert_eq!(batch.warnings[1].path, "items[2]");
    }

    #[test]
    fn wire_value_enforces_depth_budget_and_binary_isolation() {
        let bin = WireValue::Bytes(vec![1, 2, 3, 4]);
        assert!(bin.validate(16).is_ok());
        assert!(bin.validate(2).is_err());
        assert!(bin.into_json().is_err());

        // Plain object with key "t" / "v" does not collide with Bytes tagging.
        let tricky = json!({ "t": "bytes", "v": [1, 2, 3] });
        let wire = WireValue::from_json(tricky.clone()).unwrap();
        assert!(matches!(wire, WireValue::Object(_)));
        assert_eq!(wire.into_json().unwrap(), tricky);

        // Deep nesting rejected.
        let mut deep = WireValue::Null;
        for _ in 0..=MAX_WIRE_DEPTH + 1 {
            deep = WireValue::Array(vec![deep]);
        }
        assert!(deep.validate(MAX_WIRE_BYTES).is_err());
    }

    #[test]
    fn validates_plugin_capability_completeness() {
        let set = |names: &[&str]| names.iter().map(|s| s.to_string()).collect::<BTreeSet<_>>();

        assert!(validate_capabilities(
            PluginKind::Source,
            &set(&["media.getDetail", "media.resolvePlayback"])
        )
        .is_ok());

        // Pure live is valid.
        assert!(validate_capabilities(
            PluginKind::Source,
            &set(&["live.getGroups", "live.listChannels", "live.resolve"])
        )
        .is_ok());

        // Pure live + VOD home without media is rejected.
        assert!(validate_capabilities(
            PluginKind::Source,
            &set(&["live.getGroups", "live.listChannels", "live.resolve", "home.getSections"])
        )
        .is_err());

        // Partial auth namespace is rejected.
        assert!(validate_capabilities(
            PluginKind::Source,
            &set(&["media.getDetail", "media.resolvePlayback", "auth.getMethods"])
        )
        .is_err());

        // Resolver requires resolver.resolve.
        assert!(validate_capabilities(PluginKind::Resolver, &set(&["resolver.resolve"])).is_ok());
        assert!(validate_capabilities(PluginKind::Resolver, &set(&[])).is_err());
    }

    #[test]
    fn validates_stream_variants_and_forms() {
        let media_stream: Stream = serde_json::from_value(json!({
            "url": "https://cdn.example/index.m3u8",
            "format": "hls"
        }))
        .unwrap();
        assert!(media_stream.validate().is_ok());

        let page_with_format: Stream = serde_json::from_value(json!({
            "url": "https://site.example/play/1",
            "kind": "page",
            "format": "hls"
        }))
        .unwrap();
        assert!(page_with_format.validate().is_err());

        let bad_form: Form = serde_json::from_value(json!({
            "fields": [{ "key": "region", "type": "select" }]
        }))
        .unwrap();
        assert!(bad_form.validate().is_err());
    }
}
