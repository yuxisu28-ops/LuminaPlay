//! High-level Rust API exposing the persistent `AppHost` runtime to Flutter.

use ovp_manager::AppHost;
use ovp_model::HostPlatform;
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, OnceLock};

static RUNTIME: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
static APP_HOST: OnceLock<Mutex<Option<(PathBuf, Arc<AppHost>)>>> = OnceLock::new();

pub fn ping_rust() -> String {
    format!(
        "ovp-ffi/{} (protocol v{})",
        env!("CARGO_PKG_VERSION"),
        ovp_model::PROTOCOL_VERSION
    )
}

pub fn open_app_host(data_dir: &str) -> Result<Value, String> {
    let root = PathBuf::from(data_dir.trim());
    if data_dir.trim().is_empty() {
        return Err("data_dir 不能为空".to_string());
    }
    let slot = APP_HOST.get_or_init(|| Mutex::new(None));
    let mut guard = slot.lock().unwrap();
    if let Some((existing, host)) = guard.as_ref() {
        if *existing == root {
            return Ok(json!({
                "ready": true,
                "dataDir": existing.to_string_lossy(),
                "strictSecurity": host.strict_security(),
                "pluginCount": host.manager.list().len(),
            }));
        }
    }
    let opened = Arc::new(AppHost::open(&root, current_platform()).map_err(|e| e.to_string())?);
    let info = json!({
        "ready": true,
        "dataDir": root.to_string_lossy(),
        "strictSecurity": opened.strict_security(),
        "pluginCount": opened.manager.list().len(),
    });
    *guard = Some((root, opened));
    Ok(info)
}

pub fn app_host_dispatch(action: &str, params: Value) -> Result<Value, String> {
    let host = {
        let slot = APP_HOST.get_or_init(|| Mutex::new(None));
        let guard = slot.lock().unwrap();
        guard
            .as_ref()
            .map(|(_, h)| Arc::clone(h))
            .ok_or_else(|| "AppHost 尚未初始化，请先调用 ovp_host_open".to_string())?
    };
    runtime()
        .block_on(host.dispatch(action, params))
        .map_err(|e| e.to_string())
}

fn runtime() -> &'static tokio::runtime::Runtime {
    RUNTIME.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .thread_name("ovp-tokio")
            .build()
            .expect("failed to build tokio runtime")
    })
}

fn current_platform() -> HostPlatform {
    #[cfg(target_os = "android")]
    {
        HostPlatform::Android
    }
    #[cfg(target_os = "ios")]
    {
        HostPlatform::Ios
    }
    #[cfg(target_os = "windows")]
    {
        HostPlatform::Windows
    }
    #[cfg(target_os = "macos")]
    {
        HostPlatform::Macos
    }
    #[cfg(all(target_os = "linux", target_env = "ohos"))]
    {
        HostPlatform::Ohos
    }
    #[cfg(all(target_os = "linux", not(target_env = "ohos")))]
    {
        HostPlatform::Linux
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn opens_app_host_and_dispatches_status_cleanly() {
        let dir = std::env::temp_dir().join(format!("ovp-ffi-host-{}", std::process::id()));
        let opened = open_app_host(dir.to_str().unwrap()).unwrap();
        assert_eq!(opened["ready"], true);

        let status = app_host_dispatch("app.status", json!({})).unwrap();
        assert_eq!(status["strictSecurity"], true);
        assert_eq!(status["pluginCount"], 0);

        let _ = std::fs::remove_dir_all(&dir);
    }
}
