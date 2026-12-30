//! Parse the worker's own procfs view before reading a draft. This module
//! also builds in the host tests and deliberately has no dependencies.
fn mount<'a>(mounts: &'a str, path: &str) -> Option<(&'a str, &'a str)> {
    // Mount records can be stacked. If there is more than one match, we
    // cannot establish the visible mount from the order of /proc/self/mounts.
    let mut matches = mounts.lines().filter_map(|line| {
        let mut fields = line.split_whitespace();
        (fields.nth(1) == Some(path)).then_some(fields)
    });
    let mut fields = matches.next()?;
    if matches.next().is_some() {
        return None;
    }
    Some((fields.next()?, fields.next()?))
}

fn has(options: &str, flag: &str) -> bool {
    options.split(',').any(|option| option == flag)
}

pub(super) fn isolated(status: &str, cgroup: &str, mounts: &str) -> bool {
    let setting = |name: &str| {
        status
            .lines()
            .find_map(|line| line.strip_prefix(name))
            .map(str::trim)
    };
    let scratch = mount(mounts, "/tmp").is_some_and(|(fs, opts)| {
        fs == "tmpfs"
            && ["rw", "nosuid", "nodev"].iter().all(|flag| has(opts, flag))
            && opts.split(',').any(|f| {
                f.strip_prefix("size=")
                    .and_then(|size| size.strip_suffix('k'))
                    .and_then(|n| n.parse::<u64>().ok())
                    .is_some_and(|kib| kib > 0 && kib <= 384 * 1024)
            })
    });
    scratch
        && mount(mounts, "/").is_some_and(|(_, opts)| has(opts, "ro"))
        && mount(mounts, "/sys/fs/cgroup").is_some_and(|(fs, opts)| fs == "cgroup2" && has(opts, "ro"))
        && cgroup.trim() == "0::/"
        // Require real, effective, saved, and filesystem IDs to match.
        && ["Uid:", "Gid:"].iter().all(|name| {
            setting(name).is_some_and(|ids| ids.split_whitespace().eq(["65534"; 4]))
        })
        && setting("Groups:").is_some_and(|ids| ids.split_whitespace().all(|id| id == "65534"))
        && setting("CapEff:") == Some("0000000000000000")
        && setting("CapBnd:") == Some("0000000000000000")
        && setting("NoNewPrivs:") == Some("1")
        && setting("Seccomp:") == Some("2")
}
