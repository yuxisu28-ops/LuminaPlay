//! Local loopback HTTP media proxy, HLS rewriter, SRT -> VTT converter,
//! bounded AES-CBC byte transforms, resolver merge, and external stream validation.

pub mod hls;
pub mod merge;
pub mod proxy_server;
pub mod subtitles;
pub mod transform;

pub use hls::{rewrite_hls_playlist, HlsChildKind};
pub use merge::{
    build_external_confirmation, merge_resolver_playback, ExternalConfirmation, MergedPlayback,
    OwnedStream, OwnedSubtitle,
};
pub use proxy_server::{
    MediaProxy, PreparedResource, ResourceKind, ResourceSpec, DEFAULT_UPSTREAM_IDLE_TIMEOUT,
    IMAGE_CONCURRENCY_LIMIT, MEDIA_CONCURRENCY_LIMIT,
};
pub use subtitles::{convert_srt_to_vtt, decode_subtitle_text, MAX_SUBTITLE_BYTES};
pub use transform::{
    apply_native_transform, parse_byte_range, ByteRangeOutcome, MAX_TRANSFORM_BYTES,
};

use axum::{routing::get, Json, Router};
use ovp_model::{OvpError, Result};
use serde_json::{json, Value};
use std::net::SocketAddr;
use tokio::net::TcpListener;
use tokio_util::sync::CancellationToken;

/// Lightweight Step 0 smoke loopback server (retained for backwards compatibility).
pub struct LoopbackServer {
    addr: SocketAddr,
    shutdown: CancellationToken,
}

impl LoopbackServer {
    pub async fn start() -> Result<Self> {
        let listener = TcpListener::bind("127.0.0.1:0")
            .await
            .map_err(|e| OvpError::internal(format!("failed to bind loopback listener: {e}")))?;
        let addr = listener
            .local_addr()
            .map_err(|e| OvpError::internal(e.to_string()))?;
        let shutdown = CancellationToken::new();
        let token = shutdown.clone();

        let app = Router::new()
            .route("/health", get(health_handler))
            .route("/smoke", get(smoke_handler));

        tokio::spawn(async move {
            let _ = axum::serve(listener, app)
                .with_graceful_shutdown(async move {
                    token.cancelled().await;
                })
                .await;
        });

        Ok(Self { addr, shutdown })
    }

    pub fn addr(&self) -> SocketAddr {
        self.addr
    }

    pub fn port(&self) -> u16 {
        self.addr.port()
    }

    pub fn base_url(&self) -> String {
        format!("http://{}", self.addr)
    }

    pub fn stop(&self) {
        self.shutdown.cancel();
    }
}

async fn health_handler() -> Json<Value> {
    Json(json!({ "status": "ok", "service": "ovp-media" }))
}

async fn smoke_handler() -> &'static str {
    "ovp-loopback-ok"
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn loopback_binds_and_serves_smoke() {
        let server = LoopbackServer::start().await.expect("server should start");
        assert!(server.port() > 0);
        server.stop();
    }
}
