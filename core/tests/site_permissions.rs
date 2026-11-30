use aer_core::{aer_core_buffer_free, aer_core_call, aer_core_close, aer_core_open};
use rusqlite::Connection;
use serde_json::{json, Value};
use std::{
    ffi::c_void,
    fs,
    path::PathBuf,
    sync::atomic::{AtomicU64, Ordering},
    time::{SystemTime, UNIX_EPOCH},
};

type TestResult<T = ()> = Result<T, String>;
static NEXT_FIXTURE: AtomicU64 = AtomicU64::new(0);

struct Fixture {
    directory: PathBuf,
    path: PathBuf,
}
impl Fixture {
    fn new() -> TestResult<Self> {
        let nonce = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(|error| error.to_string())?
            .as_nanos();
        let directory = std::env::temp_dir().join(format!(
            "aer-site-permissions-{}-{nonce}-{}",
            std::process::id(),
            NEXT_FIXTURE.fetch_add(1, Ordering::Relaxed)
        ));
        fs::create_dir_all(&directory).map_err(|error| error.to_string())?;
        Ok(Self {
            path: directory.join("browser.sqlite3"),
            directory,
        })
    }
    fn open(&self) -> TestResult<Core> {
        Core::open(self.path.to_string_lossy().as_bytes())
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.directory);
    }
}

struct Core(*mut c_void);
impl Core {
    fn open(path: &[u8]) -> TestResult<Self> {
        let handle = unsafe { aer_core_open(path.as_ptr(), path.len()) };
        if handle.is_null() {
            return Err("Core open returned a null handle".into());
        }
        Ok(Self(handle))
    }
    fn envelope(&self, command: Value) -> TestResult<Value> {
        let bytes = serde_json::to_vec(&command).map_err(|error| error.to_string())?;
        let buffer = unsafe { aer_core_call(self.0, bytes.as_ptr(), bytes.len()) };
        if buffer.data.is_null() {
            return Err("Core returned no response".into());
        }
        let data = unsafe { std::slice::from_raw_parts(buffer.data, buffer.len) }.to_vec();
        unsafe {
            aer_core_buffer_free(buffer);
        }
        serde_json::from_slice(&data).map_err(|error| error.to_string())
    }
    fn call(&self, command: Value) -> TestResult<Value> {
        let envelope = self.envelope(command)?;
        if envelope["ok"] != true {
            return Err(format!("Unexpected core failure: {envelope}"));
        }
        Ok(envelope["data"].clone())
    }
    fn snapshot(&self) -> TestResult<Value> {
        self.call(json!({"op":"snapshot"}))
    }
    fn set(&self, origin: &str, camera: &str, microphone: &str) -> TestResult<Value> {
        self.call(json!({"op":"site_permissions_set","origin":origin,"camera":camera,"microphone":microphone}))
    }
}
impl Drop for Core {
    fn drop(&mut self) {
        unsafe {
            aer_core_close(self.0);
        }
    }
}
fn check(condition: bool, message: impl Into<String>) -> TestResult {
    if condition {
        Ok(())
    } else {
        Err(message.into())
    }
}

#[test]
fn permissions_survive_reopen_and_reset_affects_only_one_origin() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    check(
        core.snapshot()?["sitePermissions"] == json!({}),
        "Fresh snapshots must include an empty permissions map",
    )?;
    core.set("HTTPS://Example.NET:443", "allow", "block")?;
    core.set("https://example.net:8443", "block", "ask")?;
    core.set("http://example.net:80", "ask", "allow")?;
    core.set("https://example.net.", "allow", "ask")?;
    let original = core.snapshot()?;
    check(
        original["sitePermissions"]
            == json!({
                "https://example.net":{"camera":"allow","microphone":"block"},
                "https://example.net:8443":{"camera":"block","microphone":"ask"},
                "http://example.net":{"camera":"ask","microphone":"allow"},
                "https://example.net.":{"camera":"allow","microphone":"ask"}
            }),
        format!("Origins must preserve scheme, nondefault ports and trailing dots: {original}"),
    )?;
    drop(core);
    let core = fixture.open()?;
    check(
        core.snapshot()? == original,
        "Permission policies must persist across reopen",
    )?;
    let reset = core.set("https://EXAMPLE.net", "ask", "ask")?;
    check(
        reset["sitePermissions"]
            .get("https://example.net")
            .is_none(),
        "Reset must delete the selected origin override",
    )?;
    check(
        reset["sitePermissions"]
            .as_object()
            .map(|entries| entries.len())
            == Some(3),
        "Reset must preserve other origins",
    )?;
    drop(core);
    check(fixture.open()?.snapshot()? == reset, "Reset must persist")
}

#[test]
fn ipv6_and_ascii_idn_origins_are_canonical_and_invalid_input_is_atomic() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    core.set("https://[2001:0DB8:0:0:0:0:0:1]:443", "allow", "ask")?;
    core.set("https://XN--E1AFMKFD.XN--P1AI", "ask", "block")?;
    core.set("http://localhost:8080", "block", "allow")?;
    let original = core.snapshot()?;
    check(
        original["sitePermissions"]
            .get("https://[2001:db8::1]")
            .is_some(),
        "IPv6 must canonicalize and remain bracketed",
    )?;
    check(
        original["sitePermissions"]
            .get("https://xn--e1afmkfd.xn--p1ai")
            .is_some(),
        "ASCII IDNA origins must canonicalize",
    )?;
    for origin in [
        "",
        "file:///tmp/test",
        "ftp://example.net",
        "https://",
        "https://user@example.net",
        "https://example.net/",
        "https://example.net/path",
        "https://example.net?query",
        "https://example.net#fragment",
        "https://example.net:0",
        "https://example.net:65536",
        "https://example.net:-1",
        "https://example.net:",
        "https://example.net:abc",
        "https://[invalid]",
        "https://2001:db8::1",
        "https://exa mple.com",
        "https://example.net\\evil",
        "https://example..com",
        "https://-example.net",
        "https://пример.рф",
    ] {
        let result = core.envelope(json!({"op":"site_permissions_set","origin":origin,"camera":"allow","microphone":"ask"}))?;
        check(
            result["ok"] == false,
            format!("Invalid origin was accepted: {origin:?}"),
        )?;
        check(
            core.snapshot()? == original,
            format!("Invalid origin changed the database: {origin:?}"),
        )?;
    }
    for (camera, microphone) in [
        ("yes", "ask"),
        ("allow", "unknown"),
        ("ALLOW", "ask"),
        ("", "block"),
    ] {
        let result = core.envelope(json!({"op":"site_permissions_set","origin":"https://example.net","camera":camera,"microphone":microphone}))?;
        check(
            result["ok"] == false,
            "Invalid permission choice was accepted",
        )?;
        check(
            core.snapshot()? == original,
            "Invalid permission choices changed the database",
        )?;
    }
    Ok(())
}

#[test]
fn version_seven_migration_preserves_profile_and_adds_empty_permissions() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let original = core.call(json!({"op":"save_session","pages":[{"id":"kept","title":"Kept page","url":"https://kept.test","pinned":true}],"activeID":"kept"}))?;
    drop(core);
    let connection = Connection::open(&fixture.path).map_err(|error| error.to_string())?;
    connection
        .execute_batch("DROP TABLE IF EXISTS download_history; DROP TABLE IF EXISTS site_permissions; ALTER TABLE pages DROP COLUMN scroll_x; ALTER TABLE pages DROP COLUMN scroll_y; ALTER TABLE session_state DROP COLUMN split_groups; ALTER TABLE session_state DROP COLUMN split_layout; ALTER TABLE preferences DROP COLUMN block_ads; ALTER TABLE preferences DROP COLUMN ad_block_exceptions; ALTER TABLE preferences DROP COLUMN home_background; PRAGMA user_version=7;")
        .map_err(|error| error.to_string())?;
    drop(connection);
    let reopened = fixture.open()?.snapshot()?;
    check(
        reopened["sitePermissions"] == json!({}),
        "Migration must initialize empty permission overrides",
    )?;
    for key in [
        "pages",
        "activeID",
        "bookmarks",
        "history",
        "preferences",
        "setupCompleted",
        "siteZoom",
    ] {
        check(
            reopened[key] == original[key],
            format!("Migration changed {key}"),
        )?;
    }
    let connection = Connection::open(&fixture.path).map_err(|error| error.to_string())?;
    let version: i64 = connection
        .query_row("PRAGMA user_version", [], |row| row.get(0))
        .map_err(|error| error.to_string())?;
    check(
        version == 22,
        format!("Migration must update schema to 22; got {version}"),
    )
}

#[test]
fn permission_storage_constraints_and_corrupt_rows_fail_without_resetting_profile() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    core.set("https://example.net", "block", "allow")?;
    drop(core);
    let connection = Connection::open(&fixture.path).map_err(|error| error.to_string())?;
    check(
        connection
            .execute("UPDATE site_permissions SET camera='invalid'", [])
            .is_err(),
        "SQLite must reject unknown camera policies",
    )?;
    connection
        .execute_batch(
            "PRAGMA ignore_check_constraints=ON; UPDATE site_permissions SET camera='invalid';",
        )
        .map_err(|error| error.to_string())?;
    drop(connection);
    let result = fixture.open()?.envelope(json!({"op":"snapshot"}))?;
    check(
        result["ok"] == false,
        "Opening corrupt permissions must report an error",
    )?;
    let connection = Connection::open(&fixture.path).map_err(|error| error.to_string())?;
    let camera: String = connection
        .query_row("SELECT camera FROM site_permissions", [], |row| row.get(0))
        .map_err(|error| error.to_string())?;
    check(
        camera == "invalid",
        "A failed snapshot must preserve existing data for recovery",
    )
}

#[test]
fn failed_version_seven_migration_preserves_schema_and_existing_data() -> TestResult {
    let fixture = Fixture::new()?;
    drop(fixture.open()?.snapshot()?);
    let connection = Connection::open(&fixture.path).map_err(|error| error.to_string())?;
    connection
        .execute_batch(
            "DROP TABLE site_permissions;
         CREATE TABLE site_permissions(preserved_value TEXT NOT NULL);
         INSERT INTO site_permissions VALUES('keep');
         ALTER TABLE preferences DROP COLUMN home_background; PRAGMA user_version=7;",
        )
        .map_err(|error| error.to_string())?;
    drop(connection);
    let result = fixture.open()?.envelope(json!({"op":"snapshot"}))?;
    check(
        result["ok"] == false,
        "A conflicting table must fail migration without replacing it",
    )?;
    let connection = Connection::open(&fixture.path).map_err(|error| error.to_string())?;
    let version: i64 = connection
        .query_row("PRAGMA user_version", [], |row| row.get(0))
        .map_err(|error| error.to_string())?;
    let value: String = connection
        .query_row("SELECT preserved_value FROM site_permissions", [], |row| {
            row.get(0)
        })
        .map_err(|error| error.to_string())?;
    check(
        version == 7 && value == "keep",
        "Failed migration must preserve the original schema version and data",
    )
}
