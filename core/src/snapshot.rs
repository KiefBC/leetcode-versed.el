//! Verified read-only snapshots of local Versed SQLite databases.

use std::borrow::Cow;
use std::ffi::OsString;
use std::fs;
use std::io::{self, ErrorKind};
use std::path::Path;
use std::time::Duration;

use rusqlite::{Connection, OpenFlags, OptionalExtension, named_params};

use crate::progress::{SCHEMA_VERSION, migrate};

const BUSY_TIMEOUT: Duration = Duration::from_secs(5);
const STAGING_PREFIX: &str = ".versed-snapshot-";
const SIDECAR_SUFFIXES: &[&str] = &["-wal", "-shm", "-journal"];

/// Copy an entire Versed practice database without writing to the source.
///
/// # Errors
///
/// Refuses non-Versed or damaged databases, symbolic links and existing
/// destinations. The destination's parent must support hard links.
pub fn copy_verified(source: &Path, destination: &Path) -> io::Result<()> {
    validate_source(source)?;
    let parent = validate_destination(destination)?;

    // Derive the expected tables, views and constraints from the real migrations.
    // A snapshot of a mixed database could disclose unrelated data.
    let reference = Connection::open_in_memory().map_err(io::Error::other)?;
    migrate(&reference, 0).map_err(io::Error::other)?;
    let expected = schema(&reference)?;
    let source_conn = open_read_only(source)?;
    verify_snapshot(&source_conn, &expected)?;

    let staging = tempfile::Builder::new()
        .prefix(STAGING_PREFIX)
        .tempdir_in(parent)?;
    let staged = staging.path().join("snapshot.sqlite3");
    let staged_str = staged
        .to_str()
        .ok_or_else(|| invalid_input("Snapshot staging path must be valid UTF-8"))?;

    source_conn
        .execute("VACUUM INTO :dest", named_params! { ":dest": staged_str })
        .map_err(|err| io::Error::other(format!("SQLite VACUUM INTO failed: {err}")))?;
    drop(source_conn);

    let staged_conn = open_read_only(&staged)?;
    verify_snapshot(&staged_conn, &expected)?;
    drop(staged_conn);

    fs::File::open(&staged)?.sync_all()?;
    fs::hard_link(&staged, destination)?;
    staging.close()?;
    Ok(())
}

fn invalid_input(message: impl Into<String>) -> io::Error {
    io::Error::new(ErrorKind::InvalidInput, message.into())
}

fn invalid_data(message: impl Into<String>) -> io::Error {
    io::Error::new(ErrorKind::InvalidData, message.into())
}

fn sqlite_io(context: &str, err: &rusqlite::Error) -> io::Error {
    invalid_data(format!("{context}: {err}"))
}

fn validate_source(source: &Path) -> io::Result<()> {
    if source.as_os_str().is_empty() {
        return Err(invalid_input("Source database path must not be empty"));
    }
    let meta = fs::symlink_metadata(source)?;
    if meta.file_type().is_symlink() {
        return Err(invalid_input("Refusing symlink source database"));
    }
    if !meta.file_type().is_file() {
        return Err(invalid_input(
            "Source database must be a regular local file",
        ));
    }
    if meta.len() == 0 {
        return Err(invalid_data("Source database file is empty"));
    }

    for suffix in SIDECAR_SUFFIXES {
        let mut raw = OsString::from(source.as_os_str());
        raw.push(suffix);
        match fs::symlink_metadata(Path::new(&raw)) {
            Ok(sidecar) => {
                if sidecar.file_type().is_symlink() {
                    return Err(invalid_input(format!(
                        "Refusing symlink SQLite sidecar ({suffix})"
                    )));
                }
                if !sidecar.file_type().is_file() {
                    return Err(invalid_input(format!(
                        "SQLite sidecar ({suffix}) must be a regular file"
                    )));
                }
            }
            Err(err) if err.kind() == ErrorKind::NotFound => {}
            Err(err) => return Err(err),
        }
    }
    Ok(())
}

fn validate_destination(destination: &Path) -> io::Result<&Path> {
    let raw_bytes = destination.as_os_str().as_encoded_bytes();
    if raw_bytes.is_empty()
        || raw_bytes.ends_with(b"/")
        || (cfg!(windows) && raw_bytes.ends_with(b"\\"))
        || destination.file_name().is_none()
    {
        return Err(invalid_input("Destination path must name a regular file"));
    }

    match fs::symlink_metadata(destination) {
        Ok(meta) if meta.file_type().is_symlink() => {
            return Err(invalid_input("Refusing symlink destination path"));
        }
        Ok(_) => {
            return Err(io::Error::new(
                ErrorKind::AlreadyExists,
                "Destination path already exists",
            ));
        }
        Err(err) if err.kind() == ErrorKind::NotFound => {}
        Err(err) => return Err(err),
    }

    for suffix in SIDECAR_SUFFIXES {
        let mut path = destination.as_os_str().to_owned();
        path.push(suffix);
        match fs::symlink_metadata(path) {
            Err(err) if err.kind() == ErrorKind::NotFound => {}
            Err(err) => return Err(err),
            Ok(_) => {
                return Err(io::Error::new(
                    ErrorKind::AlreadyExists,
                    format!("Destination has a pre-existing SQLite sidecar ({suffix})"),
                ));
            }
        }
    }
    let parent = match destination.parent() {
        Some(dir) if !dir.as_os_str().is_empty() => dir,
        _ => Path::new("."),
    };
    let parent_meta = fs::metadata(parent)?;
    if !parent_meta.is_dir() {
        return Err(invalid_input("Destination parent must be a directory"));
    }
    Ok(parent)
}

fn literal_path(path: &Path) -> Cow<'_, Path> {
    // Prefix bare relative names so SQLite never treats names like `:memory:` specially.
    if path.is_relative() && path.parent().is_none_or(|p| p.as_os_str().is_empty()) {
        Cow::Owned(Path::new(".").join(path))
    } else {
        Cow::Borrowed(path)
    }
}

fn open_read_only(path: &Path) -> io::Result<Connection> {
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let conn = Connection::open_with_flags(literal_path(path).as_ref(), flags)
        .map_err(|err| sqlite_io("Cannot open SQLite database read-only", &err))?;
    conn.busy_timeout(BUSY_TIMEOUT)
        .map_err(|err| io::Error::other(format!("Cannot set SQLite busy timeout: {err}")))?;
    Ok(conn)
}

fn verify_snapshot(conn: &Connection, expected: &[String]) -> io::Result<()> {
    verify_version(conn)?;
    if schema(conn)? != expected {
        return Err(invalid_data(
            "Database schema does not match Versed. Check for missing or unrelated tables.",
        ));
    }
    verify_integrity(conn)?;
    verify_foreign_keys(conn)?;
    verify_data_invariants(conn)
}

fn verify_version(conn: &Connection) -> io::Result<()> {
    let version: i64 = conn
        .query_row("PRAGMA user_version", [], |row| row.get(0))
        .map_err(|err| sqlite_io("Cannot read SQLite schema version", &err))?;
    if version != SCHEMA_VERSION {
        return Err(invalid_data(format!(
            "Unsupported Versed database schema version {version} (expected schema {SCHEMA_VERSION})"
        )));
    }
    Ok(())
}

fn schema(conn: &Connection) -> io::Result<Vec<String>> {
    let mut stmt = conn
        .prepare(
            "SELECT sql FROM sqlite_schema WHERE type IN ('table', 'view', 'trigger')
         AND name NOT GLOB 'sqlite_*' ORDER BY type, name",
        )
        .map_err(|err| sqlite_io("Cannot read database schema", &err))?;
    stmt.query_map([], |row| {
        let sql: String = row.get(0)?;
        Ok(sql.split_whitespace().collect::<Vec<_>>().join(" "))
    })
    .and_then(Iterator::collect)
    .map_err(|err| sqlite_io("Cannot read database schema", &err))
}

fn verify_integrity(conn: &Connection) -> io::Result<()> {
    let mut stmt = conn
        .prepare("PRAGMA integrity_check")
        .map_err(|err| sqlite_io("Cannot prepare SQLite integrity check", &err))?;
    let messages: Vec<String> = stmt
        .query_map([], |row| row.get::<_, String>(0))
        .map_err(|err| sqlite_io("Cannot run SQLite integrity check", &err))?
        .collect::<rusqlite::Result<_>>()
        .map_err(|err| sqlite_io("SQLite integrity check failed", &err))?;
    if messages.len() != 1 || messages[0] != "ok" {
        let detail = messages
            .first()
            .map_or("empty integrity check response", String::as_str);
        return Err(invalid_data(format!(
            "SQLite integrity check failed: {detail}"
        )));
    }
    Ok(())
}

fn verify_foreign_keys(conn: &Connection) -> io::Result<()> {
    let mut stmt = conn
        .prepare("PRAGMA foreign_key_check")
        .map_err(|err| sqlite_io("Cannot prepare SQLite foreign key check", &err))?;
    let mut rows = stmt
        .query([])
        .map_err(|err| sqlite_io("Cannot run SQLite foreign key check", &err))?;
    if let Some(row) = rows
        .next()
        .map_err(|err| sqlite_io("SQLite foreign key check failed", &err))?
    {
        let table: String = row
            .get(0)
            .map_err(|err| sqlite_io("Cannot decode foreign key violation", &err))?;
        let parent: String = row
            .get(2)
            .map_err(|err| sqlite_io("Cannot decode foreign key violation", &err))?;
        return Err(invalid_data(format!(
            "SQLite foreign key check failed on table '{table}' referencing '{parent}'"
        )));
    }
    Ok(())
}

fn verify_data_invariants(conn: &Connection) -> io::Result<()> {
    let bad_profile: Option<String> = conn
        .query_row(
            "SELECT name FROM profiles
             WHERE json_valid(catalog) IS NOT 1
                OR json_type(catalog) IS NOT 'object'
                OR json_type(catalog, '$.levels') IS NOT 'array'
             LIMIT 1",
            [],
            |row| row.get(0),
        )
        .optional()
        .map_err(|err| sqlite_io("Cannot verify Versed profile catalogs", &err))?;
    if let Some(name) = bad_profile {
        return Err(invalid_data(format!(
            "Profile '{name}' has an invalid Versed quest catalog"
        )));
    }

    let bad_attempt: Option<String> = conn
        .query_row(
            "SELECT attempt_id FROM attempts
             WHERE state IS NULL
                OR state NOT IN ('pending', 'started', 'finished')
                OR (state = 'finished' AND verdict IS NULL)
                OR (state != 'finished' AND verdict IS NOT NULL)
             LIMIT 1",
            [],
            |row| row.get(0),
        )
        .optional()
        .map_err(|err| sqlite_io("Cannot verify Versed attempt states", &err))?;
    if let Some(attempt_id) = bad_attempt {
        return Err(invalid_data(format!(
            "Attempt '{attempt_id}' has an inconsistent state/verdict"
        )));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use std::fs;
    use std::io::ErrorKind;
    use std::path::Path;

    use crate::Session;
    use rusqlite::{Connection, OpenFlags};
    use serde_json::{Value, json};

    use super::copy_verified;

    fn rpc(session: &mut Session, method: &str, params: &Value) -> Value {
        let request = json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": method,
            "params": params,
        });
        let reply = session
            .handle_line(request.to_string().as_bytes())
            .expect("JSON-RPC reply");
        assert!(reply.get("error").is_none(), "{method} failed: {reply}");
        reply
    }

    fn create_versed_db(path: &Path, profile: &str) {
        let mut session = Session::with_database(path.to_path_buf());
        rpc(
            &mut session,
            "initialize",
            &json!({"protocolVersion": 1, "profile": profile}),
        );
        rpc(
            &mut session,
            "problem.get",
            &json!({"slug": "two-sum", "language": "rust"}),
        );
        rpc(
            &mut session,
            "quest.manual",
            &json!({"slug": "two-sum", "completed": true}),
        );
        rpc(
            &mut session,
            "collections.update",
            &json!({"action": "create_list", "title": "Warmup"}),
        );
        rpc(
            &mut session,
            "sessions.start",
            &json!({"kind": "interview", "problems": ["two-sum"]}),
        );
        rpc(
            &mut session,
            "learning.update",
            &json!({
                "action": "add",
                "kind": "explore",
                "title": "Arrays",
                "url": "https://leetcode.com/explore/learn/card/fun-with-arrays/"
            }),
        );
    }

    fn assert_no_temp_leftovers(dir: &Path) {
        let entries: Vec<_> = fs::read_dir(dir)
            .expect("read directory")
            .map(|entry| entry.expect("dir entry").file_name())
            .collect();
        for name in entries {
            let text = name.to_string_lossy();
            assert!(
                !text.starts_with(".versed-snapshot-"),
                "leftover staging entry found: {text}"
            );
        }
    }

    #[test]
    fn copies_real_session_database_with_spaces_and_apostrophes() {
        let scratch = tempfile::tempdir().expect("scratch directory");
        let src_dir = scratch.path().join("player's source dir");
        let dst_dir = scratch.path().join("backup's target dir");
        fs::create_dir_all(&src_dir).expect("create source dir");
        fs::create_dir_all(&dst_dir).expect("create dest dir");

        let source = src_dir.join("ada's practice db.sqlite3");
        let destination = dst_dir.join("snapshot '2026' copy.sqlite3");
        create_versed_db(&source, "ada");

        copy_verified(&source, &destination).expect("verified snapshot should succeed");
        assert!(destination.is_file());
        assert_no_temp_leftovers(&dst_dir);

        let mut reopened = Session::with_database(destination);
        rpc(
            &mut reopened,
            "initialize",
            &json!({"protocolVersion": 1, "profile": "ada"}),
        );
        let dashboard = rpc(&mut reopened, "dashboard.get", &json!({}));
        assert_eq!(dashboard["result"]["resume"]["slug"], "two-sum");
        assert_eq!(dashboard["result"]["quest"]["completedProblems"], 1);
        let learning = rpc(&mut reopened, "learning.get", &json!({}));
        assert_eq!(learning["result"]["items"][0]["title"], "Arrays");
    }

    #[test]
    fn includes_committed_wal_without_writing_source_or_leaking_uncommitted_rows() {
        let scratch = tempfile::tempdir().expect("scratch directory");
        let source = scratch.path().join("wal practice.sqlite3");
        let destination = scratch.path().join("wal snapshot.sqlite3");
        create_versed_db(&source, "ada");

        let mut writer = Connection::open(&source).expect("open source rw");
        writer
            .execute_batch(
                "PRAGMA journal_mode = WAL;
                 PRAGMA wal_autocheckpoint = 0;",
            )
            .expect("enable WAL without autocheckpoint");
        writer
            .execute(
                "INSERT INTO manual_completions(profile, provider, problem_id)
                 VALUES ('ada', 'fixture', 217)",
                [],
            )
            .expect("commit row into WAL");

        let wal_path = Path::new(&format!("{}-wal", source.display())).to_path_buf();
        assert!(wal_path.is_file(), "WAL file should exist");
        assert!(
            fs::metadata(&wal_path).expect("wal meta").len() > 0,
            "WAL should hold uncheckpointed committed frames"
        );

        // Start an uncommitted write transaction that must NOT leak into the snapshot.
        let tx = writer
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .expect("begin uncommitted tx");
        tx.execute(
            "INSERT INTO manual_completions(profile, provider, problem_id)
             VALUES ('ada', 'fixture', 242)",
            [],
        )
        .expect("insert uncommitted row");

        let source_before = fs::read(&source).expect("read source before");
        let wal_before = fs::read(&wal_path).expect("read wal before");

        copy_verified(&source, &destination).expect("WAL snapshot should succeed");

        // Source and WAL must remain untouched (no checkpointing or writes).
        assert_eq!(fs::read(&source).expect("read source after"), source_before);
        assert_eq!(fs::read(&wal_path).expect("read wal after"), wal_before);
        drop(tx);
        drop(writer);

        // Destination must be a standalone file containing committed WAL data only.
        assert!(!Path::new(&format!("{}-wal", destination.display())).exists());
        assert!(!Path::new(&format!("{}-shm", destination.display())).exists());

        let snap = Connection::open_with_flags(&destination, OpenFlags::SQLITE_OPEN_READ_ONLY)
            .expect("open snapshot ro");
        let committed: bool = snap
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM manual_completions WHERE profile = 'ada' AND problem_id = 217)",
                [],
                |row| row.get(0),
            )
            .expect("query committed WAL row");
        let uncommitted: bool = snap
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM manual_completions WHERE profile = 'ada' AND problem_id = 242)",
                [],
                |row| row.get(0),
            )
            .expect("query uncommitted row");
        assert!(committed, "snapshot must include committed WAL row");
        assert!(!uncommitted, "snapshot must not include uncommitted row");
    }

    #[test]
    fn preserves_pending_and_started_attempts_without_marking_complete() {
        let scratch = tempfile::tempdir().expect("scratch directory");
        let source = scratch.path().join("pending.sqlite3");
        let destination = scratch.path().join("pending-copy.sqlite3");
        create_versed_db(&source, "ada");

        {
            let db = Connection::open(&source).expect("open source rw");
            db.execute_batch(
                "DELETE FROM profiles WHERE name = 'local';
                 INSERT INTO attempts(profile, provider, problem_id, attempt_id, operation, language, updated_at, state, verdict, submitted_on, started_at)
                 VALUES
                   ('ada', 'fixture', 1, 'job-pending-fresh', 'submit', 'rust', unixepoch(), 'pending', NULL, date('now', 'localtime'), unixepoch()),
                   ('ada', 'fixture', 217, 'job-pending-stale', 'submit', 'rust', unixepoch() - 600, 'pending', NULL, date('now', 'localtime'), unixepoch() - 600),
                   ('ada', 'fixture', 242, 'job-started-stale', 'submit', 'python3', unixepoch() - 600, 'started', NULL, date('now', 'localtime'), unixepoch() - 600),
                   ('ada', 'fixture', 49, 'job-accepted', 'submit', 'golang', unixepoch() - 300, 'finished', 'accepted', date('now', 'localtime'), unixepoch() - 300);",
            )
            .expect("seed attempts");
        }

        copy_verified(&source, &destination).expect("snapshot with pending jobs should succeed");

        for db_path in [&source, &destination] {
            let conn = Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_ONLY)
                .expect("open db ro");
            for (id, expected_state) in [
                ("job-pending-fresh", "pending"),
                ("job-pending-stale", "pending"),
                ("job-started-stale", "started"),
            ] {
                let (state, verdict): (String, Option<String>) = conn
                    .query_row(
                        "SELECT state, verdict FROM attempts WHERE attempt_id = ?1",
                        [id],
                        |row| Ok((row.get(0)?, row.get(1)?)),
                    )
                    .expect("fetch pending attempt");
                assert_eq!(state, expected_state, "{id} in {}", db_path.display());
                assert!(verdict.is_none(), "{id} must keep NULL verdict");
            }
            let completion_count: i64 = conn
                .query_row("SELECT count(*) FROM completions", [], |row| row.get(0))
                .expect("count completions");
            assert_eq!(
                completion_count, 1,
                "only accepted submit counts as complete"
            );
            let profile_count: i64 = conn
                .query_row("SELECT count(*) FROM profiles", [], |row| row.get(0))
                .expect("count profiles");
            assert_eq!(profile_count, 1, "snapshot must not inject extra profiles");
        }
    }

    #[test]
    fn refuses_missing_and_special_source_without_auto_creating_anything() {
        let scratch = tempfile::tempdir().expect("scratch directory");
        let missing = scratch.path().join("does-not-exist.sqlite3");
        let destination = scratch.path().join("copy.sqlite3");

        let err = copy_verified(&missing, &destination).expect_err("missing source must fail");
        assert_eq!(err.kind(), ErrorKind::NotFound);
        assert!(!missing.exists(), "must not auto-create source");
        assert!(!destination.exists(), "must not create destination");

        let err = copy_verified(Path::new(":memory:"), &destination)
            .expect_err("special SQLite :memory: name must fail");
        assert_eq!(err.kind(), ErrorKind::NotFound);
        assert!(!destination.exists());

        assert_no_temp_leftovers(scratch.path());
    }

    #[cfg(unix)]
    #[test]
    fn reads_readonly_source_in_readonly_directory_without_writes() {
        use std::os::unix::fs::PermissionsExt;

        let scratch = tempfile::tempdir().expect("scratch directory");
        let ro_dir = scratch.path().join("readonly-src");
        let dst_dir = scratch.path().join("dst");
        fs::create_dir_all(&ro_dir).expect("create ro_dir");
        fs::create_dir_all(&dst_dir).expect("create dst_dir");

        let source = ro_dir.join("practice.sqlite3");
        let destination = dst_dir.join("copy.sqlite3");
        create_versed_db(&source, "ada");

        fs::set_permissions(&source, fs::Permissions::from_mode(0o444)).expect("chmod file ro");
        fs::set_permissions(&ro_dir, fs::Permissions::from_mode(0o555)).expect("chmod dir ro");

        let result = copy_verified(&source, &destination);

        // Always restore permissions so tempdir cleanup succeeds even if test fails.
        fs::set_permissions(&ro_dir, fs::Permissions::from_mode(0o755)).expect("restore dir perms");
        fs::set_permissions(&source, fs::Permissions::from_mode(0o644))
            .expect("restore file perms");

        result.expect("read-only source in read-only directory should succeed");
        assert!(destination.is_file());
    }

    #[test]
    fn preserves_existing_destination_and_rejects_non_regular_inputs() {
        let scratch = tempfile::tempdir().expect("scratch directory");
        let source = scratch.path().join("source.sqlite3");
        let existing = scratch.path().join("existing.sqlite3");
        let subdir = scratch.path().join("a-dir");
        create_versed_db(&source, "ada");
        fs::write(&existing, b"keep-me-intact").expect("write sentinel destination");
        fs::create_dir(&subdir).expect("create subdir");

        // Existing regular destination must never be clobbered.
        let err = copy_verified(&source, &existing).expect_err("existing dest must fail");
        assert_eq!(err.kind(), ErrorKind::AlreadyExists);
        assert_eq!(fs::read(&existing).expect("sentinel"), b"keep-me-intact");

        // Directory as source must be rejected.
        let dest = scratch.path().join("from-dir.sqlite3");
        let err = copy_verified(&subdir, &dest).expect_err("directory source must fail");
        assert_eq!(err.kind(), ErrorKind::InvalidInput);
        assert!(!dest.exists());

        // Existing directory as destination must be rejected.
        assert!(copy_verified(&source, &subdir).is_err());

        // Trailing slash destination must be rejected.
        let trailing =
            Path::new(&format!("{}/out.sqlite3/", scratch.path().display())).to_path_buf();
        let err = copy_verified(&source, &trailing).expect_err("trailing slash dest must fail");
        assert_eq!(err.kind(), ErrorKind::InvalidInput);

        // Missing destination parent must fail without auto-creating it.
        let missing_parent_dest = scratch.path().join("nope").join("copy.sqlite3");
        assert!(copy_verified(&source, &missing_parent_dest).is_err());
        assert!(!scratch.path().join("nope").exists());

        assert_no_temp_leftovers(scratch.path());
    }

    #[cfg(unix)]
    #[test]
    fn refuses_symlinks_for_source_sidecars_and_destination() {
        use std::os::unix::fs::symlink;

        let scratch = tempfile::tempdir().expect("scratch directory");
        let source = scratch.path().join("real.sqlite3");
        create_versed_db(&source, "ada");

        // Symlink source -> rejected.
        let link_source = scratch.path().join("link-src.sqlite3");
        symlink(&source, &link_source).expect("symlink source");
        let dest = scratch.path().join("out.sqlite3");
        let err = copy_verified(&link_source, &dest).expect_err("symlink source must fail");
        assert_eq!(err.kind(), ErrorKind::InvalidInput);
        assert!(!dest.exists());

        // Symlink destination (pointing to existing sentinel) -> rejected, target untouched.
        let sentinel = scratch.path().join("sentinel.txt");
        fs::write(&sentinel, b"untouched").expect("write sentinel");
        let link_dest = scratch.path().join("link-dst.sqlite3");
        symlink(&sentinel, &link_dest).expect("symlink dest");
        assert!(copy_verified(&source, &link_dest).is_err());
        assert_eq!(fs::read(&sentinel).expect("sentinel"), b"untouched");

        // Dangling symlink destination -> rejected, symlink preserved.
        let dangling_target = scratch.path().join("never-create-me.sqlite3");
        let dangling_dest = scratch.path().join("dangling-dst.sqlite3");
        symlink(&dangling_target, &dangling_dest).expect("dangling symlink dest");
        assert!(copy_verified(&source, &dangling_dest).is_err());
        assert!(!dangling_target.exists());
        assert!(fs::symlink_metadata(&dangling_dest).is_ok());

        // Symlink WAL sidecar -> rejected.
        let wal_link = Path::new(&format!("{}-wal", source.display())).to_path_buf();
        symlink(&sentinel, &wal_link).expect("symlink wal sidecar");
        let err = copy_verified(&source, &dest).expect_err("symlink WAL sidecar must fail");
        assert_eq!(err.kind(), ErrorKind::InvalidInput);
        assert!(!dest.exists());
        fs::remove_file(&wal_link).expect("remove wal symlink");

        assert_no_temp_leftovers(scratch.path());
    }

    #[test]
    fn snapshots_exclude_unrelated_data_and_avoid_stale_sidecars() {
        let temp = tempfile::tempdir().expect("scratch directory");
        let source = temp.path().join("player.db");
        let target = temp.path().join("copy.db");
        create_versed_db(&source, "ada");
        let sidecar = temp.path().join("copy.db-wal");
        fs::write(&sidecar, "unrelated").expect("existing sidecar");
        assert!(copy_verified(&source, &target).is_err());
        assert!(!target.exists());
        assert_eq!(
            fs::read_to_string(&sidecar).expect("preserve sidecar"),
            "unrelated"
        );
        let conn = Connection::open(&source).expect("open");
        conn.execute_batch("CREATE TABLE unrelated(body TEXT);")
            .expect("changed schema");
        drop(conn);
        let other = temp.path().join("another.db");
        assert!(copy_verified(&source, &other).is_err());
        assert!(!other.exists());
    }

    #[test]
    fn rejects_empty_non_sqlite_wrong_version_and_non_versed_databases() {
        let scratch = tempfile::tempdir().expect("scratch directory");

        // 1. Empty file
        let empty = scratch.path().join("empty.sqlite3");
        fs::write(&empty, b"").expect("write empty");
        let dest = scratch.path().join("out-empty.sqlite3");
        assert!(copy_verified(&empty, &dest).is_err());
        assert!(!dest.exists());

        // 2. Non-SQLite text file
        let text = scratch.path().join("notes.txt");
        fs::write(&text, b"not a sqlite database").expect("write text");
        let dest = scratch.path().join("out-text.sqlite3");
        assert!(copy_verified(&text, &dest).is_err());
        assert!(!dest.exists());

        // 3. Wrong schema versions (0, 5, 7)
        for version in [0_i64, 5, 7] {
            let db_path = scratch.path().join(format!("v{version}.sqlite3"));
            create_versed_db(&db_path, "ada");
            let conn = Connection::open(&db_path).expect("open db");
            conn.execute_batch(&format!("PRAGMA user_version = {version};"))
                .expect("set version");
            drop(conn);
            let dest = scratch.path().join(format!("out-v{version}.sqlite3"));
            let err = copy_verified(&db_path, &dest).expect_err("wrong version must fail");
            assert!(
                err.to_string().contains("schema"),
                "expected clear schema error, got: {err}"
            );
            assert!(!dest.exists());
        }

        // 4. Non-Versed SQLite DB that happens to have user_version = 6
        let unrelated = scratch.path().join("other-app.sqlite3");
        {
            let conn = Connection::open(&unrelated).expect("open unrelated");
            conn.execute_batch(
                "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT);
                 PRAGMA user_version = 6;",
            )
            .expect("init unrelated");
        }
        let dest = scratch.path().join("out-unrelated.sqlite3");
        assert!(copy_verified(&unrelated, &dest).is_err());
        assert!(!dest.exists());

        // 5. Versed DB missing a required table
        let partial = scratch.path().join("partial.sqlite3");
        create_versed_db(&partial, "ada");
        {
            let conn = Connection::open(&partial).expect("open partial");
            conn.execute_batch("DROP TABLE learning_resume;")
                .expect("drop required table");
        }
        let dest = scratch.path().join("out-partial.sqlite3");
        assert!(copy_verified(&partial, &dest).is_err());
        assert!(!dest.exists());

        // 6. Versed DB missing a required column
        let bad_col = scratch.path().join("bad-col.sqlite3");
        create_versed_db(&bad_col, "ada");
        {
            let conn = Connection::open(&bad_col).expect("open bad-col");
            conn.execute_batch(
                "DROP TABLE learning_resume;
                 CREATE TABLE learning_resume (profile TEXT PRIMARY KEY, item_id TEXT NOT NULL) STRICT;",
            )
            .expect("recreate without resumed_at");
        }
        let dest = scratch.path().join("out-bad-col.sqlite3");
        assert!(copy_verified(&bad_col, &dest).is_err());
        assert!(!dest.exists());

        assert_no_temp_leftovers(scratch.path());
    }

    #[test]
    fn rejects_corrupt_fk_and_invariant_broken_databases_and_cleans_up() {
        let scratch = tempfile::tempdir().expect("scratch directory");

        // 1. Invalid profile catalog JSON structure
        let bad_catalog = scratch.path().join("bad-catalog.sqlite3");
        create_versed_db(&bad_catalog, "ada");
        {
            let conn = Connection::open(&bad_catalog).expect("open bad-catalog");
            conn.execute("UPDATE profiles SET catalog = '{}'", [])
                .expect("break catalog");
        }
        let dest = scratch.path().join("out-bad-catalog.sqlite3");
        assert!(copy_verified(&bad_catalog, &dest).is_err());
        assert!(!dest.exists());

        // 2. Foreign key violation
        let broken_fk = scratch.path().join("broken-fk.sqlite3");
        create_versed_db(&broken_fk, "ada");
        {
            let conn = Connection::open(&broken_fk).expect("open fk db");
            conn.execute_batch(
                "PRAGMA foreign_keys = OFF;
                 INSERT INTO manual_completions(profile, provider, problem_id)
                 VALUES ('ghost-profile', 'fixture', 1);",
            )
            .expect("insert orphan FK row");
        }
        let dest = scratch.path().join("out-fk.sqlite3");
        let err = copy_verified(&broken_fk, &dest).expect_err("FK violation must fail");
        assert!(
            err.to_string().to_ascii_lowercase().contains("foreign key"),
            "expected foreign key error, got: {err}"
        );
        assert!(!dest.exists());

        // 3. CHECK constraint violation (pending attempt with non-NULL verdict)
        let broken_check = scratch.path().join("broken-check.sqlite3");
        create_versed_db(&broken_check, "ada");
        {
            let conn = Connection::open(&broken_check).expect("open check db");
            conn.execute_batch(
                "PRAGMA ignore_check_constraints = ON;
                 INSERT INTO attempts(profile, provider, problem_id, attempt_id, operation, language, state, verdict)
                 VALUES ('ada', 'fixture', 1, 'bad-pending', 'submit', 'rust', 'pending', 'accepted');",
            )
            .expect("insert invalid pending row");
        }
        let dest = scratch.path().join("out-check.sqlite3");
        assert!(copy_verified(&broken_check, &dest).is_err());
        assert!(!dest.exists());

        // 4. Corrupted SQLite page bytes
        let corrupt = scratch.path().join("corrupt.sqlite3");
        create_versed_db(&corrupt, "ada");
        {
            let mut bytes = fs::read(&corrupt).expect("read db bytes");
            assert!(bytes.len() > 8192);
            let len = bytes.len();
            for byte in &mut bytes[len - 4096..len - 2048] {
                *byte ^= 0xFF;
            }
            fs::write(&corrupt, bytes).expect("write corrupt db");
        }
        let dest = scratch.path().join("out-corrupt.sqlite3");
        assert!(copy_verified(&corrupt, &dest).is_err());
        assert!(!dest.exists());

        assert_no_temp_leftovers(scratch.path());
    }
}
