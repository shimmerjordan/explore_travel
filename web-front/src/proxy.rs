use crate::http::Body;
use std::io::{self, ErrorKind};
use std::net::{IpAddr, SocketAddr, ToSocketAddrs};
use std::sync::mpsc;
use std::thread;
use std::time::Duration;

/// How long an upstream may take to start answering, connecting included.
const PATIENCE: Duration = Duration::from_millis(if cfg!(test) { 400 } else { 25_000 });

/// Where the proxy may go. The target comes from the admin's own stored config, and
/// the common deployment is a NAS talking to a WebDAV server on the same LAN, so
/// private addresses are fine: whoever can rewrite that config already holds every
/// cloud credential this server stores.
///
/// Refused: loopback (a request looping back into this process), unspecified,
/// multicast, broadcast, and **link-local -- which is what keeps cloud metadata at
/// 169.254.169.254 out of reach**.
fn is_reachable_ip(ip: &IpAddr) -> bool {
    if ip.is_loopback() || ip.is_unspecified() || ip.is_multicast() {
        return false;
    }
    match ip {
        IpAddr::V4(v4) => !(v4.is_link_local() || v4.is_broadcast() || v4.is_documentation()),
        IpAddr::V6(v6) => {
            if let Some(mapped) = v6.to_ipv4_mapped() {
                return is_reachable_ip(&IpAddr::V4(mapped));
            }
            (v6.segments()[0] & 0xffc0) != 0xfe80 // fe80::/10
        }
    }
}

/// Because ureq dials the addresses we return, this both rejects bad hosts AND
/// pins the connection to a checked IP -- defeating DNS rebinding (TLS SNI/cert
/// still use the original hostname, so https validation is intact).
struct CheckedResolver;

impl ureq::Resolver for CheckedResolver {
    fn resolve(&self, netloc: &str) -> io::Result<Vec<SocketAddr>> {
        let ok: Vec<SocketAddr> =
            netloc.to_socket_addrs()?.filter(|a| is_reachable_ip(&a.ip())).collect();
        if ok.is_empty() {
            return Err(io::Error::other("blocked or unresolved target"));
        }
        Ok(ok)
    }
}

/// Every wait has a limit, the whole exchange does not: a body is relayed at
/// the pace of whoever is downloading it, and a phone on a bad line may need
/// minutes for one file.
pub fn agent() -> ureq::Agent {
    ureq::builder()
        .resolver(CheckedResolver)
        .redirects(0) // each redirect would bypass the pre-dial IP check
        .timeout_connect(Duration::from_secs(10))
        .timeout_read(PATIENCE)
        .timeout_write(PATIENCE)
        // A browser asks for several files at once; keeping one connection per
        // host (the default) would redo the TLS handshake for all the others.
        .max_idle_connections_per_host(8)
        .build()
}

/// An upstream answer whose headers are in and whose body is still arriving.
pub struct Upstream {
    pub status: u16,
    pub headers: Vec<(String, String)>,
    pub body: Body,
}

#[derive(Debug, PartialEq)]
pub enum Failure {
    /// Connected but said nothing for too long.
    TimedOut,
    Unreachable,
}

impl Failure {
    pub fn status(&self) -> u16 {
        match self {
            Failure::TimedOut => 504,
            Failure::Unreachable => 502,
        }
    }
}

/// Send a READ request and keep the headers named in `forward`. Not for anything
/// that changes the other side: a pooled connection the upstream has meanwhile
/// closed fails on first use, so one failure is retried.
pub fn relay(
    request: ureq::Request,
    payload: &[u8],
    forward: &[&str],
) -> Result<Upstream, Failure> {
    // `ureq` forgets its read timeout on a connection taken from the pool, so an
    // upstream that hangs would hold this thread for good. Waiting on another
    // thread puts a limit on it; one left behind ends when that connection does.
    let (answered, answer) = mpsc::sync_channel(1);
    let payload = payload.to_vec();
    let asking = thread::Builder::new().stack_size(512 << 10).spawn(move || {
        let ask = || {
            let r = request.clone();
            if payload.is_empty() { r.call() } else { r.send_bytes(&payload) }
        };
        let mut got = ask();
        if matches!(&got, Err(ureq::Error::Transport(t)) if !timed_out(t)) {
            got = ask();
        }
        let _ = answered.send(got.map_err(Box::new));
    });
    if asking.is_err() {
        return Err(Failure::Unreachable);
    }
    let resp = match answer.recv_timeout(PATIENCE).map_err(|_| Failure::TimedOut)? {
        Ok(r) => r,
        Err(e) => match *e {
            // redirects(0) turns 3xx into a plain answer; 4xx/5xx arrive as errors.
            ureq::Error::Status(_, r) => r,
            ureq::Error::Transport(t) if timed_out(&t) => return Err(Failure::TimedOut),
            ureq::Error::Transport(_) => return Err(Failure::Unreachable),
        },
    };
    let len = resp.header("Content-Length").and_then(|v| v.trim().parse::<u64>().ok());
    let status = resp.status();
    let headers = forward
        .iter()
        .flat_map(|h| resp.all(h).into_iter().map(|v| ((*h).to_string(), v.to_string())))
        .collect();
    Ok(Upstream { status, headers, body: Body::Stream(Box::new(resp.into_reader()), len) })
}

fn timed_out(t: &ureq::Transport) -> bool {
    std::error::Error::source(t)
        .and_then(|e| e.downcast_ref::<io::Error>())
        .is_some_and(|e| matches!(e.kind(), ErrorKind::TimedOut | ErrorKind::WouldBlock))
}

#[cfg(test)]
mod address_tests {
    use super::*;

    #[test]
    fn lan_predicate_allows_private_but_still_blocks_the_dangerous_ones() {
        // Not a TEST-NET address here on purpose: 192.0.2.0/24, 198.51.100.0/24
        // and 203.0.113.0/24 are the documentation ranges and `is_documentation`
        // refuses them, which is correct -- nobody's WebDAV lives there.
        for ok in ["192.168.1.5", "10.0.0.9", "172.16.4.4", "93.184.216.34"] {
            assert!(
                is_reachable_ip(&ok.parse().unwrap()),
                "{ok} is a plausible WebDAV host"
            );
        }
        for bad in [
            "127.0.0.1",
            "0.0.0.0",
            "169.254.169.254",
            "255.255.255.255",
            "203.0.113.9", // documentation range
        ] {
            assert!(!is_reachable_ip(&bad.parse().unwrap()), "{bad} must stay blocked");
        }
    }

    #[test]
    fn ipv6_mapped_and_link_local_follow_the_same_rules() {
        assert!(!is_reachable_ip(&"::ffff:127.0.0.1".parse().unwrap()));
        assert!(is_reachable_ip(&"::ffff:192.168.1.5".parse().unwrap()));
        assert!(!is_reachable_ip(&"fe80::1".parse().unwrap()));
        assert!(is_reachable_ip(&"fd00::1".parse().unwrap()), "ULA is a real LAN in v6");
    }
}

#[cfg(test)]
mod relay_tests {
    use super::*;
    use std::io::{Read, Write};
    use std::net::TcpListener;

    /// An upstream that answers one scripted reply per request, then keeps or
    /// drops the connection. Hands back what it was asked, and on which
    /// connection.
    fn upstream(replies: Vec<(&'static str, bool)>) -> (String, mpsc::Receiver<(usize, String)>) {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/f", l.local_addr().unwrap());
        let (tx, rx) = mpsc::channel();
        thread::spawn(move || {
            let mut replies = replies.into_iter();
            for (i, s) in l.incoming().enumerate() {
                let mut s = s.unwrap();
                loop {
                    let mut buf = [0; 4096];
                    let n = s.read(&mut buf).unwrap_or(0);
                    if n == 0 {
                        break;
                    }
                    let _ = tx.send((i, String::from_utf8_lossy(&buf[..n]).into_owned()));
                    let Some((reply, keep)) = replies.next() else { return };
                    let _ = s.write_all(reply.as_bytes());
                    if !keep {
                        break;
                    }
                }
            }
        });
        (url, rx)
    }

    fn body(u: Upstream) -> io::Result<String> {
        let Body::Stream(mut r, _) = u.body else { panic!("relayed bodies are streams") };
        let mut s = String::new();
        r.read_to_string(&mut s).map(|_| s)
    }

    fn quick() -> ureq::Agent {
        ureq::builder().timeout_read(Duration::from_millis(300)).redirects(0).build()
    }

    #[test]
    fn answers_pass_through_as_they_are() {
        let (url, asked) = upstream(vec![
            ("HTTP/1.1 304 Not Modified\r\nETag: \"a\"\r\n\r\n", true),
            ("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 2-4/9\r\nContent-Length: 3\r\nWWW-Authenticate: Basic\r\n\r\ncde", true),
            ("HTTP/1.1 302 Found\r\nLocation: http://169.254.169.254/\r\nContent-Length: 0\r\n\r\n", true),
        ]);
        let a = quick();
        let ask = |k: &str, v: &str| {
            relay(a.get(&url).set(k, v), &[], &["ETag", "Content-Range"]).unwrap()
        };
        let same = ask("If-None-Match", "\"a\"");
        assert_eq!((same.status, same.headers), (304, vec![("ETag".into(), "\"a\"".into())]));
        let part = ask("Range", "bytes=2-4");
        assert_eq!(part.headers, vec![("Content-Range".into(), "bytes 2-4/9".into())]);
        assert!(matches!(part.body, Body::Stream(_, Some(3))));
        assert_eq!((part.status, body(part).unwrap()), (206, "cde".into()));
        assert_eq!(ask("X", "y").status, 302, "a redirect is reported, never followed");
        let asked: Vec<_> = asked.try_iter().collect();
        assert!(asked[0].1.contains("If-None-Match: \"a\"") && asked[1].1.contains("Range: bytes=2-4"));
        assert_eq!(asked[2].0, 0, "one connection for all three");
    }

    /// The pool may hand out a connection the other side closed while it was
    /// idle. For a PROPFIND with a body `ureq` itself does not try again.
    #[test]
    fn a_stale_connection_is_retried() {
        const OK: &str = "HTTP/1.1 207 Multi-Status\r\nContent-Length: 2\r\n\r\nok";
        let (url, asked) = upstream(vec![(OK, false), (OK, true)]);
        let a = quick();
        for _ in 0..2 {
            let u = relay(a.request("PROPFIND", &url), b"<propfind/>", &[]).unwrap();
            assert_eq!(body(u).unwrap(), "ok");
            thread::sleep(Duration::from_millis(50));
        }
        assert_eq!(asked.try_iter().last().unwrap().0, 1);
    }

    #[test]
    fn silence_and_a_cut_are_failures() {
        let (url, _rx) = upstream(vec![("", true)]);
        assert_eq!(relay(quick().get(&url), &[], &[]).err(), Some(Failure::TimedOut));
        // Same on a connection that has worked before.
        let (url, asked) = upstream(vec![("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok", true), ("", true)]);
        let a = quick();
        assert_eq!(body(relay(a.get(&url), &[], &[]).unwrap()).unwrap(), "ok");
        assert_eq!(relay(a.get(&url), &[], &[]).err(), Some(Failure::TimedOut));
        assert_eq!(asked.try_iter().last().unwrap().0, 0, "reused");
        let (url, _rx) = upstream(vec![("HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\n123", false)]);
        assert!(body(relay(quick().get(&url), &[], &[]).unwrap()).is_err());
        assert_eq!(relay(quick().get("http://127.0.0.1:1/"), &[], &[]).err(), Some(Failure::Unreachable));
    }
}
