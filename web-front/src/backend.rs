//! The backend sharing the container (leaderboard and relay), reached over
//! loopback for the whole-server export and import. Absent when web-front runs
//! on its own: `deploy/entrypoint.sh` sets both variables.

use serde_json::Value;
use std::io::Read;
use std::time::Duration;

pub struct Backend {
    url: String,
    token: String,
    // Its own agent: the WebDAV proxy's resolver refuses loopback on purpose.
    agent: ureq::Agent,
}

impl Backend {
    pub fn from_env() -> Option<Backend> {
        let var = |k: &str| std::env::var(k).ok().filter(|v| !v.is_empty());
        Some(Backend::new(var("EJ_BACKEND_URL")?, var("EJ_INTERNAL_TOKEN")?))
    }

    pub fn new(url: String, token: String) -> Backend {
        let agent = ureq::builder().redirects(0).timeout(Duration::from_secs(60)).build();
        Backend { url: format!("{}/internal/data", url.trim_end_matches('/')), token, agent }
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
