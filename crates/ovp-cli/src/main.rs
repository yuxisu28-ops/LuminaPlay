//! Standalone CLI host for OVP plugin development, self-check, and smoke verification.
//!
//! Usage:
//!   ovp-cli                             # Step 0 smoke check
//!   ovp-cli check <plugin.js> [mediaId] # Import & run capability self-check

use ovp_manager::{HostCore, PluginManager, PluginOrigin};
use ovp_model::HostPlatform;
use std::env;
use std::fs;
use std::path::PathBuf;

#[tokio::main]
async fn main() {
    let args: Vec<String> = env::args().collect();
    if args.get(1).map(String::as_str) == Some("check") {
        let Some(plugin_path) = args.get(2) else {
            eprintln!("Usage: ovp-cli check <plugin.js> [sampleMediaId]");
            std::process::exit(2);
        };
        let code = match fs::read_to_string(plugin_path) {
            Ok(c) => c,
            Err(err) => {
                eprintln!("Failed to read {plugin_path}: {err}");
                std::process::exit(1);
            }
        };
        let temp_root: PathBuf = env::temp_dir().join(format!("ovp-cli-{}", std::process::id()));
        let mgr = PluginManager::open(temp_root.clone(), HostPlatform::Linux)
            .expect("failed to initialize CLI plugin manager");
        let summary = mgr
            .import_code(
                &code,
                Some(PluginOrigin {
                    kind: "file".into(),
                    location: plugin_path.clone(),
                    manifest_name: None,
                }),
                true,
                false,
            )
            .expect("plugin import failed");
        let sample_media = args.get(3).map(String::as_str);
        let report = mgr
            .self_check(&summary.id, sample_media)
            .expect("self-check execution failed");
        println!("{}", serde_json::to_string_pretty(&report).unwrap());
        let _ = fs::remove_dir_all(&temp_root);
        if report.failed > 0 {
            std::process::exit(1);
        }
        return;
    }

    let host = HostCore::new();
    let js_res = host
        .eval_smoke_js("1 + 1")
        .expect("QuickJS smoke evaluation should succeed");
    let server = host
        .ensure_loopback()
        .await
        .expect("Loopback server should start");
    println!(
        "{}",
        serde_json::json!({
            "service": "ovp-cli",
            "protocolVersion": ovp_model::PROTOCOL_VERSION,
            "quickjsSmoke": js_res,
            "loopbackBaseUrl": server.base_url(),
        })
    );
    server.stop();
}
