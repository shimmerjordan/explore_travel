//! 把一个已经打开的文件答给客户端：没变就回 304，要哪一段给哪一段。
//!
//! 网页文件和安装包都走这里。弱网下断一次就从头下，四十兆的安装包可能永远下不完，所以
//! 断点续传（`Range` + `If-Range`）对两边都开着。

use crate::http::{Body, Out, Request};
use std::fs::File;
use std::io::{Seek, SeekFrom};

/// `etag` 必须是强校验值（不带 `W/`）：续传时靠它确认两段来自同一份文件。
pub fn answer(req: &Request, mut file: File, len: u64, etag: &str, mime: &str) -> Out {
    let tagged = |out: Out| out.with("ETag", etag).with("X-Content-Type-Options", "nosniff");
    if req.header("If-None-Match").is_some_and(|h| etag_matches(h, etag)) {
        return tagged(Out::bytes(304, mime, Vec::new()));
    }
    // 文件已经换过了就从头给，不能把新文件的后半截接到旧文件上。
    let same = req.header("If-Range").is_none_or(|v| v.trim() == etag);
    let range = req.header("Range").filter(|_| same).map_or(Range::Whole, |h| parse_range(h, len));
    let out = match range {
        Range::Whole => Out::new(200, mime, Body::File(file, len)),
        Range::Part(from, n) => {
            if file.seek(SeekFrom::Start(from)).is_err() {
                return Out::json(500, serde_json::json!({"error":"internal error"}));
            }
            Out::new(206, mime, Body::File(file, n))
                .with("Content-Range", &format!("bytes {from}-{}/{len}", from + n - 1))
        }
        Range::Outside => Out::bytes(416, "text/plain; charset=utf-8", Vec::new())
            .with("Content-Range", &format!("bytes */{len}")),
    };
    tagged(out).with("Accept-Ranges", "bytes")
}

#[derive(Debug, PartialEq)]
enum Range {
    Whole,
    /// 从哪里开始、多少字节。
    Part(u64, u64),
    Outside,
}

/// 只认单独一段。写法不对、或者一次要好几段，按规范可以当没看见，给整个文件。
fn parse_range(header: &str, len: u64) -> Range {
    let number = |s: &str| -> Option<Option<u64>> {
        if s.is_empty() {
            return Some(None);
        }
        (s.len() <= 18 && s.bytes().all(|b| b.is_ascii_digit())).then(|| s.parse().ok())
    };
    let spec = header.trim().strip_prefix("bytes=").and_then(|s| s.split_once('-'));
    let Some((Some(from), Some(to))) = spec.map(|(a, b)| (number(a.trim()), number(b.trim()))) else {
        return Range::Whole;
    };
    match (from, to) {
        (None, None) => Range::Whole,
        (Some(a), Some(b)) if a > b => Range::Whole,
        (Some(a), _) if a >= len => Range::Outside,
        (Some(a), b) => Range::Part(a, b.map_or(len, |b| len.min(b + 1)) - a),
        // `bytes=-500`：最后 500 字节。
        (None, Some(0)) => Range::Outside,
        (None, Some(_)) if len == 0 => Range::Outside,
        (None, Some(n)) => Range::Part(len - n.min(len), n.min(len)),
    }
}

/// `If-None-Match` 是逗号分开的一串，`*` 什么都算；它只做弱比较，`W/` 前缀不看。
fn etag_matches(header: &str, etag: &str) -> bool {
    header.split(',').map(str::trim).any(|c| c == "*" || c.strip_prefix("W/").unwrap_or(c) == etag)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ranges() {
        for (h, want) in [
            ("bytes=0-99", Range::Part(0, 100)),
            ("bytes=900-", Range::Part(900, 100)),
            ("bytes=900-5000", Range::Part(900, 100)),
            ("bytes=999-999", Range::Part(999, 1)),
            ("bytes=-100", Range::Part(900, 100)),
            ("bytes=-5000", Range::Part(0, 1000)),
            ("bytes=1000-", Range::Outside),
            ("bytes=-0", Range::Outside),
            // 看不懂的当没写。
            ("bytes=5-4", Range::Whole),
            ("bytes=-", Range::Whole),
            ("bytes=0-1,5-6", Range::Whole),
            ("bytes=+1-2", Range::Whole),
            ("bytes=99999999999999999999-", Range::Whole),
            ("items=0-1", Range::Whole),
        ] {
            assert_eq!(parse_range(h, 1000), want, "{h}");
        }
        assert_eq!(parse_range("bytes=0-", 0), Range::Outside);
        assert_eq!(parse_range("bytes=-5", 0), Range::Outside);
    }

    #[test]
    fn validators() {
        assert!(etag_matches("\"a\"", "\"a\""));
        assert!(etag_matches("\"b\", W/\"a\"", "\"a\""));
        assert!(etag_matches("*", "\"a\""));
        assert!(!etag_matches("\"b\"", "\"a\""));
        assert!(!etag_matches("", "\"a\""));
    }
}
