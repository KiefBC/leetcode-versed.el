use std::io::{self, BufRead, Read, Write};

use leetcode_versed_core::{Execution, Session, copy_snapshot};

const MAX_LINE_BYTES: u64 = 1024 * 1024;

fn main() -> io::Result<()> {
    let mut input = io::stdin().lock();
    let mut output = io::stdout().lock();
    let mut args = std::env::args_os().skip(1);
    let mut execution = None;
    let mut database = None;
    let usage = || {
        io::Error::other(
            "Usage: leetcode-versed-core [--sandbox | --trusted-local | --tracking-only] [--database PATH] | --build-sandbox | --version | --snapshot SOURCE DEST",
        )
    };
    while let Some(option) = args.next() {
        if option == "--build-sandbox"
            && execution.is_none()
            && database.is_none()
            && args.next().is_none()
        {
            #[cfg(unix)]
            {
                use std::os::unix::process::CommandExt;
                // Preserve the setup PID and terminal group for cancellation.
                return Err(leetcode_versed_core::sandbox_build_command()?.exec());
            }
            #[cfg(not(unix))]
            return Err(io::Error::new(
                io::ErrorKind::Unsupported,
                "Sandbox setup requires a local Docker Unix socket",
            ));
        }
        if option == "--snapshot" && execution.is_none() && database.is_none() {
            let (Some(source), Some(destination), None) = (args.next(), args.next(), args.next())
            else {
                return Err(usage());
            };
            return copy_snapshot(source.as_ref(), destination.as_ref());
        }
        if option == "--version"
            && execution.is_none()
            && database.is_none()
            && args.next().is_none()
        {
            println!("leetcode-versed-core {}", env!("CARGO_PKG_VERSION"));
            return Ok(());
        } else if option == "--database" && database.is_none() {
            database = Some(
                args.next()
                    .filter(|p| !p.is_empty() && !p.as_encoded_bytes().starts_with(b"--"))
                    .ok_or_else(usage)?
                    .into(),
            );
        } else if execution.is_none() {
            execution = Some(match option.to_str() {
                Some("--sandbox") => Execution::Sandbox,
                Some("--tracking-only") => Execution::TrackingOnly,
                Some("--trusted-local") => Execution::TrustedLocal,
                _ => return Err(usage()),
            });
        } else {
            return Err(usage());
        }
    }
    let mut session = database
        .map_or_else(Session::default, Session::with_database)
        .with_execution(execution.unwrap_or_default());
    let mut line = Vec::new();
    loop {
        line.clear();
        let count = input
            .by_ref()
            .take(MAX_LINE_BYTES + 1)
            .read_until(b'\n', &mut line)?;
        if count == 0 {
            return Ok(());
        }
        let response = if count as u64 > MAX_LINE_BYTES {
            if !line.ends_with(b"\n") {
                input.skip_until(b'\n')?;
            }
            Some(serde_json::json!({
                "jsonrpc": "2.0", "id": null,
                "error": {"code": -32600, "message": "Request exceeds 1 MiB"}
            }))
        } else {
            session.handle_line(&line)
        };
        if let Some(response) = response {
            writeln!(output, "{response}")?;
            output.flush()?;
        }
    }
}
