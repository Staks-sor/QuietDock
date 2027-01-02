// SPDX-License-Identifier: GPL-2.0-or-later
use crate::Result;
use serde_json::Value;
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::net::TcpStream;
use std::os::unix::{
    fs::{DirBuilderExt, OpenOptionsExt},
    net::UnixStream,
};
use std::path::Path;
use std::process::{Child, Command, ExitStatus, Stdio};
use std::sync::mpsc::{Receiver, RecvTimeoutError};
use std::thread::sleep;
use std::time::{Duration, Instant};

pub const LOG: &str = "/run/engine.log";
const OP_LOG: &str = "/run/operation.log";
const COMPOSE: &[&str] = &["docker", "compose", "-f", "/opt/qd/compose.yaml"];
const USER: &[&str] = &["docker", "compose", "-p", "home", "-f", "/work/home.yaml"];
const TIMEOUT: Option<Duration> = Some(Duration::from_secs(3));

fn get(mut stream: impl Read + Write, path: &str, max: u64) -> Result<Vec<u8>> {
    // HTTP/1.0 requests with Connection: close avoid chunked responses.
    let request = format!("GET {path} HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    stream.write_all(request.as_bytes())?;
    let mut response = Vec::new();
    stream.take(max + 1).read_to_end(&mut response)?;
    if response.len() as u64 > max {
        return Err("HTTP response too large".into());
    }
    let mut headers = [httparse::EMPTY_HEADER; 64];
    let mut head = httparse::Response::new(&mut headers);
    let httparse::Status::Complete(n) = head.parse(&response)? else {
        return Err("Incomplete HTTP response".into());
    };
    if head.code != Some(200) {
        return Err(format!("HTTP {}", head.code.unwrap_or(0)).into());
    }
    Ok(response.split_off(n))
}

pub fn api(path: &str) -> Result<Value> {
    let s = UnixStream::connect("/run/docker.sock")?;
    s.set_read_timeout(TIMEOUT)?;
    s.set_write_timeout(TIMEOUT)?;
    Ok(serde_json::from_slice(&get(s, path, 4 << 20)?)?)
}

pub fn probe() -> Result<String> {
    let s = TcpStream::connect_timeout(&([127, 0, 0, 1], 8080).into(), Duration::from_secs(3))?;
    s.set_read_timeout(TIMEOUT)?;
    s.set_write_timeout(TIMEOUT)?;
    let bytes = get(s, "/", 8192)?;
    let text = std::str::from_utf8(&bytes)?.trim();
    let id = text.strip_prefix("QuietDock OK ").unwrap_or("");
    if id.len() != 32
        || !id
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
    {
        return Err("На порту 8080 ответил другой сервис".into());
    }
    Ok(text.into())
}

pub fn tail(path: &str, limit: u64) -> String {
    let read = || -> std::io::Result<String> {
        let mut f = File::open(path)?;
        f.seek(SeekFrom::Start(f.metadata()?.len().saturating_sub(limit)))?;
        let mut bytes = Vec::new();
        f.take(limit).read_to_end(&mut bytes)?;
        Ok(String::from_utf8_lossy(&bytes).trim().to_owned())
    };
    read().unwrap_or_default()
}

fn spawn(args: &[&str], path: &str) -> Result<Child> {
    let f = File::create(path)?;
    Ok(Command::new(args[0])
        .args(&args[1..])
        .env("COMPOSE_ANSI", "never")
        .stdin(Stdio::null())
        .stdout(f.try_clone()?)
        .stderr(f)
        .spawn()?)
}

fn wait(child: &mut Child, secs: u64) -> Result<ExitStatus> {
    let deadline = Instant::now() + Duration::from_secs(secs);
    loop {
        if let Some(s) = child.try_wait()? {
            return Ok(s);
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            child.wait()?;
            return Err("Время ожидания истекло".into());
        }
        sleep(Duration::from_millis(50));
    }
}

pub fn run(args: &[&str], timeout: u64) -> Result<String> {
    let status = wait(&mut spawn(args, OP_LOG)?, timeout)?;
    let text = tail(OP_LOG, 3500);
    if !status.success() {
        return Err(format!("Код {status}. {text}").into());
    }
    Ok(text)
}

pub fn install(
    root: &Path,
    text: &str,
    validate: impl FnOnce(&Path) -> Result<()>,
) -> Result<String> {
    if text.trim().is_empty() || text.len() > 65536 {
        return Err("Нужен Compose в UTF-8 до 64 КиБ".into());
    }
    let tmp = root.join(".candidate.yaml");
    if tmp.is_file() {
        fs::remove_file(&tmp)?;
    }
    let mut f = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&tmp)?;
    let save = || -> Result<()> {
        f.write_all(text.as_bytes())?;
        f.sync_all()?;
        drop(f);
        validate(&tmp)?;
        fs::rename(&tmp, root.join("home.yaml"))?;
        File::open(root)?.sync_all()?;
        Ok(())
    };
    let result = save();
    if result.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    result?;
    Ok("Файл проверен и сохранён. Нажмите «Запустить проект».".into())
}

pub fn public_key(key: &str) -> Result<String> {
    let key = key.trim();
    let msg = "Нужна одна строка из открытого ключа ssh-ed25519 (.pub)";
    let token = key
        .strip_prefix("ssh-ed25519 ")
        .ok_or(msg)?
        .split(' ')
        .next()
        .unwrap_or("");
    if key.contains(['\n', '\r', '\0'])
        || token.len() != 68
        || !token
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'+' || b == b'/')
    {
        return Err(msg.into());
    }
    Ok(format!("ssh-ed25519 {token}\n"))
}

pub fn start_ssh(key: &str) -> Result<String> {
    let line = public_key(key)?;
    let auth = "/run/quietdock.pub";
    if Path::new(auth).exists() {
        return Err("Ключ уже задан. Для замены выключите Linux.".into());
    }
    let host = "/data/ssh/host_ed25519";
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create("/data/ssh")?;
    if !Path::new(host).exists() {
        run(
            &["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", host],
            120,
        )?;
    }
    let fingerprint = run(&["ssh-keygen", "-lf", &format!("{host}.pub")], 120)?;
    fs::create_dir_all("/run/sshd")?;
    let mut f = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(auth)?;
    let start = || -> Result<()> {
        f.write_all(line.as_bytes())?;
        drop(f);
        run(&["ssh-keygen", "-lf", auth], 120)?;
        if Path::new("/sys/fs/cgroup/quietdock/ssh").is_dir() {
            run(&["sh", "-ec", "echo $$ > /sys/fs/cgroup/quietdock/ssh/cgroup.procs; exec /usr/sbin/sshd -f /opt/qd/sshd_config"], 120)?;
        } else {
            // Standalone --ssh-stdin smoke test outside the guest.
            run(&["/usr/sbin/sshd", "-f", "/opt/qd/sshd_config"], 120)?;
        }
        Ok(())
    };
    if let Err(e) = start() {
        let _ = fs::remove_file(auth);
        return Err(e);
    }
    Ok(format!(
        "SSH включён до выключения Linux. Отпечаток сервера\n{fingerprint}"
    ))
}

pub fn operate(op: &str, body: &str) -> Result<String> {
    match op {
        "deploy" => {
            let mut inspect = spawn(&["docker", "image", "inspect", "quietdock/probe:1"], OP_LOG)?;
            if !wait(&mut inspect, 30)?.success() {
                run(
                    &["docker", "import", "/opt/qd/probe.tar", "quietdock/probe:1"],
                    120,
                )?;
            }
            run(&[COMPOSE, &["up", "-d", "--force-recreate"]].concat(), 120)?;
            for _ in 0..9 {
                if let Ok(msg) = probe() {
                    return Ok(msg);
                }
                sleep(Duration::from_secs(1));
            }
            probe()
        }
        "check" => probe(),
        "remove" => run(&[COMPOSE, &["down"]].concat(), 120),
        "ssh" => start_ssh(body),
        "install" => install(Path::new("/work"), body, |path| {
            run(
                &[
                    "docker",
                    "compose",
                    "-p",
                    "home",
                    "-f",
                    path.to_str().ok_or("Invalid path")?,
                    "config",
                    "-q",
                ],
                120,
            )?;
            Ok(())
        }),
        "up" => run(&[USER, &["up", "-d", "--no-build"]].concat(), 600),
        "down" => run(&[USER, &["down"]].concat(), 600),
        _ => Err("Недопустимая операция".into()),
    }
}

pub fn supervise(stop: Receiver<()>) {
    let mut delay = 2;
    loop {
        let _ = fs::remove_file("/run/docker.pid");
        let started = Instant::now();
        match spawn(
            &[
                "dockerd",
                "--host=unix:///run/docker.sock",
                "--exec-opt=native.cgroupdriver=cgroupfs",
                "--cgroup-parent=/quietdock/docker",
                "--storage-driver=overlay2",
                "--log-level=warn",
                "--log-opt=max-size=4m",
                "--log-opt=max-file=2",
            ],
            LOG,
        ) {
            Ok(mut child) => {
                while matches!(child.try_wait(), Ok(None)) {
                    if stop.recv_timeout(Duration::from_secs(1)) != Err(RecvTimeoutError::Timeout) {
                        unsafe {
                            libc::kill(child.id() as _, libc::SIGTERM);
                        }
                        let _ = wait(&mut child, 45);
                        return;
                    }
                }
                eprintln!("dockerd exited: {}", tail(LOG, 800));
            }
            Err(e) => eprintln!("dockerd: {e}"),
        }
        if started.elapsed().as_secs() > 120 {
            delay = 2;
        }
        if stop.recv_timeout(Duration::from_secs(delay)) != Err(RecvTimeoutError::Timeout) {
            return;
        }
        delay = (delay * 2).min(60);
    }
}
