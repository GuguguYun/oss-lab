//! Scale tests for the rmcp streamable HTTP server (stateful `LocalSessionManager`
//! and stateless mode). Copied into `crates/rmcp/tests/` by
//! `.github/workflows/rmcp-http-server-scale.yml` and run with
//! `--ignored --nocapture --test-threads=1`. Lines starting with `SUMMARY: `
//! go to the job summary.
#![cfg(not(feature = "local"))]

use std::{
    alloc::{GlobalAlloc, Layout, System},
    sync::{
        Arc,
        atomic::{AtomicU64, AtomicUsize, Ordering::Relaxed},
    },
    time::{Duration, Instant},
};

use futures::{StreamExt, stream};
use rmcp::{
    ErrorData as McpError, RoleServer, ServerHandler,
    model::{
        CallToolRequestParams, CallToolResponse, CallToolResult, ContentBlock, ServerCapabilities,
        ServerConfig,
    },
    service::RequestContext,
    transport::streamable_http_server::{
        StreamableHttpServerConfig, StreamableHttpService, session::local::LocalSessionManager,
    },
};
use axum::serve::ListenerExt;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

// ---------------------------------------------------------------- heap counter

struct Counting;
static LIVE: AtomicUsize = AtomicUsize::new(0);
static PEAK: AtomicUsize = AtomicUsize::new(0);

fn add(n: usize) {
    let now = LIVE.fetch_add(n, Relaxed) + n;
    PEAK.fetch_max(now, Relaxed);
}
fn sub(n: usize) {
    LIVE.fetch_sub(n, Relaxed);
}

unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let p = unsafe { System.alloc(layout) };
        if !p.is_null() {
            add(layout.size());
        }
        p
    }
    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        let p = unsafe { System.alloc_zeroed(layout) };
        if !p.is_null() {
            add(layout.size());
        }
        p
    }
    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        unsafe { System.dealloc(ptr, layout) };
        sub(layout.size());
    }
    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        let p = unsafe { System.realloc(ptr, layout, new_size) };
        if !p.is_null() {
            if new_size >= layout.size() {
                add(new_size - layout.size());
            } else {
                sub(layout.size() - new_size);
            }
        }
        p
    }
}

#[global_allocator]
static GLOBAL: Counting = Counting;

fn mib(bytes: isize) -> f64 {
    bytes as f64 / 1_048_576.0
}

fn live() -> isize {
    LIVE.load(Relaxed) as isize
}

fn reset_peak() -> isize {
    let now = LIVE.load(Relaxed);
    PEAK.store(now, Relaxed);
    now as isize
}

fn rss_mib() -> f64 {
    std::fs::read_to_string("/proc/self/status")
        .ok()
        .and_then(|s| {
            s.lines()
                .find(|l| l.starts_with("VmRSS:"))
                .and_then(|l| l.split_whitespace().nth(1)?.parse::<f64>().ok())
        })
        .map_or(0.0, |kb| kb / 1024.0)
}

fn nodelay() -> bool {
    env_usize("STRESS_NODELAY", 0) != 0
}

fn env_usize(name: &str, default: usize) -> usize {
    std::env::var(name)
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(default)
}

fn summary(line: impl AsRef<str>) {
    println!("SUMMARY: {}", line.as_ref());
}

// ---------------------------------------------------------------- server

#[derive(Clone)]
struct Stress;

impl ServerHandler for Stress {
    fn get_info(&self) -> ServerConfig {
        ServerConfig::new(ServerCapabilities::builder().enable_tools().build())
    }

    async fn call_tool(
        &self,
        request: CallToolRequestParams,
        _context: RequestContext<RoleServer>,
    ) -> Result<CallToolResponse, McpError> {
        let arg = |key: &str| {
            request
                .arguments
                .as_ref()
                .and_then(|a| a.get(key))
                .and_then(Value::as_u64)
                .unwrap_or(0)
        };
        let text = match request.name.as_ref() {
            "echo" => "ok".to_owned(),
            "blob" => "x".repeat(arg("bytes") as usize),
            "slow" => {
                tokio::time::sleep(Duration::from_millis(arg("ms"))).await;
                "slow".to_owned()
            }
            other => {
                return Err(McpError::invalid_params(
                    format!("unknown tool {other}"),
                    None,
                ));
            }
        };
        Ok(CallToolResult::success(vec![ContentBlock::text(text)]).into())
    }
}

struct Server {
    url: String,
    mgr: Arc<LocalSessionManager>,
    ct: CancellationToken,
    join: tokio::task::JoinHandle<()>,
}

impl Server {
    async fn start(mgr: LocalSessionManager, stateful: bool) -> Self {
        let mgr = Arc::new(mgr);
        let ct = CancellationToken::new();
        let config = StreamableHttpServerConfig::default()
            .with_legacy_session_mode(stateful)
            .with_cancellation_token(ct.child_token());
        let service: StreamableHttpService<Stress, LocalSessionManager> =
            StreamableHttpService::new(|| Ok(Stress), mgr.clone(), config);
        let router = axum::Router::new().route_service("/mcp", service);
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let join = tokio::spawn({
            let ct = ct.clone();
            async move {
                let shutdown = async move { ct.cancelled_owned().await };
                // STRESS_NODELAY=1 sets TCP_NODELAY on accepted sockets.
                let _ = if nodelay() {
                    let listener = listener.tap_io(|tcp| {
                        let _ = tcp.set_nodelay(true);
                    });
                    axum::serve(listener, router)
                        .with_graceful_shutdown(shutdown)
                        .await
                } else {
                    axum::serve(listener, router)
                        .with_graceful_shutdown(shutdown)
                        .await
                };
            }
        });
        Self {
            url: format!("http://{addr}/mcp"),
            mgr,
            ct,
            join,
        }
    }

    async fn sessions(&self) -> usize {
        self.mgr.sessions.read().await.len()
    }

    async fn stop(self) {
        self.ct.cancel();
        let _ = tokio::time::timeout(Duration::from_secs(10), self.join).await;
    }
}

fn session_manager(ttl: Option<Duration>, keep_alive: Option<Duration>) -> LocalSessionManager {
    let mut mgr = LocalSessionManager::default();
    if let Some(ttl) = ttl {
        mgr.session_config.completed_cache_ttl = ttl;
    }
    if let Some(keep_alive) = keep_alive {
        mgr.session_config.keep_alive = Some(keep_alive);
    }
    mgr
}

fn alive_tasks() -> usize {
    tokio::runtime::Handle::current()
        .metrics()
        .num_alive_tasks()
}

// ---------------------------------------------------------------- client

const PV: &str = "2025-11-25";
static NEXT_ID: AtomicU64 = AtomicU64::new(1);

fn client() -> reqwest::Client {
    reqwest::Client::builder()
        .pool_max_idle_per_host(1024)
        .build()
        .unwrap()
}

async fn post(
    c: &reqwest::Client,
    url: &str,
    sid: Option<&str>,
    body: String,
    timeout: Option<Duration>,
) -> anyhow::Result<reqwest::Response> {
    let mut rb = c
        .post(url)
        .header("Content-Type", "application/json")
        .header("Accept", "application/json, text/event-stream")
        .header("Mcp-Protocol-Version", PV)
        .body(body);
    if let Some(sid) = sid {
        rb = rb.header("mcp-session-id", sid);
    }
    if let Some(t) = timeout {
        rb = rb.timeout(t);
    }
    Ok(rb.send().await?)
}

async fn open_session(c: &reqwest::Client, url: &str) -> anyhow::Result<String> {
    let id = NEXT_ID.fetch_add(1, Relaxed);
    let body = json!({
        "jsonrpc": "2.0", "id": id, "method": "initialize",
        "params": {"protocolVersion": PV, "capabilities": {}, "clientInfo": {"name": "stress", "version": "1.0"}}
    })
    .to_string();
    let resp = post(c, url, None, body, None).await?;
    anyhow::ensure!(resp.status() == 200, "initialize: {}", resp.status());
    let sid = resp
        .headers()
        .get("mcp-session-id")
        .ok_or_else(|| anyhow::anyhow!("no session id"))?
        .to_str()?
        .to_owned();
    let _ = resp.text().await?;
    let body = json!({"jsonrpc": "2.0", "method": "notifications/initialized"}).to_string();
    let resp = post(c, url, Some(&sid), body, None).await?;
    anyhow::ensure!(resp.status() == 202, "initialized: {}", resp.status());
    Ok(sid)
}

async fn call(
    c: &reqwest::Client,
    url: &str,
    sid: Option<&str>,
    tool: &str,
    args: Value,
    timeout: Option<Duration>,
) -> anyhow::Result<usize> {
    let id = NEXT_ID.fetch_add(1, Relaxed);
    let body = json!({
        "jsonrpc": "2.0", "id": id, "method": "tools/call",
        "params": {"name": tool, "arguments": args}
    })
    .to_string();
    let resp = post(c, url, sid, body, timeout).await?;
    anyhow::ensure!(resp.status() == 200, "tools/call: {}", resp.status());
    let text = resp.text().await?;
    anyhow::ensure!(
        text.contains(&format!("\"id\":{id}")),
        "no response for {id}: {}",
        &text[..text.len().min(300)]
    );
    Ok(text.len())
}

async fn delete(c: &reqwest::Client, url: &str, sid: &str) -> anyhow::Result<()> {
    let resp = c
        .delete(url)
        .header("mcp-session-id", sid)
        .header("Mcp-Protocol-Version", PV)
        .send()
        .await?;
    anyhow::ensure!(resp.status().is_success(), "delete: {}", resp.status());
    Ok(())
}

async fn open_sessions(
    c: &reqwest::Client,
    url: &str,
    n: usize,
    conc: usize,
) -> anyhow::Result<Vec<String>> {
    stream::iter(0..n)
        .map(|_| open_session(c, url))
        .buffer_unordered(conc)
        .collect::<Vec<_>>()
        .await
        .into_iter()
        .collect()
}

fn percentile(sorted: &[u64], p: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    let idx = ((sorted.len() as f64 - 1.0) * p).round() as usize;
    sorted[idx] as f64 / 1000.0
}

// ---------------------------------------------------------------- scenarios

/// One stateful session, many small sequential-ish requests. Reports
/// throughput and latency per batch, so a per-request cost that grows with
/// the number of requests already served shows up as falling throughput.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn single_session_throughput() -> anyhow::Result<()> {
    let total = env_usize("STRESS_S1_TOTAL", 20_000);
    let batch = env_usize("STRESS_S1_BATCH", 2_000);
    let conc = env_usize("STRESS_S1_CONC", 8);
    summary(format!(
        "#### single_session_throughput: one session, {total} `echo` calls, concurrency {conc}, server TCP_NODELAY {}",
        nodelay()
    ));
    summary("");
    summary("| completed_cache_ttl | requests done | req/s in batch | mean ms | p99 ms | max ms | heap Δ MiB |");
    summary("|---|---|---|---|---|---|---|");
    for (label, ttl) in [
        ("60s (default)", None),
        ("0", Some(Duration::ZERO)),
    ] {
        let server = Server::start(session_manager(ttl, None), true).await;
        let c = client();
        let sid = open_session(&c, &server.url).await?;
        let base = live();
        let started = Instant::now();
        let mut done = 0;
        while done < total {
            let t0 = Instant::now();
            let lats: Vec<anyhow::Result<u64>> = stream::iter(0..batch)
                .map(|_| {
                    let (c, url, sid) = (&c, &server.url, &sid);
                    async move {
                        let t = Instant::now();
                        call(c, url, Some(sid), "echo", json!({}), None).await?;
                        Ok(t.elapsed().as_micros() as u64)
                    }
                })
                .buffer_unordered(conc)
                .collect()
                .await;
            let mut lats = lats.into_iter().collect::<anyhow::Result<Vec<_>>>()?;
            lats.sort_unstable();
            done += batch;
            let el = t0.elapsed().as_secs_f64();
            let mean = lats.iter().sum::<u64>() as f64 / lats.len() as f64 / 1000.0;
            summary(format!(
                "| {label} | {done} | {:.0} | {mean:.2} | {:.2} | {:.2} | {:.1} |",
                batch as f64 / el,
                percentile(&lats, 0.99),
                percentile(&lats, 1.0),
                mib(live() - base),
            ));
            if started.elapsed() > Duration::from_secs(300) {
                summary(format!("| {label} | stopped after 300 s | | | | | |"));
                break;
            }
        }
        drop(c);
        server.stop().await;
    }
    Ok(())
}

/// Many sessions returning large tool results. Reports how much heap stays
/// allocated once every response has been fully read by the client.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn completed_cache_memory() -> anyhow::Result<()> {
    let sessions = env_usize("STRESS_S2_SESSIONS", 50);
    let per_session = env_usize("STRESS_S2_PER_SESSION", 40);
    let bytes = env_usize("STRESS_S2_BYTES", 256 * 1024);
    let conc = env_usize("STRESS_S2_CONC", 32);
    let total = sessions * per_session;
    summary(format!(
        "#### completed_cache_memory: {sessions} sessions × {per_session} `blob` calls of {} KiB = {:.0} MiB of tool results, all fully read",
        bytes / 1024,
        mib((total * bytes) as isize)
    ));
    summary("");
    summary("| completed_cache_ttl | when | live sessions | heap Δ MiB | peak heap Δ MiB | RSS MiB | wall s |");
    summary("|---|---|---|---|---|---|---|");
    for (label, ttl) in [
        ("60s (default)", None),
        ("0", Some(Duration::ZERO)),
    ] {
        let server = Server::start(session_manager(ttl, None), true).await;
        let c = client();
        let sids = open_sessions(&c, &server.url, sessions, 16).await?;
        let base = reset_peak();
        let t0 = Instant::now();
        let results: Vec<anyhow::Result<usize>> = stream::iter(0..total)
            .map(|i| {
                let (c, url, sid) = (&c, &server.url, &sids[i % sessions]);
                async move { call(c, url, Some(sid), "blob", json!({"bytes": bytes}), None).await }
            })
            .buffer_unordered(conc)
            .collect()
            .await;
        for r in results {
            r?;
        }
        let wall = t0.elapsed().as_secs_f64();
        tokio::time::sleep(Duration::from_secs(1)).await;
        summary(format!(
            "| {label} | 1 s after last response | {} | {:.1} | {:.1} | {:.0} | {wall:.1} |",
            server.sessions().await,
            mib(live() - base),
            mib(PEAK.load(Relaxed) as isize - base),
            rss_mib(),
        ));
        if ttl.is_none() {
            // All sessions are idle now; their workers wake up for the TTL.
            tokio::time::sleep(Duration::from_secs(61)).await;
            summary(format!(
                "| {label} | 62 s after last response | {} | {:.1} | | {:.0} | |",
                server.sessions().await,
                mib(live() - base),
                rss_mib(),
            ));
        }
        drop(c);
        server.stop().await;
    }
    Ok(())
}

/// Session table, task count and heap after many sessions end in different
/// ways, against the baseline of an idle server.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn session_lifecycle_leak() -> anyhow::Result<()> {
    let n = env_usize("STRESS_S3_SESSIONS", 10_000);
    let n_slow = env_usize("STRESS_S3_SLOW", 1_000);
    let conc = 64;
    let keep_alive = Duration::from_secs(2);
    summary(format!(
        "#### session_lifecycle_leak: keep_alive {keep_alive:?}, completed_cache_ttl 60 s"
    ));
    summary("");
    summary("| mode | phase | live sessions | alive tasks | heap Δ MiB | RSS MiB |");
    summary("|---|---|---|---|---|---|");

    // ---- stateful
    let server = Server::start(session_manager(None, Some(keep_alive)), true).await;
    tokio::time::sleep(Duration::from_millis(200)).await;
    let base = live();
    let row = |mode: &str, phase: String, sessions: usize| {
        summary(format!(
            "| {mode} | {phase} | {sessions} | {} | {:.1} | {:.0} |",
            alive_tasks(),
            mib(live() - base),
            rss_mib()
        ))
    };
    row("stateful", "baseline".into(), server.sessions().await);

    let c = client();
    let r: Vec<anyhow::Result<()>> = stream::iter(0..n)
        .map(|_| {
            let (c, url) = (&c, &server.url);
            async move {
                let sid = open_session(c, url).await?;
                call(c, url, Some(&sid), "echo", json!({}), None).await?;
                delete(c, url, &sid).await
            }
        })
        .buffer_unordered(conc)
        .collect()
        .await;
    r.into_iter().collect::<anyhow::Result<Vec<_>>>()?;
    drop(c);
    tokio::time::sleep(Duration::from_secs(1)).await;
    row("stateful", format!("{n} × init+call+DELETE, +1 s"), server.sessions().await);

    let c = client();
    let r: Vec<anyhow::Result<()>> = stream::iter(0..n)
        .map(|_| {
            let (c, url) = (&c, &server.url);
            async move {
                let sid = open_session(c, url).await?;
                call(c, url, Some(&sid), "echo", json!({}), None).await?;
                Ok(())
            }
        })
        .buffer_unordered(conc)
        .collect()
        .await;
    r.into_iter().collect::<anyhow::Result<Vec<_>>>()?;
    drop(c);
    row("stateful", format!("{n} × init+call, no DELETE, right after"), server.sessions().await);
    tokio::time::sleep(keep_alive + Duration::from_secs(3)).await;
    row("stateful", "… keep_alive + 3 s later".into(), server.sessions().await);

    let c = client();
    let r: Vec<bool> = stream::iter(0..n_slow)
        .map(|_| {
            let (c, url) = (&c, &server.url);
            async move {
                let Ok(sid) = open_session(c, url).await else {
                    return false;
                };
                call(
                    c,
                    url,
                    Some(&sid),
                    "slow",
                    json!({"ms": 15_000}),
                    Some(Duration::from_millis(300)),
                )
                .await
                .is_err()
            }
        })
        .buffer_unordered(conc)
        .collect()
        .await;
    let cut = r.iter().filter(|x| **x).count();
    drop(c);
    row("stateful", format!("{n_slow} × init + 15 s call, client gone after 0.3 s ({cut} cut), right after"), server.sessions().await);
    tokio::time::sleep(keep_alive + Duration::from_secs(3)).await;
    row("stateful", "… keep_alive + 3 s later".into(), server.sessions().await);
    tokio::time::sleep(Duration::from_secs(12)).await;
    row("stateful", "… 15 s handler finished".into(), server.sessions().await);
    server.stop().await;

    // ---- stateless
    let server = Server::start(LocalSessionManager::default(), false).await;
    tokio::time::sleep(Duration::from_millis(200)).await;
    let base = live();
    let row = |phase: String, sessions: usize| {
        summary(format!(
            "| stateless | {phase} | {sessions} | {} | {:.1} | {:.0} |",
            alive_tasks(),
            mib(live() - base),
            rss_mib()
        ))
    };
    row("baseline".into(), server.sessions().await);
    let c = client();
    let r: Vec<anyhow::Result<usize>> = stream::iter(0..n)
        .map(|_| call(&c, &server.url, None, "echo", json!({}), None))
        .buffer_unordered(conc)
        .collect()
        .await;
    r.into_iter().collect::<anyhow::Result<Vec<_>>>()?;
    drop(c);
    tokio::time::sleep(Duration::from_secs(1)).await;
    row(format!("{n} × call, +1 s"), server.sessions().await);
    let c = client();
    let r: Vec<bool> = stream::iter(0..n_slow)
        .map(|_| {
            call(
                &c,
                &server.url,
                None,
                "slow",
                json!({"ms": 15_000}),
                Some(Duration::from_millis(300)),
            )
        })
        .buffer_unordered(conc)
        .map(|r| r.is_err())
        .collect()
        .await;
    let cut = r.iter().filter(|x| **x).count();
    drop(c);
    tokio::time::sleep(Duration::from_secs(2)).await;
    row(format!("{n_slow} × 15 s call, client gone after 0.3 s ({cut} cut), +2 s"), server.sessions().await);
    tokio::time::sleep(Duration::from_secs(14)).await;
    row("… 15 s handler finished".into(), server.sessions().await);
    server.stop().await;
    Ok(())
}

/// Latency of one request while N stateful sessions are open.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn latency_vs_session_count() -> anyhow::Result<()> {
    let steps: Vec<usize> = std::env::var("STRESS_S4_STEPS")
        .unwrap_or_else(|_| "1000 10000 50000".into())
        .split_whitespace()
        .filter_map(|s| s.parse().ok())
        .collect();
    let samples = env_usize("STRESS_S4_SAMPLES", 2_000);
    summary(format!(
        "#### latency_vs_session_count: {samples} sequential `echo` calls spread over the open sessions; 200 sequential new sessions; server TCP_NODELAY {}",
        nodelay()
    ));
    summary("");
    summary("| open sessions | call p50 ms | call p99 ms | call max ms | initialize p50 ms | initialize p99 ms | heap per session KiB | tasks per session | RSS MiB | open time s |");
    summary("|---|---|---|---|---|---|---|---|---|---|");
    let server = Server::start(LocalSessionManager::default(), true).await;
    tokio::time::sleep(Duration::from_millis(200)).await;
    let base = live();
    let base_tasks = alive_tasks();
    let c = client();
    let mut sids: Vec<String> = Vec::new();
    for step in steps {
        let t0 = Instant::now();
        let more = step.saturating_sub(sids.len());
        sids.extend(open_sessions(&c, &server.url, more, 128).await?);
        let open_time = t0.elapsed().as_secs_f64();
        let mut lats = Vec::with_capacity(samples);
        for i in 0..samples {
            let sid = &sids[(i * 7919) % sids.len()];
            let t = Instant::now();
            call(&c, &server.url, Some(sid), "echo", json!({}), None).await?;
            lats.push(t.elapsed().as_micros() as u64);
        }
        lats.sort_unstable();
        let mut inits = Vec::with_capacity(200);
        for _ in 0..200 {
            let t = Instant::now();
            sids.push(open_session(&c, &server.url).await?);
            inits.push(t.elapsed().as_micros() as u64);
        }
        inits.sort_unstable();
        let n = server.sessions().await;
        summary(format!(
            "| {n} | {:.3} | {:.3} | {:.3} | {:.3} | {:.3} | {:.1} | {:.2} | {:.0} | {open_time:.1} |",
            percentile(&lats, 0.5),
            percentile(&lats, 0.99),
            percentile(&lats, 1.0),
            percentile(&inits, 0.5),
            percentile(&inits, 0.99),
            (live() - base) as f64 / 1024.0 / n as f64,
            (alive_tasks() - base_tasks) as f64 / n as f64,
            rss_mib(),
        ));
    }
    drop(c);
    server.stop().await;
    Ok(())
}

/// A 30 MiB request body and a 32 MiB tool result, while another session
/// keeps making small calls.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn big_messages() -> anyhow::Result<()> {
    let big = env_usize("STRESS_S6_BYTES", 32 * 1024 * 1024);
    summary("#### big_messages");
    summary("");
    summary("| mode | case | status / size | wall s | peak heap Δ MiB | heap Δ 1 s after MiB | other session max ms |");
    summary("|---|---|---|---|---|---|---|");
    for stateful in [true, false] {
        let mode = if stateful { "stateful" } else { "stateless" };
        let server = Server::start(LocalSessionManager::default(), stateful).await;
        let c = client();
        let sid = if stateful {
            Some(open_session(&c, &server.url).await?)
        } else {
            None
        };
        let other = if stateful {
            Some(open_session(&c, &server.url).await?)
        } else {
            None
        };

        // Oversized request body.
        let base = reset_peak();
        let t0 = Instant::now();
        let body = format!(
            r#"{{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{{"name":"echo","arguments":{{"pad":"{}"}}}}}}"#,
            "y".repeat(30 * 1024 * 1024)
        );
        let resp = post(&c, &server.url, sid.as_deref(), body, None).await?;
        let status = resp.status();
        let _ = resp.text().await;
        let wall = t0.elapsed().as_secs_f64();
        tokio::time::sleep(Duration::from_secs(1)).await;
        summary(format!(
            "| {mode} | 30 MiB POST body | {status} | {wall:.2} | {:.1} | {:.1} | |",
            mib(PEAK.load(Relaxed) as isize - base),
            mib(live() - base),
        ));

        // Large tool result while another client keeps calling.
        let base = reset_peak();
        let stop = CancellationToken::new();
        let max_other = Arc::new(AtomicU64::new(0));
        let pinger = tokio::spawn({
            let (c, url, other, stop, max_other) = (
                c.clone(),
                server.url.clone(),
                other.clone(),
                stop.clone(),
                max_other.clone(),
            );
            async move {
                while !stop.is_cancelled() {
                    let t = Instant::now();
                    let _ = call(&c, &url, other.as_deref(), "echo", json!({}), None).await;
                    max_other.fetch_max(t.elapsed().as_micros() as u64, Relaxed);
                    tokio::time::sleep(Duration::from_millis(10)).await;
                }
            }
        });
        let t0 = Instant::now();
        let len = call(&c, &server.url, sid.as_deref(), "blob", json!({"bytes": big}), None).await?;
        let wall = t0.elapsed().as_secs_f64();
        stop.cancel();
        let _ = pinger.await;
        tokio::time::sleep(Duration::from_secs(1)).await;
        summary(format!(
            "| {mode} | {} MiB tool result | {:.1} MiB SSE body | {wall:.2} | {:.1} | {:.1} | {:.1} |",
            big / 1024 / 1024,
            mib(len as isize),
            mib(PEAK.load(Relaxed) as isize - base),
            mib(live() - base),
            max_other.load(Relaxed) as f64 / 1000.0,
        ));
        drop(c);
        server.stop().await;
    }
    Ok(())
}

/// One stateful session with `completed_cache_ttl` 0, so nothing should stay
/// once requests end. Clients give up after 0.2–2 ms, some while the request
/// is still being set up in the session worker.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn cancelled_requests_residue() -> anyhow::Result<()> {
    let n = env_usize("STRESS_S7_REQUESTS", 10_000);
    let conc = env_usize("STRESS_S7_CONC", 64);
    summary(format!(
        "#### cancelled_requests_residue: one session, completed_cache_ttl 0, concurrency {conc}"
    ));
    summary("");
    summary("| phase | live sessions | alive tasks | heap Δ MiB | RSS MiB |");
    summary("|---|---|---|---|---|");
    let server = Server::start(session_manager(Some(Duration::ZERO), None), true).await;
    let c = client();
    let sid = open_session(&c, &server.url).await?;
    tokio::time::sleep(Duration::from_millis(200)).await;
    let base = live();
    let row = |phase: String, sessions: usize| {
        summary(format!(
            "| {phase} | {sessions} | {} | {:.2} | {:.0} |",
            alive_tasks(),
            mib(live() - base),
            rss_mib()
        ))
    };
    row("baseline".into(), server.sessions().await);
    for round in 1..=2 {
        let r: Vec<anyhow::Result<usize>> = stream::iter(0..n)
            .map(|_| call(&c, &server.url, Some(&sid), "echo", json!({}), None))
            .buffer_unordered(conc)
            .collect()
            .await;
        r.into_iter().collect::<anyhow::Result<Vec<_>>>()?;
        tokio::time::sleep(Duration::from_secs(1)).await;
        row(format!("round {round}: {n} normal calls, +1 s"), server.sessions().await);
        let cut = stream::iter(0..n)
            .map(|i| {
                call(
                    &c,
                    &server.url,
                    Some(&sid),
                    "echo",
                    json!({}),
                    Some(Duration::from_micros(200 + (i % 19) as u64 * 100)),
                )
            })
            .buffer_unordered(conc)
            .filter(|r| futures::future::ready(r.is_err()))
            .count()
            .await;
        tokio::time::sleep(Duration::from_secs(2)).await;
        row(
            format!("round {round}: {n} calls with 0.2–2 ms client timeout ({cut} cut), +2 s"),
            server.sessions().await,
        );
    }
    delete(&c, &server.url, &sid).await?;
    drop(c);
    tokio::time::sleep(Duration::from_secs(1)).await;
    row("after DELETE".into(), server.sessions().await);
    server.stop().await;
    Ok(())
}
