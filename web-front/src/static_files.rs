//! Static hosting for the Flutter web build, with an SPA fallback to
//! `index.html` for any path that doesn't resolve to a real file.
//!
//! This module serves whatever directory the operator points `EJ_WEB_ROOT`
//! at, so a single missed traversal case here is a filesystem read
//! primitive for anyone who can reach the port. Two independent checks
//! apply, and both have to hold:
//!
//!   1. The decoded URL path is split into `/`-segments, and `.`/`..`
//!      segments are dropped outright -- one segment at a time, never by
//!      string replacement (a single-pass `str::replace("../", "")` has a
//!      well-known bypass: `"..././".replace("../", "")` leaves `".."`
//!      behind). Decoding happens *before* splitting, so an encoded
//!      traversal (`..%2f`) is caught too, not smuggled past the filter.
//!   2. Every segment is appended with `PathBuf::push` (never string
//!      concatenation, which can blur a sibling directory into looking like
//!      a child of `root` -- see the tests), the candidate is then *opened*,
//!      and containment is decided against the inode that was actually
//!      opened rather than against the path that was requested (see
//!      `open_within`). That second check is what catches a symlink under
//!      `root` that points outside of it: dropping `..` segments doesn't
//!      help there, because the escape happens during symlink resolution,
//!      not in the URL text.
//!
//! Check 2 deliberately works on an open file descriptor, not on a path.
//! Canonicalizing a path and then reading that path is two separate lookups
//! with a window in between, and the window is exploitable: an attacker who
//! can rename inside `root` (the same capability the symlink attack needs)
//! can flip a name between a regular file and a symlink-to-outside, so a
//! path that passed the check is not the file that gets read. Holding the
//! descriptor collapses check and read onto one inode -- the file cannot be
//! swapped after it has been opened, only unlinked -- which is why the
//! containment comparison uses `/proc/self/fd/<n>` and the bytes are read
//! from the same `File` that was checked. If procfs is unavailable the
//! module fails closed (serves nothing) rather than falling back to the
//! raceable path comparison; see `open_within`.
//!
//! The tradeoff of check 2: a *legitimate* symlink under `root` that
//! happens to point outside of it is refused right along with a malicious
//! one -- this module has no way to tell the two apart, and the deliberate
//! choice here is to refuse rather than trust the symlink's target.
//!
//! What the packing script (`scripts/pack-web.mjs`) leaves next to the files --
//! `pack.json` plus `.br` / `.gz` copies -- is an optimisation, never a
//! requirement: a plain `flutter build web` directory mounted at `EJ_WEB_ROOT`
//! is served correctly without any of it, just larger and revalidated more
//! often.

use serde::Deserialize;
use std::collections::HashMap;
use std::fs::{File, Metadata};
use std::os::fd::AsRawFd;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

/// Result of resolving one request against the web root.
pub enum Served {
    File(Found),
    NotConfigured,
    NotFound,
}

pub struct Found {
    pub file: File,
    pub len: u64,
    pub mime: &'static str,
    pub etag: String,
    /// `br` / `gzip` when a pre-compressed copy was picked.
    pub encoding: Option<&'static str>,
    /// The answer depends on `Accept-Encoding`, whichever copy was picked.
    pub varies: bool,
    pub life: Life,
}

/// How long a browser may keep the file without asking again.
#[derive(Debug, PartialEq, Clone, Copy)]
pub enum Life {
    /// This URL can only ever mean these bytes: the content hash is in it.
    Forever,
    /// Ask every time; an unchanged file costs one 304.
    Ask,
    /// Not packed, so there is nothing to tell a new deploy apart by.
    Hour,
}

/// The web root plus the packing script's list of what is in it.
pub struct Site {
    root: PathBuf,
    packed: Mutex<Arc<Packed>>,
}

#[derive(Default)]
struct Packed {
    /// Length and mtime of the `pack.json` this was read from.
    stamp: Option<(u64, SystemTime)>,
    files: HashMap<String, Entry>,
}

#[derive(Deserialize)]
struct Entry {
    hash: String,
    /// Length of the uncompressed file. If the file on disk has another length,
    /// someone replaced it without packing again and the entry is worthless.
    len: u64,
    #[serde(default)]
    br: bool,
    #[serde(default)]
    gz: bool,
    /// The path itself carries a version.
    #[serde(default)]
    forever: bool,
}

const PACK_LIST: &str = "pack.json";

impl Site {
    pub fn new(root: &Path) -> Site {
        Site {
            root: root.to_path_buf(),
            packed: Mutex::default(),
        }
    }

    /// The list, re-read when the file changed: the root may be a mount whose
    /// contents get swapped under a running server.
    fn packed(&self, canonical_root: &Path) -> Arc<Packed> {
        let path = canonical_root.join(PACK_LIST);
        let file = open_within(canonical_root, &path);
        let stamp = file
            .as_ref()
            .and_then(|f| f.metadata().ok())
            .and_then(|m| Some((m.len(), m.modified().ok()?)));
        let mut cur = self.packed.lock().unwrap();
        if cur.stamp != stamp {
            let files = file
                .and_then(|f| match serde_json::from_reader(std::io::BufReader::new(f)) {
                    Ok(files) => Some(files),
                    Err(e) => {
                        eprintln!("WARN: static: cannot read {PACK_LIST} ({e}); serving plain files");
                        None
                    }
                })
                .unwrap_or_default();
            *cur = Arc::new(Packed { stamp, files });
        }
        cur.clone()
    }
}

/// Whether `Accept-Encoding` lists `coding` (and not with `q=0`). `*` is not
/// taken as a yes: a client that means br says br.
pub fn accepts(header: Option<&str>, coding: &str) -> bool {
    header.unwrap_or("").split(',').any(|part| {
        let mut bits = part.split(';').map(str::trim);
        bits.next().is_some_and(|name| name.eq_ignore_ascii_case(coding))
            && !bits.any(|p| {
                p.strip_prefix("q=").is_some_and(|q| q.parse::<f32>().is_ok_and(|q| q <= 0.0))
            })
    })
}

/// Shown at `/` (and other paths that expect a page, see `main.rs`) when
/// `EJ_WEB_ROOT` is missing or empty, so an operator who starts the container
/// without a web build gets an explanation instead of a bare 404.
pub const SETUP_HTML: &str = r#"<!doctype html>
<html>
<head><meta charset="utf-8"><title>explore_journal</title></head>
<body>
<h1>No web build is mounted</h1>
<p>This image's <code>/web</code> directory is empty, so there is nothing to
serve here yet. Either:</p>
<ul>
<li>mount a directory containing a Flutter web build at the path
<code>EJ_WEB_ROOT</code> points to, or</li>
<li>use an image tag that already bundles the web build.</li>
</ul>
</body>
</html>
"#;

/// Serve `url_path` from the site. The caller has already stripped the query
/// string; `version` is its `v` parameter, i.e. the content hash the page
/// expects to get.
pub fn serve(site: &Site, url_path: &str, version: Option<&str>, accept: Option<&str>) -> Served {
    let canonical_root = match site.root.canonicalize() {
        Ok(p) => p,
        Err(_) => return Served::NotConfigured,
    };
    match is_empty_or_placeholder_only(&canonical_root) {
        Ok(true) => return Served::NotConfigured,
        Ok(false) => {}
        // A root that exists but can't be listed (wrong owner, mode 000, a
        // bind mount that didn't come back after a reboot) is NOT "empty":
        // reporting it as `NotConfigured` would show the operator a page
        // saying the directory has no web build in it, sending them off to
        // fix a mount that is already mounted. The real errno goes to the
        // log only, per this crate's convention of never putting filesystem
        // detail in a response body.
        Err(e) => {
            eprintln!(
                "ERROR: static: cannot list web root {}: {e}",
                canonical_root.display()
            );
            return Served::NotFound;
        }
    }

    let packed = site.packed(&canonical_root);
    let candidate = resolve(&canonical_root, url_path);
    if let Some(found) = find(&canonical_root, &candidate, &packed, version, accept) {
        return Served::File(found);
    }
    // Something that names a file and isn't there is a 404. Handing out the
    // page instead makes a script tag choke on `<!DOCTYPE html>`, which is a
    // blank screen with nothing to say why.
    if !expects_a_page(url_path) {
        return Served::NotFound;
    }
    // Either nothing matched, or it matched a directory, or containment refused
    // it -- all of them are "this path had no asset". The shell goes through
    // the exact same containment check: `root/index.html` being a symlink out
    // of the root is no more trustworthy than any other escape.
    match find(&canonical_root, &canonical_root.join("index.html"), &packed, None, accept) {
        Some(found) => Served::File(found),
        None => Served::NotFound,
    }
}

/// Whether a path is a page rather than a file: its last segment has no
/// extension. A Flutter build asks for `/version.json`, `/main.dart.js`,
/// `/canvaskit/canvaskit.wasm`; `/` and deep links like `/settings/sync` are
/// pages.
pub fn expects_a_page(path: &str) -> bool {
    !path.rsplit('/').next().unwrap_or("").contains('.')
}

/// Open `path`, confirm it is contained and is a regular file, and pick the
/// smallest copy the client can read. `None` means "treat this as a miss".
fn find(
    canonical_root: &Path,
    path: &Path,
    packed: &Packed,
    version: Option<&str>,
    accept: Option<&str>,
) -> Option<Found> {
    let file = open_within(canonical_root, path)?;
    // Stat the *descriptor*, not the path, for the same reason containment is
    // checked on the descriptor: this is the file that will be read.
    let meta = file.metadata().ok()?;
    // A directory (or a fifo/socket someone dropped in the web root) is never
    // read directly -- reading it would surface an I/O error for what is
    // really just a miss.
    if !meta.is_file() {
        return None;
    }

    // MIME comes from the *requested* name, not from the opened inode's name:
    // a symlink `foo.js -> bar.txt` inside the root is legitimate, and the
    // client asked for a script.
    let mime = mime_for(path.file_name().and_then(|n| n.to_str()).unwrap_or(""));
    let entry = path
        .strip_prefix(canonical_root)
        .ok()
        .and_then(|p| packed.files.get(p.to_str()?))
        .filter(|e| e.len == meta.len());
    let Some(entry) = entry else {
        let ask = packed.stamp.is_some() || mime.starts_with("text/html") || is_service_worker(path);
        return Some(Found {
            len: meta.len(),
            etag: etag_for(&meta),
            file,
            mime,
            encoding: None,
            varies: false,
            life: if ask { Life::Ask } else { Life::Hour },
        });
    };

    let known = entry.forever || version.is_some_and(|v| v == entry.hash);
    let life = if known && !mime.starts_with("text/html") && !is_service_worker(path) {
        Life::Forever
    } else {
        Life::Ask
    };
    let copies = [(entry.br, "br", "br"), (entry.gz, "gzip", "gz")];
    for (there, coding, ext) in copies {
        if !there || !accepts(accept, coding) {
            continue;
        }
        let mut name = path.as_os_str().to_owned();
        name.push(".");
        name.push(ext);
        let small = open_within(canonical_root, Path::new(&name))
            .and_then(|f| f.metadata().ok().filter(Metadata::is_file).map(|m| (f, m.len())));
        if let Some((file, len)) = small {
            return Some(Found {
                file,
                len,
                mime,
                // Different bytes, different validator -- a range of one copy
                // must never be glued onto the other.
                etag: format!("\"{}-{ext}\"", entry.hash),
                encoding: Some(coding),
                varies: true,
                life,
            });
        }
    }
    Some(Found {
        len: meta.len(),
        etag: format!("\"{}\"", entry.hash),
        file,
        mime,
        encoding: None,
        varies: entry.br || entry.gz,
        life,
    })
}

/// How browsers that still run a service worker from an older deploy find out
/// that it is gone.
fn is_service_worker(path: &Path) -> bool {
    path.file_name().is_some_and(|n| n == "flutter_service_worker.js")
}

/// Set once the procfs lookup in `open_within` has failed, so a platform
/// without `/proc/self/fd` logs the explanation a single time instead of once
/// per request.
static PROCFS_WARNED: AtomicBool = AtomicBool::new(false);

/// Open `path` and return the handle only if the inode that was actually
/// opened lies inside `canonical_root`.
///
/// The containment comparison is done on `/proc/self/fd/<n>`, the kernel's
/// name for the open descriptor, rather than on `path` or on
/// `path.canonicalize()`. Checking a path and then reading it are two
/// lookups, and between them the name can be re-pointed at a symlink
/// leading out of the root; the descriptor cannot be re-pointed once opened,
/// so checking it and reading it is one atomic decision about one inode.
///
/// `strip_prefix` compares path *components*, not characters -- `/x/webother`
/// is not inside `/x/web` even though one string is a prefix of the other
/// (see the sibling-directory tests).
///
/// If the procfs lookup fails, this refuses to serve rather than falling
/// back to comparing paths: the fallback is exactly the raceable check this
/// exists to remove, and a static file server that serves nothing is a much
/// smaller problem than one that can be raced into reading `/data`.
pub fn open_within(canonical_root: &Path, path: &Path) -> Option<File> {
    let f = File::open(path).ok()?;
    let opened = match std::fs::read_link(format!("/proc/self/fd/{}", f.as_raw_fd())) {
        Ok(p) => p,
        Err(e) => {
            if !PROCFS_WARNED.swap(true, Ordering::Relaxed) {
                eprintln!(
                    "ERROR: static: cannot resolve /proc/self/fd ({e}); refusing to serve \
                     any static file. Containment against the web root is checked on the \
                     open descriptor and there is no non-raceable substitute for it, so \
                     this fails closed. Mount procfs into the container, or put the web \
                     build behind a separate static file server."
                );
            }
            return None;
        }
    };
    if opened.strip_prefix(canonical_root).is_ok() {
        Some(f)
    } else {
        None
    }
}

/// Cache validator for a file the packing script knows nothing about: length
/// plus mtime, which together change on every real redeploy.
///
/// The mtime's sub-second part is included on purpose: two consecutive
/// deploys can land inside the same wall-clock second, and a validator that
/// can't tell them apart would serve the previous build's bytes.
fn etag_for(meta: &Metadata) -> String {
    let (secs, nanos) = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| (d.as_secs(), d.subsec_nanos()))
        .unwrap_or((0, 0));
    format!("\"{:x}-{:x}.{:x}\"", meta.len(), secs, nanos)
}

/// Map `url_path` onto a candidate path under `canonical_root` -- see the
/// module doc for why segments are filtered rather than string-replaced. The
/// result is only a *candidate*: whether it is contained is decided by
/// `open_within` on the opened descriptor, not here.
fn resolve(canonical_root: &Path, url_path: &str) -> PathBuf {
    let path_only = url_path.split('?').next().unwrap_or("");
    let decoded = percent_decode(path_only);

    let mut joined = canonical_root.to_path_buf();
    for seg in decoded.split('/') {
        match seg {
            "" | "." | ".." => continue, // dropped, never resolved against a parent
            s => joined.push(s),
        }
    }
    joined
}

/// A directory that holds nothing but the git placeholder counts as "not
/// configured" -- the same as a missing directory -- rather than serving an
/// empty tree with no `index.html`. An unreadable directory is neither, and
/// the error is propagated so the caller can say so; see `serve`.
fn is_empty_or_placeholder_only(dir: &Path) -> std::io::Result<bool> {
    let entries = std::fs::read_dir(dir)?;
    Ok(entries
        .filter_map(|e| e.ok())
        .all(|e| e.file_name() == ".gitkeep"))
}

/// Percent-decode a URL path. Unlike query-string decoding, `+` is left
/// alone here -- it's a literal character in a path segment, not a space
/// encoding (that convention is specific to `application/x-www-form-urlencoded`
/// query strings and bodies).
fn percent_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            let hi = (bytes[i + 1] as char).to_digit(16);
            let lo = (bytes[i + 2] as char).to_digit(16);
            if let (Some(h), Some(l)) = (hi, lo) {
                out.push((h * 16 + l) as u8);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// MIME table covering what a Flutter web build actually produces. Unknown
/// extensions fall back to `application/octet-stream` rather than guessing.
pub fn mime_for(name: &str) -> &'static str {
    let ext = match name.rsplit_once('.') {
        Some((_, ext)) => ext,
        None => "",
    };
    match ext.to_ascii_lowercase().as_str() {
        "html" => "text/html; charset=utf-8",
        "js" => "text/javascript; charset=utf-8",
        "css" => "text/css; charset=utf-8",
        // `charset=utf-8` matches what the JSON API routes send. JSON is
        // UTF-8 by definition, so the parameter is redundant per RFC 8259 --
        // but having two different Content-Types for the same media type in
        // one server invites someone to "fix" the mismatch by dropping the
        // charset from the API instead, where it is not redundant to the
        // browsers that still sniff.
        "json" | "map" => "application/json; charset=utf-8",
        "wasm" => "application/wasm",
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "webp" => "image/webp",
        "svg" => "image/svg+xml",
        "ico" => "image/x-icon",
        "woff2" => "font/woff2",
        "ttf" => "font/ttf",
        "otf" => "font/otf",
        "bin" => "application/octet-stream",
        "txt" => "text/plain; charset=utf-8",
        _ => "application/octet-stream",
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testdir::TestDir;

    /// What the client ends up with, file read out.
    enum Served {
        File { bytes: Vec<u8>, mime: &'static str },
        NotConfigured,
        NotFound,
    }

    fn serve(root: &Path, url_path: &str) -> Served {
        match super::serve(&Site::new(root), url_path, None, None) {
            super::Served::File(f) => Served::File { bytes: read(f.file), mime: f.mime },
            super::Served::NotConfigured => Served::NotConfigured,
            super::Served::NotFound => Served::NotFound,
        }
    }

    fn read(mut f: File) -> Vec<u8> {
        let mut b = Vec::new();
        std::io::Read::read_to_end(&mut f, &mut b).unwrap();
        b
    }

    fn found(site: &Site, path: &str, v: Option<&str>, accept: &str) -> Found {
        match super::serve(site, path, v, Some(accept)) {
            super::Served::File(f) => f,
            _ => panic!("{path} not served"),
        }
    }

    #[test]
    fn mime_table_covers_flutter_web_assets() {
        assert_eq!(mime_for("index.html"), "text/html; charset=utf-8");
        assert_eq!(mime_for("main.dart.js"), "text/javascript; charset=utf-8");
        assert_eq!(mime_for("sqlite3.wasm"), "application/wasm");
        assert_eq!(mime_for("style.css"), "text/css; charset=utf-8");
        assert_eq!(mime_for("manifest.json"), "application/json; charset=utf-8");
        assert_eq!(mime_for("main.dart.js.map"), "application/json; charset=utf-8");
        assert_eq!(mime_for("icon.png"), "image/png");
        assert_eq!(mime_for("f.woff2"), "font/woff2");
        assert_eq!(mime_for("unknown.xyz"), "application/octet-stream");
    }

    #[test]
    fn empty_or_missing_root_yields_not_configured() {
        let d = TestDir::new();
        assert!(matches!(serve(&d, "/"), Served::NotConfigured));
        assert!(matches!(serve(&d.join("nope"), "/"), Served::NotConfigured));
    }

    /// A root that exists but cannot be listed is a broken mount or a
    /// permissions mistake, NOT an empty directory -- reporting
    /// `NotConfigured` would show the operator a setup page telling them the
    /// directory is empty while the file they need is sitting right there,
    /// unreadable.
    #[test]
    fn unreadable_root_is_not_reported_as_unconfigured() {
        use std::os::unix::fs::PermissionsExt;
        let d = TestDir::new();
        std::fs::write(d.join("index.html"), "hi").unwrap();
        std::fs::set_permissions(&d, std::fs::Permissions::from_mode(0o000)).unwrap();

        // Running as root defeats the whole premise (mode 000 is still
        // readable), so verify the setup actually denies access first rather
        // than passing vacuously.
        let denied = std::fs::read_dir(&d).is_err();
        let got = serve(&d, "/");
        std::fs::set_permissions(&d, std::fs::Permissions::from_mode(0o755)).unwrap();

        if !denied {
            eprintln!("SKIP unreadable_root_is_not_reported_as_unconfigured: this user can \
                       still list a mode-000 directory (running as root?)");
            return;
        }
        assert!(
            matches!(got, Served::NotFound),
            "an unreadable root must not be reported as an empty one"
        );
    }

    #[test]
    fn serves_index_at_root() {
        let d = TestDir::new();
        std::fs::write(d.join("index.html"), "<h1>hi</h1>").unwrap();
        match serve(&d, "/") {
            Served::File { bytes, mime, .. } => {
                assert_eq!(bytes, b"<h1>hi</h1>");
                assert_eq!(mime, "text/html; charset=utf-8");
            }
            _ => panic!("根路径应返回 index.html"),
        }
    }

    #[test]
    fn unknown_path_falls_back_to_index() {
        let d = TestDir::new();
        std::fs::write(d.join("index.html"), "<h1>spa</h1>").unwrap();
        match serve(&d, "/deep/link") {
            Served::File { bytes, .. } => assert_eq!(bytes, b"<h1>spa</h1>"),
            _ => panic!("未命中路径应回退 index.html"),
        }
    }

    #[test]
    fn serves_nested_asset() {
        let d = TestDir::new();
        std::fs::create_dir_all(d.join("assets")).unwrap();
        std::fs::write(d.join("assets/a.png"), [0x89, 0x50]).unwrap();
        match serve(&d, "/assets/a.png") {
            Served::File { mime, .. } => assert_eq!(mime, "image/png"),
            _ => panic!("嵌套资源应能取到"),
        }
    }

    /// The plan's own version of this test has a `_ => {}` arm that treats
    /// "returned NotFound" and "returned some other file" as equally
    /// passing -- it only proves the secret didn't leak, not that the
    /// implementation actually filters by path segment. The added
    /// `assert_eq!(bytes, b"ok")` below closes that gap: a traversal attempt
    /// against a *configured* root may only ever produce the SPA fallback,
    /// nothing else.
    #[test]
    fn path_traversal_is_refused() {
        let (outer, d) = nested_root();
        std::fs::write(d.join("index.html"), "ok").unwrap();
        std::fs::write(outer.join("wf-secret.txt"), "TOPSECRET").unwrap();
        for attack in ["/../wf-secret.txt", "/..%2fwf-secret.txt", "/a/../../wf-secret.txt"] {
            match serve(&d, attack) {
                Served::File { bytes, .. } => {
                    assert_ne!(bytes, b"TOPSECRET", "路径穿越必须被拒: {attack}");
                    assert_eq!(bytes, b"ok", "穿越路径只能落到 index.html 回退: {attack}");
                }
                Served::NotFound => {}
                Served::NotConfigured => panic!("root 已配置，不应是 NotConfigured: {attack}"),
            }
        }
    }

    /// `root`'s basename plus "other" is a *sibling* directory, not a child
    /// of it -- e.g. root=`/tmp/x/web`, sibling=`/tmp/x/webother`. A
    /// containment check built by turning both paths into strings and
    /// calling `starts_with` on them would wrongly treat the sibling as
    /// "inside" root, since the two strings share a prefix even though the
    /// paths themselves don't share a parent/child relationship. Appending
    /// path segments one at a time with `PathBuf::push` (rather than
    /// `format!("{root}{url_path}")`) can't produce this confusion: `push`
    /// always inserts its own separator, so there is no URL path that joins
    /// onto `root` and lands on `root`'s sibling.
    ///
    /// This test therefore only falsifies the *join*, not the containment
    /// check -- `symlink_into_prefix_sharing_sibling_is_refused` below is the
    /// one that falsifies the containment check.
    #[test]
    fn sibling_directory_sharing_a_path_prefix_is_not_reachable() {
        let (outer, root) = nested_root();
        std::fs::write(root.join("index.html"), "root-index").unwrap();
        let sibling = outer.join("webother");
        std::fs::create_dir(&sibling).unwrap();
        std::fs::write(sibling.join("secret.txt"), "TOPSECRET").unwrap();

        // Deliberately no leading slash: this is the exact input shape a
        // naive `format!("{}{}", root.display(), url_path)` join would
        // concatenate directly onto root's string form with no separator in
        // between, landing on the sibling.
        assert!(matches!(serve(&root, "other/secret.txt"), Served::NotFound));
        // The same shape without an extension lands on the page.
        std::fs::write(sibling.join("secret"), "TOPSECRET").unwrap();
        match serve(&root, "other/secret") {
            Served::File { bytes, .. } => assert_eq!(bytes, b"root-index"),
            _ => panic!("expected the SPA shell"),
        }
    }

    /// The case that actually falsifies *how* containment is judged.
    ///
    /// `sibling_directory_sharing_a_path_prefix_is_not_reachable` can't:
    /// there is no URL that makes the join land on the sibling, so the
    /// containment check never even sees an out-of-root path. And
    /// `symlink_escaping_root_is_refused` can't either: its target doesn't
    /// share a string prefix with the root, so a
    /// `to_string_lossy().starts_with()` check rejects it correctly by
    /// accident.
    ///
    /// Both weaknesses are needed at once to expose a string-prefix check: a
    /// symlink *inside* the root pointing at a sibling directory whose name
    /// merely starts with the root's name. Then the resolved target is
    /// genuinely outside the root while its string form still starts with the
    /// root's string form -- `strip_prefix` refuses it, `starts_with` lets it
    /// through.
    #[test]
    fn symlink_into_prefix_sharing_sibling_is_refused() {
        let (outer, root) = nested_root();
        std::fs::write(root.join("index.html"), "root-index").unwrap();
        let sibling = outer.join("webother");
        std::fs::create_dir(&sibling).unwrap();
        std::fs::write(sibling.join("secret.txt"), "TOPSECRET-SIBLING").unwrap();

        std::os::unix::fs::symlink(&sibling, root.join("link")).unwrap();

        // Guard against the test passing because the setup silently failed.
        assert!(
            sibling.to_string_lossy().starts_with(&*root.to_string_lossy()),
            "test premise: the sibling's path must share a string prefix with the root"
        );

        match serve(&root, "/link/secret.txt") {
            Served::File { bytes, .. } => {
                assert_ne!(
                    bytes, b"TOPSECRET-SIBLING",
                    "containment must be judged on path components, not on string prefixes"
                );
                assert_eq!(bytes, b"root-index", "must land on the SPA shell, nothing else");
            }
            Served::NotFound => {}
            Served::NotConfigured => panic!("root is populated, must not be NotConfigured"),
        }
    }

    /// A symlink under `root` pointing at a file outside of it must not be
    /// followed out. This is the case the segment-based `..`/`.` filtering
    /// does NOT catch -- the escape happens when the symlink is resolved, not
    /// in the URL text -- so it's `open_within`'s containment check on the
    /// opened descriptor that has to catch it instead.
    #[test]
    fn symlink_escaping_root_is_refused() {
        let (outer, d) = nested_root();
        std::fs::write(d.join("index.html"), "spa-index").unwrap();
        let outside = outer.join("outside.txt");
        std::fs::write(&outside, "TOPSECRET").unwrap();
        std::os::unix::fs::symlink(&outside, d.join("escape")).unwrap();

        if let Served::File { bytes, .. } = serve(&d, "/escape") {
            assert_ne!(bytes, b"TOPSECRET", "symlink escape must be refused");
        }
    }

    /// A symlink that stays *inside* the root is fine, and must keep working
    /// -- otherwise "refuse escapes" could be implemented as "refuse every
    /// symlink" and every test above would still pass.
    #[test]
    fn symlink_inside_root_is_followed() {
        let d = TestDir::new();
        std::fs::write(d.join("index.html"), "spa-index").unwrap();
        std::fs::write(d.join("real.txt"), "INSIDE").unwrap();
        let _ = std::fs::remove_file(d.join("alias.txt"));
        std::os::unix::fs::symlink(d.join("real.txt"), d.join("alias.txt")).unwrap();

        match serve(&d, "/alias.txt") {
            Served::File { bytes, mime, .. } => {
                assert_eq!(bytes, b"INSIDE");
                assert_eq!(mime, "text/plain; charset=utf-8");
            }
            _ => panic!("a symlink that stays inside the root must still be served"),
        }
    }

    /// `serve` must not panic or return a read error when a request path
    /// resolves to a directory rather than a file -- it should behave
    /// exactly like a miss and fall back to the SPA shell.
    #[test]
    fn directory_hit_falls_back_to_index_not_panic() {
        let d = TestDir::new();
        std::fs::write(d.join("index.html"), "spa-index").unwrap();
        std::fs::create_dir_all(d.join("assets")).unwrap();
        match serve(&d, "/assets") {
            Served::File { bytes, .. } => assert_eq!(bytes, b"spa-index"),
            Served::NotFound => {}
            Served::NotConfigured => panic!("root is populated, must not be NotConfigured"),
        }
    }

    /// `main.rs` already splits the query string off of `path` before
    /// calling in, but `serve` is `pub` and must not rely on every caller
    /// having done that -- a `?v=1` cache-buster must not be treated as part
    /// of the filename.
    #[test]
    fn serve_strips_query_string_defensively() {
        let d = TestDir::new();
        std::fs::write(d.join("index.html"), "spa-index").unwrap();
        match serve(&d, "/index.html?v=1") {
            Served::File { bytes, mime, .. } => {
                assert_eq!(bytes, b"spa-index");
                assert_eq!(mime, "text/html; charset=utf-8");
            }
            _ => panic!("query string must not stop index.html from being served"),
        }
    }

    #[test]
    fn gitkeep_only_directory_is_not_configured_but_with_index_it_is() {
        let d = TestDir::new();
        std::fs::write(d.join(".gitkeep"), "").unwrap();
        assert!(matches!(serve(&d, "/"), Served::NotConfigured));

        std::fs::write(d.join("index.html"), "hi").unwrap();
        match serve(&d, "/") {
            Served::File { bytes, .. } => assert_eq!(bytes, b"hi"),
            _ => panic!(".gitkeep alongside index.html must not count as empty"),
        }
    }

    /// Different content must produce a different validator, or a redeploy
    /// would keep serving the previous build out of the browser cache.
    #[test]
    fn validator_changes_when_an_unpacked_file_changes() {
        let d = TestDir::new();
        std::fs::write(d.join("index.html"), "shell").unwrap();
        std::fs::write(d.join("app.js"), "v1").unwrap();
        let site = Site::new(&d);
        let first = found(&site, "/app.js", None, "br");
        assert_eq!((first.life, first.encoding), (Life::Hour, None));
        std::fs::write(d.join("app.js"), "version-two").unwrap();
        assert_ne!(first.etag, found(&site, "/app.js", None, "br").etag);
        assert_eq!(found(&site, "/", None, "").life, Life::Ask, "the shell is always revalidated");
    }

    /// An empty web root with room beside it, for things a request must not
    /// be able to reach.
    fn nested_root() -> (TestDir, PathBuf) {
        let outer = TestDir::new();
        let root = outer.join("web");
        std::fs::create_dir(&root).unwrap();
        (outer, root)
    }

    fn packed_site() -> (TestDir, Site) {
        let d = TestDir::new();
        for (name, text) in [
            ("index.html", "shell"),
            ("app.js", "plain-js"),
            ("app.js.br", "BR"),
            ("app.js.gz", "GZ-"),
            ("flutter_service_worker.js", "bye"),
            ("pack.json", r#"{"index.html":{"hash":"h0","len":5},
                "app.js":{"hash":"h1","len":8,"br":true,"gz":true},
                "flutter_service_worker.js":{"hash":"h2","len":3},
                "kit/a.js":{"hash":"h3","len":2,"forever":true}}"#),
        ] {
            std::fs::write(d.join(name), text).unwrap();
        }
        std::fs::create_dir(d.join("kit")).unwrap();
        std::fs::write(d.join("kit/a.js"), "ok").unwrap();
        let site = Site::new(&d);
        (d, site)
    }

    #[test]
    fn the_smallest_readable_copy_is_picked_and_each_has_its_own_validator() {
        let (_d, site) = packed_site();
        let get = |accept| {
            let f = found(&site, "/app.js", None, accept);
            assert!(f.varies && f.mime == "text/javascript; charset=utf-8");
            (f.encoding, f.etag, f.len, read(f.file))
        };
        assert_eq!(get("gzip, deflate, br, zstd"), (Some("br"), "\"h1-br\"".into(), 2, b"BR".to_vec()));
        assert_eq!(get("gzip"), (Some("gzip"), "\"h1-gz\"".into(), 3, b"GZ-".to_vec()));
        for none in ["", "identity", "br;q=0, gzip;q=0.0", "*", "brx"] {
            assert_eq!(get(none), (None, "\"h1\"".into(), 8, b"plain-js".to_vec()), "{none}");
        }
        assert_eq!(get("br;q=0, gzip;q=0.5").0, Some("gzip"));
    }

    #[test]
    fn only_the_right_version_is_kept_forever() {
        let (_d, site) = packed_site();
        let life = |p, v| found(&site, p, v, "br").life;
        assert_eq!(life("/app.js", Some("h1")), Life::Forever);
        // A page from another deploy still gets a working file, but nobody may
        // remember it under that address.
        assert_eq!(life("/app.js", Some("h9")), Life::Ask);
        assert_eq!(life("/app.js", None), Life::Ask);
        assert_eq!(life("/kit/a.js", None), Life::Forever);
        assert_eq!(life("/index.html", Some("h0")), Life::Ask);
        assert_eq!(life("/deep/link", Some("h0")), Life::Ask);
        assert_eq!(life("/flutter_service_worker.js", Some("h2")), Life::Ask);
    }

    #[test]
    fn a_missing_file_is_a_404_not_the_page() {
        let (d, site) = packed_site();
        for gone in ["/main.dart.js", "/assets/x.png", "/kit-old/kit.wasm"] {
            assert!(matches!(super::serve(&site, gone, None, None), super::Served::NotFound), "{gone}");
        }
        // A copy that went missing falls back to the plain file.
        std::fs::remove_file(d.join("app.js.br")).unwrap();
        assert_eq!(found(&site, "/app.js", None, "br").encoding, None);
    }

    #[test]
    fn a_file_replaced_without_packing_is_served_as_it_is() {
        let (d, site) = packed_site();
        std::fs::write(d.join("app.js"), "edited by hand").unwrap();
        let f = found(&site, "/app.js", Some("h1"), "br");
        assert_eq!((f.encoding, f.life), (None, Life::Ask));
        assert_eq!(read(f.file), b"edited by hand");
        // Swapping the list under a running server takes effect at once; a
        // broken one costs the optimisation, not the site.
        std::fs::write(d.join("pack.json"), r#"{"app.js":{"hash":"n","len":14}}"#).unwrap();
        assert_eq!(found(&site, "/app.js", Some("n"), "br").life, Life::Forever);
        std::fs::write(d.join("pack.json"), "{oops").unwrap();
        assert_eq!(read(found(&site, "/app.js", None, "br").file), b"edited by hand");
    }

    /// The compressed copies are opened by a name the request never spelled
    /// out; they get the same containment check as everything else.
    #[test]
    fn a_compressed_copy_linking_outside_is_ignored() {
        let (d, site) = packed_site();
        let outside = TestDir::new();
        std::fs::write(outside.join("secret"), "SECRET").unwrap();
        std::fs::remove_file(d.join("app.js.br")).unwrap();
        std::os::unix::fs::symlink(outside.join("secret"), d.join("app.js.br")).unwrap();
        let f = found(&site, "/app.js", None, "br");
        assert_eq!(read(f.file), b"plain-js");
        std::fs::remove_file(d.join("pack.json")).unwrap();
        std::os::unix::fs::symlink(outside.join("secret"), d.join("pack.json")).unwrap();
        assert_eq!(found(&site, "/app.js", None, "br").encoding, None);
    }
}
