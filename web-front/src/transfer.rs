//! Moving a whole server: `GET /api/export-all` and `PUT /api/import-all`.
//!
//! One JSON file holds what this process keeps on disk -- the admin record
//! (password hash and key salt), the config envelope exactly as stored (still
//! encrypted), the metrics -- plus whatever the backend next door hands over
//! (the leaderboard). Because the envelope and the key salt travel together,
//! the config opens on the new server with the old password and with nothing
//! else.

use crate::admin_file::{self, AdminFile};
use crate::{auth, config_store, metrics};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fs;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

const APP: &str = "explore_journal";
const KIND: &str = "server";
const FORMAT: u32 = 1;

/// Upper bound on an uploaded package. The leaderboard is the big part (16 MB
/// of entries by default, `LB_MAX_MB`); this leaves room for a raised limit.
pub const MAX_BYTES: usize = 48 << 20;

#[derive(Serialize, Deserialize)]
pub struct Package {
    app: String,
    kind: String,
    v: u32,
    created_at: u64,
    pub web: Web,
    /// What the backend's `/internal/data` gave; absent without a backend.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub backend: Option<Value>,
}

#[derive(Serialize, Deserialize)]
pub struct Web {
    pub admin: AdminFile,
    /// The `config.json` envelope, or null if no config was ever pushed.
    #[serde(default)]
    pub config: Option<Value>,
    #[serde(default)]
    pub metrics: Option<Value>,
}

impl Package {
    pub fn new(web: Web, backend: Option<Value>) -> Package {
        Package { app: APP.into(), kind: KIND.into(), v: FORMAT, created_at: now_secs(), web, backend }
    }
}

/// Parse and check an uploaded package, completely, before anything changes.
/// The messages are shown on the console, hence Chinese.
pub fn read(bytes: &[u8]) -> Result<Package, String> {
    let doc: Value = serde_json::from_slice(bytes).map_err(|_| "这不是导出的数据文件")?;
    if doc["app"] != APP || doc["kind"] != KIND {
        return Err("这不是 explore_journal 服务器导出的数据文件".into());
    }
    if doc["v"].as_u64().is_none_or(|v| v > u64::from(FORMAT)) {
        return Err("这个文件是更新版本导出的，先升级这台服务器".into());
    }
    let p: Package = serde_json::from_value(doc).map_err(|_| "数据文件缺了东西或者读不懂")?;
    let a = &p.web.admin;
    if a.v != 1
        || a.username.is_empty()
        || !auth::is_password_hash(&a.password_phc)
        || a.key_salt().map_or(true, |s| s.len() < 16)
    {
        return Err("数据文件里的登录信息读不懂".into());
    }
    if p.web.config.as_ref().is_some_and(|c| !config_store::is_envelope(c)) {
        return Err("数据文件里的配置读不懂".into());
    }
    if p.web.metrics.as_ref().is_some_and(|m| !metrics::readable(m)) {
        return Err("数据文件里的运行指标读不懂".into());
    }
    Ok(p)
}

/// Put an imported admin record and config in place of the ones in `dir`,
/// after copying what is there into `pre-import-<time>/`. `admin.json` goes in
/// last: it is what makes the old password stop working.
pub fn apply(dir: &Path, web: &Web) -> Result<PathBuf, String> {
    let kept = keep_copy(dir)?;
    admin_file::write_tmp(dir, &web.admin)?;
    match &web.config {
        Some(envelope) => config_store::write_envelope(dir, envelope)?,
        None => config_store::remove(dir)?,
    }
    admin_file::commit_tmp(dir)?;
    Ok(kept)
}

fn keep_copy(dir: &Path) -> Result<PathBuf, String> {
    let to = dir.join(format!("pre-import-{}", now_secs()));
    fs::create_dir_all(&to).map_err(|e| format!("create {}: {e}", to.display()))?;
    for name in ["admin.json", "config.json", "metrics.json"] {
        match fs::copy(dir.join(name), to.join(name)) {
            Ok(_) => {}
            Err(e) if e.kind() == ErrorKind::NotFound => {}
            Err(e) => return Err(format!("copy {name}: {e}")),
        }
    }
    Ok(to)
}

fn now_secs() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testdir::TestDir;
    use serde_json::json;

    /// A server's data directory with a password of its own and a pushed config.
    fn server(password: &[u8], config: &[u8]) -> (TestDir, AdminFile, [u8; 32]) {
        let d = TestDir::new();
        let mut admin = admin_file::load_or_init(&d).unwrap();
        admin.password_phc = auth::hash_password(password).unwrap();
        admin.is_default = false;
        admin_file::save(&d, &admin).unwrap();
        let key = auth::derive_config_key(password, &admin.key_salt().unwrap()).unwrap();
        config_store::save(&d, &key, config).unwrap();
        (d, admin, key)
    }

    fn package(d: &TestDir, admin: &AdminFile) -> Vec<u8> {
        let config = config_store::read_envelope(d).unwrap();
        let web = Web { admin: admin.clone(), config, metrics: Some(json!({"requests": 7})) };
        serde_json::to_vec(&Package::new(web, Some(json!({"leaderboard": {}})))).unwrap()
    }

    #[test]
    fn a_moved_server_opens_the_config_with_the_old_password() {
        let (from, admin, key) = server(b"old server password", br#"{"webdavPass":"s"}"#);
        let bytes = package(&from, &admin);
        // Nothing readable travels: the config is still sealed.
        assert!(!String::from_utf8_lossy(&bytes).contains("webdavPass"));

        let (to, _, _) = server(b"new server password", br#"{"webdavPass":"other"}"#);
        let p = read(&bytes).unwrap();
        let kept = apply(&to, &p.web).unwrap();
        let now = admin_file::load_or_init(&to).unwrap();
        assert!(auth::verify_password(&now.password_phc, b"old server password"));
        assert_eq!(config_store::load(&to, &key).unwrap().unwrap(), br#"{"webdavPass":"s"}"#);
        assert!(kept.join("admin.json").exists() && kept.join("config.json").exists());
        assert_eq!(p.backend, Some(json!({"leaderboard": {}})));
    }

    #[test]
    fn no_config_in_the_package_means_none_after_import() {
        let from = TestDir::new();
        let admin = admin_file::load_or_init(&from).unwrap();
        let p = read(&package(&from, &admin)).unwrap();
        assert!(p.web.config.is_none());

        let (to, _, _) = server(b"new server password", b"{}");
        apply(&to, &p.web).unwrap();
        assert!(!to.join("config.json").exists());
    }

    #[test]
    fn bad_packages_are_refused() {
        let (from, admin, _) = server(b"old server password", b"{}");
        let good: Value = serde_json::from_slice(&package(&from, &admin)).unwrap();
        let broken = |f: &dyn Fn(&mut Value)| {
            let mut doc = good.clone();
            f(&mut doc);
            read(&serde_json::to_vec(&doc).unwrap()).err().expect("accepted")
        };
        assert!(read(b"not json").is_err());
        assert!(broken(&|d| d["app"] = json!("famledger")).contains("explore_journal"));
        assert!(broken(&|d| d["v"] = json!(FORMAT + 1)).contains("更新版本"));
        assert!(broken(&|d| d["web"]["admin"]["password_phc"] = json!("plain")).contains("登录信息"));
        assert!(broken(&|d| d["web"]["admin"]["key_salt_b64"] = json!("AAAA")).contains("登录信息"));
        assert!(broken(&|d| d["web"]["config"] = json!({"v": 1})).contains("配置"));
        assert!(broken(&|d| d["web"]["metrics"] = json!("x")).contains("指标"));
        assert!(broken(&|d| { d["web"].as_object_mut().unwrap().remove("admin"); }).contains("读不懂"));
    }
}
