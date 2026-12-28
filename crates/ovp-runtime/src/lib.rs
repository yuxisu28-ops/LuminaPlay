//! Isolated QuickJS sandbox runtime for OVP plugins (upstream rquickjs, no C patches).

pub mod codec;
pub mod crypto;
pub mod html;
pub mod logs;
pub mod worker;

pub use logs::{LogEntry, LogLevel, LogSnapshot, PluginLogs};
pub use worker::{
    inspect_module, PluginWorker, WorkerConfig, DEFAULT_MEMORY_LIMIT_BYTES,
    DEFAULT_STACK_LIMIT_BYTES, SYNC_SLICE_LIMIT,
};

use ovp_model::{ErrorCode, OvpError, Result};
use rquickjs::{Context, Runtime};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
};
use std::time::Instant;

/// Step 0 smoke evaluation: boots a bounded QuickJS runtime, executes a JS snippet,
/// resets interrupt state cleanly, and returns the stringified result.
pub fn eval_smoke_js(expression: &str) -> Result<String> {
    let runtime = Runtime::new().map_err(|e| OvpError::internal(e.to_string()))?;
    runtime.set_memory_limit(DEFAULT_MEMORY_LIMIT_BYTES);
    runtime.set_max_stack_size(DEFAULT_STACK_LIMIT_BYTES);

    let interrupted = Arc::new(AtomicBool::new(false));
    let started = Instant::now();
    {
        let interrupted = Arc::clone(&interrupted);
        runtime.set_interrupt_handler(Some(Box::new(move || {
            let timed_out = started.elapsed() > SYNC_SLICE_LIMIT;
            if timed_out {
                interrupted.store(true, Ordering::SeqCst);
            }
            timed_out
        })));
    }

    let context = Context::full(&runtime).map_err(|e| OvpError::internal(e.to_string()))?;
    interrupted.store(false, Ordering::SeqCst);

    let eval_result: Result<String> = context.with(|ctx| {
        let value: String = ctx
            .eval(format!("String(({expression}))"))
            .map_err(|e| {
                if interrupted.load(Ordering::SeqCst) {
                    OvpError::new(ErrorCode::Timeout, "JS sync slice exceeded 1s budget")
                } else {
                    OvpError::internal(format!("QuickJS eval failed: {e}"))
                }
            })?;
        Ok(value)
    });

    interrupted.store(false, Ordering::SeqCst);
    eval_result
}

#[cfg(test)]
mod tests {
    use super::*;
    use ovp_model::{Codec, HostEnv, HostPlatform, MediaCapabilities, MediaFormat, NamedVersion, PluginIdentity};
    use serde_json::json;
    use std::collections::BTreeMap;
    use std::time::Duration;
    use tokio_util::sync::CancellationToken;

    fn sample_env() -> HostEnv {
        HostEnv {
            protocol: "1.0.0".into(),
            app: NamedVersion {
                name: "ovp-test".into(),
                version: "0.1.0".into(),
            },
            plugin: PluginIdentity {
                id: "demo.source".into(),
                version: "1.0.0".into(),
            },
            platform: HostPlatform::Android,
            locale: "zh-CN".into(),
            features: vec![],
            media: MediaCapabilities {
                codecs: vec![Codec::H264, Codec::Hevc],
                formats: vec![MediaFormat::Hls, MediaFormat::Progressive],
            },
        }
    }

    #[test]
    fn smoke_eval_returns_expected_value() {
        let out = eval_smoke_js("20 + 22").expect("QuickJS eval should succeed");
        assert_eq!(out, "42");
    }

    #[test]
    fn infinite_loop_is_interrupted() {
        let err = eval_smoke_js("(() => { while (true) {} })()").unwrap_err();
        assert_eq!(err.code, ErrorCode::Timeout);
    }

    #[test]
    fn inspect_module_does_not_execute_factory() {
        let code = r#"
            export const meta = {
                id: "demo.inspect",
                name: "Inspect Only",
                version: "1.0.0",
                apiVersion: 1,
                kind: "source"
            };
            export function create() {
                throw new Error("factory must NOT be called during inspect!");
            }
        "#;
        let meta = inspect_module(code).expect("inspect should succeed without running factory");
        assert_eq!(meta.id, "demo.inspect");
    }

    #[test]
    fn worker_runs_crypto_codec_url_html_logs_and_recovers_after_timeout() {
        let code = r#"
            export const meta = {
                id: "demo.source",
                name: "Demo Source",
                version: "1.0.0",
                apiVersion: 1,
                kind: "source"
            };
            export function create(host) {
                let disposed = false;
                return {
                    media: {
                        async getDetail({ id }, ctx) {
                            host.log.info("fetching detail", id, ctx.requestId);
                            const hash = host.codec.hexEncode(host.crypto.digest("sha256", id));
                            const doc = host.html.parse('<div class="box"><a href="/ep/1">Ep 1</a></div>');
                            const a = doc.first(".box a");
                            const u = new URL("https://example.com:8443/path?a=1");
                            u.host = "cdn.example.com";
                            const fullBuf = new Uint8Array([0, 65, 66, 67, 0]);
                            const sub = fullBuf.subarray(1, 4);
                            const text = new TextDecoder("utf-8").decode(sub);
                            return {
                                id,
                                title: a.text() + ":" + text,
                                href: a.attr("href"),
                                hashPrefix: hash.slice(0, 8),
                                preservedPortUrl: u.href,
                                bridgeHidden: typeof globalThis.__ovpSync === "undefined"
                            };
                        },
                        async resolvePlayback({ episodeId }) {
                            if (episodeId === "hang") {
                                while (true) {}
                            }
                            return { streams: [{ url: "https://cdn.example/v.m3u8", format: "hls" }] };
                        }
                    },
                    dispose() {
                        disposed = true;
                        host.log.info("disposed", disposed);
                    }
                };
            }
        "#;

        let logs = PluginLogs::new();
        let worker = PluginWorker::spawn(WorkerConfig {
            code: code.to_string(),
            env: sample_env(),
            settings: BTreeMap::new(),
            endpoint: None,
            logs: logs.clone(),
            network: None,
            kv: None,
            tokio_handle: None,
        })
        .expect("worker spawn should succeed");

        assert!(worker.methods.contains("media.getDetail"));
        assert!(worker.methods.contains("media.resolvePlayback"));

        // 1. Trigger a timeout loop first to verify interrupt flag resets cleanly afterwards.
        let timeout_err = worker
            .call(
                "media.resolvePlayback",
                json!({ "episodeId": "hang" }),
                "req-timeout",
                Duration::from_secs(2),
                CancellationToken::new(),
            )
            .unwrap_err();
        assert_eq!(timeout_err.code, ErrorCode::Timeout);

        // 2. Subsequent normal call must succeed cleanly (no poisoned interrupt flag!).
        let detail = worker
            .call(
                "media.getDetail",
                json!({ "id": "movie-1" }),
                "req-ok",
                Duration::from_secs(5),
                CancellationToken::new(),
            )
            .expect("call after timeout should succeed");

        assert_eq!(detail["title"], "Ep 1:ABC");
        assert_eq!(detail["href"], "/ep/1");
        assert_eq!(detail["preservedPortUrl"], "https://cdn.example.com:8443/path?a=1");
        assert_eq!(detail["bridgeHidden"], true);

        // 3. Shutdown runs dispose() cleanly.
        worker.shutdown();
        let exported = logs.export_text("demo.source");
        assert!(exported.contains("fetching detail movie-1 req-ok"));
        assert!(exported.contains("disposed true"));
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn worker_supports_http_storage_cookies_and_plugin_error() {
        use axum::http::header::SET_COOKIE;
        use axum::response::IntoResponse;
        use axum::routing::get;
        use axum::Router;
        use ovp_net::{DualCookieJar, NetworkHub, PluginNetwork, ProxyManager};
        use ovp_store::PluginKvStore;
        use tokio::net::TcpListener;

        let app = Router::new().route(
            "/api/item",
            get(|| async {
                (
                    [(SET_COOKIE, "sid=abc123; Path=/")],
                    axum::Json(json!({ "ok": true, "name": "demo-item" })),
                )
                    .into_response()
            }),
        );
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });

        let dir = std::env::temp_dir().join(format!("ovp-rt-bridge-{}", uuid::Uuid::new_v4()));
        let kv = Arc::new(PluginKvStore::open(&dir.join("kv.json")));
        let hub = Arc::new(NetworkHub::new(Arc::new(ProxyManager::new())));
        hub.set_strict_security(false);
        let net = PluginNetwork::new(
            "hpp.compat",
            true,
            hub,
            Arc::new(DualCookieJar::in_memory()),
        );

        let code = r#"
            export const meta = {
                id: "hpp.compat",
                name: "HPP Compat",
                version: "1.0.0",
                protocol: 1,
                kind: "source",
                allowInsecureHttp: true
            };
            export default function (hg) {
                return {
                    media: {
                        async getDetail({ url }) {
                            await hg.storage.set("token", "xyz", { ttlSec: 60 });
                            await hg.storage.set("bytes", new Uint8Array([7, 8, 9]));
                            const token = await hg.storage.get("token");
                            const rawBytes = await hg.storage.get("bytes");
                            const keys = await hg.storage.keys();
                            await hg.storage.delete("bytes");
                            const res = await hg.http.fetch({
                                url,
                                query: { v: "1" },
                                responseType: "json"
                            });
                            await hg.cookies.set({
                                url,
                                cookie: { name: "custom", value: "v1" }
                            });
                            const cookies = await hg.cookies.get({ url });
                            const err = new hg.PluginError("NOT_FOUND", "missing");
                            return {
                                token,
                                byteLen: rawBytes instanceof Uint8Array ? rawBytes.length : -1,
                                keys,
                                httpOk: res.ok,
                                itemName: res.data.name,
                                cookieCount: cookies.length,
                                errorCode: err.code
                            };
                        },
                        async resolvePlayback() {
                            return { streams: [] };
                        }
                    }
                };
            }
        "#;

        let worker = PluginWorker::spawn(WorkerConfig {
            code: code.to_string(),
            env: sample_env(),
            settings: std::collections::BTreeMap::new(),
            endpoint: None,
            logs: PluginLogs::new(),
            network: Some(net),
            kv: Some(kv),
            tokio_handle: Some(tokio::runtime::Handle::current()),
        })
        .expect("worker should spawn with network + kv");

        let url = format!("http://{addr}/api/item");
        let detail = worker
            .call(
                "media.getDetail",
                json!({ "url": url }),
                "req-hpp",
                Duration::from_secs(5),
                CancellationToken::new(),
            )
            .expect("HPP bridge call should succeed");

        assert_eq!(detail["token"], "xyz");
        assert_eq!(detail["byteLen"], 3);
        assert_eq!(detail["httpOk"], true);
        assert_eq!(detail["itemName"], "demo-item");
        assert!(detail["cookieCount"].as_u64().unwrap_or(0) >= 2);
        assert_eq!(detail["errorCode"], "NOT_FOUND");

        worker.shutdown();
        server.abort();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn worker_runs_promise_all_http_fetches_concurrently_and_supports_set_timeout() {
        use axum::extract::Path;
        use axum::routing::get;
        use axum::Router;
        use ovp_net::{DualCookieJar, NetworkHub, PluginNetwork, ProxyManager};
        use tokio::net::TcpListener;

        let app = Router::new().route(
            "/slow/:id",
            get(|Path(id): Path<String>| async move {
                tokio::time::sleep(Duration::from_millis(350)).await;
                axum::Json(json!({ "id": id }))
            }),
        );
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });

        let hub = Arc::new(NetworkHub::new(Arc::new(ProxyManager::new())));
        hub.set_strict_security(false);
        let net = PluginNetwork::new(
            "async.parallel",
            true,
            hub,
            Arc::new(DualCookieJar::in_memory()),
        );

        let code = r#"
            export const meta = {
                id: "async.parallel",
                name: "Async Parallel",
                version: "1.0.0",
                protocol: 1,
                kind: "source",
                allowInsecureHttp: true
            };
            export default function (hg) {
                return {
                    media: {
                        async getDetail({ base }) {
                            const timerDone = new Promise((resolve) => {
                                const tid = setTimeout(() => resolve("cancelled"), 5000);
                                clearTimeout(tid);
                                setTimeout(() => resolve("fired"), 50);
                            });
                            const [t, r1, r2, r3, r4] = await Promise.all([
                                timerDone,
                                hg.http.fetch({ url: base + "/slow/1", responseType: "json" }),
                                hg.http.fetch({ url: base + "/slow/2", responseType: "json" }),
                                hg.http.fetch({ url: base + "/slow/3", responseType: "json" }),
                                hg.http.fetch({ url: base + "/slow/4", responseType: "json" }),
                            ]);
                            return {
                                timer: t,
                                ids: [r1.data.id, r2.data.id, r3.data.id, r4.data.id],
                            };
                        },
                        async resolvePlayback() {
                            return { streams: [] };
                        }
                    }
                };
            }
        "#;

        let worker = PluginWorker::spawn(WorkerConfig {
            code: code.to_string(),
            env: sample_env(),
            settings: BTreeMap::new(),
            endpoint: None,
            logs: PluginLogs::new(),
            network: Some(net),
            kv: None,
            tokio_handle: Some(tokio::runtime::Handle::current()),
        })
        .expect("worker should spawn");

        let started = Instant::now();
        let res = worker
            .call(
                "media.getDetail",
                json!({ "base": format!("http://{addr}") }),
                "req-parallel",
                Duration::from_millis(1200),
                CancellationToken::new(),
            )
            .expect("concurrent Promise.all should finish well under 1200ms");
        let elapsed = started.elapsed();

        assert_eq!(res["timer"], "fired");
        assert_eq!(res["ids"], json!(["1", "2", "3", "4"]));
        assert!(
            elapsed < Duration::from_millis(1100),
            "expected concurrent fetches (<1100ms), got {elapsed:?}"
        );

        worker.shutdown();
        server.abort();
    }
}
