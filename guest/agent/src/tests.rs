// SPDX-License-Identifier: GPL-2.0-or-later
use super::*;
use std::fs;
use std::io::Cursor;
use std::os::unix::net::UnixStream;

#[test]
fn vsock_allows_only_embedding_app() {
    assert!(vsock::host_only(2).is_ok());
    for id in [0, 1, 3, u32::MAX] {
        assert!(vsock::host_only(id).is_err());
    }
}
#[test]
fn control_frames_and_shutdown() {
    let (mut client, server) = UnixStream::pair().unwrap();
    let t = thread::spawn(|| handle(server).unwrap());
    client.write_all(b"{\"op\":\"ex").unwrap();
    client.write_all(b"ec\"}\n").unwrap();
    let reply: Value = serde_json::from_reader(client).unwrap();
    assert!(reply["error"].is_string());
    assert!(!t.join().unwrap());
    for bad in [b"{}".to_vec(), vec![b'a'; 150001]] {
        assert!(!handle(Cursor::new(bad)).unwrap());
    }
    TASK.lock().unwrap().busy = true;
    let (reply, shutdown) = respond(json!({"op":"shutdown"}));
    assert!(!shutdown && reply["error"].is_string());
    TASK.lock().unwrap().busy = false;
    assert!(respond(json!({"op":"shutdown"})).1);
    assert_eq!(
        respond(json!({"op":"ssh","body":"PRIVATE KEY"})).0["ok"],
        true
    );
    for _ in 0..100 {
        if !TASK.lock().unwrap().busy {
            break;
        }
        thread::sleep(Duration::from_millis(5));
    }
    let task = TASK.lock().unwrap();
    assert!(!task.busy && task.result.starts_with("Ошибка."));
}
#[test]
fn docker_status() {
    let data = status(&Task::default(), |path| match path {
        "/version" => Ok(json!({"Version":"1.0"})),
        "/containers/json?all=1" => {
            Ok(json!([{"Id":"123456789012345","Names":["/demo"],"State":"running","Image":"test"}]))
        }
        _ => panic!(),
    });
    assert_eq!(
        data["containers"][0],
        json!({"id":"123456789012","name":"demo","image":"test","state":"running"})
    );
    assert_eq!(data["version"], "1.0");
    assert_eq!(data["busy"], false);
}
#[test]
fn docker_offline() {
    let data = status(&Task::default(), |_| Err("offline".into()));
    assert_eq!(data["version"], "");
    assert!(data["log"].as_str().unwrap().contains("offline"));
}
#[test]
fn ssh_rejects_options_and_private_keys() {
    let k = format!("ssh-ed25519 {}", "A".repeat(68));
    assert_eq!(
        engine::public_key(&format!("{k} comment")).unwrap(),
        format!("{k}\n")
    );
    for key in [
        "".into(),
        "PRIVATE KEY".into(),
        format!("command=id {k}"),
        format!("{k}\n{k}"),
        format!("{k} comment\rmore"),
    ] {
        assert!(engine::public_key(&key).is_err())
    }
}
#[test]
fn compose_config_is_atomic() {
    let dir = std::env::temp_dir().join(format!("qd-test-{}", std::process::id()));
    fs::create_dir(&dir).unwrap();
    engine::install(&dir, "first", |file| {
        assert_eq!(fs::read_to_string(file)?, "first");
        Ok(())
    })
    .unwrap();
    assert!(engine::install(&dir, "second", |_| Err("bad yaml".into())).is_err());
    assert!(engine::install(&dir, &"a".repeat(65537), |_| panic!()).is_err());
    assert_eq!(fs::read_to_string(dir.join("home.yaml")).unwrap(), "first");
    assert!(!dir.join(".candidate.yaml").exists());
    fs::remove_dir_all(dir).unwrap();
}
#[test]
fn ocr_framing_keeps_connection() {
    let (mut a, mut b) = UnixStream::pair().unwrap();
    for _ in 0..2 {
        b.write_all(b"\0\0\0\x0b{\"ok\":true}").unwrap();
        assert_eq!(ocr::recognize(&mut a, b"abc").unwrap()["ok"], true);
        let mut sent = [0; 7];
        b.read_exact(&mut sent).unwrap();
        assert_eq!(&sent, b"\0\0\0\x03abc");
    }
}
#[test]
fn ocr_bad_replies() {
    for reply in [
        b"\0\x10\0\x01".as_slice(),
        b"\0\0\0\x03xy",
        b"\0\0\0\x02{}",
        b"\0\0\0\0",
    ] {
        let (mut a, mut b) = UnixStream::pair().unwrap();
        b.write_all(reply).unwrap();
        b.shutdown(std::net::Shutdown::Write).unwrap();
        assert!(ocr::recognize(&mut a, b"abc").is_err());
    }
}
#[test]
fn ocr_raw_and_multipart() {
    let png = b"\x89PNG\r\n\x1a\n\xff\0\n";
    let parts=[b"--test\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.png\"\r\nContent-Type: image/png\r\n\r\n".as_slice(),png,b"\r\n--test--\r\n"].concat();
    for (body, mime) in [
        (png.as_slice(), "image/png"),
        (&parts, "multipart/form-data; boundary=test"),
    ] {
        let req = [
            format!(
                "POST /ocr HTTP/1.1\r\nContent-Type: {mime}\r\nContent-Length: {}\r\n\r\n",
                body.len()
            )
            .as_bytes(),
            body,
        ]
        .concat();
        for code in [200, 422, 503] {
            let reply = ocr::request(Cursor::new(req.clone()), |data| {
                assert_eq!(data, png);
                if code == 503 {
                    return Err("offline".into());
                }
                Ok(json!({"ok":code==200}))
            })
            .unwrap();
            assert_eq!(reply.0, code);
        }
    }
}
#[test]
fn ocr_rejects_bad_requests() {
    for (path, header, code) in [
        ("/other", "", 404),
        ("/ocr", "Content-Length: 1", 415),
        ("/ocr", "Content-Length: 9000000", 413),
        (
            "/ocr",
            "Content-Length: 1\r\nContent-Type: multipart/form-data; boundary=x",
            400,
        ),
        ("/ocr", "Content-Length: 1\r\nContent-Length: 1", 411),
        ("/ocr", "Transfer-Encoding: chunked", 411),
    ] {
        let request = format!("POST {path} HTTP/1.1\r\n{header}\r\n\r\nx").into_bytes();
        assert_eq!(
            ocr::request(Cursor::new(request), |_| panic!()).unwrap().0,
            code
        );
    }
    assert!(ocr::image(b"--x\r\n", "multipart/form-data; boundary=x").is_none());
}
