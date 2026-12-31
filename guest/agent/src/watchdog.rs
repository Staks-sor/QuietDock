// SPDX-License-Identifier: GPL-2.0-or-later
use crate::{engine, Result, TASK};
use serde_json::Value;
use std::collections::HashMap;
use std::sync::mpsc::{Receiver, RecvTimeoutError};
use std::time::{Duration, Instant};

const INTERVAL: Duration = Duration::from_secs(15);
const BACKOFF: Duration = Duration::from_secs(1800);
pub const EVENT: &str = "/run/quietdock-watchdog";

#[derive(Default)]
struct History {
    started: String,
    failures: u8,
    attempted: Option<Instant>,
}

impl History {
    fn due(&mut self, started: &str, failed: bool, now: Instant) -> bool {
        if self.started != started {
            self.started = started.into();
            self.failures = 0;
        }
        if !failed
            || self
                .attempted
                .is_some_and(|t| now.duration_since(t) < BACKOFF)
        {
            self.failures = 0;
            return false;
        }
        self.failures = self.failures.saturating_add(1);
        self.failures >= 3
    }
}

#[derive(Clone, Copy, PartialEq, Debug)]
enum Check {
    Http,
    Docker,
}

fn policy(labels: &Value, image: &Value, name: &Value) -> Option<Check> {
    let flag = labels["quietdock.watchdog"].as_str();
    let project = &labels["com.docker.compose.project"];
    if flag.is_some() && flag != Some("true") {
        return None;
    }
    if project == "quietdock"
        && labels["com.docker.compose.service"] == "probe"
        && image == "quietdock/probe:1"
        && name == "/quietdock-probe-1"
    {
        Some(Check::Http)
    } else if project == "home" || flag == Some("true") {
        Some(Check::Docker)
    } else {
        None
    }
}

fn running(c: &Value, id: &str, check: Check) -> Option<String> {
    let state = &c["State"];
    let config = &c["Config"];
    if c["Id"] != id
        || state["Status"] != "running"
        || state["Running"] != true
        || state["Paused"] != false
        || state["Restarting"] != false
        || policy(&config["Labels"], &config["Image"], &c["Name"]) != Some(check)
    {
        return None;
    }
    Some(state["StartedAt"].as_str()?.to_owned())
}

fn failing(c: &Value, check: Check) -> bool {
    match check {
        Check::Http => engine::probe().is_err(),
        Check::Docker => c["State"]["Health"]["Status"] == "unhealthy",
    }
}

fn restart(id: &str, check: Check, history: &mut History) -> Result<()> {
    let path = format!("/containers/{id}/json");
    let c = engine::api(&path)?;
    if running(&c, id, check).as_ref() != Some(&history.started) || !failing(&c, check) {
        return Ok(());
    }
    // A timed-out HTTP request can outlive a stop or a new container start.
    if check == Check::Http
        && running(&engine::api(&path)?, id, check).as_ref() != Some(&history.started)
    {
        return Ok(());
    }
    history.attempted = Some(Instant::now());
    let result = engine::run(&["docker", "restart", "-t", "5", id], 20);
    let action = if result.is_ok() {
        "Перезапуск"
    } else {
        "Ошибка перезапуска"
    };
    let event = format!(
        "{action} · {} · {}",
        c["Name"].as_str().unwrap_or("").trim_start_matches('/'),
        &id[..12]
    );
    eprintln!("QuietDock watchdog: {event}");
    let _ = std::fs::write(EVENT, event);
    result.map(|_| ())
}

fn scan(records: &mut HashMap<String, History>) -> Result<()> {
    let list = engine::api("/containers/json?all=1")?;
    let mut previous = std::mem::take(records);
    for c in list.as_array().ok_or("Docker containers")? {
        let Some(id) = c["Id"].as_str() else { continue };
        if id.len() != 64 || !id.bytes().all(|v| v.is_ascii_hexdigit()) {
            continue;
        }
        let Some(check) = policy(&c["Labels"], &c["Image"], &c["Names"][0]) else {
            continue;
        };
        let history = records
            .entry(id.into())
            .or_insert_with(|| previous.remove(id).unwrap_or_default());
        if c["State"] != "running" {
            history.failures = 0;
            continue;
        }
        let inspect = engine::api(&format!("/containers/{id}/json"));
        let Some((info, started)) = inspect
            .ok()
            .and_then(|info| running(&info, id, check).map(|started| (info, started)))
        else {
            history.failures = 0;
            continue;
        };
        if !history.due(&started, failing(&info, check), Instant::now()) {
            continue;
        }
        // Serialize with the app's deploy, remove and shutdown actions without
        // holding the status mutex during a network timeout or Docker restart.
        {
            let mut task = TASK.lock().unwrap();
            if task.busy {
                continue;
            }
            task.busy = true;
        }
        history.failures = 0;
        let _ = restart(id, check, history);
        TASK.lock().unwrap().busy = false;
    }
    Ok(())
}

pub fn run(stop: Receiver<()>) {
    let mut records = HashMap::new();
    while matches!(stop.recv_timeout(INTERVAL), Err(RecvTimeoutError::Timeout)) {
        if scan(&mut records).is_err() {
            for item in records.values_mut() {
                item.failures = 0;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn consecutive_and_cooldown() {
        let mut h = History::default();
        let now = Instant::now();
        assert!(!h.due("a", true, now));
        assert!(!h.due("a", true, now));
        assert!(!h.due("a", false, now));
        assert!(!h.due("a", true, now));
        assert!(!h.due("b", true, now));
        assert!(!h.due("b", true, now));
        assert!(h.due("b", true, now));
        h.attempted = Some(now);
        for _ in 0..5 {
            assert!(!h.due("c", true, now + INTERVAL));
        }
        assert!(!h.due("c", true, now + BACKOFF));
    }

    #[test]
    fn scope_and_manual_stop() {
        let mut c = json!({"Id":"id","Name":"/api","Config":{"Image":"app","Labels":{}},
            "State":{"Running":true,"Paused":false,"Restarting":false,"Status":"running","StartedAt":"a"}});
        assert!(running(&c, "id", Check::Docker).is_none());
        c["Config"]["Labels"]["com.docker.compose.project"] = json!("home");
        assert!(running(&c, "id", Check::Docker).is_some());
        assert!(!failing(&c, Check::Docker));
        c["State"]["Health"] = json!({"Status":"unhealthy"});
        assert!(failing(&c, Check::Docker));
        assert!(running(&c, "changed", Check::Docker).is_none());
        for (field, value) in [("Paused", true), ("Restarting", true), ("Running", false)] {
            c["State"][field] = json!(value);
            assert!(running(&c, "id", Check::Docker).is_none());
            c["State"][field] = json!(!value);
        }
        c["Config"]["Labels"]["quietdock.watchdog"] = json!("false");
        assert!(running(&c, "id", Check::Docker).is_none());
    }
}
