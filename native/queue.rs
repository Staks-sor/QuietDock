// SPDX-License-Identifier: GPL-2.0-or-later
//! Native iOS batch service. Swift keeps security-scoped URLs and the callback
//! context alive until all workers have joined. No sockets or subprocesses.
use std::ffi::c_void;
use std::fs::File;
use std::io::Read;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::thread;
use std::time::{Duration, Instant};

const MAX_IMAGE: u64 = 8 << 20;
fn read_image(path: &str) -> Option<Vec<u8>> {
    let file = File::open(path).ok()?;
    let meta = file.metadata().ok()?;
    if !meta.is_file() || !(1..=MAX_IMAGE).contains(&meta.len()) {
        return None;
    }
    let mut bytes = Vec::with_capacity(meta.len() as usize + 1);
    file.take(MAX_IMAGE + 1).read_to_end(&mut bytes).ok()?;
    (bytes.len() as u64 == meta.len()).then_some(bytes)
}

// Thermal values match NSProcessInfoThermalState. Headroom is in MiB.
#[no_mangle]
pub extern "C" fn qd_capacity(thermal: i32, headroom: u64) -> u32 {
    match (thermal, headroom) {
        (0, 512..) => 3,
        (0 | 1, 192..) => 1,
        _ => 0,
    }
}

fn run(count: usize, workers: u32, capacity: impl Fn() -> u32 + Sync, job: impl Fn(usize) + Sync) {
    let next = AtomicUsize::new(0);
    thread::scope(|scope| {
        let work = |slot| {
            let mut stalled = None;
            while next.load(Ordering::Relaxed) < count {
                if slot >= capacity() {
                    if stalled.get_or_insert_with(Instant::now).elapsed() >= Duration::from_secs(30)
                    {
                        break;
                    }
                    thread::sleep(Duration::from_millis(150));
                    continue;
                }
                stalled = None;
                let index = next.fetch_add(1, Ordering::Relaxed);
                if index < count {
                    job(index);
                }
            }
        };
        // Always run the first worker on the caller's background thread.
        let mut handles = Vec::new();
        for slot in 1..workers.clamp(1, 3).min(count as u32) {
            if let Ok(h) = thread::Builder::new()
                .stack_size(2 << 20)
                .spawn_scoped(scope, move || work(slot))
            {
                handles.push(h);
            }
        }
        work(0);
    });
}

/// # Safety
/// paths references len bytes of NUL-separated UTF-8 file paths. The caller
/// owns ctx and provides synchronous, thread-safe, non-retaining callbacks.
#[no_mangle]
pub unsafe extern "C" fn qd_batch(
    paths: *const u8,
    len: usize,
    workers: u32,
    ctx: *mut c_void,
    capacity: extern "C" fn() -> u32,
    result: extern "C" fn(*mut c_void, usize, *const u8, usize),
) {
    let raw = std::slice::from_raw_parts(paths, len);
    let Ok(list) = std::str::from_utf8(raw) else {
        return;
    };
    let files: Vec<_> = list.split('\0').collect();
    let context = ctx as usize;
    run(
        files.len(),
        workers,
        || capacity(),
        |i| {
            let bytes = read_image(files[i]).unwrap_or_default();
            result(context as *mut c_void, i, bytes.as_ptr(), bytes.len());
        },
    );
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn safety_limits() {
        assert_eq!(qd_capacity(0, 512), 3);
        assert_eq!(qd_capacity(1, 900), 1);
        assert_eq!(qd_capacity(0, 300), 1);
        assert_eq!(qd_capacity(0, 191), 0);
        for state in [2, 3, 4] {
            assert_eq!(qd_capacity(state, 1024), 0);
        }
    }
    #[test]
    fn once_per_job() {
        for limit in 1..=3 {
            let seen = [const { AtomicUsize::new(0) }; 100];
            run(
                100,
                8,
                || limit,
                |i| {
                    seen[i].fetch_add(1, Ordering::Relaxed);
                },
            );
            assert!(seen.iter().all(|n| n.load(Ordering::Relaxed) == 1));
        }
    }
    #[test]
    fn reject_empty_large_or_missing() {
        let f = std::env::temp_dir().join(format!("qd-test-{}", std::process::id()));
        let path = f.to_str().unwrap();
        let file = File::create_new(&f).unwrap();
        assert!(read_image(path).is_none());
        file.set_len(MAX_IMAGE + 1).unwrap();
        assert!(read_image(path).is_none());
        std::fs::remove_file(f.as_path()).unwrap();
        assert!(read_image(path).is_none());
    }
}
