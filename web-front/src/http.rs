//! HTTP/1.1 服务端：每条连接一个线程，慢的人只占住自己那一个。
//!
//! 自己写而不用现成的同步库，为的是把下面几条都管住——对外开着的端口，少一条就能被几个
//! 网不好的手机（或一个故意的人）拖垮：
//!
//!   * 连接有总数上限；满了先请走让我们等得最久的那条（没说话的、正文说好了不来的、回答
//!     送到门口不收的），而不是把新来的人关在门外。
//!   * 大响应另有名额（总数、每个访客各一个），占满了也还有连接留给登录、接口和健康检查。
//!   * 读请求头、读正文、写响应都有时限；一直发不动、或慢得离谱的会被断开。
//!   * 请求头有长度上限；同时带两种长度写法的请求一律拒绝，不给前面的反代留下歧义。
//!   * 接受连接出错（比如文件描述符用完）只是歇一下再来，不会从此不再接客。
//!
//! 大响应边读边发，内存里只有一小块；文件有多大都一样。

use std::collections::{BTreeMap, HashMap};
use std::fs::File;
use std::io::{self, ErrorKind, Read, Write};
use std::net::{IpAddr, Shutdown, TcpListener, TcpStream};
use std::os::fd::AsRawFd;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// 请求行加请求头一共能有多长。浏览器带着 cookie 也就 1–2 KB。
const MAX_HEAD: usize = 16 << 10;
const MAX_HEADERS: usize = 64;

/// 正文超过这么多就算大响应，要占名额。以下的基本一次就进了内核的发送缓冲，不会卡住线程。
const BULK_BYTES: u64 = 16 << 10;

/// 边读边发时每次搬多少。
const COPY_CHUNK: usize = 64 << 10;

/// 内核里最多替一条连接攒多少还没发出去的数据。默认能攒到 4 MB，几十个只收不确认的
/// 连接就是几百兆内核内存。
const UNSENT_LIMIT: libc::c_int = 128 << 10;

/// 每条连接的线程栈。默认 2 MB 只是地址空间，写小一点是为了连接多的时候不至于撞上
/// 容器的虚拟内存限制。
const STACK: usize = 512 << 10;

#[derive(Clone, Debug)]
pub struct Limits {
    /// 同时最多多少条连接。
    pub conns: usize,
    /// 同时最多多少个大响应。
    pub bulk: usize,
    /// 同一个访客同时最多多少个大响应。
    pub bulk_per_client: usize,
    /// 空闲的连接留多久。要比前面的反代留得久（cloudflared 90 秒，Caddy 2 分钟）：由这边
    /// 先关的话，正好赶上反代拿这条连接发下一个请求，那个请求就丢了。
    pub idle: Duration,
    /// 从第一个字节算起，多久之内要把请求头发完。
    pub head: Duration,
    /// 多久收不到一个字节、或者一块（`COPY_CHUNK`）发不出去，就断开。断过网的连接，TCP 自己
    /// 重发的间隔一直翻倍，网好了可能还要再等同样久才动，所以要留得长。
    pub stall: Duration,
    /// 过了 `grace` 之后，平均每秒至少要走这么多字节。
    pub min_rate: u64,
    pub grace: Duration,
}

impl Limits {
    pub fn for_conns(conns: usize) -> Limits {
        Limits {
            conns,
            bulk: (conns * 3 / 4).max(1),
            bulk_per_client: (conns / 5).max(1),
            idle: Duration::from_secs(125),
            head: Duration::from_secs(30),
            stall: Duration::from_secs(180),
            min_rate: 1024,
            grace: Duration::from_secs(120),
        }
    }
}

pub enum Body {
    Bytes(Vec<u8>),
    /// 文件里的一段：`File` 已经停在开头，从那里发这么多字节。
    File(File, u64),
    /// 边来边发。知道总长就带 `Content-Length`，不知道就分块。
    Stream(Box<dyn Read + Send>, Option<u64>),
}

impl Body {
    fn len(&self) -> Option<u64> {
        match self {
            Body::Bytes(b) => Some(b.len() as u64),
            Body::File(_, n) => Some(*n),
            Body::Stream(_, n) => *n,
        }
    }
}

/// 一份完整的响应。
pub struct Out {
    pub status: u16,
    pub content_type: String,
    pub body: Body,
    pub extra: Vec<(String, String)>,
}

impl Out {
    pub fn new(status: u16, content_type: &str, body: Body) -> Out {
        Out {
            status,
            content_type: content_type.into(),
            body,
            extra: Vec::new(),
        }
    }

    pub fn bytes(status: u16, content_type: &str, body: Vec<u8>) -> Out {
        Out::new(status, content_type, Body::Bytes(body))
    }

    pub fn json(status: u16, v: serde_json::Value) -> Out {
        Out::bytes(
            status,
            "application/json; charset=utf-8",
            serde_json::to_vec(&v).unwrap_or_default(),
        )
    }

    pub fn with(mut self, k: &str, v: &str) -> Out {
        self.extra.push((k.to_string(), v.to_string()));
        self
    }
}

pub trait Service: Send + Sync + 'static {
    fn handle(&self, req: &mut Request) -> Out;
    /// 一份响应发完（或发到一半断了）之后调一次，`bytes` 是真正写出去的正文长度。
    fn sent(&self, req: &Request, status: u16, bytes: u64);
}

pub struct Request<'a> {
    /// 原样大写，不认识的方法也保留自己的名字。
    pub method: String,
    pub target: String,
    pub headers: Vec<(String, String)>,
    pub peer: Option<IpAddr>,
    /// 这个请求算在谁头上。处理函数填（要看反代头），大响应按它分名额。
    pub client: String,
    http11: bool,
    framing: Framing,
    conn: &'a mut Conn,
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Framing {
    None,
    Length(u64),
    Chunked,
}

#[derive(Debug, PartialEq)]
pub enum BodyError {
    TooLarge,
    /// 断了、超时、或者分块写得不对。
    Broken,
}

impl Request<'_> {
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case(name))
            .map(|(_, v)| v.as_str())
    }

    /// 把正文读完，超过 `cap` 就停。没有调用过的话，这条连接答完就关（正文还堵在里面，
    /// 不能当成下一个请求的开头）。
    pub fn read_body(&mut self, cap: u64) -> Result<Vec<u8>, BodyError> {
        let framing = std::mem::replace(&mut self.framing, Framing::None);
        let out = self.read_framed(framing, cap);
        if out.is_err() {
            self.framing = framing;
        }
        out
    }

    fn read_framed(&mut self, framing: Framing, cap: u64) -> Result<Vec<u8>, BodyError> {
        if framing == Framing::None {
            return Ok(Vec::new());
        }
        if let Framing::Length(n) = framing {
            if n > cap {
                return Err(BodyError::TooLarge);
            }
        }
        if self.http11
            && self
                .header("Expect")
                .is_some_and(|v| v.eq_ignore_ascii_case("100-continue"))
        {
            (&*self.conn.stream)
                .write_all(b"HTTP/1.1 100 Continue\r\n\r\n")
                .map_err(|_| BodyError::Broken)?;
        }
        let _waiting = self.conn.waiting();
        let start = Instant::now();
        let mut body = Vec::new();
        match framing {
            Framing::None => {}
            Framing::Length(n) => self.conn.take_exact(n, &mut body, start)?,
            Framing::Chunked => loop {
                let line = self.conn.line(start)?;
                let size = line.split(';').next().unwrap_or("").trim();
                if size.is_empty() || size.len() > 8 || !size.bytes().all(|b| b.is_ascii_hexdigit())
                {
                    return Err(BodyError::Broken);
                }
                let n = u64::from_str_radix(size, 16).map_err(|_| BodyError::Broken)?;
                if n == 0 {
                    // 尾部字段用不上，读到空行为止。
                    while !self.conn.line(start)?.is_empty() {}
                    break;
                }
                if body.len() as u64 + n > cap {
                    return Err(BodyError::TooLarge);
                }
                self.conn.take_exact(n, &mut body, start)?;
                if !self.conn.line(start)?.is_empty() {
                    return Err(BodyError::Broken);
                }
            },
        }
        Ok(body)
    }
}

/// 一条连接：收到但还没用掉的字节在 `buf[pos..]`。
struct Conn {
    stream: Arc<TcpStream>,
    buf: Vec<u8>,
    pos: usize,
    shared: Arc<Shared>,
}

impl Conn {
    /// 从现在起在等对方：连接满了可以先请它走。放手（drop）就不算了。
    fn waiting(&self) -> Waiting {
        let mut t = self.shared.table.lock().unwrap();
        let id = t.next;
        t.next += 1;
        t.waiting.insert(id, self.stream.clone());
        Waiting(self.shared.clone(), id)
    }

    fn pending(&self) -> &[u8] {
        &self.buf[self.pos..]
    }

    fn consume(&mut self, n: usize) {
        self.pos += n;
        if self.pos == self.buf.len() {
            self.buf.clear();
            self.pos = 0;
        }
    }

    /// 再收一点，最迟等到 `deadline`。返回 0 表示对方关了。
    fn fill(&mut self, deadline: Instant) -> io::Result<usize> {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return Err(ErrorKind::TimedOut.into());
        }
        self.stream.set_read_timeout(Some(left))?;
        if self.pos > 0 {
            self.buf.drain(..self.pos);
            self.pos = 0;
        }
        let mut tmp = [0u8; 8 << 10];
        loop {
            match (&*self.stream).read(&mut tmp) {
                Ok(n) => {
                    self.buf.extend_from_slice(&tmp[..n]);
                    return Ok(n);
                }
                Err(e) if e.kind() == ErrorKind::Interrupted => {}
                Err(e) => return Err(e),
            }
        }
    }

    /// 收正文时的时限：每次最多等 `stall`，整体不低于 `min_rate`。
    fn fill_body(&mut self, start: Instant, got: u64) -> Result<(), BodyError> {
        let limits = &self.shared.limits;
        let floor = start + limits.grace + Duration::from_secs(got / limits.min_rate.max(1));
        let deadline = floor.min(Instant::now() + limits.stall);
        match self.fill(deadline) {
            Ok(n) if n > 0 => Ok(()),
            _ => Err(BodyError::Broken),
        }
    }

    fn take_exact(&mut self, n: u64, out: &mut Vec<u8>, start: Instant) -> Result<(), BodyError> {
        let mut left = n as usize;
        while left > 0 {
            if self.pending().is_empty() {
                self.fill_body(start, out.len() as u64)?;
            }
            let take = left.min(self.pending().len());
            out.extend_from_slice(&self.buf[self.pos..self.pos + take]);
            self.consume(take);
            left -= take;
        }
        Ok(())
    }

    /// 分块编码里的一行，不含换行。只认 CRLF：单独一个 LF 有的反代当换行、有的当内容。
    fn line(&mut self, start: Instant) -> Result<String, BodyError> {
        loop {
            if let Some(i) = self.pending().iter().position(|&b| b == b'\n') {
                let line = self.pending()[..i].strip_suffix(b"\r").ok_or(BodyError::Broken)?;
                let line = String::from_utf8_lossy(line).into_owned();
                self.consume(i + 1);
                return Ok(line);
            }
            if self.pending().len() > 1024 {
                return Err(BodyError::Broken);
            }
            self.fill_body(start, 0)?;
        }
    }
}

struct Head {
    method: String,
    target: String,
    headers: Vec<(String, String)>,
    http11: bool,
    framing: Framing,
    keep_alive: bool,
}

/// `Ok(None)` 表示还没收全；`Err` 是该回的状态码。
fn parse_head(buf: &[u8]) -> Result<Option<(Head, usize)>, u16> {
    let mut slots = [httparse::EMPTY_HEADER; MAX_HEADERS];
    let mut r = httparse::Request::new(&mut slots);
    let used = match r.parse(buf) {
        Ok(httparse::Status::Complete(n)) => n,
        Ok(httparse::Status::Partial) => return Ok(None),
        Err(httparse::Error::TooManyHeaders) => return Err(431),
        Err(_) => return Err(400),
    };
    let http11 = r.version == Some(1);
    let headers: Vec<(String, String)> = r
        .headers
        .iter()
        .map(|h| {
            (
                h.name.to_string(),
                String::from_utf8_lossy(h.value).into_owned(),
            )
        })
        .collect();
    let all = |name: &str| -> Vec<&str> {
        headers
            .iter()
            .filter(|(k, _)| k.eq_ignore_ascii_case(name))
            .map(|(_, v)| v.as_str())
            .collect()
    };

    // 两种长度写法同时出现、或者重复出现，前面的反代和这里可能各信一个，后半截正文就会被
    // 当成下一个请求。正常客户端不会这么发，直接拒绝。
    let (te, cl) = (all("Transfer-Encoding"), all("Content-Length"));
    let framing = match (te.as_slice(), cl.as_slice()) {
        ([], []) => Framing::None,
        ([], [n]) => {
            if n.is_empty() || n.len() > 18 || !n.bytes().all(|b| b.is_ascii_digit()) {
                return Err(400);
            }
            match n.parse() {
                Ok(0) => Framing::None,
                Ok(n) => Framing::Length(n),
                Err(_) => return Err(400),
            }
        }
        ([one], []) if http11 && one.eq_ignore_ascii_case("chunked") => Framing::Chunked,
        _ => return Err(400),
    };
    if http11 && all("Host").len() != 1 {
        return Err(400);
    }
    let close = all("Connection")
        .iter()
        .flat_map(|v| v.split(','))
        .any(|t| t.trim().eq_ignore_ascii_case("close"));

    let raw = r.path.unwrap_or("/");
    // `GET http://主机/路径` 也是合法写法，主机那段用不上。
    let target = match raw.split_once("://") {
        Some((scheme, rest)) if !scheme.contains(['/', '?']) => match rest.find('/') {
            Some(i) => &rest[i..],
            None => "/",
        },
        _ => raw,
    };
    Ok(Some((
        Head {
            method: r.method.unwrap_or("").to_ascii_uppercase(),
            target: target.to_string(),
            http11,
            framing,
            keep_alive: http11 && !close,
            headers,
        },
        used,
    )))
}

/// 所有连接共用的账本。
#[derive(Default)]
struct Table {
    conns: usize,
    bulk: usize,
    bulk_by_client: HashMap<String, usize>,
    /// 正等着对方的连接，序号小的等得久。大响应不在里面，它们有自己的名额。
    waiting: BTreeMap<u64, Arc<TcpStream>>,
    next: u64,
}

struct Shared {
    limits: Limits,
    table: Mutex<Table>,
}

impl Shared {
    fn admit(&self) -> bool {
        let mut t = self.table.lock().unwrap();
        if t.conns >= self.limits.conns {
            // 关掉它，那边的线程读到结尾自己会退出来还名额；这里不等，超出的只有这一条。
            match t.waiting.pop_first() {
                Some((_, s)) => {
                    let _ = s.shutdown(Shutdown::Both);
                }
                None => return false,
            }
        }
        t.conns += 1;
        true
    }

    fn crowded(&self) -> bool {
        self.table.lock().unwrap().conns > self.limits.conns / 4 * 3
    }
}

/// 名额用完即还，中途从哪条路退出都一样。
struct ConnSlot(Arc<Shared>);
impl Drop for ConnSlot {
    fn drop(&mut self) {
        self.0.table.lock().unwrap().conns -= 1;
    }
}

struct Waiting(Arc<Shared>, u64);
impl Drop for Waiting {
    fn drop(&mut self) {
        self.0.table.lock().unwrap().waiting.remove(&self.1);
    }
}

struct BulkSlot<'a>(&'a Shared, String);
impl<'a> BulkSlot<'a> {
    fn take(shared: &'a Shared, client: &str) -> Option<BulkSlot<'a>> {
        let mut t = shared.table.lock().unwrap();
        let mine = t.bulk_by_client.get(client).copied().unwrap_or(0);
        if t.bulk >= shared.limits.bulk || mine >= shared.limits.bulk_per_client {
            return None;
        }
        t.bulk += 1;
        t.bulk_by_client.insert(client.to_string(), mine + 1);
        Some(BulkSlot(shared, client.to_string()))
    }
}
impl Drop for BulkSlot<'_> {
    fn drop(&mut self) {
        let mut t = self.0.table.lock().unwrap();
        t.bulk -= 1;
        if let Some(n) = t.bulk_by_client.get_mut(&self.1) {
            *n -= 1;
            if *n == 0 {
                t.bulk_by_client.remove(&self.1);
            }
        }
    }
}

/// 一直接受连接，不返回。
pub fn run<S: Service>(listener: TcpListener, limits: Limits, service: Arc<S>) -> ! {
    let shared = Arc::new(Shared {
        limits,
        table: Mutex::new(Table::default()),
    });
    loop {
        let (stream, peer) = match listener.accept() {
            Ok(x) => x,
            Err(e) => {
                // 描述符用完、对方在握手后立刻走了……都是一时的。
                eprintln!("WARN: accept: {e}");
                thread::sleep(Duration::from_millis(100));
                continue;
            }
        };
        if !shared.admit() {
            let _ = stream.set_write_timeout(Some(Duration::from_millis(100)));
            let _ = (&stream).write_all(
                b"HTTP/1.1 503 Service Unavailable\r\nRetry-After: 5\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            );
            continue;
        }
        let slot = ConnSlot(shared.clone());
        let service = service.clone();
        let spawned = thread::Builder::new().stack_size(STACK).spawn(move || {
            connection(slot.0.clone(), &*service, stream, Some(peer.ip()));
            drop(slot);
        });
        if let Err(e) = spawned {
            eprintln!("WARN: spawn: {e}");
        }
    }
}

fn connection<S: Service>(shared: Arc<Shared>, service: &S, stream: TcpStream, peer: Option<IpAddr>) {
    // 不开的话，超过一个包的小响应，尾巴要等对方确认了前一个包才发：高延迟下白等一个来回。
    let _ = stream.set_nodelay(true);
    let _ = stream.set_write_timeout(Some(shared.limits.stall));
    unsafe {
        libc::setsockopt(
            stream.as_raw_fd(),
            libc::IPPROTO_TCP,
            libc::TCP_NOTSENT_LOWAT,
            &UNSENT_LIMIT as *const libc::c_int as *const libc::c_void,
            std::mem::size_of::<libc::c_int>() as libc::socklen_t,
        );
    }
    let mut conn = Conn {
        stream: Arc::new(stream),
        buf: Vec::new(),
        pos: 0,
        shared: shared.clone(),
    };
    loop {
        let head = match read_head(&mut conn) {
            Ok(Some(h)) => h,
            Ok(None) => return,
            Err(status) => {
                let out = Out::bytes(status, "text/plain; charset=utf-8", Vec::new());
                let _ = send(&shared.limits, &conn.stream, out, false, false, true);
                linger(&conn);
                return;
            }
        };
        let is_head = head.method == "HEAD";
        let mut req = Request {
            method: head.method,
            target: head.target,
            headers: head.headers,
            peer,
            client: String::new(),
            http11: head.http11,
            framing: head.framing,
            conn: &mut conn,
        };
        let mut out = service.handle(&mut req);

        let big = !is_head && out.body.len().is_none_or(|n| n > BULK_BYTES);
        let slot = if big { BulkSlot::take(&shared, &req.client) } else { None };
        if big && slot.is_none() {
            out = Out::json(503, serde_json::json!({"error":"busy"})).with("Retry-After", "5");
        }
        // 正文没读完，剩下的字节不能当成下一个请求。
        let unread = req.framing != Framing::None;
        let keep = head.keep_alive && !unread && !shared.crowded();
        let status = out.status;
        // 小响应一次就进了内核，卡得住的只有连发一堆请求却不收回答的人。
        let waiting = slot.is_none().then(|| req.conn.waiting());
        let (bytes, ok) = send(&shared.limits, &req.conn.stream, out, is_head, keep, req.http11);
        drop((slot, waiting));
        service.sent(&req, status, bytes);
        if !ok {
            return;
        }
        if !keep {
            linger(&conn);
            return;
        }
    }
}

/// 等下一个请求并读完它的头。`Ok(None)` 是该安静地关掉：对方走了、空闲太久、半天说不完。
fn read_head(conn: &mut Conn) -> Result<Option<Head>, u16> {
    let _waiting = conn.waiting();
    let (idle, head) = (conn.shared.limits.idle, conn.shared.limits.head);
    let mut deadline = Instant::now() + if conn.pending().is_empty() { idle } else { head };
    loop {
        // 上一个请求后面可能已经跟着下一个，先看手里的。
        while matches!(conn.pending().first(), Some(b'\r' | b'\n')) {
            conn.consume(1);
        }
        if conn.pending().contains(&b'\n') {
            if let Some((head, used)) = parse_head(conn.pending())? {
                conn.consume(used);
                return Ok(Some(head));
            }
        }
        if conn.pending().len() >= MAX_HEAD {
            return Err(431);
        }
        let fresh = conn.pending().is_empty();
        match conn.fill(deadline) {
            Ok(0) | Err(_) => return Ok(None),
            Ok(_) if fresh => deadline = Instant::now() + head,
            Ok(_) => {}
        }
    }
}

/// 说完再走：直接关的话，对方还没读走的那几个字节会被内核的 RST 冲掉，看到的是「连接被
/// 重置」而不是 413、503。
fn linger(conn: &Conn) {
    let _waiting = conn.waiting();
    let _ = conn.stream.shutdown(Shutdown::Write);
    let _ = conn.stream.set_read_timeout(Some(Duration::from_secs(1)));
    let start = Instant::now();
    let mut tmp = [0u8; 8 << 10];
    let mut left = 256 << 10;
    while left > 0 && start.elapsed() < Duration::from_secs(3) {
        match (&*conn.stream).read(&mut tmp) {
            Ok(n) if n > 0 => left -= n.min(left),
            _ => return,
        }
    }
}

/// 发一份响应。返回写出去的正文字节数，和这条连接还能不能接着用。
fn send(
    limits: &Limits,
    stream: &TcpStream,
    out: Out,
    is_head: bool,
    keep: bool,
    http11: bool,
) -> (u64, bool) {
    let len = out.body.len();
    let no_body = matches!(out.status, 204 | 304);
    let chunked = len.is_none() && http11 && !no_body && !is_head;

    let mut buf = Vec::with_capacity(1024);
    let _ = write!(
        buf,
        "HTTP/1.1 {} {}\r\nDate: {}\r\n",
        out.status,
        reason(out.status),
        http_date(SystemTime::now())
    );
    let mut field = |k: &str, v: &str| {
        // 有的值来自上游或文件名，夹着换行就能多塞出一个头来。
        if !v.bytes().any(|b| (b < 0x20 && b != b'\t') || b == 0x7f) {
            let _ = write!(buf, "{k}: {v}\r\n");
        }
    };
    field("Content-Type", &out.content_type);
    for (k, v) in &out.extra {
        field(k, v);
    }
    if let (Some(n), false) = (len, no_body) {
        field("Content-Length", &n.to_string());
    }
    if chunked {
        field("Transfer-Encoding", "chunked");
    }
    let keep = keep && (len.is_some() || chunked || no_body || is_head);
    if !keep {
        field("Connection", "close");
    }
    buf.extend_from_slice(b"\r\n");

    if is_head || no_body {
        return (0, (&*stream).write_all(&buf).is_ok());
    }

    let mut pace = Pace {
        start: Instant::now(),
        sent: 0,
        limits,
    };
    let reader: Box<dyn Read> = match out.body {
        // 头和小正文放在一起发，一个包就到。
        Body::Bytes(b) => {
            if b.len() <= COPY_CHUNK {
                buf.extend_from_slice(&b);
                let ok = pace.write(stream, &buf, b.len() as u64);
                return (pace.sent, ok);
            }
            Box::new(io::Cursor::new(b))
        }
        Body::File(f, n) => Box::new(f.take(n)),
        Body::Stream(r, _) => r,
    };
    let ok = pump(reader, stream, &mut pace, buf, len, chunked);
    (pace.sent, ok && keep)
}

/// 边读边发。读到一半断了就直接返回失败：长度对不上、或者少了结尾的空块，对方才知道没收全。
fn pump(
    mut reader: Box<dyn Read>,
    stream: &TcpStream,
    pace: &mut Pace,
    mut head: Vec<u8>,
    len: Option<u64>,
    chunked: bool,
) -> bool {
    let mut chunk = vec![0u8; COPY_CHUNK];
    let mut wire = Vec::with_capacity(COPY_CHUNK + 1024);
    wire.append(&mut head);
    let mut read = 0u64;
    loop {
        let n = match reader.read(&mut chunk) {
            Ok(n) => n,
            Err(e) if e.kind() == ErrorKind::Interrupted => continue,
            Err(_) => {
                let _ = pace.write(stream, &wire, 0);
                return false;
            }
        };
        if n == 0 {
            if chunked {
                wire.extend_from_slice(b"0\r\n\r\n");
            }
            return pace.write(stream, &wire, 0) && len.is_none_or(|want| want == read);
        }
        read += n as u64;
        if len.is_some_and(|want| read > want) {
            // 说好的长度之外还有东西，多发一个字节都会被当成下一份响应的开头。
            return false;
        }
        if chunked {
            let _ = write!(wire, "{n:x}\r\n");
        }
        wire.extend_from_slice(&chunk[..n]);
        if chunked {
            wire.extend_from_slice(b"\r\n");
        }
        if !pace.write(stream, &wire, n as u64) {
            return false;
        }
        wire.clear();
    }
}

/// 盯着发送的快慢。
struct Pace<'a> {
    start: Instant,
    sent: u64,
    limits: &'a Limits,
}

impl Pace<'_> {
    /// 写完 `data`，其中正文占 `body` 字节。写超时和平均太慢都算失败。
    fn write(&mut self, stream: &TcpStream, mut data: &[u8], body: u64) -> bool {
        while !data.is_empty() {
            match (&*stream).write(data) {
                Ok(n) if n == data.len() => data = &[],
                // 写是阻塞的，只写进去一截就是等满了 `stall` 也没腾出地方。
                Ok(_) => return false,
                Err(e) if e.kind() == ErrorKind::Interrupted => {}
                Err(_) => return false,
            }
            let allowed =
                self.limits.grace + Duration::from_secs(self.sent / self.limits.min_rate.max(1));
            if self.start.elapsed() > allowed {
                return false;
            }
        }
        self.sent += body;
        true
    }
}

fn reason(status: u16) -> &'static str {
    match status {
        200 => "OK",
        204 => "No Content",
        206 => "Partial Content",
        207 => "Multi-Status",
        301 => "Moved Permanently",
        302 => "Found",
        304 => "Not Modified",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        408 => "Request Timeout",
        409 => "Conflict",
        412 => "Precondition Failed",
        413 => "Content Too Large",
        416 => "Range Not Satisfiable",
        429 => "Too Many Requests",
        431 => "Request Header Fields Too Large",
        500 => "Internal Server Error",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        504 => "Gateway Timeout",
        _ => "Status",
    }
}

/// `Sun, 06 Nov 1994 08:49:37 GMT`。缓存要靠它算东西放了多久。
fn http_date(t: SystemTime) -> String {
    const DAYS: [&str; 7] = ["Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed"];
    const MONTHS: [&str; 12] = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ];
    let secs = t.duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs());
    let (days, rem) = (secs / 86400, secs % 86400);
    // 公历换算：把年份挪到 3 月开头，闰日就落在年末，不用分情况。
    let z = days + 719_468;
    let era = z / 146_097;
    let doe = z % 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + u64::from(month <= 2);
    format!(
        "{}, {:02} {} {} {:02}:{:02}:{:02} GMT",
        DAYS[(days % 7) as usize],
        day,
        MONTHS[(month - 1) as usize],
        year,
        rem / 3600,
        rem / 60 % 60,
        rem % 60
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{BufRead, BufReader};
    use std::net::SocketAddr;
    use std::sync::atomic::{AtomicU64, Ordering};

    /// `/big/<字节>` 给大响应，`/echo` 回正文，`/stream` 给不知道多长的流，`/broken` 是读到
    /// 一半就断的上游，其余回自己的方法和地址。
    #[derive(Default)]
    struct Fake {
        sent: AtomicU64,
    }

    struct Breaks(u32);
    impl Read for Breaks {
        fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
            if self.0 == 0 {
                return Err(ErrorKind::ConnectionReset.into());
            }
            self.0 -= 1;
            buf[..100].fill(b'x');
            Ok(100)
        }
    }

    impl Service for Fake {
        fn handle(&self, req: &mut Request) -> Out {
            req.client = req.header("X-Client").unwrap_or("someone").to_string();
            let path = req.target.clone();
            if let Some(n) = path.strip_prefix("/big/") {
                let n: u64 = n.parse().unwrap();
                return Out::new(200, "x/y", Body::Stream(Box::new(io::repeat(b'x').take(n)), Some(n)));
            }
            match path.as_str() {
                "/echo" => match req.read_body(1000) {
                    Ok(b) => Out::bytes(200, "x/y", b),
                    Err(BodyError::TooLarge) => Out::bytes(413, "x/y", Vec::new()),
                    Err(BodyError::Broken) => Out::bytes(400, "x/y", Vec::new()),
                },
                "/stream" => Out::new(
                    200,
                    "x/y",
                    Body::Stream(Box::new(io::Cursor::new(vec![b'y'; 70_000])), None),
                ),
                "/broken" => Out::new(200, "x/y", Body::Stream(Box::new(Breaks(3)), None)),
                "/inject" => Out::bytes(200, "x/y", Vec::new()).with("X-Bad", "a\r\nX-Evil: 1"),
                _ => Out::bytes(200, "x/y", format!("{} {}", req.method, path).into_bytes()),
            }
        }
        fn sent(&self, _: &Request, _: u16, bytes: u64) {
            self.sent.fetch_add(bytes, Ordering::SeqCst);
        }
    }

    fn quick(conns: usize) -> Limits {
        Limits {
            idle: Duration::from_millis(600),
            head: Duration::from_millis(400),
            stall: Duration::from_millis(500),
            grace: Duration::from_secs(5),
            ..Limits::for_conns(conns)
        }
    }

    fn start(limits: Limits) -> (SocketAddr, Arc<Fake>) {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = l.local_addr().unwrap();
        let svc = Arc::new(Fake::default());
        let s = svc.clone();
        thread::spawn(move || run(l, limits, s));
        (addr, svc)
    }

    fn connect(addr: SocketAddr) -> TcpStream {
        let s = TcpStream::connect(addr).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        s
    }

    /// 发一段原始字节，读到对方关闭为止。
    fn raw(addr: SocketAddr, bytes: &str) -> String {
        let mut s = connect(addr);
        s.write_all(bytes.as_bytes()).unwrap();
        let mut out = Vec::new();
        let _ = s.read_to_end(&mut out);
        String::from_utf8_lossy(&out).into_owned()
    }

    /// 从连接上读一份带 Content-Length 的响应。
    fn one(r: &mut BufReader<TcpStream>) -> (String, Vec<u8>) {
        let mut head = String::new();
        loop {
            let mut line = String::new();
            assert!(r.read_line(&mut line).unwrap() > 0, "断了：{head}");
            if line == "\r\n" {
                break;
            }
            head.push_str(&line);
        }
        let n = head
            .lines()
            .find_map(|l| l.strip_prefix("Content-Length: "))
            .map_or(0, |v| v.parse().unwrap());
        let mut body = vec![0; n];
        r.read_exact(&mut body).unwrap();
        (head, body)
    }

    #[test]
    fn one_connection_serves_many_requests() {
        let (addr, _) = start(quick(8));
        let mut r = BufReader::new(connect(addr));
        // 两个请求连着发，回答按顺序来。
        r.get_mut()
            .write_all(b"GET /a HTTP/1.1\r\nHost: x\r\n\r\nPOST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\nhelloGET /b HTTP/1.1\r\nHost: x\r\n\r\n")
            .unwrap();
        assert_eq!(one(&mut r).1, b"GET /a");
        assert_eq!(one(&mut r).1, b"hello");
        let (head, body) = one(&mut r);
        assert_eq!(body, b"GET /b");
        assert!(head.contains("\r\nDate: ") && !head.contains("Connection: close"));
    }

    #[test]
    fn head_keeps_the_length_and_sends_no_body() {
        let (addr, _) = start(quick(8));
        let got = raw(addr, "HEAD /big/50000 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
        assert!(got.contains("Content-Length: 50000\r\n"), "{got}");
        assert!(got.ends_with("\r\n\r\n"), "{got}");
    }

    #[test]
    fn chunked_request_bodies_are_read() {
        let (addr, _) = start(quick(8));
        let head = "POST /echo HTTP/1.1\r\nHost: x\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n";
        let ok = raw(addr, &format!("{head}5;a=b\r\nhello\r\n6\r\n world\r\n0\r\nX: y\r\n\r\n"));
        assert!(ok.ends_with("hello world"), "{ok}");
        for bad in ["zz\r\nhello\r\n0\r\n\r\n", "5\r\nhelloXX0\r\n\r\n", "\r\n", "-1\r\n\r\n", "5\nhello\n0\n\n", "5;a\nb\r\nhello\r\n0\r\n\r\n"] {
            let got = raw(addr, &format!("{head}{bad}"));
            assert!(got.starts_with("HTTP/1.1 400"), "{bad:?} → {got}");
        }
        // 超过上限：说得清楚，而且不会继续收。
        let big = raw(addr, &format!("{head}fffff\r\n"));
        assert!(big.starts_with("HTTP/1.1 413"), "{big}");
    }

    #[test]
    fn ambiguous_or_malformed_requests_are_refused() {
        let (addr, _) = start(quick(8));
        for (bad, want) in [
            // 两种长度写法各信一个，就能把后半截夹带成另一个请求。
            ("POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n", 400),
            ("POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\nContent-Length: 5\r\n\r\n", 400),
            ("POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: +4\r\n\r\n", 400),
            ("POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 4, 4\r\n\r\n", 400),
            ("POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip, chunked\r\n\r\n", 400),
            ("POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding : chunked\r\n\r\n", 400),
            // 不换行空格不算空白：前面的反代不认的写法，这里也不能认。
            ("POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: \u{a0}chunked\r\n\r\n0\r\n\r\n", 400),
            ("POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 1\u{a0}\r\n\r\nx", 400),
            ("GET /a HTTP/1.1\r\n\r\n", 400),
            ("GET /a HTTP/1.1\r\nHost: x\r\nHost: y\r\n\r\n", 400),
            ("GET /a HTTP/1.1\r\nHost: x\r\n folded: y\r\n\r\n", 400),
            ("GET /a HTTP/2.0\r\nHost: x\r\n\r\n", 400),
            ("乱来\r\n\r\n", 400),
        ] {
            let got = raw(addr, bad);
            assert!(got.starts_with(&format!("HTTP/1.1 {want}")), "{bad:?} → {got}");
        }
        let long = format!("GET /a HTTP/1.1\r\nHost: x\r\nX: {}\r\n\r\n", "y".repeat(MAX_HEAD));
        assert!(raw(addr, &long).starts_with("HTTP/1.1 431"));
        let many = format!("GET /a HTTP/1.1\r\nHost: x\r\n{}\r\n", "A: b\r\n".repeat(MAX_HEADERS));
        assert!(raw(addr, &many).starts_with("HTTP/1.1 431"));
        // 绝对地址写法是合法的，只取路径。
        let abs = raw(addr, "GET http://h/p?q=http://z/ HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n");
        assert!(abs.ends_with("GET /p?q=http://z/"), "{abs}");
        let query = raw(addr, "GET /p?u=http://z/ HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n");
        assert!(query.ends_with("GET /p?u=http://z/"), "{query}");
    }

    #[test]
    fn an_unread_body_is_never_taken_for_the_next_request() {
        let (addr, svc) = start(quick(8));
        // `/x` 不读正文；正文里藏着另一个请求。
        let got = raw(addr, "POST /x HTTP/1.1\r\nHost: x\r\nContent-Length: 34\r\n\r\nGET /smuggled HTTP/1.1\r\nHost: x\r\n\r\n");
        assert!(got.contains("Connection: close") && !got.contains("smuggled"), "{got}");
        assert_eq!(svc.sent.load(Ordering::SeqCst), "POST /x".len() as u64);
        // 太大的正文：413 要能送到，不是一个重置。
        let big = raw(addr, &format!("POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 60000\r\n\r\n{}", "z".repeat(60000)));
        assert!(big.starts_with("HTTP/1.1 413"), "{big}");
    }

    #[test]
    fn expect_continue_is_answered_before_the_body() {
        let (addr, _) = start(quick(8));
        let mut r = BufReader::new(connect(addr));
        r.get_mut()
            .write_all(b"PUT /echo HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 2\r\n\r\n")
            .unwrap();
        assert!(one(&mut r).0.starts_with("HTTP/1.1 100"));
        r.get_mut().write_all(b"ok").unwrap();
        assert_eq!(one(&mut r).1, b"ok");
    }

    #[test]
    fn unknown_length_is_chunked_and_a_broken_source_is_not_a_clean_end() {
        let (addr, svc) = start(quick(8));
        let req = |p: &str| format!("GET {p} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
        let whole = raw(addr, &req("/stream"));
        assert!(whole.contains("Transfer-Encoding: chunked") && whole.ends_with("\r\n0\r\n\r\n"));
        assert_eq!(whole.matches("yy").count(), 35_000);
        assert_eq!(svc.sent.load(Ordering::SeqCst), 70_000);
        let cut = raw(addr, &req("/broken"));
        assert!(cut.contains("xxxx") && !cut.ends_with("0\r\n\r\n"), "{cut}");
        // HTTP/1.0 不懂分块，发完关闭。
        let old = raw(addr, "GET /stream HTTP/1.0\r\n\r\n");
        assert!(!old.contains("chunked") && old.ends_with("yyyy"));
    }

    #[test]
    fn a_header_value_cannot_smuggle_another_header() {
        let (addr, _) = start(quick(8));
        let got = raw(addr, "GET /inject HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
        assert!(!got.contains("X-Evil"), "{got}");
    }

    #[test]
    fn stuck_downloads_do_not_block_others_and_are_dropped() {
        let limits = Limits { conns: 12, bulk: 6, bulk_per_client: 4, ..quick(12) };
        let (addr, _) = start(limits);
        let stuck: Vec<TcpStream> = (0..4)
            .map(|_| {
                let mut s = connect(addr);
                s.write_all(b"GET /big/90000000 HTTP/1.1\r\nHost: x\r\n\r\n").unwrap();
                s
            })
            .collect();
        thread::sleep(Duration::from_millis(100));
        // 同一个访客的名额用完了，别人的还有；小响应不受影响。
        let get = |p: &str, who: &str| {
            raw(addr, &format!("GET {p} HTTP/1.1\r\nHost: x\r\nX-Client: {who}\r\nConnection: close\r\n\r\n"))
        };
        assert!(get("/big/20000", "someone").starts_with("HTTP/1.1 503"));
        assert!(get("/big/20000", "other").starts_with("HTTP/1.1 200"));
        let t = Instant::now();
        assert!(get("/small", "someone").ends_with("GET /small"));
        assert!(t.elapsed() < Duration::from_millis(200));
        // 一点都不收的，过了时限就断，名额还回来。
        thread::sleep(Duration::from_millis(900));
        assert!(get("/big/20000", "someone").starts_with("HTTP/1.1 200"));
        drop(stuck);
    }

    /// 内核常常先收下一小截再卡住。不能因此从头计时，不然一点都不收的人能多占两三倍的时间。
    #[test]
    fn a_write_that_only_partly_fits_counts_as_stuck() {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let _client = connect(l.local_addr().unwrap());
        let (s, _) = l.accept().unwrap();
        let limits = quick(8);
        s.set_write_timeout(Some(limits.stall)).unwrap();
        let data = vec![0; 64 << 20];
        let mut pace = Pace { start: Instant::now(), sent: 0, limits: &limits };
        // 比内核肯存的多得多，所以总有一截写得进去。
        assert!(!pace.write(&s, &data, 0));
        let took = pace.start.elapsed();
        assert!(took >= limits.stall && took < limits.stall * 2, "{took:?}");
    }

    #[test]
    fn a_crawling_download_is_dropped_too() {
        // 交给内核的就算发出去了，而内核替一条连接能存多少各不相同，新的光收的那头就有 32 MB。
        // 所以要求的速度得远高于下面读的速度；也不等那些存货读完，服务端一松手就算数。
        let limits = Limits {
            stall: Duration::from_secs(30),
            grace: Duration::from_millis(700),
            min_rate: 40_000_000,
            ..quick(8)
        };
        let (addr, svc) = start(limits);
        let mut s = connect(addr);
        s.write_all(b"GET /big/90000000 HTTP/1.1\r\nHost: x\r\n\r\n").unwrap();
        let start = Instant::now();
        let mut buf = vec![0; 200_000];
        // 一直在收，只是慢。
        while svc.sent.load(Ordering::SeqCst) == 0 {
            assert!(start.elapsed() < Duration::from_secs(6), "还没断");
            let _ = s.read(&mut buf);
            thread::sleep(Duration::from_millis(50));
        }
        assert!(svc.sent.load(Ordering::SeqCst) < 90_000_000);
    }

    #[test]
    fn a_full_house_drops_the_longest_idle_connection_first() {
        let limits = Limits { idle: Duration::from_secs(30), head: Duration::from_secs(30), ..quick(4) };
        let (addr, _) = start(limits);
        // 四个占着不说话的：两个什么都没发，两个请求头只发了一半。
        let mut idle: Vec<TcpStream> = Vec::new();
        for i in 0..4 {
            let mut s = connect(addr);
            if i % 2 == 1 {
                s.write_all(b"GET /half HTTP/1.1\r\n").unwrap();
            }
            idle.push(s);
            thread::sleep(Duration::from_millis(30));
        }
        let got = raw(addr, "GET /new HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
        assert!(got.ends_with("GET /new"), "{got}");
        // 被请出去的是等得最久的那个。
        assert_eq!(idle[0].read(&mut [0; 8]).unwrap(), 0);
        idle[3].set_read_timeout(Some(Duration::from_millis(100))).unwrap();
        assert!(idle[3].read(&mut [0; 8]).is_err(), "不该动后来的");
    }

    /// 占满全部连接的人不管卡在哪一步——正文只说不发、连发一堆请求却不收回答、被拒绝了
    /// 还赖着——新来的都得进得去。
    #[test]
    fn whoever_keeps_us_waiting_gives_way_to_a_newcomer() {
        let slow = Duration::from_secs(30);
        let many = "GET /big/16000 HTTP/1.1\r\nHost: x\r\n\r\n".repeat(400);
        for (what, stuck) in [
            ("正文不来", "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 9\r\n\r\n"),
            ("回答不收", many.as_str()),
            ("拒绝了不走", "POST /x HTTP/1.1\r\nHost: x\r\nContent-Length: 9\r\n\r\n"),
        ] {
            let limits = Limits { idle: slow, head: slow, stall: slow, ..quick(4) };
            let (addr, _) = start(limits);
            // 第四条是正经在下大文件的，不该动它。
            let download = "GET /big/90000000 HTTP/1.1\r\nHost: x\r\n\r\n";
            let mut held: Vec<TcpStream> = [stuck, stuck, stuck, download]
                .iter()
                .map(|ask| {
                    let mut s = connect(addr);
                    s.write_all(ask.as_bytes()).unwrap();
                    thread::sleep(Duration::from_millis(100));
                    s
                })
                .collect();
            let got = raw(addr, "GET /new HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
            assert!(got.ends_with("GET /new"), "{what} → {got}");
            held[3].read_exact(&mut vec![0; 3_000_000]).expect(what);
        }
    }

    #[test]
    fn silent_and_half_finished_requests_time_out() {
        let (addr, _) = start(quick(8));
        for start_with in ["", "GET /a HTTP/1.1\r\nHo"] {
            let t = Instant::now();
            assert_eq!(raw(addr, start_with), "");
            let took = t.elapsed();
            assert!(took > Duration::from_millis(300) && took < Duration::from_secs(3), "{took:?}");
        }
    }

    #[test]
    fn dates_are_right_across_leap_days() {
        let at = |s| http_date(UNIX_EPOCH + Duration::from_secs(s));
        assert_eq!(at(0), "Thu, 01 Jan 1970 00:00:00 GMT");
        assert_eq!(at(784_111_777), "Sun, 06 Nov 1994 08:49:37 GMT");
        assert_eq!(at(1_709_210_096), "Thu, 29 Feb 2024 12:34:56 GMT");
        assert_eq!(at(1_798_675_199), "Wed, 30 Dec 2026 23:59:59 GMT");
    }
}
