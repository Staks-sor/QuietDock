// SPDX-License-Identifier: GPL-2.0-or-later
mod engine;
mod ocr;
#[cfg(test)]
mod tests;
mod thermal;
mod vsock;
mod watchdog;

use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Read, Write};
use std::path::Path;
use std::sync::Mutex;
use std::thread;
use std::time::Duration;

type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;
const ALLOWED: &[&str] = &[
    "deploy", "remove", "check", "shutdown", "install", "up", "down", "ssh",
];
const PORT: u32 = 47001;

#[derive(Default)]
struct Task {
    busy: bool,
    result: String,
}

static TASK: Mutex<Task> = Mutex::new(Task {
    busy: false,
    result: String::new(),
});

fn status(task: &Task, api: impl Fn(&str) -> Result<Value>) -> Value {
    let mut reply = json!({"busy":task.busy,"result":task.result,"version":"","containers":[],
                        "log":"","watchdog":engine::tail(watchdog::EVENT,512),"installed":Path::new("/work/home.yaml").is_file()});
    let query = || -> Result<(Value, Value)> {
        let version = api("/version")?["Version"]
            .as_str()
            .ok_or("Docker version")?
            .to_owned();
        let data = api("/containers/json?all=1")?;
        let mut containers = Vec::new();
        for c in data.as_array().ok_or("Docker containers")?.iter().take(40) {
            let short = |v: &Value, n| {
                v.as_str()
                    .unwrap_or("")
                    .trim_start_matches('/')
                    .chars()
                    .take(n)
                    .collect::<String>()
            };
            containers.push(
                json!({"id":short(&c["Id"],12),"name":short(&c["Names"][0],90),
                "state":short(&c["State"],32),"image":short(&c["Image"],120)}),
            );
        }
        Ok((json!(version), Value::Array(containers)))
    };
    match query() {
        Ok((version, containers)) => {
            reply["version"] = version;
            reply["containers"] = containers;
        }
        Err(e) => reply["log"] = json!(format!("{e}\n{}", engine::tail(engine::LOG, 1800))),
    }
    reply
}

fn respond(req: Value) -> (Value, bool) {
    let op = req["op"].as_str().unwrap_or("");
    if op == "budget" {
        let reply = match thermal::apply(req["percent"].as_u64().unwrap_or(0)) {
            Ok(()) => json!({"ok":true}),
            Err(e) => json!({"error":e.to_string()}),
        };
        return (reply, false);
    }
    let mut task = TASK.lock().unwrap();
    if op == "status" {
        return (status(&task, engine::api), false);
    }
    if !ALLOWED.contains(&op) {
        return (json!({"error":"Неизвестная команда"}), false);
    }
    if task.busy {
        return (json!({"error":"Дождитесь завершения операции"}), false);
    }
    if op == "shutdown" {
        return (json!({"ok":true}), true);
    }
    task.busy = true;
    task.result.clear();
    let op = op.to_string();
    let body = req["body"].as_str().unwrap_or("").to_string();
    if let Err(e) = thread::Builder::new().spawn(move || {
        let result = std::panic::catch_unwind(|| engine::operate(&op, &body))
            .unwrap_or_else(|_| Err("Сбой операции".into()))
            .unwrap_or_else(|e| format!("Ошибка. {e}"));
        *TASK.lock().unwrap() = Task {
            busy: false,
            result,
        };
    }) {
        task.busy = false;
        return (json!({"error":e.to_string()}), false);
    }
    (json!({"ok":true}), false)
}

fn handle(mut stream: impl Read + Write) -> Result<bool> {
    let mut line = Vec::new();
    BufReader::new((&mut stream).take(150001)).read_until(b'\n', &mut line)?;
    if line.len() > 150000 || !line.ends_with(b"\n") {
        return Ok(false);
    }
    let req: Value = serde_json::from_slice(&line)?;
    if !req.is_object() {
        return Ok(false);
    }
    let (reply, shutdown) = respond(req);
    let mut response = serde_json::to_vec(&reply)?;
    response.push(b'\n');
    stream.write_all(&response)?;
    Ok(shutdown)
}

fn main() -> Result<()> {
    unsafe {
        libc::umask(0o022);
    }
    // Local disposable-container SSH smoke test, never a network command.
    if std::env::args().nth(1).as_deref() == Some("--ssh-stdin") {
        engine::start_ssh(
            &std::io::stdin()
                .lock()
                .lines()
                .next()
                .ok_or("Empty key")??,
        )?;
        return Ok(());
    }
    let control = vsock::Listener::bind(PORT)?;
    let vision = vsock::Listener::bind(47002)?;
    let http = std::net::TcpListener::bind("127.0.0.1:8800")?;
    let (stop, rx) = std::sync::mpsc::channel();
    let worker = thread::spawn(move || engine::supervise(rx));
    let (end_watch, watch_rx) = std::sync::mpsc::channel();
    let watch = thread::spawn(move || watchdog::run(watch_rx));
    thread::spawn(move || ocr::serve(vision, http));
    println!("QuietDock: vsock ready");
    loop {
        match control.accept(8) {
            Ok(stream) => {
                if let Ok(true) = handle(stream) {
                    break;
                }
            }
            Err(e) => {
                eprintln!("vsock: {e}");
                thread::sleep(Duration::from_millis(100));
            }
        }
    }
    drop(control);
    let _ = end_watch.send(());
    let _ = watch.join();
    let _ = stop.send(());
    let _ = worker.join();
    std::env::set_current_dir("/")?;
    unsafe {
        libc::sync();
    }
    for path in ["/var/lib/containerd", "/var/lib/docker", "/work", "/data"] {
        if let Err(e) = engine::run(&["umount", path], 15) {
            eprintln!("umount: {e}");
        }
    }
    unsafe {
        libc::sync();
        libc::reboot(libc::RB_POWER_OFF);
    }
    eprintln!("Power off failed");
    loop {
        thread::park();
    }
}
