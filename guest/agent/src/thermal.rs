// SPDX-License-Identifier: GPL-2.0-or-later
use crate::Result;
use std::fs;

const PERIOD_US: usize = 20_000;

fn quota(percent: u64, cpus: usize) -> Result<String> {
    if !(25..=100).contains(&percent) || cpus == 0 {
        return Err("Invalid CPU budget".into());
    }
    let limit = if percent == 100 {
        "max".to_owned()
    } else {
        (PERIOD_US * cpus * percent as usize / 100).to_string()
    };
    Ok(format!("{limit} {PERIOD_US}"))
}

pub fn apply(percent: u64) -> Result<()> {
    // The agent runs outside the limited subtree, even during recovery.
    let cpus = std::thread::available_parallelism()?.get();
    let value = quota(percent, cpus)?;
    let path = "/sys/fs/cgroup/quietdock/cpu.max";
    fs::write(path, &value)?;
    if fs::read_to_string(path)?.trim() != value {
        return Err("CPU quota readback failed".into());
    }
    Ok(())
}

#[test]
fn shared_cpu_budget() {
    assert_eq!(quota(85, 2).unwrap(), "34000 20000");
    assert_eq!(quota(65, 2).unwrap(), "26000 20000");
    assert_eq!(quota(65, 3).unwrap(), "39000 20000");
    assert_eq!(quota(25, 4).unwrap(), "20000 20000");
    assert_eq!(quota(100, 2).unwrap(), "max 20000");
    assert!(quota(0, 2).is_err());
    assert!(quota(101, 2).is_err());
    assert!(quota(65, 0).is_err());
}
