// SPDX-License-Identifier: GPL-2.0-or-later
use std::io::{self, Read, Write};
use std::net::{TcpListener, TcpStream};

fn serve(mut client: TcpStream, buf: &mut [u8]) -> io::Result<()> {
    let mut used = 0;
    while used < buf.len() {
        let n = client.read(&mut buf[used..])?;
        if n == 0 {
            break;
        }
        used += n;
        if !buf[..used].ends_with(b"\r\n\r\n") {
            continue;
        }
        return if buf[..used].starts_with(b"GET /health HTTP/1.1\r\n") {
            client.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 12\r\nConnection: close\r\n\r\n{\"ok\":true}\n")
        } else {
            client.write_all(
                b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            )
        };
    }
    Ok(())
}

fn main() -> io::Result<()> {
    let listener = TcpListener::bind("127.0.0.1:18361")?;
    let mut buf = vec![0; 4096];
    for client in listener.incoming() {
        let _ = serve(client?, &mut buf);
    }
    Ok(())
}
