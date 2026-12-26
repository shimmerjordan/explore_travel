//! `/app/`：手机和车机的应用内更新来这里取清单和安装包，不用登录。
//!
//! 先看数据目录的 `app/`（自己放进去的），没有再看镜像自带的那一份。只给 `latest.json` 和
//! `.apk`：别的文件就算误放进来也取不到。格式见 docs/car.md 的「更新清单」。
//!
//! 同一个版本号可能重新打包再发一次，所以安装包不能只按名字长期缓存。清单给出去的时候，
//! 每个安装包的地址后面都带上它的内容编号，照着这个地址来取的才让缓存一直留着——手机多、
//! 前面又有 CDN 的时候，家里的上行只用出一份。

use crate::files;
use crate::http::{Out, Request};
use crate::static_files::open_within;
use serde_json::{json, Value};
use std::fs::File;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

const LIST: &str = "latest.json";

/// 清单本身不会超过几 KB。
const MAX_LIST: u64 = 256 << 10;

pub fn serve(req: &Request, dirs: &[PathBuf], name: &str, version: Option<&str>) -> Out {
    let missing = || {
        Out::json(404, json!({"error":"not found"})).with("X-Content-Type-Options", "nosniff")
    };
    if !plain_name(name) || !(name == LIST || name.ends_with(".apk")) {
        return missing();
    }
    let Some((dir, file)) = dirs.iter().find_map(|d| Some((d, open(d, name)?))) else {
        return missing();
    };
    if name == LIST {
        return match read_list(file) {
            Some(list) => Out::json(200, stamped(list)).with("Cache-Control", "no-cache"),
            None => {
                eprintln!("ERROR: {}/{LIST} is not a JSON object", dir.display());
                Out::json(500, json!({"error":"broken latest.json"}))
            }
        };
    }

    let Ok(meta) = file.metadata() else { return missing() };
    let listed = open(dir, LIST)
        .and_then(read_list)
        .and_then(|l| sha_in(&l, name, meta.len()));
    let etag = match &listed {
        // 换了容器、搬了目录，只要还是同一个包，下到一半的就能接着下。
        Some(sha) => format!("\"{sha}\""),
        None => {
            let at = meta.modified().ok().and_then(|t| t.duration_since(UNIX_EPOCH).ok());
            format!("\"{:x}-{:x}\"", meta.len(), at.map_or(0, |d| d.as_nanos()))
        }
    };
    let exact = version.is_some_and(|v| listed.as_deref().is_some_and(|sha| stamp(sha) == v));
    files::answer(req, file, meta.len(), &etag, "application/vnd.android.package-archive")
        .with(
            "Cache-Control",
            if exact { "public, max-age=31536000, immutable" } else { "no-cache" },
        )
        .with("Content-Disposition", &format!("attachment; filename=\"{name}\""))
}

/// 单独一个文件名：不带目录，不以点开头。
fn plain_name(name: &str) -> bool {
    name.starts_with(|c: char| c.is_ascii_alphanumeric())
        && name.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b'_' | b'+'))
}

fn open(dir: &Path, name: &str) -> Option<File> {
    let root = dir.canonicalize().ok()?;
    let file = open_within(&root, &root.join(name))?;
    file.metadata().ok()?.is_file().then_some(file)
}

fn read_list(file: File) -> Option<Value> {
    let mut text = String::new();
    file.take(MAX_LIST).read_to_string(&mut text).ok()?;
    serde_json::from_str::<Value>(&text).ok().filter(Value::is_object)
}

fn sha_of(package: &Value) -> Option<&str> {
    package["sha256"].as_str().filter(|s| s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit()))
}

fn stamp(sha: &str) -> &str {
    &sha[..12]
}

/// 清单里登记的 `name` 的校验值；大小对不上说明文件换过而清单没换，不能信。
fn sha_in(list: &Value, name: &str, len: u64) -> Option<String> {
    let package = list["packages"].as_array()?.iter().find(|p| p["url"] == name)?;
    (package["size"].as_u64() == Some(len)).then(|| sha_of(package).map(str::to_string))?
}

fn stamped(mut list: Value) -> Value {
    for package in list["packages"].as_array_mut().into_iter().flatten() {
        let Some(sha) = sha_of(package).map(|s| stamp(s).to_string()) else { continue };
        // 写成别处完整地址的原样留着。
        if let Some(url) = package["url"].as_str().filter(|u| plain_name(u)) {
            package["url"] = json!(format!("{url}?v={sha}"));
        }
    }
    list
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::http::{self, Service};
    use crate::testdir::TestDir;
    use std::io::Write;
    use std::net::{SocketAddr, TcpListener, TcpStream};
    use std::sync::Arc;

    struct Site(Vec<PathBuf>);
    impl Service for Site {
        fn handle(&self, req: &mut Request) -> Out {
            let (path, version) = match req.target.split_once("?v=") {
                Some((p, v)) => (p.to_string(), Some(v.to_string())),
                None => (req.target.clone(), None),
            };
            serve(req, &self.0, path.trim_start_matches("/app/"), version.as_deref())
        }
        fn sent(&self, _: &Request, _: u16, _: u64) {}
    }

    fn sha(c: char) -> String {
        c.to_string().repeat(64)
    }

    fn release(d: &Path, build: u32, apk: &[u8], sha: &str) {
        std::fs::write(d.join("a-arm64.apk"), apk).unwrap();
        let list = json!({"format": 1, "build": build, "packages": [
            {"abis": ["arm64-v8a"], "url": "a-arm64.apk", "size": apk.len(), "sha256": sha},
            {"abis": ["x86_64"], "url": "https://cdn.example/b.apk", "size": 1, "sha256": sha},
        ]});
        std::fs::write(d.join(LIST), list.to_string()).unwrap();
    }

    fn start(dirs: &[&Path]) -> SocketAddr {
        let dirs = dirs.iter().map(|d| d.to_path_buf()).collect();
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = l.local_addr().unwrap();
        std::thread::spawn(move || http::run(l, http::Limits::for_conns(16), Arc::new(Site(dirs))));
        addr
    }

    fn get(addr: SocketAddr, path: &str, extra: &str) -> (u16, String, Vec<u8>) {
        let mut s = TcpStream::connect(addr).unwrap();
        write!(s, "GET {path} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n{extra}\r\n").unwrap();
        let mut all = Vec::new();
        s.read_to_end(&mut all).unwrap();
        let at = all.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
        let head = String::from_utf8_lossy(&all[..at]).into_owned();
        (head[9..12].parse().unwrap(), head, all[at + 4..].to_vec())
    }

    #[test]
    fn the_list_and_the_package_it_points_to() {
        let d = TestDir::new();
        release(&d, 7, b"0123456789", &sha('a'));
        let addr = start(&[&d]);
        let (code, head, body) = get(addr, "/app/latest.json", "");
        assert!(code == 200 && head.contains("Cache-Control: no-cache"), "{head}");
        let list: Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(list["build"], 7);
        assert_eq!(list["packages"][0]["url"], "a-arm64.apk?v=aaaaaaaaaaaa");
        assert_eq!(list["packages"][1]["url"], "https://cdn.example/b.apk");

        let (code, head, body) = get(addr, "/app/a-arm64.apk?v=aaaaaaaaaaaa", "");
        assert_eq!((code, body.as_slice()), (200, b"0123456789".as_slice()));
        let etag = format!("ETag: \"{}\"", sha('a'));
        for want in [&etag, "immutable", "Accept-Ranges: bytes", "Content-Length: 10", "vnd.android"] {
            assert!(head.contains(want), "{want} — {head}");
        }
        // 没带编号、或者带的是上一次打包的编号，都不能让缓存留着。
        for old in ["/app/a-arm64.apk", "/app/a-arm64.apk?v=bbbbbbbbbbbb"] {
            assert!(get(addr, old, "").1.contains("Cache-Control: no-cache"), "{old}");
        }
        // 文件换了清单没换：校验值不能再用。
        std::fs::write(d.join("a-arm64.apk"), b"other").unwrap();
        let (_, head, _) = get(addr, "/app/a-arm64.apk?v=aaaaaaaaaaaa", "");
        assert!(!head.contains(&etag) && head.contains("no-cache"), "{head}");
    }

    #[test]
    fn an_interrupted_download_picks_up_where_it_stopped() {
        let d = TestDir::new();
        release(&d, 7, b"0123456789", &sha('a'));
        let addr = start(&[&d]);
        let etag = sha('a');
        let rest = format!("Range: bytes=4-\r\nIf-Range: \"{etag}\"\r\n");
        let (code, head, body) = get(addr, "/app/a-arm64.apk", &rest);
        assert_eq!((code, body.as_slice()), (206, b"456789".as_slice()));
        assert!(head.contains("Content-Range: bytes 4-9/10") && head.contains("Content-Length: 6"), "{head}");
        // 已经下完了还来要后面的。
        let (code, head, _) = get(addr, "/app/a-arm64.apk", "Range: bytes=10-\r\n");
        assert!(code == 416 && head.contains("Content-Range: bytes */10"), "{head}");
        // 半路上换了包：从头给整个新的，不能接到旧的后面。
        release(&d, 8, b"ABCDEFGHIJ", &sha('b'));
        let (code, _, body) = get(addr, "/app/a-arm64.apk", &rest);
        assert_eq!((code, body.as_slice()), (200, b"ABCDEFGHIJ".as_slice()));
        assert_eq!(get(addr, "/app/a-arm64.apk", &format!("If-None-Match: \"{}\"\r\n", sha('b'))).0, 304);
    }

    #[test]
    fn your_own_files_win_over_the_ones_in_the_image() {
        let (mine, image) = (TestDir::new(), TestDir::new());
        release(&image, 5, b"from-image", &sha('a'));
        let addr = start(&[&mine, &image]);
        let build = || serde_json::from_slice::<Value>(&get(addr, "/app/latest.json", "").2).unwrap()["build"].clone();
        assert_eq!(build(), 5);
        release(&mine, 9, b"mine", &sha('b'));
        assert_eq!(build(), 9);
        assert_eq!(get(addr, "/app/a-arm64.apk", "").2, b"mine");
    }

    /// 不用登录就能到这里，所以目录里、目录外的别的东西都不能带出去。
    #[test]
    fn nothing_else_can_be_fetched() {
        let (d, outside) = (TestDir::new(), TestDir::new());
        release(&d, 1, b"apk", &sha('a'));
        std::fs::write(d.join("keystore.jks"), "SECRET").unwrap();
        std::fs::write(d.join(".hidden.apk"), "SECRET").unwrap();
        std::fs::create_dir(d.join("dir.apk")).unwrap();
        std::fs::write(outside.join("x.apk"), "SECRET").unwrap();
        std::fs::write(outside.join("admin.json"), "SECRET").unwrap();
        std::os::unix::fs::symlink(outside.join("x.apk"), d.join("link.apk")).unwrap();
        std::os::unix::fs::symlink(&outside, d.join("sub")).unwrap();
        let addr = start(&[&d]);
        let up = outside.file_name().unwrap().to_str().unwrap();
        for bad in [
            "/app/", "/app/keystore.jks", "/app/.hidden.apk", "/app/dir.apk", "/app/link.apk",
            "/app/sub/x.apk", "/app/nope.apk", "/app/..", "/app/a-arm64.apk/",
            &format!("/app/../{up}/x.apk"), &format!("/app/..%2f{up}%2fx.apk"),
            &format!("/app/%2e%2e/{up}/x.apk"), &format!("/app//{up}/x.apk"), "/app/%2e%2e%2fadmin.json",
            "/app/x.apk%00.json", "/app/..\\x.apk",
        ] {
            let (code, head, body) = get(addr, bad, "");
            assert_eq!(code, 404, "{bad} → {head}");
            assert!(!String::from_utf8_lossy(&body).contains("SECRET"), "{bad}");
            assert!(!head.contains("text/html"), "{bad} must not answer with a page");
        }
        // 清单换成指向外面的链接，一样取不到。
        std::fs::remove_file(d.join(LIST)).unwrap();
        std::os::unix::fs::symlink(outside.join("admin.json"), d.join(LIST)).unwrap();
        assert_eq!(get(addr, "/app/latest.json", "").0, 404);
    }

    #[test]
    fn no_release_at_all_is_a_plain_404() {
        let empty = TestDir::new();
        let addr = start(&[Path::new("/nonexistent"), &empty]);
        assert_eq!(get(addr, "/app/latest.json", "").0, 404);
    }
}
