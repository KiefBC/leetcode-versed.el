//! Standalone Linux worker built using rustc and std. No editor, RPC, SQLite,
//! saved solutions, grading logic or expected answers are linked into it.
mod execution;
mod limits;
mod wire;
use execution::{Failure, Job};
use std::io::{self, Read, Write};
use std::sync::atomic::AtomicBool;
use std::{fs, process, thread};

fn terminate(child: &mut process::Child) {
    let _ = child.kill();
    let _ = child.wait();
    // Failed jobs exit immediately. Docker tears down this entire PID namespace.
}

fn run(mut data: &[u8]) -> Result<Vec<u8>, Failure> {
    let slug = wire::read(&mut data)?;
    let lang = wire::read(&mut data)?;
    let code = wire::read(&mut data)?;
    let cancel = AtomicBool::new(false);
    let mut job = Job::build(&cancel, std::path::Path::new("/tmp"), slug, lang, code)?;
    let mut reply = vec![0];
    let mut count = 0;
    while !data.is_empty() {
        if count >= 16 {
            return Err(io::Error::from(io::ErrorKind::InvalidData).into());
        }
        let args = wire::read(&mut data)?
            .split('\0')
            .map(str::to_owned)
            .collect::<Vec<_>>();
        let (answer, stdout) = job.solve(slug, count, &args)?;
        wire::field(&mut reply, &answer)?;
        wire::field(&mut reply, &stdout)?;
        count += 1;
    }
    Ok(reply)
}

fn verify_limits() -> io::Result<()> {
    let status = fs::read_to_string("/proc/self/status")?;
    let cgroup = fs::read_to_string("/proc/self/cgroup")?;
    let mounts = fs::read_to_string("/proc/self/mounts")?;
    if !limits::isolated(&status, &cgroup, &mounts) {
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    let read = |name: &str| fs::read_to_string(format!("/sys/fs/cgroup/{name}"));
    let limit = |name: &str| read(name).ok()?.trim().parse::<u64>().ok();
    let cpu = read("cpu.max")?;
    let quota = cpu.trim().split_once(' ').and_then(|(limit, period)| {
        Some((limit.parse::<u64>().ok()?, period.parse::<u64>().ok()?))
    });
    if !quota.is_some_and(|(max, period)| max > 0 && max <= period.saturating_mul(2))
        || limit("memory.max").is_none_or(|n| n > 1024 * 1024 * 1024)
        || limit("memory.swap.max") != Some(0)
        || limit("pids.max").is_none_or(|n| n > 96)
        || fs::read_dir("/sys/class/net")?.any(|dev| !dev.is_ok_and(|d| d.file_name() == "lo"))
    {
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    Ok(())
}

fn main() -> io::Result<()> {
    if verify_limits().is_err() {
        let mut failure = vec![5];
        wire::field(
            &mut failure,
            "Docker could not confirm isolation. Use a Linux engine with cgroup v2 resource limits, seccomp and private tmpfs. No draft ran.",
        )?;
        return io::stdout().write_all(&failure);
    }
    let mut prefix = [0; 4];
    io::stdin().read_exact(&mut prefix)?;
    let length = u32::from_be_bytes(prefix) as usize;
    if length > wire::MAX_REQUEST {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    let mut frame = vec![0; length];
    io::stdin().read_exact(&mut frame)?;
    // EOF is independent of the host's graceful shutdown path. An outer
    // wall-clock deadline also applies if the Docker connection gets stuck.
    thread::Builder::new().spawn(|| {
        let _ = io::stdin().read(&mut [0]);
        process::exit(1)
    })?;
    let bytes = match run(&frame) {
        Ok(bytes) => bytes,
        Err(Failure(kind, message)) => {
            let mut reply = vec![match kind {
                "compile_error" => 1,
                "runtime_error" => 2,
                "timeout" => 3,
                "output_limit" => 4,
                _ => 5,
            }];
            wire::field(&mut reply, &message)?;
            reply
        }
    };
    io::stdout().write_all(&bytes)?;
    io::stdout().flush()
}
