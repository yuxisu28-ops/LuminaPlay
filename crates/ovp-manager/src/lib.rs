//! High-level plugin manager, distribution/update orchestrator, and self-check host.

pub mod host;
pub mod manager;

pub use host::{AppHost, ResolverRoutePrefs};
pub use manager::{
    CheckStatus, ManifestPreview, ManifestPreviewItem, PendingApplyResult, PluginManager,
    PluginOrigin, PluginStatus, PluginSummary, SelfCheckReport, SelfCheckStep, Subscription,
    UpdatePolicy, AUTO_UPDATE_COOLDOWN_MS, MAX_ACTIVE_WORKERS,
};

use ovp_media::LoopbackServer;
use ovp_model::{MediaCapabilities, Result};
use std::sync::Mutex;

pub struct HostCore {
    capabilities: Mutex<MediaCapabilities>,
    loopback: tokio::sync::OnceCell<LoopbackServer>,
}

impl Default for HostCore {
    fn default() -> Self {
        Self::new()
    }
}

impl HostCore {
    pub fn new() -> Self {
        Self {
            capabilities: Mutex::new(MediaCapabilities::default()),
            loopback: tokio::sync::OnceCell::new(),
        }
    }

    pub fn configure_media(&self, caps: MediaCapabilities) {
        if let Ok(mut guard) = self.capabilities.lock() {
            *guard = caps;
        }
    }

    pub async fn ensure_loopback(&self) -> Result<&LoopbackServer> {
        self.loopback.get_or_try_init(LoopbackServer::start).await
    }

    pub fn eval_smoke_js(&self, expr: &str) -> Result<String> {
        ovp_runtime::eval_smoke_js(expr)
    }
}
