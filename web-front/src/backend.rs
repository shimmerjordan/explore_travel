//! The backend sharing the container (leaderboard and relay), reached over
//! loopback for the whole-server export and import, and asked which version it
//! runs for the console. Absent when web-front runs on its own:
//! `deploy/entrypoint.sh` sets both variables.

use serde_json::{json, Value};
use std::io::Read;
use std::time::Duration;

pub struct Backend {
    url: String,
    token: String,
    // Its own agent: the WebDAV proxy's resolver refuses loopback on purpose.
    agent: ureq::Agent,
    status_url: String,
    // And another for the status: the console waits on this one, so it gives up
    // far sooner than a transfer of the whole leaderboard may.
    status_agent: ureq::Agent,
}

/// Far more than `/api/status` ever is.
const MAX_STATUS: u64 = 256 << 10;

impl Backend {
    pub fn from_env() -> Option<Backend> {
        let var = |k: &str| std::env::var(k).ok().filter(|v| !v.is_empty());
        Some(Backend::new(var("EJ_BACKEND_URL")?, var("EJ_INTERNAL_TOKEN")?))
    }

    pub fn new(url: String, token: String) -> Backend {
        let agent = ureq::builder().redirects(0).timeout(Duration::from_secs(60)).build();
        let status_agent = ureq::builder().redirects(0).timeout(Duration::from_secs(2)).build();
        let base = url.trim_end_matches('/');
        Backend {
            url: format!("{base}/internal/data"),
            status_url: format!("{base}/api/status"),
            token,
            agent,
            status_agent,
        }
    }

    /// The `version` and `update` of the backend's status, and nothing else of
    /// it. `None` for anything short of a good answer: the console shows
    /// "unknown", which is no reason to fail or to log every ten seconds.
    pub fn status(&self) -> Option<Value> {
        let res = self.status_agent.get(&self.status_url).call().ok()?;
        if res.status() != 200 {
            return None;
        }
        let mut body = Vec::new();
        res.into_reader().take(MAX_STATUS).read_to_end(&mut body).ok()?;
        let doc: Value = serde_json::from_slice(&body).ok()?;
        let doc = doc.as_object()?;
        let pick = |k: &str| doc.get(k).cloned().unwrap_or(Value::Null);
        Some(json!({"version": pick("version"), "update": pick("update")}))
    }

    /// Everything the backend keeps.
    pub fn export(&self) -> Result<Value, (u16, String)> {
        let res = self.agent.get(&self.url).set("Authorization", &self.auth()).call();
        read(res)
    }

    /// Hand the backend its part of a package. It checks all of it before it
    /// changes anything; a 400 means nothing happened.
    pub fn import(&self, data: &Value) -> Result<(), (u16, String)> {
        let body = serde_json::to_vec(data).map_err(|e| (500, e.to_string()))?;
        let res = self
            .agent
            .put(&self.url)
            .set("Authorization", &self.auth())
            .set("Content-Type", "application/json")
            .send_bytes(&body);
        read(res).map(|_| ())
    }

    fn auth(&self) -> String {
        format!("Bearer {}", self.token)
    }
}

/// The answer as JSON, or the status and the reason to show on the console.
fn read(res: Result<ureq::Response, ureq::Error>) -> Result<Value, (u16, String)> {
    let gone = |why: String| {
        eprintln!("ERROR: backend: {why}");
        (502, "连不上排行榜后端，详情见容器日志".to_string())
    };
    match res {
        Ok(r) => {
            let mut body = Vec::new();
            r.into_reader()
                .take(crate::transfer::MAX_BYTES as u64 + 1)
                .read_to_end(&mut body)
                .map_err(|e| gone(e.to_string()))?;
            serde_json::from_slice(&body).map_err(|e| gone(e.to_string()))
        }
        Err(ureq::Error::Status(400, r)) => {
            let why = r.into_string().ok().and_then(|s| serde_json::from_str::<Value>(&s).ok());
            let why = why.and_then(|v| v["error"].as_str().map(str::to_owned));
            Err((400, format!("排行榜数据不对：{}", why.unwrap_or_default())))
        }
        Err(e) => Err(gone(e.to_string())),
    }
}
