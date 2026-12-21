//! Hang probe for the rmcp streamable HTTP client (oss-lab, not for upstream).
//!
//! `rmcp-httpclient-probe.yml` copies this file to
//! `crates/rmcp/tests/zz_httpclient_probe.rs` and runs it. Each test starts a
//! misbehaving axum server on its own thread and runtime, connects the default
//! reqwest client to it, sends pings with an outer timeout, and writes one
//! markdown table row to `$PROBE_ROWS`. Nothing here asserts: a ping that is
//! still pending when the outer timeout fires is reported as a hang.
//!
//! Server-side `open` counts response bodies the server is still streaming;
//! a body is dropped when the client closes its connection.
#![cfg(all(
    feature = "client",
    feature = "transport-streamable-http-client-reqwest",
    not(feature = "local")
))]

use std::{
    future::IntoFuture,
    io::{self, Write},
    sync::{
        Arc, Mutex,
        atomic::{AtomicI64, AtomicUsize, Ordering::SeqCst},
    },
    time::{Duration, Instant},
};

use axum::{
    Router,
    body::{Body, Bytes},
    extract::State,
    http::{HeaderMap, HeaderValue, Method, StatusCode, header::CONTENT_TYPE},
    response::Response,
    routing::any,
};
use futures::{Stream, StreamExt, stream};
use rmcp::{
    model::{ClientConfig, ClientRequest, PingRequest},
    service::{ClientLifecycleMode, serve_client_with_lifecycle},
    transport::{
        StreamableHttpClientTransport, streamable_http_client::StreamableHttpClientTransportConfig,
    },
};
use serde_json::{Value, json};

const SETUP_TIMEOUT: Duration = Duration::from_secs(10);
const CLOSE_TIMEOUT: Duration = Duration::from_secs(10);
const SETTLE: Duration = Duration::from_millis(500);

#[derive(Clone, Copy, Debug)]
enum PingMode {
    /// 200 application/json with the response.
    Json,
    /// SSE: the response, then a clean end of stream.
    SseResponse,
    /// SSE: the response, then the server keeps the stream open forever.
    SseResponseThenHold,
    /// SSE: a notification without an event id, then a clean end.
    SseNoteThenEnd,
    /// SSE: a notification without an event id, then the connection is cut.
    SseNoteThenAbort,
    /// SSE: a priming event with an id, then a clean end (client must resume).
    PrimingThenEnd,
    /// SSE: a priming event with an id, then the connection is cut.
    PrimingThenAbort,
    /// SSE: the full `data:` line of the response without the blank line, then EOF.
    HalfEventThenEnd,
    /// SSE: half of the response event, then the connection is cut.
    HalfJsonThenAbort,
    /// SSE: only `: keep-alive` comments, every 300 ms, forever.
    KeepAliveOnly,
    /// SSE: the response event, one byte every 20 ms.
    SlowBytes,
    /// application/json with Content-Length of the full body; half is sent, then cut.
    JsonTruncated,
    /// SSE headers, then the body fails before its first byte.
    AbortAtStart,
    /// SSE: a response for another id, then a clean end.
    WrongIdThenEnd,
    /// 202 Accepted for a request.
    Accepted202,
    /// SSE headers, then silence forever.
    HeadersThenSilence,
    /// 404 while the request carries the first session id; JSON afterwards.
    NotFoundUntilReinit,
    /// Rotates Json, SseResponse, SseNoteThenAbort, SseNoteThenEnd, AbortAtStart.
    Mixed,
}

#[derive(Clone, Copy, Debug)]
enum GetMode {
    NotAllowed,
    ServerError,
    /// 200 SSE whose body fails at once.
    Abort,
    /// 200 SSE with no events and a clean end.
    EmptyEnd,
    /// 200 SSE that stays open and silent.
    Hold,
    /// 200 SSE with the response to the last ping, then a clean end.
    DeliverPending,
}

#[derive(Clone, Copy, Debug)]
enum Close {
    Cancel,
    Drop,
}

#[derive(Clone, Copy, Debug)]
struct Scenario {
    name: &'static str,
    ping: PingMode,
    listener_get: GetMode,
    resume_get: GetMode,
    session: bool,
    reinit: bool,
    calls: usize,
    call_timeout: Duration,
    close: Close,
}

impl Default for Scenario {
    fn default() -> Self {
        Self {
            name: "",
            ping: PingMode::Json,
            listener_get: GetMode::NotAllowed,
            resume_get: GetMode::NotAllowed,
            session: true,
            reinit: true,
            calls: 1,
            call_timeout: Duration::from_secs(10),
            close: Close::Cancel,
        }
    }
}

struct Mock {
    scenario: Scenario,
    initializes: AtomicUsize,
    pings: AtomicUsize,
    listener_gets: AtomicUsize,
    resume_gets: AtomicUsize,
    deletes: AtomicUsize,
    open_bodies: Arc<AtomicI64>,
    last_ping_id: Mutex<Option<Value>>,
}

struct OpenBody(Arc<AtomicI64>);

impl Drop for OpenBody {
    fn drop(&mut self) {
        self.0.fetch_sub(1, SeqCst);
    }
}

type Chunk = io::Result<Bytes>;

fn tracked(mock: &Mock, body: impl Stream<Item = Chunk> + Send + 'static) -> Body {
    mock.open_bodies.fetch_add(1, SeqCst);
    let guard = OpenBody(mock.open_bodies.clone());
    Body::from_stream(Box::pin(body.map(move |chunk| {
        let _keep = &guard;
        chunk
    })))
}

fn chunks(parts: Vec<String>) -> impl Stream<Item = Chunk> + Send + 'static {
    stream::iter(parts.into_iter().map(|part| Ok(Bytes::from(part))))
}

fn cut() -> impl Stream<Item = Chunk> + Send + 'static {
    stream::once(async { Err(io::Error::other("probe: cut the connection")) })
}

fn hold() -> impl Stream<Item = Chunk> + Send + 'static {
    stream::pending()
}

fn keep_alive() -> impl Stream<Item = Chunk> + Send + 'static {
    stream::unfold((), |()| async {
        tokio::time::sleep(Duration::from_millis(300)).await;
        Some((Ok(Bytes::from_static(b": keep-alive\n\n")), ()))
    })
}

fn slow(text: String) -> impl Stream<Item = Chunk> + Send + 'static {
    stream::iter(text.into_bytes()).then(|byte| async move {
        tokio::time::sleep(Duration::from_millis(20)).await;
        Ok(Bytes::from(vec![byte]))
    })
}

fn status(code: StatusCode) -> Response {
    let mut response = Response::new(Body::empty());
    *response.status_mut() = code;
    response
}

fn with_type(mut response: Response, content_type: &'static str) -> Response {
    response
        .headers_mut()
        .insert(CONTENT_TYPE, HeaderValue::from_static(content_type));
    response
}

fn sse(mock: &Mock, body: impl Stream<Item = Chunk> + Send + 'static) -> Response {
    with_type(Response::new(tracked(mock, body)), "text/event-stream")
}

fn response_json(id: &Value) -> Value {
    json!({ "jsonrpc": "2.0", "id": id, "result": {} })
}

fn response_event(id: &Value) -> String {
    format!("data: {}\n\n", response_json(id))
}

fn note_event() -> String {
    format!(
        "data: {}\n\n",
        json!({
            "jsonrpc": "2.0",
            "method": "notifications/message",
            "params": { "level": "info", "data": "probe" }
        })
    )
}

const PRIMING: &str = "id: p1\n\n";

fn ping_response(mock: &Mock, mode: PingMode, id: Value, n: usize, session: Option<&str>) -> Response {
    match mode {
        PingMode::Json => with_type(
            Response::new(Body::from(response_json(&id).to_string())),
            "application/json",
        ),
        PingMode::SseResponse => sse(mock, chunks(vec![response_event(&id)])),
        PingMode::SseResponseThenHold => sse(mock, chunks(vec![response_event(&id)]).chain(hold())),
        PingMode::SseNoteThenEnd => sse(mock, chunks(vec![note_event()])),
        PingMode::SseNoteThenAbort => sse(mock, chunks(vec![note_event()]).chain(cut())),
        PingMode::PrimingThenEnd => sse(mock, chunks(vec![PRIMING.to_owned()])),
        PingMode::PrimingThenAbort => sse(mock, chunks(vec![PRIMING.to_owned()]).chain(cut())),
        PingMode::HalfEventThenEnd => sse(
            mock,
            chunks(vec![format!("data: {}\n", response_json(&id))]),
        ),
        PingMode::HalfJsonThenAbort => {
            let full = response_event(&id);
            sse(mock, chunks(vec![full[..full.len() / 2].to_owned()]).chain(cut()))
        }
        PingMode::KeepAliveOnly => sse(mock, keep_alive()),
        PingMode::SlowBytes => sse(mock, slow(response_event(&id))),
        PingMode::JsonTruncated => {
            let full = response_json(&id).to_string();
            let mut response = with_type(
                Response::new(tracked(
                    mock,
                    chunks(vec![full[..full.len() / 2].to_owned()]).chain(cut()),
                )),
                "application/json",
            );
            response.headers_mut().insert(
                "content-length",
                HeaderValue::from_str(&full.len().to_string()).expect("length header"),
            );
            response
        }
        PingMode::AbortAtStart => sse(mock, cut()),
        PingMode::WrongIdThenEnd => sse(mock, chunks(vec![response_event(&json!(987_654))])),
        PingMode::Accepted202 => status(StatusCode::ACCEPTED),
        PingMode::HeadersThenSilence => sse(mock, hold()),
        PingMode::NotFoundUntilReinit => {
            if session == Some("s-1") {
                status(StatusCode::NOT_FOUND)
            } else {
                ping_response(mock, PingMode::Json, id, n, session)
            }
        }
        PingMode::Mixed => {
            let mode = match n % 5 {
                0 => PingMode::Json,
                1 => PingMode::SseResponse,
                2 => PingMode::SseNoteThenAbort,
                3 => PingMode::SseNoteThenEnd,
                _ => PingMode::AbortAtStart,
            };
            ping_response(mock, mode, id, n, session)
        }
    }
}

fn get_response(mock: &Mock, mode: GetMode) -> Response {
    match mode {
        GetMode::NotAllowed => status(StatusCode::METHOD_NOT_ALLOWED),
        GetMode::ServerError => status(StatusCode::INTERNAL_SERVER_ERROR),
        GetMode::Abort => sse(mock, cut()),
        GetMode::EmptyEnd => sse(mock, stream::empty()),
        GetMode::Hold => sse(mock, hold()),
        GetMode::DeliverPending => {
            let id = mock
                .last_ping_id
                .lock()
                .expect("last ping id")
                .clone()
                .unwrap_or(Value::Null);
            sse(mock, chunks(vec![response_event(&id)]))
        }
    }
}

async fn handler(
    State(mock): State<Arc<Mock>>,
    method: Method,
    headers: HeaderMap,
    body: Bytes,
) -> Response {
    let session = headers
        .get("mcp-session-id")
        .and_then(|value| value.to_str().ok());
    if method == Method::GET {
        let mode = if headers.contains_key("last-event-id") {
            mock.resume_gets.fetch_add(1, SeqCst);
            mock.scenario.resume_get
        } else {
            mock.listener_gets.fetch_add(1, SeqCst);
            mock.scenario.listener_get
        };
        return get_response(&mock, mode);
    }
    if method == Method::DELETE {
        mock.deletes.fetch_add(1, SeqCst);
        return status(StatusCode::OK);
    }
    if method != Method::POST {
        return status(StatusCode::METHOD_NOT_ALLOWED);
    }
    let Ok(value) = serde_json::from_slice::<Value>(&body) else {
        return status(StatusCode::BAD_REQUEST);
    };
    match value["method"].as_str() {
        Some("initialize") => {
            let n = mock.initializes.fetch_add(1, SeqCst) + 1;
            let body = json!({
                "jsonrpc": "2.0",
                "id": value["id"].clone(),
                "result": {
                    "protocolVersion": "2025-11-25",
                    "capabilities": {},
                    "serverInfo": { "name": "probe", "version": "1" }
                }
            });
            let mut response = with_type(
                Response::new(Body::from(body.to_string())),
                "application/json",
            );
            if mock.scenario.session {
                response.headers_mut().insert(
                    "mcp-session-id",
                    HeaderValue::from_str(&format!("s-{n}")).expect("session header"),
                );
            }
            response
        }
        Some("ping") => {
            let n = mock.pings.fetch_add(1, SeqCst);
            let id = value["id"].clone();
            *mock.last_ping_id.lock().expect("last ping id") = Some(id.clone());
            ping_response(&mock, mock.scenario.ping, id, n, session)
        }
        _ if value.get("id").is_none() => status(StatusCode::ACCEPTED),
        _ => status(StatusCode::INTERNAL_SERVER_ERROR),
    }
}

struct MockServer {
    mock: Arc<Mock>,
    url: String,
    stop: Option<tokio::sync::oneshot::Sender<()>>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl MockServer {
    fn start(scenario: Scenario) -> Self {
        let mock = Arc::new(Mock {
            scenario,
            initializes: AtomicUsize::new(0),
            pings: AtomicUsize::new(0),
            listener_gets: AtomicUsize::new(0),
            resume_gets: AtomicUsize::new(0),
            deletes: AtomicUsize::new(0),
            open_bodies: Arc::new(AtomicI64::new(0)),
            last_ping_id: Mutex::new(None),
        });
        let (addr_tx, addr_rx) = std::sync::mpsc::channel();
        let (stop_tx, stop_rx) = tokio::sync::oneshot::channel::<()>();
        let state = mock.clone();
        let thread = std::thread::spawn(move || {
            let runtime = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build()
                .expect("server runtime");
            runtime.block_on(async move {
                let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
                    .await
                    .expect("bind");
                addr_tx
                    .send(listener.local_addr().expect("local addr"))
                    .expect("send addr");
                let app = Router::new().route("/mcp", any(handler)).with_state(state);
                tokio::select! {
                    _ = axum::serve(listener, app).into_future() => {}
                    _ = stop_rx => {}
                }
            });
            runtime.shutdown_background();
        });
        let addr = addr_rx.recv().expect("server address");
        Self {
            mock,
            url: format!("http://{addr}/mcp"),
            stop: Some(stop_tx),
            thread: Some(thread),
        }
    }
}

impl Drop for MockServer {
    fn drop(&mut self) {
        if let Some(stop) = self.stop.take() {
            let _ = stop.send(());
        }
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

fn alive_tasks() -> usize {
    tokio::runtime::Handle::current()
        .metrics()
        .num_alive_tasks()
}

fn short(text: &str) -> String {
    let text = text.replace(['|', '\n'], "/");
    match text.char_indices().nth(90) {
        Some((index, _)) => format!("{}…", &text[..index]),
        None => text,
    }
}

fn emit(line: &str) {
    println!("PROBE {line}");
    if let Ok(path) = std::env::var("PROBE_ROWS")
        && let Ok(mut file) = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)
    {
        let _ = file.write_all(format!("{line}\n").as_bytes());
    }
}

async fn run(scenario: Scenario) {
    let server = MockServer::start(scenario);
    let tasks_before = alive_tasks();
    let mut config = StreamableHttpClientTransportConfig::with_uri(server.url.clone());
    config.reinit_on_expired_session = scenario.reinit;
    let transport = StreamableHttpClientTransport::from_config(config);
    let client = match tokio::time::timeout(
        SETUP_TIMEOUT,
        serve_client_with_lifecycle(
            ClientConfig::default(),
            transport,
            ClientLifecycleMode::Initialize,
        ),
    )
    .await
    {
        Ok(Ok(client)) => client,
        Ok(Err(error)) => {
            emit(&format!(
                "| {} | setup failed: {} |",
                scenario.name,
                short(&error.to_string())
            ));
            return;
        }
        Err(_) => {
            emit(&format!("| {} | setup hung |", scenario.name));
            return;
        }
    };
    let tasks_ready = alive_tasks();

    let peer = client.peer().clone();
    let started = Instant::now();
    let results = futures::future::join_all((0..scenario.calls).map(|_| {
        let peer = peer.clone();
        async move {
            let call_started = Instant::now();
            let result = tokio::time::timeout(
                scenario.call_timeout,
                peer.send_request(ClientRequest::PingRequest(PingRequest::default())),
            )
            .await;
            (call_started.elapsed(), result)
        }
    }))
    .await;
    let all_calls = started.elapsed();
    let (mut ok, mut err, mut hung) = (0, 0, 0);
    let mut slowest = Duration::ZERO;
    let mut first_error = String::new();
    for (elapsed, result) in &results {
        match result {
            Ok(Ok(_)) => {
                ok += 1;
                slowest = slowest.max(*elapsed);
            }
            Ok(Err(error)) => {
                err += 1;
                slowest = slowest.max(*elapsed);
                if first_error.is_empty() {
                    first_error = short(&error.to_string());
                }
            }
            Err(_) => hung += 1,
        }
    }
    drop(results);
    tokio::time::sleep(SETTLE).await;
    let tasks_after_calls = alive_tasks();
    let open_after_calls = server.mock.open_bodies.load(SeqCst);

    drop(peer);
    let close_started = Instant::now();
    let close = match scenario.close {
        Close::Cancel => match tokio::time::timeout(CLOSE_TIMEOUT, client.cancel()).await {
            Ok(_) => format!("cancel {} ms", close_started.elapsed().as_millis()),
            Err(_) => "cancel HUNG".to_owned(),
        },
        Close::Drop => {
            drop(client);
            "drop".to_owned()
        }
    };
    tokio::time::sleep(SETTLE).await;
    let tasks_closed = alive_tasks();
    let open_closed = server.mock.open_bodies.load(SeqCst);
    let mock = &server.mock;
    emit(&format!(
        "| {} | {} | {} | {} | **{}** | {} | {} | {} | {} | {} | {}→{}→{}→{} | {} | {}→{} | {} | {} |",
        scenario.name,
        scenario.calls,
        ok,
        err,
        hung,
        slowest.as_millis(),
        all_calls.as_millis(),
        mock.pings.load(SeqCst),
        mock.resume_gets.load(SeqCst),
        mock.listener_gets.load(SeqCst),
        tasks_before,
        tasks_ready,
        tasks_after_calls,
        tasks_closed,
        close,
        open_after_calls,
        open_closed,
        mock.initializes.load(SeqCst),
        first_error,
    ));
    drop(server);
}

macro_rules! probe {
    ($name:ident $(, $field:ident : $value:expr)* $(,)?) => {
        #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
        async fn $name() {
            run(Scenario {
                name: stringify!($name),
                $($field: $value,)*
                ..Scenario::default()
            })
            .await;
        }
    };
}

// Baselines.
probe!(a01_json_ok);
probe!(a02_sse_response, ping: PingMode::SseResponse);
probe!(a03_sse_response_then_hold, ping: PingMode::SseResponseThenHold);
probe!(a04_slow_bytes, ping: PingMode::SlowBytes);

// Response stream ends or is cut before the response, no event id.
probe!(b01_sse_note_then_end, ping: PingMode::SseNoteThenEnd);
probe!(b02_sse_note_then_abort, ping: PingMode::SseNoteThenAbort);
probe!(b03_half_event_then_end, ping: PingMode::HalfEventThenEnd);
probe!(b04_half_json_then_abort, ping: PingMode::HalfJsonThenAbort);
probe!(b05_abort_at_start, ping: PingMode::AbortAtStart);
probe!(b06_json_truncated, ping: PingMode::JsonTruncated);
probe!(b07_wrong_id_then_end, ping: PingMode::WrongIdThenEnd);

// Response stream with an event id, then resume via GET.
probe!(c01_priming_end_resume_405, ping: PingMode::PrimingThenEnd);
probe!(c02_priming_end_resume_delivers, ping: PingMode::PrimingThenEnd, resume_get: GetMode::DeliverPending);
probe!(c03_priming_abort_resume_500, ping: PingMode::PrimingThenAbort, resume_get: GetMode::ServerError);
probe!(c04_priming_abort_resume_cut, ping: PingMode::PrimingThenAbort, resume_get: GetMode::Abort);
probe!(c05_priming_end_resume_empty, ping: PingMode::PrimingThenEnd, resume_get: GetMode::EmptyEnd);
probe!(c06_priming_end_resume_hold, ping: PingMode::PrimingThenEnd, resume_get: GetMode::Hold, call_timeout: Duration::from_secs(5));
probe!(c07_priming_end_resume_500_stateless, ping: PingMode::PrimingThenEnd, resume_get: GetMode::ServerError, session: false);

// Server never finishes.
probe!(d01_keep_alive_only, ping: PingMode::KeepAliveOnly, call_timeout: Duration::from_secs(5));
probe!(d02_headers_then_silence, ping: PingMode::HeadersThenSilence, call_timeout: Duration::from_secs(3));
probe!(d03_headers_then_silence_drop, ping: PingMode::HeadersThenSilence, call_timeout: Duration::from_secs(3), close: Close::Drop);

// 202 Accepted for a request.
probe!(e01_accepted_get_405, ping: PingMode::Accepted202);
probe!(e02_accepted_stateless, ping: PingMode::Accepted202, session: false);
probe!(e03_accepted_get_hold, ping: PingMode::Accepted202, listener_get: GetMode::Hold, call_timeout: Duration::from_secs(5));
probe!(e04_accepted_get_ends, ping: PingMode::Accepted202, listener_get: GetMode::EmptyEnd);

// Session expiry.
probe!(f01_post_404_reinit, ping: PingMode::NotFoundUntilReinit);
probe!(f02_post_404_no_reinit, ping: PingMode::NotFoundUntilReinit, reinit: false);

// Client teardown with open streams.
probe!(g01_listener_hold_cancel, listener_get: GetMode::Hold);
probe!(g02_listener_hold_drop, listener_get: GetMode::Hold, close: Close::Drop);

// Many concurrent calls.
probe!(h01_storm_mixed_1000, ping: PingMode::Mixed, calls: 1000);
probe!(h02_storm_mixed_1000_drop, ping: PingMode::Mixed, calls: 1000, close: Close::Drop);
probe!(h03_storm_mixed_1000_listener_hold, ping: PingMode::Mixed, calls: 1000, listener_get: GetMode::Hold);
probe!(h04_storm_silence_300, ping: PingMode::HeadersThenSilence, calls: 300, call_timeout: Duration::from_secs(3));
probe!(h05_storm_priming_cut_resume_cut_200, ping: PingMode::PrimingThenAbort, resume_get: GetMode::Abort, calls: 200, call_timeout: Duration::from_secs(5));
