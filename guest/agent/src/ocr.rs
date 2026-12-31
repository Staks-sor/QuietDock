// SPDX-License-Identifier: GPL-2.0-or-later
use crate::{vsock::Listener, Result};
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpListener;
use std::os::unix::net::UnixStream;
use std::time::Duration;

const MAX_IMAGE: usize = 8 << 20;
const MAX_REPLY: usize = 1 << 20;

pub fn recognize(conn: &mut (impl Read + Write), image: &[u8]) -> Result<Value> {
    conn.write_all(&(image.len() as u32).to_be_bytes())?;
    conn.write_all(image)?;
    let mut prefix = [0; 4];
    conn.read_exact(&mut prefix)?;
    let len = u32::from_be_bytes(prefix) as usize;
    if !(1..=MAX_REPLY).contains(&len) {
        return Err("Invalid response size".into());
    }
    let mut reply = vec![0; len];
    conn.read_exact(&mut reply)?;
    let result: Value = serde_json::from_slice(&reply)?;
    if !result["ok"].is_boolean() {
        return Err("Invalid OCR result".into());
    }
    Ok(result)
}

fn field<'a>(header: &'a str, key: &str) -> Option<&'a str> {
    header.split(';').skip(1).find_map(|part| {
        let (k, v) = part.trim().split_once('=')?;
        k.eq_ignore_ascii_case(key).then(|| v.trim_matches('"'))
    })
}

// Only the "file" field of a single-image curl -F request is accepted.
pub fn image<'a>(data: &'a [u8], mime: &str) -> Option<&'a [u8]> {
    if !mime
        .split(';')
        .next()?
        .trim()
        .eq_ignore_ascii_case("multipart/form-data")
    {
        return Some(data);
    }
    let boundary = field(mime, "boundary")?;
    if boundary.is_empty() || boundary.len() > 70 {
        return None;
    }
    let part = data.strip_prefix(format!("--{boundary}\r\n").as_bytes())?;
    let mut storage = [httparse::EMPTY_HEADER; 16];
    let httparse::Status::Complete((n, headers)) =
        httparse::parse_headers(part, &mut storage).ok()?
    else {
        return None;
    };
    let disp = headers
        .iter()
        .find(|h| h.name.eq_ignore_ascii_case("Content-Disposition"))?;
    if field(std::str::from_utf8(disp.value).ok()?, "name")? != "file" {
        return None;
    }
    let marker = format!("\r\n--{boundary}");
    let payload = part[n..]
        .strip_suffix(b"\r\n")
        .unwrap_or(&part[n..])
        .strip_suffix(b"--")?
        .strip_suffix(marker.as_bytes())?;
    if payload
        .windows(marker.len())
        .any(|w| w == marker.as_bytes())
    {
        return None;
    }
    Some(payload)
}

fn failure(status: u16, message: &str) -> (u16, Value) {
    (status, json!({"ok":false,"error":message}))
}

pub fn request(
    mut io: impl Read + Write,
    vision: impl FnOnce(&[u8]) -> Result<Value>,
) -> Result<(u16, Value)> {
    let mut input = BufReader::new(&mut io);
    let mut raw = Vec::new();
    loop {
        let n = (&mut input)
            .take(16385 - raw.len() as u64)
            .read_until(b'\n', &mut raw)?;
        if n == 0 || raw.len() > 16384 {
            return Ok(failure(400, "Invalid headers"));
        }
        if raw.ends_with(b"\r\n\r\n") {
            break;
        }
    }
    let mut headers = [httparse::EMPTY_HEADER; 64];
    let mut req = httparse::Request::new(&mut headers);
    if !req.parse(&raw)?.is_complete() || req.method != Some("POST") || req.path != Some("/ocr") {
        return Ok(failure(404, "Use POST /ocr"));
    }
    let mut size = None;
    let mut mime = "";
    let mut expect = false;
    for h in req.headers.iter() {
        let value = std::str::from_utf8(h.value)?;
        if h.name.eq_ignore_ascii_case("Transfer-Encoding")
            || (h.name.eq_ignore_ascii_case("Content-Length") && size.is_some())
        {
            return Ok(failure(411, "Content-Length required"));
        }
        if h.name.eq_ignore_ascii_case("Content-Length") {
            let Ok(length) = value.parse::<usize>() else {
                return Ok(failure(400, "Invalid Content-Length"));
            };
            size = Some(length)
        }
        if h.name.eq_ignore_ascii_case("Content-Type") {
            mime = value
        }
        if h.name.eq_ignore_ascii_case("Expect") && value.eq_ignore_ascii_case("100-continue") {
            expect = true
        }
    }
    let Some(size) = size else {
        return Ok(failure(411, "Content-Length required"));
    };
    if !(1..=MAX_IMAGE + 16384).contains(&size) {
        return Ok(failure(413, "Expected one image up to 8 MiB"));
    }
    if expect {
        input
            .get_mut()
            .write_all(b"HTTP/1.1 100 Continue\r\n\r\n")?;
    }
    let mut body = vec![0; size];
    if input.read_exact(&mut body).is_err() {
        return Ok(failure(400, "Incomplete body"));
    }
    let Some(img) = image(&body, mime) else {
        return Ok(failure(400, "Expected a single file field"));
    };
    if img.len() > MAX_IMAGE {
        return Ok(failure(413, "Image over 8 MiB"));
    }
    if !img.starts_with(b"\x89PNG\r\n\x1a\n") && !img.starts_with(b"\xff\xd8\xff") {
        return Ok(failure(415, "Expected PNG or JPEG"));
    }
    match vision(img) {
        Ok(v) => Ok((if v["ok"] == true { 200 } else { 422 }, v)),
        Err(_) => Ok(failure(
            503,
            "Apple Vision unavailable. Keep QuietDock open and retry.",
        )),
    }
}

pub fn serve(listener: Listener, http: TcpListener) {
    let mut peer: Option<UnixStream> = None;
    println!("QuietDock: OCR ready");
    for mut client in http.incoming().flatten() {
        let timeout = Some(Duration::from_secs(15));
        if client.set_read_timeout(timeout).is_err() || client.set_write_timeout(timeout).is_err() {
            continue;
        }
        let (code, reply) = request(&mut client, |image| {
            let mut s = match peer.take() {
                Some(s) => s,
                None => {
                    listener.wait(20000)?;
                    listener.accept(45)?
                }
            };
            let result = recognize(&mut s, image)?;
            peer = Some(s);
            Ok(result)
        })
        .unwrap_or_else(|_| failure(400, "Invalid request"));
        let data = reply.to_string();
        let reason = if code == 200 { "OK" } else { "Error" };
        let _=write!(client,"HTTP/1.0 {code} {reason}\r\nContent-Type: application/json; charset=utf-8\r\nCache-Control: no-store\r\nContent-Length: {}\r\n\r\n{data}",data.len());
    }
}
