mod admin_file;
mod app_release;
mod atomic_file;
mod auth;
mod backend;
mod config;
mod config_store;
mod dashboard;
mod dav;
mod export;
mod files;
mod http;
mod metrics;
mod proxy;
mod session;
mod static_files;
#[cfg(test)]
mod testdir;
mod transfer;

use admin_file::AdminFile;
use config::Config;
use http::{Body, BodyError, Out, Request};
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::io::Write;
use std::net::{IpAddr, TcpListener};
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

// POST /api/session and PUT /api/password bodies are small, fixed-shape JSON
// objects and share this tight cap. PUT /api/config carries the user's actual
// config (WebDAV credentials, tokens, etc.), which can be larger, so it uses
// `config_store::MAX_CONFIG_BYTES` instead -- see `body_cap` below.
const MAX_API_BODY: u64 = 8 << 10; // 8 KiB

/// Shared state. Three of these fields are locks, and they have a mandatory
/// acquisition order:
///
/// ```text
///     admin  →  config_write  →  sessions
/// ```
///
/// Every path that takes more than one MUST take them left to right, and any
/// new path must too -- an endpoint that reads the config and the admin
/// record together (e.g. an export/backup route) is the easy way to write the
/// reverse order by accident and deadlock against a concurrent password
/// change. Today's callers:
///
/// - `handle_change_password`: `admin` → `config_write` → `sessions`
///   (`revoke_all`), all three held together across re-encryption and commit.
/// - `handle_put_config`: `config_write` → `sessions` (`get_key`).
/// - `handle_login`: `admin` → `sessions` (`create`).
///
/// Note also that all of these are `.lock().unwrap()`, i.e. a panic while a
/// lock is held would poison it and make every later `unwrap` panic too. That
/// is deliberately not handled, and it is sound only because the release
/// profile sets `panic = "abort"` (see Cargo.toml): the first panic takes the
/// whole process down and Docker's `restart: unless-stopped` brings up a
/// fresh one, so a poisoned lock is unreachable in production. Do not
/// "improve" this into poison recovery -- continuing to serve requests after
/// a panic mid-way through a password change is strictly worse than dying.
struct AppState {
    cfg: Config,
    limiter: Mutex<Limiter>,
    dav: ureq::Agent,
    /// The backend next door, for the whole-server export and import.
    backend: Option<backend::Backend>,
    site: static_files::Site,
    sessions: session::Sessions,
    admin: Mutex<AdminFile>,
    /// Serializes writers of `config.json`: `PUT /api/config`'s `save` and
    /// password-change's `reencrypt` both go through `config_store`, which
    /// writes via a shared, fixed `config.json.tmp` path with no locking of
    /// its own (see config_store.rs). Without this, two concurrent writers
    /// (e.g. two overlapping `PUT /api/config` calls, or one racing a
    /// password change) could interleave writes to that shared tmp path and
    /// have one of them silently lose its update.
    ///
    /// It guards more than the tmp path, though: it is also what makes a
    /// password change atomic with respect to config writes. A writer must
    /// hold this lock across BOTH the key lookup and the write, and a
    /// password change must hold it from `reencrypt` through `revoke_all`.
    /// See the comments in `handle_put_config` and
    /// `handle_change_password` -- getting that scope wrong lets a writer
    /// holding a pre-change key overwrite freshly re-encrypted ciphertext.
    ///
    /// Readers (`GET /api/config`) don't need to take this lock:
    /// `config_store::save`'s write-tmp-then-rename is atomic, so a
    /// concurrent read always observes a complete file, old or new, never a
    /// torn one.
    config_write: Mutex<()>,
    /// Request counters. Holds a mutex of its own, but a *leaf* one: nothing
    /// in `metrics` acquires another lock, so it is outside the order above
    /// and can be taken anywhere.
    ///
    /// The other half of "leaf" has to be maintained here, not there: never
    /// take this lock while holding one of the three above. Both credential
    /// checks (`handle_login`, `handle_change_password`) therefore `drop(admin)`
    /// before counting their 401. Nothing deadlocks if you forget -- metrics
    /// takes nothing else -- but the moment one call site nests it, "metrics is
    /// a leaf" stops being checkable by reading this list and becomes something
    /// the next person has to audit every call site to believe.
    metrics: metrics::Metrics,
    /// When this process started, for the uptime the console shows. An
    /// `Instant` rather than a wall-clock time because it is monotonic: a
    /// clock correction (NTP step on a NAS that just got its network back)
    /// must not make uptime jump or go negative.
    // The console's metrics endpoint reads this back as `uptime_secs`.
    started: Instant,
}

/// A 500 whose *detail* stays on the server.
///
/// The internal error strings these handlers deal with are built for an
/// operator reading `docker logs`, and several of them embed absolute
/// filesystem paths (`write /data/admin.json.tmp: ...`) or library internals.
/// None of that helps the client and all of it hands an attacker free
/// reconnaissance about the container's layout, so the response body carries a
/// fixed, generic message and `detail` goes to the log only.
///
/// Errors that are safe AND useful to the caller -- currently just
/// `config_store::DECRYPT_ERR`, which is fixed text with no path in it and
/// tells the operator how to recover -- are returned directly with
/// `Out::json(500, ...)` instead of through here.
fn server_error(context: &str, detail: &str) -> Out {
    eprintln!("ERROR: {context}: {detail}");
    Out::json(500, json!({"error": "internal error"}))
}

fn main() {
    // Every connection is its own thread, and glibc gives each new thread its
    // own heap which then keeps what was freed: one login (Argon2, 19 MB) per
    // heap adds up. Two heaps are plenty here, and anything big goes straight
    // back to the system.
    #[cfg(target_env = "gnu")]
    unsafe {
        libc::mallopt(libc::M_ARENA_MAX, 2);
        libc::mallopt(libc::M_MMAP_THRESHOLD, 1 << 20);
    }

    let cfg = match Config::load() {
        Ok(c) => c,
        Err(e) => {
            eprintln!("config error: {e}");
            std::process::exit(1);
        }
    };
    println!("explore_journal web-front — {}", cfg.redacted());

    let listen = cfg.listen.clone();
    let limits = http::Limits::for_conns(cfg.max_conns);

    let data_dir = std::path::PathBuf::from(&cfg.data_dir);
    if let Err(e) = std::fs::create_dir_all(&data_dir) {
        eprintln!("failed to create data dir {}: {e}", data_dir.display());
        std::process::exit(1);
    }
    let admin = match admin_file::load_or_init(&data_dir) {
        Ok(a) => a,
        Err(e) => {
            eprintln!("admin file error: {e}");
            std::process::exit(1);
        }
    };
    let sessions = session::Sessions::new(cfg.token_ttl_secs);

    let sample_interval = Duration::from_secs(cfg.metrics_interval_secs);
    let state = Arc::new(AppState {
        site: static_files::Site::new(Path::new(&cfg.web_root)),
        sessions,
        admin: Mutex::new(admin),
        cfg,
        limiter: Mutex::new(Limiter::new()),
        dav: proxy::agent(),
        backend: backend::Backend::from_env(),
        config_write: Mutex::new(()),
        metrics: metrics::Metrics::load_or_new(data_dir.clone()),
        started: Instant::now(),
    });

    spawn_metrics_sampler(state.clone(), sample_interval);

    let listener = match TcpListener::bind(&listen) {
        Ok(l) => l,
        Err(e) => {
            eprintln!("listen on {listen}: {e}");
            std::process::exit(1);
        }
    };
    println!("listening on {listen}");
    http::run(listener, limits, state)
}

/// Start the metrics sampler: one detached thread that appends a point to the
/// ring every `interval`, and rewrites `metrics.json` every
/// `PERSIST_EVERY_SAMPLES` of those.
///
/// The two cadences are separate on purpose. The ring is what the console
/// graphs, so it must gain a point per interval; the file only has to be recent
/// enough that a restart doesn't lose history worth caring about. Writing on
/// every sample meant rewriting the whole ~160 KB document (plus two fsyncs)
/// once a minute forever -- see `PERSIST_EVERY_SAMPLES` for the arithmetic and
/// what is being traded.
///
/// Detached on purpose -- it is never joined, so it cannot hold up process
/// exit. Docker sends SIGTERM and the process dies with whatever the last
/// written file said; a partial window of counters is not worth a shutdown
/// handshake.
///
/// It also must not be able to take the service down with it. `persist`
/// returns its error instead of unwrapping (a full or read-only volume logs a
/// warning and the loop keeps sampling in memory), and the body does nothing
/// else that can fail: no indexing, no parsing, no `unwrap` on anything but
/// the metrics mutex, whose only failure mode is poisoning by an earlier panic
/// -- which the release profile's `panic = "abort"` makes unreachable (see
/// `AppState`).
fn spawn_metrics_sampler(state: Arc<AppState>, interval: Duration) {
    thread::spawn(move || {
        // Counts samples since the last write, so the first write lands one
        // full persist period in rather than immediately.
        let mut since_write: u32 = 0;
        loop {
            // Sleep first: sampling at t=0 would only record an empty process.
            thread::sleep(interval);
            state.metrics.take_sample();
            since_write += 1;
            if since_write >= metrics::PERSIST_EVERY_SAMPLES {
                since_write = 0;
                if let Err(e) = state.metrics.persist() {
                    eprintln!("WARN: metrics persist failed: {e}");
                }
            }
        }
    });
}

/// Extract the session token from a request: `Authorization: Bearer <token>`
/// takes priority (native/mobile clients), falling back to the `ej_session`
/// cookie (the browser client).
fn session_token(req: &Request) -> Option<String> {
    if let Some(auth) = req.header("Authorization") {
        if let Some(tok) = auth.strip_prefix("Bearer ") {
            let tok = tok.trim();
            if !tok.is_empty() {
                return Some(tok.to_string());
            }
        }
    }
    if let Some(cookie) = req.header("Cookie") {
        for part in cookie.split(';') {
            if let Some(v) = part.trim().strip_prefix("ej_session=") {
                if !v.is_empty() {
                    return Some(v.to_string());
                }
            }
        }
    }
    None
}

fn has_valid_session(state: &AppState, req: &Request) -> bool {
    session_token(req)
        .map(|t| state.sessions.get_key(&t).is_some())
        .unwrap_or(false)
}

/// Who this request is billed to, in the log and in every limit.
fn client_ip(state: &AppState, req: &Request) -> String {
    let told = |name: &str| -> Vec<&str> {
        // A proxy that appends may do it as a second header of the same name.
        let of = req.headers.iter().filter(|(k, _)| k.eq_ignore_ascii_case(name));
        of.flat_map(|(_, v)| v.split(',')).collect()
    };
    let forwarded = if state.cfg.trust_proxy_header {
        forwarded_client_ip(&told("CF-Connecting-IP"), &told("X-Forwarded-For"))
    } else {
        None
    };
    forwarded.or(req.peer).map(household).unwrap_or_default()
}

/// The client address a trusted proxy reported, if it reported one. Same rule as
/// `clientIp()` in `backends/server/lib/ratelimit.js`: the two services sit
/// behind the same proxy and should bucket identically.
///
/// Every proxy APPENDS the peer it saw to `X-Forwarded-For`, and what stands
/// before that is the client's own text. So the answer is the LAST public
/// address: taking the leftmost (the usual convention) lets a caller pick its
/// own bucket, i.e. try the admin password without a limit. Trailing private
/// addresses are our own proxies one layer further in.
///
/// `CF-Connecting-IP` only comes second. Cloudflare writes both headers and they
/// agree, but the operator's own Nginx or Caddy passes on whatever
/// `CF-Connecting-IP` the client made up. It is needed when such a proxy stands
/// BEHIND a Cloudflare tunnel and reports nothing but the tunnel's private
/// address.
///
/// With `trust_proxy_header` on and NO proxy in front, all of this is the
/// client's own text. That is why the flag exists, and why the compose comments
/// insist on turning it on only when something really is in front.
fn forwarded_client_ip(cf: &[&str], xff: &[&str]) -> Option<IpAddr> {
    let parse = |s: &&str| s.trim().parse::<IpAddr>().ok().map(|ip| ip.to_canonical());
    let hops: Vec<IpAddr> = xff.iter().filter_map(parse).collect();
    let public = hops.iter().rfind(|ip| !is_private(ip)).copied();
    public.or_else(|| cf.iter().find_map(parse)).or(hops.first().copied())
}

fn is_private(ip: &IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => v4.is_loopback() || v4.is_private() || v4.is_link_local(),
        IpAddr::V6(v6) => {
            let first = v6.segments()[0];
            v6.is_loopback() || first & 0xfe00 == 0xfc00 || first & 0xffc0 == 0xfe80
        }
    }
}

/// One household, or one rented server, holds a whole IPv6 /64. Counting single
/// addresses would hand each of them as many buckets as they care to have.
fn household(ip: IpAddr) -> String {
    match ip.to_canonical() {
        IpAddr::V4(v4) => v4.to_string(),
        IpAddr::V6(v6) => {
            let [a, b, c, d, ..] = v6.segments();
            format!("{a:x}:{b:x}:{c:x}:{d:x}::/64")
        }
    }
}

/// Which rate-limit bucket (and per-minute cap) a request counts against.
///
/// The split is by *what an attacker gains from repeating the request*
/// crossed with *how the route is actually used*, not by URL prefix alone:
///
/// - `"auth"` (10/min) -- the two routes that check a credential and can be
///   attacked without already holding a session: login and password change.
///   The tight cap is the brute-force defence, and it's the only place a tight
///   cap buys anything.
/// - `"api"` (120/min) -- every other `/api/*` route. These all require a
///   valid session before they do anything, so hammering them is pointless
///   for an attacker but entirely normal for the real admin: the web client
///   fetches `/api/config` on load, writes it back on every settings change,
///   and the console polls its own endpoints. A 10/min cap here would throttle
///   ordinary use.
/// - `"healthz"` (120/min) -- the liveness probe, in its own bucket separate
///   from every kind of user traffic. A monitor polls at a fixed interval
///   regardless of how busy the console is, so sharing a budget with
///   static/proxy traffic would let a page-load storm starve the health
///   check -- making the container look unhealthy purely because someone
///   else is using it. 120/min is generous for any sane probe interval (a
///   1-second interval is 60/min).
/// - `"proxy"` (600/min) -- `/proxy/dav/*`. It requires a valid admin session
///   (`handle_dav`), so the cap here isn't a brute-force defence -- it bounds
///   how hard one browser tab can hammer the WebDAV server through this
///   process, since paging through photos or syncing fog tiles can fire a
///   request per file. 600/min (10/sec) covers that comfortably without
///   leaving the upstream connection effectively uncapped.
/// - `"static"` (1200/min) -- every other `GET`, i.e. the web build served at
///   the bottom of `route`. This traffic is a local disk read with no
///   credential and no upstream dependency, so it's the one bucket that can
///   be sized for the *shape* of the traffic instead of for abuse
///   resistance: a cold Flutter web load is about 20 requests plus one per
///   fallback font piece a page turns out to need, a hard refresh doubles
///   that, and a few concurrent tabs behind the same NAT'd IP stack on top of
///   it -- 1200/min (20/sec) leaves headroom over all of that at once.
/// - `"other"` (60/min) -- everything that matched none of the above, which
///   after the `GET` arm above means non-`GET` methods on unrouted paths
///   (`POST /foo`, `DELETE /foo`, `OPTIONS /anything`). `route` answers all
///   of them with a 404. They must not inherit the static bucket's 1200/min:
///   nothing legitimate sends them at all, so the tight cap costs a real client
///   nothing. Restricting the wide bucket to `GET` is what keeps this arm from
///   being dead code -- with a bare `_ =>` catch-all for static, an
///   unauthenticated `POST` flood was landing in the 1200/min bucket.
///
/// Keeping `"auth"` in its own bucket remains the load-bearing part: config
/// reads and writes must not be able to spend the login budget, or a client
/// that polls its config would lock the admin out of the login form -- which
/// is exactly what a single shared `/api/*` bucket did before that split.
///
/// `HEAD` never reaches here as itself: `answer` maps it onto `GET` first, so a
/// `HEAD` for a static asset is billed to `"static"` like the `GET` it mirrors.
fn bucket_for(method: &str, path: &str) -> (&'static str, u32) {
    match (method, path) {
        ("POST", "/api/session") | ("PUT", "/api/password") => ("auth", 10),
        (_, p) if p.starts_with("/api/") => ("api", 120),
        ("GET", "/healthz") => ("healthz", 120),
        // The console shell is the ONE route answered without a session, and it
        // is ~50 KB of compiled-in HTML. Left in the catch-all it would inherit
        // 1200/min, i.e. roughly 60 MB/min of unauthenticated egress per IP.
        // A human opens this page a handful of times; a scanner does not.
        ("GET", "/admin") => ("console", 60),
        // Anyone may fetch the installer, and it is 40 MB of the owner's uplink.
        // Resuming on a bad line takes many requests, a scanner has no use for
        // more than this.
        ("GET", p) if p.starts_with("/app/") => ("app", 60),
        (_, p) if p.starts_with("/proxy/") => ("proxy", 600),
        ("GET", _) => ("static", 1200),
        _ => ("other", 60),
    }
}

/// Rolling window for the rate limiter, and the staleness threshold used by
/// `sweep_expired` -- an entry whose window has fully elapsed carries no
/// information worth keeping.
const LIMITER_WINDOW: Duration = Duration::from_secs(60);

/// A sweep is only considered once the limiter table holds more than this
/// many tracked `(ip, bucket)` keys. A flat size threshold (rather than
/// "sweep every Nth call") means a slow trickle of distinct keys gets swept
/// just as reliably as a burst, and it keeps the common case -- well under
/// this many active keys -- from ever paying an O(n) scan.
///
/// Note the check runs *before* the insert, so the steady state parks at
/// THRESHOLD+1 resident entries even if every one of them has expired: at
/// 512 the sweep doesn't run, and the 513th key is inserted without one.
/// That is deliberate, not an oversight -- 513 entries is roughly 50 KB and
/// not worth a scan. This is a size ceiling on when scanning *starts*, not a
/// promise that an expired entry is removed promptly.
const LIMITER_SWEEP_THRESHOLD: usize = 512;

/// Minimum time between two sweeps, whatever the table size.
///
/// The size threshold alone is not a bound on sweep *frequency*, only on
/// table size, and the difference is remotely exploitable. `retain` can only
/// drop entries whose window has fully elapsed, so a caller that mints N
/// distinct keys inside one window leaves the table holding N entries that
/// are all still live: every subsequent request then re-scans all N of them
/// under the global mutex and frees nothing, turning an O(1) `allow` into
/// O(n) for every request at once. That is reachable without a session -- with
/// `EJ_TRUST_PROXY=1` and no proxy in front the client picks its own key (see
/// `forwarded_client_ip`) -- and it measurably collapses throughput (~24k req/s
/// at 10k keys, ~280 req/s at 500k).
///
/// Gating on elapsed time caps the cost at one scan per interval no matter
/// how the table got big. Half the window is the natural value: anything
/// worth reclaiming has to have sat idle for a full `LIMITER_WINDOW`, so
/// sweeping more often than twice per window cannot free more memory, and
/// sweeping less often would let the table carry more than a window's worth
/// of dead keys. The cost is that the table can grow for up to half a window
/// between scans, i.e. the resident bound is ~1.5 windows of distinct keys
/// instead of ~1 -- a constant factor, paid to make the scan itself
/// unreachable as an amplification lever.
const LIMITER_MIN_SWEEP_INTERVAL: Duration = Duration::from_secs(LIMITER_WINDOW.as_secs() / 2);

/// The rate limiter's whole state, behind one mutex: the per-`(ip, bucket)`
/// counters plus when they were last swept. `last_sweep` has to live next to
/// the map rather than in a separate lock -- the decision to sweep reads both
/// the size and the timestamp, and they must be consistent with each other.
struct Limiter {
    counters: HashMap<String, (Instant, u32)>,
    last_sweep: Instant,
}

impl Limiter {
    fn new() -> Limiter {
        Limiter {
            counters: HashMap::new(),
            last_sweep: Instant::now(),
        }
    }
}

/// Remove every `(ip, bucket)` counter whose window has fully elapsed as of
/// `now`. Pulled out as a pure function over an explicit `now` so a test can
/// simulate "long after" without waiting on the wall clock: `Instant`
/// supports plain `Duration` arithmetic, so a later point can be constructed
/// directly (`now + Duration::from_secs(...)`) instead of introducing a
/// mockable clock abstraction just for this.
fn sweep_expired(m: &mut HashMap<String, (Instant, u32)>, now: Instant, window: Duration) {
    m.retain(|_, (seen, _)| now.duration_since(*seen) <= window);
}

/// Rate limit `ip` within `bucket`: at most `limit` requests per rolling
/// 60-second window. Counters are per-(ip, bucket) and never share a budget,
/// so exhausting one can't spill over into another -- see `bucket_for` for
/// which routes land where, and why that isolation is what makes this safe.
///
/// Every visitor leaves a table entry behind. `sweep_expired`, triggered once
/// the table is big enough to matter AND not more often than
/// `LIMITER_MIN_SWEEP_INTERVAL`, is what bounds it -- both conditions are
/// load-bearing, see each constant's doc.
fn allow(state: &AppState, ip: &str, bucket: &str, limit: u32) -> bool {
    let mut l = state.limiter.lock().unwrap();
    let now = Instant::now();

    if l.counters.len() > LIMITER_SWEEP_THRESHOLD
        && now.duration_since(l.last_sweep) >= LIMITER_MIN_SWEEP_INTERVAL
    {
        sweep_expired(&mut l.counters, now, LIMITER_WINDOW);
        // Stamped even when the sweep freed nothing. That is the point: a
        // table full of live keys must not re-scan on the next request just
        // because it is still over the size threshold.
        l.last_sweep = now;
    }

    let key = format!("{ip}|{bucket}");
    let e = l.counters.entry(key).or_insert((now, 0));
    if now.duration_since(e.0) > LIMITER_WINDOW {
        *e = (now, 1);
        return true;
    }
    if e.1 >= limit {
        return false;
    }
    e.1 += 1;
    true
}

impl http::Service for AppState {
    fn handle(&self, req: &mut Request) -> Out {
        req.client = client_ip(self, req);
        let (path, query) = split_target(&req.target);
        let out = answer(self, req, &path, &query);
        log_access(&req.client, &req.method, &path, out.status);
        compress(req, out)
    }

    /// Counted once the response is out, with the bytes that really left: a
    /// download abandoned halfway is not a whole file served.
    fn sent(&self, req: &Request, status: u16, bytes: u64) {
        let (path, _) = split_target(&req.target);
        self.metrics.record_access(&path, status, bytes, &req.client);
    }
}

fn split_target(target: &str) -> (String, String) {
    match target.split_once('?') {
        Some((p, q)) => (p.to_string(), q.to_string()),
        None => (target.to_string(), String::new()),
    }
}

fn answer(state: &AppState, req: &mut Request, path: &str, query: &str) -> Out {
    // A `HEAD` is a `GET` whose body is discarded (`http::send` drops it and
    // keeps the headers), so it is routed and rate limited as one. Falling into
    // the unrouted arm instead produced `HEAD / -> 404` next to `GET / -> 200`,
    // which is what uptime probes send by default.
    let method = if req.method == "HEAD" { "GET".to_string() } else { req.method.clone() };

    let (bucket, limit) = bucket_for(&method, path);
    if !allow(state, &req.client, bucket, limit) {
        return Out::json(429, json!({"error":"rate limited"})).with("Retry-After", "60");
    }

    // Only routes that take a body get one read. Anything else keeps its bytes
    // in the socket and `http` closes the connection after answering.
    let mut body = Vec::new();
    if let Some(cap) = body_cap(&method, path) {
        // Without a session only the login form gets to send anything. A body
        // may take minutes to arrive, and until then its connection is taken:
        // a stranger could hold all of them that way. The route itself does the
        // refusing. It also makes 401 win over 413 when both would apply.
        if path == "/api/session" || has_valid_session(state, req) {
            body = match req.read_body(cap) {
                Ok(b) => b,
                Err(BodyError::TooLarge) => return Out::json(413, json!({"error":"body too large"})),
                Err(BodyError::Broken) => return Out::json(400, json!({"error":"incomplete body"})),
            };
        }
    }
    route(state, req, &method, path, query, &body)
}

/// gzip a text answer worth the trouble. Static files come pre-compressed (see
/// `static_files`) and are never touched here.
fn compress(req: &Request, mut out: Out) -> Out {
    const MIN: usize = 1024;
    let level = flate2::Compression::new(6);
    let text = ["application/json", "text/", "application/xml"]
        .iter()
        .any(|t| out.content_type.starts_with(t));
    // Part of a file has to stay part of that file, and a file served from disk
    // already is what it should be.
    let whole = matches!(out.status, 200 | 207) || out.status >= 400;
    let worth = match &out.body {
        Body::Bytes(b) => b.len() >= MIN,
        Body::Stream(_, len) => len.is_none_or(|n| n >= MIN as u64),
        Body::File(..) => false,
    };
    if !text || !whole || !worth || req.method == "HEAD" {
        return out;
    }
    if static_files::accepts(req.header("Accept-Encoding"), "gzip") {
        let coded = match std::mem::replace(&mut out.body, Body::Bytes(Vec::new())) {
            Body::Bytes(plain) => {
                let mut gz = flate2::write::GzEncoder::new(Vec::new(), level);
                // Writing into a Vec has nothing to fail on.
                gz.write_all(&plain).and_then(|()| gz.finish()).map(Body::Bytes).ok()
            }
            Body::Stream(from, _) => {
                let gz = flate2::read::GzEncoder::new(from, level);
                Some(Body::Stream(Box::new(gz), None))
            }
            Body::File(..) => None,
        };
        let Some(coded) = coded else {
            return server_error("compress", "gzip failed");
        };
        out.body = coded;
        // These bytes are not the ones the upstream's validator vouches for,
        // only the same content.
        for (k, v) in &mut out.extra {
            if k == "ETag" && !v.starts_with("W/") {
                v.insert_str(0, "W/");
            }
        }
        out = out.with("Content-Encoding", "gzip");
    }
    out.with("Vary", "Accept-Encoding")
}

/// How much request body a route may read; `None` for routes that take none.
/// Everything but `PUT /api/config` and `PUT /api/import-all` is a small
/// fixed-shape JSON object (or a PROPFIND's property list).
fn body_cap(method: &str, path: &str) -> Option<u64> {
    match (method, path) {
        ("PUT", "/api/config") => Some(config_store::MAX_CONFIG_BYTES as u64),
        ("PUT", "/api/import-all") => Some(transfer::MAX_BYTES as u64),
        ("POST", "/api/session") | ("PUT", "/api/password") => Some(MAX_API_BODY),
        ("PROPFIND", p) if p.starts_with("/proxy/dav") => Some(MAX_API_BODY),
        _ => None,
    }
}

/// One access-log line per request → visible in `docker logs web-front`.
fn log_access(ip: &str, method: &str, path: &str, status: u16) {
    println!("{ip} {method} {path} -> {status}");
}

fn route(state: &AppState, req: &Request, method: &str, path: &str, query: &str, body: &[u8]) -> Out {
    match (method, path) {
        ("GET", "/healthz") => Out::json(200, json!({"status":"ok"})),
        ("POST", "/api/session") => handle_login(state, req, body),
        ("DELETE", "/api/session") => handle_logout(state, req),
        ("PUT", "/api/password") => handle_change_password(state, req, body),
        ("GET", "/api/config") => handle_get_config(state, req),
        ("PUT", "/api/config") => handle_put_config(state, req, body),
        ("GET", "/api/metrics") => handle_metrics(state, req),
        ("GET", "/api/export") => handle_export(state, req, query),
        ("GET", "/api/export-all") => handle_export_all(state, req),
        ("PUT", "/api/import-all") => handle_import_all(state, req, body),
        // Any read verb under this prefix. Must sit above the static fallback,
        // and above the `/proxy/` JSON-404 arm, or a PROPFIND would never
        // reach it.
        (m, p) if p.starts_with("/proxy/dav/") || p == "/proxy/dav" => {
            let rest = p.strip_prefix("/proxy/dav").unwrap_or("");
            handle_dav(state, req, m, rest, query, body)
        }
        // The console is a page, so it deliberately does NOT require a session
        // to be served -- it renders its own login form and then talks to the
        // session-gated endpoints. Serving the shell unauthenticated leaks
        // nothing (it is a constant compiled into the binary) and is what lets
        // an operator reach the login form at all.
        ("GET", "/admin") => no_cache_html(dashboard::DASHBOARD_HTML),
        // Anything left under these two prefixes is a missing *endpoint*, not
        // a missing page, and must 404 as JSON instead of falling through to
        // the SPA shell below. Without this arm the catch-all served
        // `text/html` with a 200 for `GET /api/anything`, so a client that
        // called an endpoint this server doesn't implement yet (or misspelled
        // one) got a JSON parse error pointing at `<!doctype html>` rather
        // than a 404 -- and a "not logged in" check against such a route
        // would read as success. No SPA deep link lives under `/api/` or
        // `/proxy/`, so nothing legitimate is caught here.
        ("GET", p) if p.starts_with("/api/") || p.starts_with("/proxy/") => {
            Out::json(404, json!({"error":"not found"}))
        }
        ("GET", p) if p.starts_with("/app/") => {
            let dirs = [
                Path::new(&state.cfg.data_dir).join("app"),
                Path::new(&state.cfg.app_dir).to_path_buf(),
            ];
            let version = query_get(query, "v");
            app_release::serve(req, &dirs, &p["/app/".len()..], version.as_deref())
        }
        ("GET", p) => handle_static(state, req, p, query),
        _ => Out::json(404, json!({"error":"not found"})),
    }
}

/// Fall back to the static web build for any `GET` that didn't match a route
/// above. This has to sit at the very bottom of `route`'s match, after every
/// `/api/*`, `/proxy/*` and `/healthz` arm, so none of those can be shadowed
/// by a same-named static asset.
fn handle_static(state: &AppState, req: &Request, path: &str, query: &str) -> Out {
    let version = query_get(query, "v");
    match static_files::serve(&state.site, path, version.as_deref(), req.header("Accept-Encoding")) {
        static_files::Served::File(f) => {
            let mut out = files::answer(req, f.file, f.len, &f.etag, f.mime).with(
                "Cache-Control",
                match f.life {
                    static_files::Life::Forever => "public, max-age=31536000, immutable",
                    static_files::Life::Ask => "no-cache",
                    static_files::Life::Hour => "public, max-age=3600",
                },
            );
            if let Some(coding) = f.encoding {
                out = out.with("Content-Encoding", coding);
            }
            if f.varies {
                out = out.with("Vary", "Accept-Encoding");
            }
            out
        }
        // Answering the setup page for *every* path is worse than a 404 for
        // the paths that aren't pages: a script or a JSON file made of HTML
        // fails with an unrelated parse error, and nothing says the mount is
        // gone.
        static_files::Served::NotConfigured if static_files::expects_a_page(path) => {
            Out::bytes(
                200,
                "text/html; charset=utf-8",
                static_files::SETUP_HTML.as_bytes().to_vec(),
            )
            // `no-store`, not just `no-cache`: this page is a transient
            // description of a misconfiguration, and once the operator
            // fixes the mount the page must not be what a reload shows.
            .with("Cache-Control", "no-store")
            .with("X-Content-Type-Options", "nosniff")
        }
        static_files::Served::NotConfigured | static_files::Served::NotFound => {
            Out::json(404, json!({"error":"not found"})).with("X-Content-Type-Options", "nosniff")
        }
    }
}

#[derive(Deserialize)]
struct LoginBody {
    username: String,
    password: String,
}

/// `POST /api/session`: verify the admin credential and mint a session.
///
/// Failure is always a single undifferentiated 401 -- it never distinguishes
/// "unknown username" from "wrong password", so the response can't be used
/// to enumerate the (single, fixed) admin username.
fn handle_login(state: &AppState, req: &Request, body: &[u8]) -> Out {
    let req_body: LoginBody = match serde_json::from_slice(body) {
        Ok(b) => b,
        Err(_) => return Out::json(400, json!({"error":"bad request"})),
    };

    let admin = state.admin.lock().unwrap();
    let ok = req_body.username == admin.username
        && auth::verify_password(&admin.password_phc, req_body.password.as_bytes());
    if !ok {
        // Release `admin` before touching the metrics mutex. Not a deadlock
        // risk (metrics is a leaf lock and takes nothing else), but keeping
        // the nesting one-directional is what lets that stay a checkable
        // property instead of a comment.
        drop(admin);
        state.metrics.record_login_failure();
        return Out::json(401, json!({"error":"unauthorized"}));
    }

    let key_salt = match admin.key_salt() {
        Ok(k) => k,
        Err(e) => return server_error("login: decode key_salt", &e),
    };
    let key = match auth::derive_config_key(req_body.password.as_bytes(), &key_salt) {
        Ok(k) => k,
        Err(e) => return server_error("login: derive config key", &e),
    };
    let is_default = admin.is_default;

    // `create` runs while the `admin` lock is still held, and `drop(admin)`
    // comes after it -- not before. `handle_change_password` holds that same
    // lock from its credential check all the way through `revoke_all`, so
    // minting the session under it makes "this session was created before the
    // password changed" impossible: a login either completes entirely before
    // the change starts (and is then revoked by it), or waits and derives its
    // key from the new password. Dropping the lock first reopens a window
    // where a session minted with the OLD key lands in the table *after*
    // `revoke_all` has run, surviving the change while holding a key that no
    // longer matches the stored config.
    let token = state.sessions.create(key);
    drop(admin);
    let cookie = session_cookie(state, req, &token);
    Out::json(
        200,
        json!({"ok": true, "is_default_password": is_default, "token": token}),
    )
    .with("Set-Cookie", &cookie)
}

fn session_cookie(state: &AppState, req: &Request, token: &str) -> String {
    let ttl = state.cfg.token_ttl_secs;
    // Not always `Secure`: LAN access over plain HTTP is this project's normal
    // deployment mode (self-hosted NAS, no TLS), and there the browser would
    // silently refuse to store the cookie, breaking login outright.
    let https = state.cfg.trust_proxy_header
        && req.header("X-Forwarded-Proto").is_some_and(|p| p.eq_ignore_ascii_case("https"));
    let secure = if https { "; Secure" } else { "" };
    format!("ej_session={token}; HttpOnly; SameSite=Strict; Path=/; Max-Age={ttl}{secure}")
}

/// `DELETE /api/session`: drop only the caller's own session (a sibling
/// session, e.g. a concurrently logged-in phone, is left untouched) and
/// clear the cookie.
fn handle_logout(state: &AppState, req: &Request) -> Out {
    if let Some(token) = session_token(req) {
        state.sessions.remove(&token);
    }
    Out::json(200, json!({"ok": true}))
        .with("Set-Cookie", "ej_session=; HttpOnly; SameSite=Strict; Path=/; Max-Age=0")
}

#[derive(Deserialize)]
struct PasswordBody {
    old: String,
    new: String,
}

/// `PUT /api/password`: rotate the admin password.
///
/// Requires BOTH a valid session AND the correct `old` password -- knowing
/// `old` is capability-equivalent to being able to log in (see `POST
/// /api/session`), so this session check doesn't raise the bar on what an
/// attacker needs to know. It exists for defense in depth: without it, a
/// future logic bug in `verify_password`/`admin_file::save` would be
/// directly reachable by ANY unauthenticated network client, rather than
/// only by a client that already holds a session. The session check runs
/// FIRST, before touching `old` at all, so an unauthenticated caller never
/// even reaches the password-verification path.
///
/// The config-encryption key is derived from the admin password (see
/// `auth::derive_config_key`), so changing the password means the stored
/// config -- if any -- must be re-encrypted from the old key to the new one.
/// `admin.json` (which password verifies) and `config.json` (which key the
/// ciphertext is under) therefore have to change *together*: any outcome where
/// one moved and the other didn't leaves the config permanently
/// undecryptable, because the old password no longer verifies (so its key
/// can't be re-derived by logging in) and the new password derives a key that
/// can't open ciphertext written under the old one. That is data loss, not a
/// failed request.
///
/// Two files can't be replaced in one atomic step, so the order below instead
/// pushes every fallible operation ahead of a single commit that is as close
/// to infallible as the filesystem allows:
///
///   1. validate the session (401)
///   2. validate `old` against the stored PHC (401)
///   3. validate `new`'s length (400)
///   4. derive `old_key` and `new_key` from the (now-verified) passwords
///   5. hash `new` and STAGE the new `admin.json` to `admin.json.tmp`
///      (`admin_file::write_tmp`): fsync'd, but the live file is untouched
///   6. `config_store::reencrypt(dir, &old_key, &new_key)`
///   7. COMMIT the staged file (`admin_file::commit_tmp`): a single
///      same-directory `rename` of already-fsync'd bytes
///   8. only now mutate the in-memory `AdminFile`
///   9. revoke every existing session
///
/// Steps 1-6 can all fail, and every one of them aborts with 500 while the
/// pair on disk is still consistent (before 6 nothing has changed at all;
/// during 6 `config_store::save` is itself atomic, and a `reencrypt` that
/// fails to decrypt has written nothing). Step 7 is what makes the change
/// real, and it is deliberately reduced to a rename so that the mundane
/// reasons a write fails -- ENOSPC, EACCES, a serialization error -- have
/// already been paid for in step 5. If step 7 nonetheless fails, the config
/// has already been re-encrypted, so the handler tries to roll that back to
/// `old_key` and reports *in the response and the log* whether the rollback
/// worked; that is the difference between "retry with the old password" and
/// "restore from backup", and an operator can't guess which without being
/// told.
///
/// Step 8's placement is not cosmetic either: mutating the in-memory record
/// before the commit succeeds would leave the process serving a password that
/// isn't the one on disk -- new password accepted, old password rejected, and
/// a restart flipping it back.
///
/// LOCKING: `admin` is held from step 2 (so the credential this decision was
/// based on can't change under us) and `config_write` from step 6 through step
/// 9, i.e. `reencrypt`, the commit and `revoke_all` are one indivisible unit.
/// `revoke_all` MUST be inside that scope: sessions minted before the change
/// hold the OLD key, and a `PUT /api/config` from one of them -- which takes
/// `config_write` too -- would otherwise slip in between `reencrypt` and the
/// revocation and rewrite `config.json` under the old key, silently undoing
/// step 6. Acquisition order is `admin` → `config_write` → `sessions`, the
/// global order documented on `AppState`.
fn handle_change_password(state: &AppState, req: &Request, body: &[u8]) -> Out {
    if !has_valid_session(state, req) {
        return Out::json(401, json!({"error":"unauthorized"}));
    }

    let req_body: PasswordBody = match serde_json::from_slice(body) {
        Ok(b) => b,
        Err(_) => return Out::json(400, json!({"error":"bad request"})),
    };

    let mut admin = state.admin.lock().unwrap();
    // Undifferentiated 401 -- same rationale as `handle_login`: never lets a
    // caller distinguish "wrong old password" from any other failure mode.
    if !auth::verify_password(&admin.password_phc, req_body.old.as_bytes()) {
        // Counted as a login failure, like `handle_login`'s 401. `bucket_for`
        // already treats `POST /api/session` and `PUT /api/password` as one
        // `("auth", 10)` bucket because they are the same kind of credential
        // check; a brute-force run against this endpoint has to show up in the
        // same counter, or the console reads zero while it happens.
        //
        // `admin` is released first: the metrics mutex is a leaf lock and
        // taking it under `admin` would be the one place in the process where
        // it is not, which is the property `AppState` claims.
        drop(admin);
        state.metrics.record_login_failure();
        return Out::json(401, json!({"error":"unauthorized"}));
    }
    if req_body.new.len() < 8 {
        return Out::json(400, json!({"error":"new password too short"}));
    }

    let key_salt = match admin.key_salt() {
        Ok(k) => k,
        Err(e) => return server_error("password change: decode key_salt", &e),
    };
    let old_key = match auth::derive_config_key(req_body.old.as_bytes(), &key_salt) {
        Ok(k) => k,
        Err(e) => return server_error("password change: derive old config key", &e),
    };
    let new_key = match auth::derive_config_key(req_body.new.as_bytes(), &key_salt) {
        Ok(k) => k,
        Err(e) => return server_error("password change: derive new config key", &e),
    };
    let new_phc = match auth::hash_password(req_body.new.as_bytes()) {
        Ok(p) => p,
        Err(e) => return server_error("password change: hash new password", &e),
    };

    // The record we intend to commit. `admin` itself is left alone until the
    // commit has actually succeeded (step 8).
    let mut next = admin.clone();
    next.password_phc = new_phc;
    next.is_default = false;

    let dir = Path::new(&state.cfg.data_dir);

    // Step 5: stage admin.json. Nothing on disk changes yet, so any failure
    // here is a clean 500 -- the password and the config are both exactly as
    // they were.
    if let Err(e) = admin_file::write_tmp(dir, &next) {
        return server_error("password change: stage admin.json", &e);
    }

    // Steps 6-9 are one critical section; see the LOCKING note above.
    let _config_guard = state.config_write.lock().unwrap();

    // Step 6.
    if let Err(e) = config_store::reencrypt(dir, &old_key, &new_key) {
        // Drop the staged file: leaving it behind would hand a later commit a
        // new PHC that no config was ever re-encrypted for.
        let _ = std::fs::remove_file(admin_file::tmp_path(dir));
        if e == config_store::DECRYPT_ERR || e == config_store::NOT_AN_ENVELOPE {
            // Safe to surface verbatim, and the only 500 here that tells the
            // operator something actionable -- see `config_store::DECRYPT_ERR`.
            eprintln!("ERROR: password change aborted: {e}");
            return Out::json(500, json!({"error": e}));
        }
        return server_error("password change: reencrypt config", &e);
    }

    // Step 7: the commit.
    if let Err(e) = admin_file::commit_tmp(dir) {
        // The config is now under `new_key` but `admin.json` still verifies
        // the OLD password, which is the one mismatch we cannot leave behind.
        // Put the ciphertext back the way it was.
        match config_store::reencrypt(dir, &new_key, &old_key) {
            Ok(()) => {
                eprintln!(
                    "ERROR: password change: failed to commit admin.json ({e}); \
                     re-encrypted config back to the old password successfully. \
                     Password is UNCHANGED and the config is readable with it -- \
                     fix the cause (see the error above; check the data directory's \
                     permissions and free space) and retry the change."
                );
                Out::json(500, json!({"error":
                    "password change failed while committing; it was rolled back \
                     cleanly -- your password is unchanged and the stored config is \
                     still readable with it. Retry after checking the server log."}))
            }
            Err(rollback_err) => {
                eprintln!(
                    "ERROR: password change: failed to commit admin.json ({e}) AND failed \
                     to roll the config back to the old key ({rollback_err}). The stored \
                     config is now encrypted under the NEW password while admin.json still \
                     verifies the OLD one -- logging in with the old password will not be \
                     able to read the config. Recover by restoring config.json from backup, \
                     or by overwriting it with a fresh PUT /api/config after logging in with \
                     the old password."
                );
                Out::json(500, json!({"error":
                    "password change failed while committing and could NOT be rolled back: \
                     the password is unchanged but the stored config is no longer readable \
                     with it. Overwrite the config with a fresh PUT /api/config to recover, \
                     and check the server log."}))
            }
        }
    } else {
        // Step 8: on-disk state is now the new password; make the process
        // agree with it.
        *admin = next;
        // Step 9, still inside the `config_write` critical section.
        state.sessions.revoke_all();
        Out::json(200, json!({"ok": true}))
    }
}

/// `GET /api/config`: return the caller's decrypted config JSON verbatim.
///
/// `config_store::load` returning `Ok(None)` means no config has ever been
/// pushed -- a normal, common first-run state, not an error -- so the
/// response is `200 {}`, not a 404 or 500. `Err` is `config_store`'s single,
/// deliberately undifferentiated `DECRYPT_ERR` (see that module's doc comment
/// for why it must not be differentiated, and why its fixed text is safe to
/// return verbatim) and is passed through unchanged, not rewrapped here.
///
/// Every response carries `Cache-Control: no-store`. The whole point of this
/// endpoint is that the config is encrypted at rest, and the body here is the
/// decrypted form of it -- WebDAV password, OneDrive/GitHub/AI tokens, in
/// cleartext. Letting a browser write that to its own on-disk HTTP cache would
/// undo the encryption at the other end of the wire: an attacker with the
/// user's laptop wouldn't need the admin password at all. `nosniff` rides
/// along because this hands back a body whose bytes the client supplied.
///
/// The page asks for this every time it opens, with the token it keeps itself.
/// Using a session extends it, so the cookie has to be extended here too: it
/// would otherwise run out a fixed time after login, and `/proxy/dav`, which
/// has nothing but the cookie to go by, would start answering 401 to a browser
/// that is still logged in.
fn handle_get_config(state: &AppState, req: &Request) -> Out {
    let session = session_token(req).and_then(|t| Some((state.sessions.get_key(&t)?, t)));
    let Some((key, token)) = session else {
        return no_store(Out::json(401, json!({"error":"unauthorized"})));
    };
    let dir = Path::new(&state.cfg.data_dir);
    no_store(match config_store::load(dir, &key) {
        Ok(None) => Out::json(200, json!({})),
        Ok(Some(plaintext)) => Out::bytes(200, "application/json; charset=utf-8", plaintext),
        Err(e) => Out::json(500, json!({"error": e})),
    })
    .with("Set-Cookie", &session_cookie(state, req, &token))
}

/// Mark a response as never-cacheable. See `handle_get_config`.
/// `GET /admin`: the operator console shell.
///
/// `no-cache` rather than a long `max-age`: the page is compiled into the
/// binary, so its version is the image's version, and a stale copy in the
/// browser after a container upgrade would be a console that disagrees with
/// the `/api/metrics` shape it is reading. Revalidation is one request against
/// a host the operator is already talking to.
fn no_cache_html(html: &str) -> Out {
    Out::bytes(200, "text/html; charset=utf-8", html.as_bytes().to_vec())
        .with("Cache-Control", "no-cache")
        .with("X-Content-Type-Options", "nosniff")
}

/// `GET /api/metrics`: the console's data source.
///
/// `no_store` is not optional here: the snapshot carries the recent-access
/// ring, and that ring carries client IPs. Letting it into a shared browser
/// cache would persist visitor addresses on disk for exactly the surface whose
/// whole point is that they stay in memory (see `metrics::snapshot_json`).
///
/// `is_default_password` rides along rather than living on its own endpoint so
/// the console cannot show a stale "all good" after a password change: every
/// poll re-reads it.
fn handle_metrics(state: &AppState, req: &Request) -> Out {
    if !has_valid_session(state, req) {
        return no_store(Out::json(401, json!({"error":"unauthorized"})));
    }
    let uptime = state.started.elapsed().as_secs();
    let mut doc = state.metrics.snapshot_json(uptime, metrics::rss_mb());
    let is_default = state.admin.lock().unwrap().is_default;
    // Asked with no lock held: a hung backend costs this poll its two seconds
    // and nobody else anything.
    let backend_status = state.backend.as_ref().and_then(backend::Backend::status);
    if let Some(obj) = doc.as_object_mut() {
        obj.insert("is_default_password".into(), json!(is_default));
        obj.insert("backend_status".into(), json!(backend_status));
    }
    no_store(Out::json(200, doc))
}

/// `GET /api/export`: hand the operator their own data back as a download.
///
/// Three artifacts, selected by `what`, all behind a session. The one decision
/// that matters here is that `secrets=1` is the ONLY way to get cleartext
/// credentials out -- see `export::wants_secrets`. That path is also the only
/// one that logs, because "someone pulled every cloud credential off this box"
/// is exactly the line an operator wants to find afterwards, and the access log
/// alone cannot distinguish it from the scrubbed download.
fn handle_export(state: &AppState, req: &Request, query: &str) -> Out {
    let key = match session_token(req).and_then(|t| state.sessions.get_key(&t)) {
        Some(k) => k,
        None => return no_store(Out::json(401, json!({"error":"unauthorized"}))),
    };
    let what = match export::what(query) {
        Some(w) => w,
        None => {
            return no_store(Out::json(
                400,
                json!({"error":"what must be one of config, metrics, all"}),
            ))
        }
    };
    let secrets = export::wants_secrets(query);

    // Reading the config is the expensive/failable half, so only do it for the
    // two artifacts that contain one.
    let config = if what == "config" || what == "all" {
        match config_store::load(Path::new(&state.cfg.data_dir), &key) {
            Ok(bytes) => {
                let mut doc = export::config_doc(bytes);
                if !secrets {
                    export::scrub(&mut doc);
                }
                Some(doc)
            }
            Err(e) if e == config_store::DECRYPT_ERR => {
                return no_store(Out::json(500, json!({"error": e})))
            }
            Err(e) => return server_error("export: load config", &e),
        }
    } else {
        None
    };

    if secrets && config.is_some() {
        eprintln!(
            "AUDIT: cleartext credential export (what={what}) served to a valid session from {}",
            client_ip(state, req)
        );
    }

    // `snapshot_shareable_json`, never `snapshot_json`: the latter carries the
    // recent-access ring, and that ring carries client IPs. An export is by
    // definition a file that leaves this machine.
    let metrics = || {
        state
            .metrics
            .snapshot_shareable_json(state.started.elapsed().as_secs(), metrics::rss_mb())
    };

    let (body, mime) = match what.as_str() {
        "config" => (
            serde_json::to_vec_pretty(&config.unwrap_or_else(|| json!({}))).unwrap_or_default(),
            "application/json; charset=utf-8",
        ),
        "metrics" => (
            export::metrics_csv(&metrics()).into_bytes(),
            "text/csv; charset=utf-8",
        ),
        "all" => (
            serde_json::to_vec_pretty(&export::bundle(
                config.unwrap_or_else(|| json!({})),
                metrics(),
            ))
            .unwrap_or_default(),
            "application/json; charset=utf-8",
        ),
        _ => {
            return no_store(Out::json(
                400,
                json!({"error":"what must be one of config, metrics, all"}),
            ))
        }
    };

    no_store(Out::bytes(200, mime, body)).with(
        "Content-Disposition",
        &export::attachment(export::filename(&what, secrets)),
    )
}

/// `GET /api/export-all`: the whole server in one file, to move it elsewhere
/// (see `transfer`). It carries the password hash, so it is logged like the
/// cleartext export.
fn handle_export_all(state: &AppState, req: &Request) -> Out {
    if !has_valid_session(state, req) {
        return no_store(Out::json(401, json!({"error":"unauthorized"})));
    }
    // The backend first, with no lock held: it is a network call.
    let backend = match state.backend.as_ref().map(backend::Backend::export).transpose() {
        Ok(b) => b,
        Err((status, e)) => return no_store(Out::json(status, json!({"error": e}))),
    };
    let package = {
        // Both locks, so the password hash and the ciphertext are of the same moment.
        let admin = state.admin.lock().unwrap();
        let _config = state.config_write.lock().unwrap();
        let config = match config_store::read_envelope(Path::new(&state.cfg.data_dir)) {
            Ok(c) => c,
            Err(e) => return server_error("export-all: config", &e),
        };
        let web = transfer::Web {
            admin: admin.clone(),
            config,
            metrics: Some(state.metrics.persisted_json()),
        };
        transfer::Package::new(web, backend)
    };
    let body = match serde_json::to_vec(&package) {
        Ok(b) => b,
        Err(e) => return server_error("export-all: serialize", &e.to_string()),
    };
    eprintln!("AUDIT: whole-server export served to a valid session from {}", client_ip(state, req));
    no_store(Out::bytes(200, "application/json; charset=utf-8", body))
        .with("Content-Disposition", &export::attachment("explore-journal-all.json"))
}

/// `PUT /api/import-all`: replace this server's data with a whole-server export.
/// Everything is checked before anything changes; the backend goes first, so
/// that its refusal leaves this side untouched. Afterwards the old server's
/// password is the password, and every session is gone.
fn handle_import_all(state: &AppState, req: &Request, body: &[u8]) -> Out {
    if !has_valid_session(state, req) {
        return no_store(Out::json(401, json!({"error":"unauthorized"})));
    }
    let package = match transfer::read(body) {
        Ok(p) => p,
        Err(e) => return no_store(Out::json(400, json!({"error": e}))),
    };
    let backend = match (&state.backend, &package.backend) {
        (_, None) => "none",
        (None, Some(_)) => "skipped",
        (Some(b), Some(data)) => {
            if let Err((status, e)) = b.import(data) {
                return no_store(Out::json(status, json!({"error": e})));
            }
            "imported"
        }
    };

    let dir = Path::new(&state.cfg.data_dir);
    {
        // Same order as a password change: `admin` → `config_write` → `sessions`.
        let mut admin = state.admin.lock().unwrap();
        let _config = state.config_write.lock().unwrap();
        match transfer::apply(dir, &package.web) {
            Ok(kept) => println!("imported a server; what was here is in {}", kept.display()),
            Err(e) => return server_error("import-all", &e),
        }
        *admin = package.web.admin;
        state.sessions.revoke_all();
    }
    if let Some(doc) = package.web.metrics {
        if let Err(e) = state.metrics.replace(doc) {
            eprintln!("WARN: import-all: metrics: {e}");
        }
    }
    no_store(Out::json(200, json!({"ok": true, "backend": backend})))
        .with("Set-Cookie", "ej_session=; HttpOnly; SameSite=Strict; Path=/; Max-Age=0")
}

/// `GET|HEAD|PROPFIND|OPTIONS /proxy/dav/<path>`: read the user's own WebDAV
/// through this server, because the browser cannot.
///
/// The order of the checks below is the security design, not an accident:
/// session first (so an unauthenticated caller learns nothing, not even
/// whether WebDAV is configured), then method (so a write verb is refused
/// before any config is decrypted), then the password, then config, then path
/// confinement. Each step's failure is a different status precisely so an
/// operator can tell "not logged in" from "not configured" from "that path is
/// not allowed". The reasons are in Chinese because the web page shows them.
fn handle_dav(
    state: &AppState,
    req: &Request,
    method: &str,
    rest: &str,
    query: &str,
    body: &[u8],
) -> Out {
    let key = match session_token(req).and_then(|t| state.sessions.get_key(&t)) {
        Some(k) => k,
        None => return no_store(Out::json(401, json!({"error":"unauthorized"}))),
    };
    if !dav::ALLOWED_METHODS.contains(&method) {
        return no_store(Out::json(
            405,
            json!({"error":"this proxy is read-only", "allowed": dav::ALLOWED_METHODS}),
        ))
        .with("Allow", &dav::ALLOWED_METHODS.join(", "));
    }
    // Whoever is logged in decides which address this server fetches from. With
    // the password everybody knows, that is anybody, and the server would be a
    // window into the network it stands in.
    if state.admin.lock().unwrap().is_default {
        return no_store(Out::json(
            403,
            json!({"error": "这台服务器还在用默认口令，先在 /admin 改掉，才能读 WebDAV 里的数据"}),
        ));
    }

    let cfg = match dav::load_config(Path::new(&state.cfg.data_dir), &key) {
        Ok(Some(v)) => v,
        Ok(None) => return no_store(Out::json(409, json!({"error": DAV_UNCONFIGURED}))),
        Err(e) if e == config_store::DECRYPT_ERR => {
            return no_store(Out::json(500, json!({"error": e})))
        }
        Err(e) => return server_error("dav: load config", &e),
    };
    let dc = match dav::dav_config(&cfg) {
        Some(c) => c,
        None => return no_store(Out::json(409, json!({"error": DAV_UNCONFIGURED}))),
    };

    let target = match dav::resolve_target(&dc.base, rest) {
        // Paged listings carry their cursor in the query; it cannot move the
        // path, which is all the confinement above is about.
        Ok(t) if !query.is_empty() => format!("{t}?{query}"),
        Ok(t) => t,
        Err(why) => return no_store(Out::json(403, json!({"error": why}))),
    };
    let depth_hdr = req.header("Depth");
    let depth = match dav::depth_or_default(depth_hdr) {
        Ok(d) => d,
        Err(why) => return no_store(Out::json(400, json!({"error": why}))),
    };

    let mut up = state.dav.request(req.method.as_str(), &target);
    if let Some(auth) = dav::basic_auth(&dc.user, &dc.pass) {
        up = up.set("Authorization", &auth);
    }
    if method == "PROPFIND" {
        up = up.set("Depth", depth).set("Content-Type", "application/xml; charset=utf-8");
    } else {
        // The file as it is stored, so that its length, validator and ranges
        // are the ones the upstream talks about.
        up = up.set("Accept-Encoding", "identity");
    }
    for name in dav::FORWARDED_REQUEST_HEADERS {
        if let Some(v) = req.header(name) {
            up = up.set(name, v);
        }
    }
    match proxy::relay(up, body, dav::FORWARDED_RESPONSE_HEADERS) {
        Err(why) => no_store(Out::json(
            why.status(),
            json!({"error":"WebDAV 服务器没有应答"}),
        )),
        Ok(r) => {
            let mut out = Out::new(r.status, "application/octet-stream", r.body);
            let mut checkable = false;
            for (k, v) in r.headers {
                if k == "Content-Type" {
                    out.content_type = v;
                } else {
                    checkable |= k == "ETag" || k == "Last-Modified";
                    out = out.with(&k, &v);
                }
            }
            // A file the browser can ask about again may stay on its disk --
            // the page keeps the same data in its own database anyway -- but
            // every use goes through here first, so a logged-out browser gets
            // nothing out of it.
            if checkable && matches!(r.status, 200 | 206 | 304) {
                out.with("Cache-Control", "private, no-cache")
                    .with("X-Content-Type-Options", "nosniff")
            } else {
                no_store(out)
            }
        }
    }
}

/// One message for "no WebDAV to talk to", whether that is a missing config or
/// a config without a usable URL. The distinction is invisible to the caller
/// and the fix is the same, so telling them apart would only invite guessing.
const DAV_UNCONFIGURED: &str = "这台服务器上还没有 WebDAV 的地址和账号，先在手机上把配置\
推过来：更多 → 同步与备份 → 网页版服务器";

fn no_store(out: Out) -> Out {
    out.with("Cache-Control", "no-store")
        .with("X-Content-Type-Options", "nosniff")
}

/// `PUT /api/config`: encrypt and persist the caller's config JSON verbatim.
///
/// `body` arrives here already capped at `config_store::MAX_CONFIG_BYTES`, and
/// empty when the caller has no session (see `answer`); that caller gets its
/// 401 from the key lookup below. What's left is checking that the body
/// actually parses as a JSON *object* (not an array, string, number, bool, or
/// null) before it's handed to `config_store::save` -- `config_store` stores
/// opaque bytes and has no opinion on their shape, so this is the only place
/// that would ever catch a malformed payload.
///
/// The `config_write` lock is taken BEFORE the session's key is looked up, and
/// that order is load-bearing rather than incidental. The key this handler
/// writes with is the one derived at login from the password in effect *then*.
/// A concurrent password change re-encrypts `config.json` to a new key and
/// revokes every session in one `config_write` critical section, so looking
/// the key up inside the lock is what makes the two mutually exclusive: this
/// handler either gets the lock first (and the password change's `reencrypt`
/// then correctly re-encrypts what was just written) or waits, and by the time
/// it wakes up `revoke_all` has run, its token is gone, and it returns 401
/// instead of overwriting fresh ciphertext with a stale key. Hoisting the
/// lookup back above the lock reintroduces exactly that overwrite: the token
/// was still valid when it was read, so the handler proceeds with a key the
/// stored config is no longer encrypted under, and the config becomes
/// unreadable with the new password. Note this is an ordinary collision (the
/// phone pushing settings while the console changes the password), not an
/// attack that needs a hostile client.
fn handle_put_config(state: &AppState, req: &Request, body: &[u8]) -> Out {
    // Serialize against other `PUT /api/config` calls and against
    // password-change's `reencrypt`/`revoke_all` -- see the doc comment on
    // `AppState::config_write`, and the paragraph above on why the key lookup
    // belongs under this lock.
    let _guard = state.config_write.lock().unwrap();

    let key = match session_token(req).and_then(|t| state.sessions.get_key(&t)) {
        Some(k) => k,
        None => return Out::json(401, json!({"error":"unauthorized"})),
    };
    match serde_json::from_slice::<Value>(body) {
        Ok(Value::Object(_)) => {}
        _ => return Out::json(400, json!({"error":"config must be a JSON object"})),
    }

    let dir = Path::new(&state.cfg.data_dir);
    match config_store::save(dir, &key, body) {
        Ok(()) => Out::json(200, json!({"ok": true})),
        Err(e) => server_error("put config: save", &e),
    }
}

// ── tiny URL helpers ─────────────────────────────────────────────────────────

fn query_get(query: &str, key: &str) -> Option<String> {
    for pair in query.split('&') {
        if let Some((k, v)) = pair.split_once('=') {
            if k == key {
                return Some(url_decode(v));
            }
        }
    }
    None
}

fn url_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'%' if i + 2 < bytes.len() => {
                let hi = (bytes[i + 1] as char).to_digit(16);
                let lo = (bytes[i + 2] as char).to_digit(16);
                if let (Some(h), Some(l)) = (hi, lo) {
                    out.push((h * 16 + l) as u8);
                    i += 3;
                    continue;
                }
                out.push(b'%');
                i += 1;
            }
            b'+' => {
                out.push(b' ');
                i += 1;
            }
            c => {
                out.push(c);
                i += 1;
            }
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn test_state() -> AppState {
        AppState {
            site: static_files::Site::new(Path::new("/nonexistent")),
            cfg: config::Config::default(),
            limiter: Mutex::new(Limiter::new()),
            dav: proxy::agent(),
            backend: None,
            sessions: session::Sessions::new(60),
            admin: Mutex::new(AdminFile {
                v: 1,
                username: "admin".into(),
                password_phc: String::new(),
                key_salt_b64: String::new(),
                is_default: true,
            }),
            config_write: Mutex::new(()),
            metrics: metrics::Metrics::new(std::env::temp_dir().join("wf-main-tests")),
            started: Instant::now(),
        }
    }

    /// The whole service on a real port.
    fn start(state: AppState) -> std::net::SocketAddr {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = l.local_addr().unwrap();
        thread::spawn(move || http::run(l, http::Limits::for_conns(16), Arc::new(state)));
        addr
    }

    /// Send `raw`, never finish it, and read what comes back within 5 seconds.
    fn talk(addr: std::net::SocketAddr, raw: &str) -> String {
        use std::io::Read;
        let mut s = std::net::TcpStream::connect(addr).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        s.write_all(raw.as_bytes()).unwrap();
        let mut buf = [0u8; 4096];
        let n = s.read(&mut buf).expect("no answer while the body was still missing");
        String::from_utf8_lossy(&buf[..n]).into_owned()
    }

    /// Waiting for a body ties up a connection for minutes, so a caller without
    /// a session must be turned away before that wait starts.
    #[test]
    fn a_stranger_is_refused_without_waiting_for_the_body() {
        let addr = start(test_state());
        for (m, p) in [
            ("PUT", "/api/config"),
            ("PUT", "/api/password"),
            ("PROPFIND", "/proxy/dav/x"),
            ("PUT", "/proxy/dav/x"),
        ] {
            let raw = format!("{m} {p} HTTP/1.1\r\nHost: x\r\nContent-Length: 500\r\n\r\n");
            let got = talk(addr, &raw);
            assert!(got.starts_with("HTTP/1.1 401 "), "{m} {p} -> {got}");
        }
    }

    /// Under the password everybody knows, a stranger could point this server at
    /// any address on the network around it and read the answer.
    #[test]
    fn nothing_is_fetched_while_the_password_is_the_default() {
        for (is_default, want) in [(true, "HTTP/1.1 403 "), (false, "HTTP/1.1 409 ")] {
            let mut state = test_state();
            state.cfg.data_dir = "/nonexistent".into();
            state.admin.lock().unwrap().is_default = is_default;
            let token = state.sessions.create([0; 32]);
            let raw = format!("GET /proxy/dav/x HTTP/1.1\r\nHost: x\r\nCookie: ej_session={token}\r\n\r\n");
            let got = talk(start(state), &raw);
            assert!(got.starts_with(want), "is_default={is_default} -> {got}");
        }
    }

    /// The property that matters: the two credential-checking routes are the
    /// ONLY ones in the tight bucket, and every other route -- session-gated
    /// `/api/*`, the health probe, the proxy, and the static build -- is in
    /// one of the separate, looser buckets. If someone widens `"auth"` back
    /// to all of `/api/*`, or folds another route back into it, the
    /// assertions below fail.
    #[test]
    fn credential_routes_are_the_only_tightly_capped_ones() {
        assert_eq!(bucket_for("POST", "/api/session"), ("auth", 10));
        assert_eq!(bucket_for("PUT", "/api/password"), ("auth", 10));

        for (m, p) in [
            ("GET", "/api/config"),
            ("PUT", "/api/config"),
            ("DELETE", "/api/session"), // logout checks a session, not a password
            ("GET", "/api/metrics"),    // an unrouted /api/* path lands here too
            ("GET", "/healthz"),
            ("GET", "/proxy/dav/a/b"),
            ("GET", "/index.html"),
            ("GET", "/"),
        ] {
            let (bucket, limit) = bucket_for(m, p);
            assert_ne!(bucket, "auth", "{m} {p} must not share the login/password budget");
            assert!(limit > 10, "{m} {p} cap {limit} is too tight for normal use");
        }

        // Each of those lands in its own bucket, not lumped together --
        // otherwise a page-load storm could starve the health probe, or
        // static traffic could starve the proxy.
        assert_eq!(bucket_for("GET", "/healthz").0, "healthz");
        // The unauthenticated console page gets its own, deliberately tight
        // bucket -- not the catch-all's 1200/min. It is ~50 KB of compiled-in
        // HTML served with no session, so cheap repetition is pure egress.
        let (cb, cl) = bucket_for("GET", "/admin");
        assert_eq!(cb, "console");
        assert!(cl <= 120, "an unauthenticated 50 KB page must not be cheap to hammer");
        assert_eq!(bucket_for("GET", "/proxy/dav/a/b").0, "proxy");
        assert_eq!(bucket_for("GET", "/index.html").0, "static");
        assert_eq!(bucket_for("GET", "/").0, "static");
        assert_eq!(bucket_for("GET", "/api/config").0, "api");
    }

    /// The wide static bucket is for `GET`s only. An unrouted non-`GET`
    /// (`POST /foo`, `DELETE /foo`, an `OPTIONS` preflight) is answered with a
    /// 404 and nothing legitimate sends any of them -- so they belong in the
    /// tight bucket, not in the 1200/min one a bare `_ =>` catch-all was
    /// handing them.
    #[test]
    fn unrouted_non_get_requests_do_not_get_the_static_budget() {
        for (m, p) in [
            ("POST", "/foo"),
            ("PUT", "/foo"),
            ("DELETE", "/foo"),
            ("OTHER", "/foo"), // OPTIONS/PATCH/... all fold into "OTHER"
            ("OTHER", "/"),
        ] {
            assert_eq!(
                bucket_for(m, p),
                ("other", 60),
                "{m} {p} must not inherit the static bucket"
            );
        }
        // ...while the GET side of the same paths keeps the wide budget.
        assert_eq!(bucket_for("GET", "/foo"), ("static", 1200));
    }

    /// A client must not be able to choose its own bucket: that turns the 10/min
    /// auth bucket (the brute-force defence on the admin password) into no
    /// defence at all.
    #[test]
    fn a_forged_header_cannot_steer_the_bucket() {
        let mut state = test_state();
        state.cfg.trust_proxy_header = true;
        let addr = start(state);
        // Each attempt claims to be someone else, the way a real proxy would
        // hand it over: `real` is what the proxy itself added.
        let codes = |headers: &dyn Fn(u32) -> String| -> Vec<String> {
            (0..12)
                .map(|n| {
                    let h = headers(n);
                    let got = talk(addr, &format!(
                        "POST /api/session HTTP/1.1\r\nHost: x\r\n{h}Connection: close\r\nContent-Length: 2\r\n\r\n{{}}"
                    ));
                    got[9..12].to_string()
                })
                .collect()
        };
        for (what, headers) in [
            ("cloudflare", &(|n| format!("X-Forwarded-For: 1.2.3.{n}, 198.51.100.1\r\nCF-Connecting-IP: 198.51.100.1\r\n")) as &dyn Fn(u32) -> String),
            ("own proxy, made-up CF header", &|n| format!("CF-Connecting-IP: 1.2.3.{n}\r\nX-Forwarded-For: 198.51.100.2\r\n")),
            ("proxy that adds a line of its own", &|n| format!("X-Forwarded-For: 1.2.3.{n}\r\nX-Forwarded-For: 198.51.100.3\r\n")),
            ("one IPv6 household", &|n| format!("X-Forwarded-For: 2001:db8:1:2::{n:x}\r\n")),
        ] {
            let got = codes(headers);
            assert!(got[..10].iter().all(|c| c == "400") && got[10] == "429" && got[11] == "429", "{what}: {got:?}");
        }
    }

    /// On the LAN the page is plain http and `Secure` would make the browser drop
    /// the cookie. Behind an https proxy, leaving it out sends the session in the
    /// clear the first time someone types the address without `https://`.
    #[test]
    fn the_cookie_is_secure_over_https_and_lasts_as_long_as_the_session() {
        let login = "{\"username\":\"admin\",\"password\":\"admin\"}";
        for (trust, proto, want) in [
            (true, "X-Forwarded-Proto: https\r\n", true),
            (true, "X-Forwarded-Proto: http\r\n", false),
            (true, "", false),
            (false, "X-Forwarded-Proto: https\r\n", false),
        ] {
            let mut state = test_state();
            state.cfg.trust_proxy_header = trust;
            {
                let mut admin = state.admin.lock().unwrap();
                admin.password_phc = auth::hash_password(b"admin").unwrap();
                admin.key_salt_b64 = auth::new_salt_b64();
            }
            let addr = start(state);
            let got = talk(addr, &format!(
                "POST /api/session HTTP/1.1\r\nHost: x\r\n{proto}Connection: close\r\nContent-Length: {}\r\n\r\n{login}",
                login.len()
            ));
            let cookie = got.lines().find(|l| l.starts_with("Set-Cookie: ")).expect("logged in");
            assert!(cookie.contains("HttpOnly; SameSite=Strict"), "{cookie}");
            assert_eq!(cookie.contains("; Secure"), want, "trust={trust} {proto:?}");

            // Opening the page again extends the session, and the cookie with it.
            let token = cookie.split(['=', ';']).nth(1).unwrap();
            let again = talk(addr, &format!(
                "GET /api/config HTTP/1.1\r\nHost: x\r\n{proto}Authorization: Bearer {token}\r\nConnection: close\r\n\r\n"
            ));
            assert!(again.contains(cookie), "{again}");
        }
        let got = talk(start(test_state()), "GET /api/config HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
        assert!(got.starts_with("HTTP/1.1 401") && !got.contains("Set-Cookie"), "{got}");
    }

    #[test]
    fn the_reported_address_is_the_last_public_one() {
        let ip = |cf: &str, xff: &str| {
            let split = |s: &'static str| s.split(',').collect::<Vec<_>>();
            let (cf, xff) = (cf.to_string().leak(), xff.to_string().leak());
            forwarded_client_ip(&split(cf), &split(xff)).map(household)
        };
        for (cf, xff, want) in [
            ("", "198.51.100.9", Some("198.51.100.9")),
            // Edge, then an internal proxy.
            ("", "1.2.3.4, 203.0.113.7, 10.0.0.2", Some("203.0.113.7")),
            // Cloudflare tunnel, then our own proxy that only sees the tunnel.
            (" 203.0.113.7 ", "172.18.0.3", Some("203.0.113.7")),
            ("203.0.113.7", "", Some("203.0.113.7")),
            ("", "192.168.1.8, 10.0.0.9", Some("192.168.1.8")),
            ("", "::ffff:203.0.113.7", Some("203.0.113.7")),
            ("", "junk, 198.51.100.9,", Some("198.51.100.9")),
            // Nothing usable: the socket address decides, not an empty key
            // shared by everyone.
            ("", " , ", None),
            ("junk", "unknown", None),
        ] {
            assert_eq!(ip(cf, xff).as_deref(), want, "{cf:?} {xff:?}");
        }
    }

    /// The whole server moves over HTTP: the backend's refusal leaves this
    /// side alone, and after a good import only the old password works.
    #[test]
    fn a_whole_server_is_exported_and_imported() {
        use std::io::Read;
        // Whatever it is sent, the fake backend answers with this.
        fn backend(status: &'static str, body: &'static str) -> backend::Backend {
            let l = TcpListener::bind("127.0.0.1:0").unwrap();
            let url = format!("http://{}", l.local_addr().unwrap());
            thread::spawn(move || {
                for s in l.incoming() {
                    let mut s = s.unwrap();
                    let mut got = Vec::new();
                    let mut buf = [0u8; 65536];
                    // Read the whole request before answering it.
                    loop {
                        let n = s.read(&mut buf).unwrap();
                        got.extend_from_slice(&buf[..n]);
                        let text = String::from_utf8_lossy(&got);
                        let Some(head) = text.find("\r\n\r\n") else { continue };
                        let want = text[..head]
                            .lines()
                            .find_map(|l| l.to_ascii_lowercase().strip_prefix("content-length: ").map(str::to_owned))
                            .map_or(0, |v| v.parse::<usize>().unwrap());
                        if n == 0 || got.len() >= head + 4 + want {
                            break;
                        }
                    }
                    write!(s, "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len())
                        .unwrap();
                }
            });
            backend::Backend::new(url, "t".into())
        }

        // A server in its own data directory, logged in, with `password`.
        fn server(dir: &Path, password: &[u8], b: backend::Backend) -> (std::net::SocketAddr, String) {
            let mut a = admin_file::load_or_init(dir).unwrap();
            a.password_phc = auth::hash_password(password).unwrap();
            a.is_default = false;
            admin_file::save(dir, &a).unwrap();
            let mut state = test_state();
            state.cfg.data_dir = dir.to_str().unwrap().into();
            state.admin = Mutex::new(a);
            state.backend = Some(b);
            let token = state.sessions.create([0; 32]);
            (start(state), token)
        }

        // Status line, headers and body of one request.
        fn call(addr: std::net::SocketAddr, head: &str, token: &str, body: &[u8]) -> (String, Vec<u8>) {
            let mut s = std::net::TcpStream::connect(addr).unwrap();
            s.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
            let head = format!(
                "{head} HTTP/1.1\r\nHost: x\r\nCookie: ej_session={token}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            s.write_all(head.as_bytes()).unwrap();
            s.write_all(body).unwrap();
            let mut got = Vec::new();
            s.read_to_end(&mut got).unwrap();
            let split = got.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
            (String::from_utf8_lossy(&got[..split]).into_owned(), got[split + 4..].to_vec())
        }

        let (from, to) = (testdir::TestDir::new(), testdir::TestDir::new());
        let (old, token) = server(&from, b"old server password", backend("200 OK", r#"{"leaderboard":{}}"#));
        let (head, package) = call(old, "GET /api/export-all", &token, b"");
        assert!(head.starts_with("HTTP/1.1 200") && head.contains("explore-journal-all.json"), "{head}");
        let doc: Value = serde_json::from_slice(&package).unwrap();
        assert_eq!(doc["backend"], json!({"leaderboard": {}}));

        // The backend says no: nothing here changes, the session stays.
        let refusal = backend("400 Bad Request", r#"{"error":"leaderboard: pins invalid"}"#);
        let (new, token) = server(&to, b"new server password", refusal);
        let (head, body) = call(new, "PUT /api/import-all", &token, &package);
        assert!(head.starts_with("HTTP/1.1 400"), "{head}");
        assert!(String::from_utf8_lossy(&body).contains("pins invalid"));
        let kept = admin_file::load_or_init(&to).unwrap();
        assert!(auth::verify_password(&kept.password_phc, b"new server password"));

        let (new, token) = server(&to, b"new server password", backend("200 OK", r#"{"imported":["leaderboard"]}"#));
        let (head, body) = call(new, "PUT /api/import-all", &token, &package);
        assert!(head.starts_with("HTTP/1.1 200") && head.contains("Max-Age=0"), "{head}");
        assert_eq!(serde_json::from_slice::<Value>(&body).unwrap(), json!({"ok": true, "backend": "imported"}));
        let (head, _) = call(new, "GET /api/metrics", &token, b"");
        assert!(head.starts_with("HTTP/1.1 401"), "the old session must be gone: {head}");
        let login = |p: &str| {
            let body = format!(r#"{{"username":"admin","password":"{p}"}}"#);
            call(new, "POST /api/session", "", body.as_bytes()).0
        };
        assert!(login("new server password").starts_with("HTTP/1.1 401"));
        assert!(login("old server password").starts_with("HTTP/1.1 200"));
    }

    /// The console learns the version from the backend, gets only the two keys
    /// it shows, and is never held up or broken by a backend that isn't there.
    #[test]
    fn metrics_carry_the_backend_version_and_update_only() {
        use std::io::Read;
        // Answers every request with `reply`; `None` accepts and stays silent.
        fn fake(reply: Option<(&'static str, &'static str)>) -> String {
            let l = TcpListener::bind("127.0.0.1:0").unwrap();
            let url = format!("http://{}", l.local_addr().unwrap());
            thread::spawn(move || {
                let mut held = Vec::new();
                for s in l.incoming() {
                    let mut s = s.unwrap();
                    let _ = s.read(&mut [0u8; 4096]).unwrap();
                    match reply {
                        Some((status, body)) => write!(
                            s,
                            "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                            body.len()
                        )
                        .unwrap(),
                        None => held.push(s),
                    }
                }
            });
            url
        }
        // The metrics document of a server whose backend is at `url`.
        fn metrics_of(url: String) -> Value {
            let mut state = test_state();
            state.backend = Some(backend::Backend::new(url, "t".into()));
            let token = state.sessions.create([0; 32]);
            let mut s = std::net::TcpStream::connect(start(state)).unwrap();
            s.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
            write!(
                s,
                "GET /api/metrics HTTP/1.1\r\nHost: x\r\nCookie: ej_session={token}\r\nConnection: close\r\n\r\n"
            )
            .unwrap();
            let mut got = String::new();
            s.read_to_string(&mut got).unwrap();
            assert!(got.starts_with("HTTP/1.1 200"), "{got}");
            let doc: Value = serde_json::from_str(got.split_once("\r\n\r\n").unwrap().1).unwrap();
            assert!(doc["is_default_password"].is_boolean() && doc["requests"].is_u64(), "{doc}");
            doc
        }

        let full = r#"{"uptimeSec":5,"rssMb":40,"modules":{"group":{"rooms":1}},
            "version":{"version":"2.0.0","build":100},
            "update":{"available":true,"version":"2.1.0","build":200,"checkedAt":1,"how":"x"}}"#;
        assert_eq!(
            metrics_of(fake(Some(("200 OK", full))))["backend_status"],
            json!({
                "version": {"version": "2.0.0", "build": 100},
                "update": {"available": true, "version": "2.1.0", "build": 200, "checkedAt": 1, "how": "x"},
            })
        );
        // A backend from before these fields.
        assert_eq!(
            metrics_of(fake(Some(("200 OK", r#"{"uptimeSec":5}"#))))["backend_status"],
            json!({"version": null, "update": null})
        );

        // Nobody listening, an error, nonsense, and one that never answers.
        let closed = {
            let l = TcpListener::bind("127.0.0.1:0").unwrap();
            format!("http://{}", l.local_addr().unwrap())
        };
        for url in [
            closed,
            fake(Some(("500 Internal Server Error", r#"{"version":1}"#))),
            fake(Some(("200 OK", "not json"))),
            fake(None),
        ] {
            let began = Instant::now();
            let doc = metrics_of(url);
            assert!(doc.as_object().unwrap().contains_key("backend_status"), "{doc}");
            assert_eq!(doc["backend_status"], Value::Null);
            assert!(began.elapsed() < Duration::from_secs(5), "{:?}", began.elapsed());
        }
    }

    /// Buckets must not share a counter: spending one to exhaustion has to
    /// leave the others untouched. This is what keeps a config-polling client
    /// from locking the admin out of the login form.
    #[test]
    fn exhausting_one_bucket_leaves_the_others_alone() {
        let state = test_state();

        // Drain "api" completely.
        for _ in 0..120 {
            assert!(allow(&state, "1.2.3.4", "api", 120));
        }
        assert!(!allow(&state, "1.2.3.4", "api", 120), "api bucket should be spent");

        // Login still works for that same IP...
        assert!(allow(&state, "1.2.3.4", "auth", 10), "auth budget must be independent");
        // ...and a different IP is unaffected in the drained bucket.
        assert!(allow(&state, "5.6.7.8", "api", 120), "buckets must be per-IP");
    }

    /// A cold Flutter web load alone is 20-30 requests; this pins the
    /// concrete number the static bucket must absorb without a 429. Against
    /// the old shared `("other", 60)` bucket this passes too in isolation
    /// (40 < 60) -- what actually catches a regression back to a shared
    /// bucket is the end-to-end script, which runs this alongside the other
    /// static-serving checks on the same IP; see its own notes on why.
    #[test]
    fn forty_consecutive_static_requests_are_not_rate_limited() {
        let state = test_state();
        let (bucket, limit) = bucket_for("GET", "/index.html");
        assert_eq!(bucket, "static");
        for i in 0..40 {
            assert!(allow(&state, "9.9.9.9", bucket, limit), "request {i} should not be limited");
        }
    }

    /// Without eviction, a table entry is only ever reset in place once its
    /// window passes -- never removed -- so distinct keys accumulate for as
    /// long as the process runs (see `allow`'s doc comment on
    /// `X-Forwarded-For` under `EJ_TRUST_PROXY=1`). This drives `sweep_expired`
    /// directly rather than through `allow`, so it can simulate "long after"
    /// by constructing a later `Instant` instead of waiting on the real clock.
    #[test]
    fn limiter_table_is_swept_once_windows_elapse() {
        let mut m: HashMap<String, (Instant, u32)> = HashMap::new();
        let base = Instant::now();
        for i in 0..500 {
            m.insert(format!("ip-{i}|static"), (base, 1));
        }
        assert_eq!(m.len(), 500);

        // Sweeping before the window has elapsed must not touch anything --
        // otherwise this test would pass even with a sweep that just clears
        // the whole table unconditionally.
        sweep_expired(&mut m, base, LIMITER_WINDOW);
        assert_eq!(m.len(), 500, "entries still inside their window must survive a sweep");

        let later = base + LIMITER_WINDOW + Duration::from_secs(1);
        sweep_expired(&mut m, later, LIMITER_WINDOW);
        assert_eq!(m.len(), 0, "entries whose window fully elapsed must be swept");
    }

    /// Build a limiter state that a sweep *should* act on: `n` keys whose
    /// windows elapsed long ago, and a `last_sweep` far enough back that the
    /// interval gate is open. Returns `false` if this platform can't construct
    /// a past `Instant`, in which case the caller skips rather than asserting
    /// on a state it failed to set up.
    fn backdate_limiter(state: &AppState, n: usize, stamp_last_sweep_in_the_past: bool) -> bool {
        let Some(long_ago) = Instant::now().checked_sub(Duration::from_secs(120)) else {
            return false;
        };
        let mut l = state.limiter.lock().unwrap();
        for i in 0..n {
            l.counters.insert(format!("10.0.{}.{}|static", i / 250, i % 250), (long_ago, 1));
        }
        if stamp_last_sweep_in_the_past {
            l.last_sweep = long_ago;
        }
        true
    }

    /// `limiter_table_is_swept_once_windows_elapse` drives `sweep_expired`
    /// directly, so it proves the sweep *function* works while saying nothing
    /// about whether anything calls it -- deleting the call in `allow`
    /// outright leaves it green. This one goes through `allow`, which is the
    /// only thing that ever triggers eviction in production.
    #[test]
    fn allow_evicts_expired_entries_when_the_table_is_large() {
        let state = test_state();
        if !backdate_limiter(&state, 600, true) {
            eprintln!(
                "SKIP allow_evicts_expired_entries_when_the_table_is_large: \
                 Instant::checked_sub returned None on this platform, so a limiter \
                 state with elapsed windows cannot be constructed without sleeping \
                 for a real minute"
            );
            return;
        }

        assert!(allow(&state, "9.9.9.9", "static", 1200));

        let n = state.limiter.lock().unwrap().counters.len();
        assert_eq!(
            n, 1,
            "allow must evict the 600 elapsed entries and keep only the new one, got {n}"
        );
    }

    /// The other half of the eviction contract: a sweep that just ran must
    /// not run again on the next request merely because the table is still
    /// over the size threshold. Without the interval gate, a caller who mints
    /// enough distinct `X-Forwarded-For` values inside one window makes every
    /// later request re-scan a table where nothing is evictable yet -- an
    /// unauthenticated way to turn `allow` into an O(n) scan under the global
    /// mutex. Here the entries ARE evictable and the sweep still must not
    /// run, which is what pins the gate rather than the size check.
    #[test]
    fn allow_does_not_sweep_twice_within_the_interval() {
        let state = test_state();
        if !backdate_limiter(&state, 600, false) {
            eprintln!(
                "SKIP allow_does_not_sweep_twice_within_the_interval: \
                 Instant::checked_sub returned None on this platform"
            );
            return;
        }
        // `test_state` stamped `last_sweep` at construction, i.e. just now.
        assert!(allow(&state, "9.9.9.9", "static", 1200));

        let n = state.limiter.lock().unwrap().counters.len();
        assert_eq!(
            n, 601,
            "a sweep ran again inside LIMITER_MIN_SWEEP_INTERVAL; the table size \
             threshold alone does not bound how often the O(n) scan happens (got {n})"
        );
    }

    /// `NotConfigured` may only answer with the setup page for requests that
    /// are asking for a page. Everything a Flutter build fetches by filename
    /// -- above all `version.json`, which the installed service worker polls
    /// to discover new deploys -- has to get a 404 instead of 200 HTML.
    #[test]
    fn only_page_requests_get_the_setup_html() {
        for p in ["/", "/settings/sync", "/deep/link"] {
            assert!(static_files::expects_a_page(p), "{p} is a page request");
        }
        for p in [
            "/version.json",
            "/flutter_service_worker.js",
            "/canvaskit/canvaskit.wasm",
            "/assets/AssetManifest.bin.json",
            "/favicon.png",
        ] {
            assert!(!static_files::expects_a_page(p), "{p} is an asset, not a page");
        }
    }
}
