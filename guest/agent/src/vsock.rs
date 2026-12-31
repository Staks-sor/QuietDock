// SPDX-License-Identifier: GPL-2.0-or-later
use std::io;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::net::UnixStream;
use std::time::Duration;

pub struct Listener(OwnedFd);

fn checked(value: i32) -> io::Result<i32> {
    if value < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(value)
    }
}

pub fn host_only(cid: u32) -> io::Result<()> {
    if cid != libc::VMADDR_CID_HOST {
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    Ok(())
}

impl Listener {
    pub fn bind(port: u32) -> io::Result<Self> {
        // Linux sockaddr_vm has reserved fields which must be zero.
        unsafe {
            let fd = OwnedFd::from_raw_fd(checked(libc::socket(
                libc::AF_VSOCK,
                libc::SOCK_STREAM | libc::SOCK_CLOEXEC,
                0,
            ))?);
            let mut addr: libc::sockaddr_vm = std::mem::zeroed();
            addr.svm_family = libc::AF_VSOCK as _;
            addr.svm_cid = libc::VMADDR_CID_ANY;
            addr.svm_port = port;
            checked(libc::bind(
                fd.as_raw_fd(),
                (&raw const addr).cast(),
                size_of_val(&addr) as _,
            ))?;
            checked(libc::listen(fd.as_raw_fd(), 4))?;
            Ok(Self(fd))
        }
    }

    pub fn accept(&self, timeout: u64) -> io::Result<UnixStream> {
        // Use the stream wrapper for read/write and timeouts only. Both FDs
        // are owned from creation, including the rejected-client path.
        unsafe {
            let mut addr: libc::sockaddr_vm = std::mem::zeroed();
            let mut len = size_of_val(&addr) as libc::socklen_t;
            let stream = UnixStream::from_raw_fd(checked(libc::accept4(
                self.0.as_raw_fd(),
                (&raw mut addr).cast(),
                &mut len,
                libc::SOCK_CLOEXEC,
            ))?);
            host_only(addr.svm_cid)?;
            let t = Some(Duration::from_secs(timeout));
            stream.set_read_timeout(t)?;
            stream.set_write_timeout(t)?;
            Ok(stream)
        }
    }

    pub fn wait(&self, ms: i32) -> io::Result<()> {
        let mut p = libc::pollfd {
            fd: self.0.as_raw_fd(),
            events: libc::POLLIN,
            revents: 0,
        };
        if checked(unsafe { libc::poll(&mut p, 1, ms) })? == 0 {
            return Err(io::ErrorKind::TimedOut.into());
        }
        Ok(())
    }
}
