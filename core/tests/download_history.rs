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
            "aer-download-history-{}-{nonce}-{}",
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
        let bytes = self.path.to_string_lossy();
        let handle = unsafe { aer_core_open(bytes.as_ptr(), bytes.len()) };
        check(!handle.is_null(), "Core open returned a null handle")?;
        Ok(Core(handle))
    }
    fn connection(&self) -> TestResult<Connection> {
        Connection::open(&self.path).map_err(|error| error.to_string())
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.directory);
    }
}
struct Core(*mut c_void);
impl Core {
    fn envelope(&self, command: Value) -> TestResult<Value> {
        let bytes = serde_json::to_vec(&command).map_err(|error| error.to_string())?;
        self.bytes(&bytes)
    }
    fn bytes(&self, bytes: &[u8]) -> TestResult<Value> {
        let buffer = unsafe { aer_core_call(self.0, bytes.as_ptr(), bytes.len()) };
        check(!buffer.data.is_null(), "Core returned no response")?;
        let bytes = unsafe { std::slice::from_raw_parts(buffer.data, buffer.len) }.to_vec();
        unsafe {
            aer_core_buffer_free(buffer);
        }
        serde_json::from_slice(&bytes).map_err(|error| error.to_string())
    }
    fn call(&self, command: Value) -> TestResult<Value> {
        let envelope = self.envelope(command)?;
        check(
            envelope["ok"] == true,
            format!("Unexpected core failure: {envelope}"),
        )?;
        Ok(envelope["data"].clone())
    }
    fn snapshot(&self) -> TestResult<Value> {
        self.call(json!({"op":"snapshot"}))
    }
    fn save(&self, downloads: Vec<Value>) -> TestResult<Value> {
        self.call(json!({"op":"download_history_save","downloads":downloads}))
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
fn record(index: usize, updated_at: f64) -> Value {
    json!({
        "id":format!("00000000-0000-4000-8000-{index:012x}"),
        "filename":"Report.pdf", "destinationURL":"file:///tmp/aer-tests/Report.pdf",
        "sourceURL":"https://example.test/Report.pdf?token=download", "receivedBytes":42,
        "totalBytes":100, "status":"paused",
        "resumeKey":"11111111-2222-4333-8444-555555555555", "updatedAt":updated_at
    })
}

// Catches in-memory-only storage, field-name mismatches, or sorting by input position.
#[test]
fn metadata_round_trips_and_replaces_history_in_newest_first_order() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let initial = core.snapshot()?;
    check(
        initial["downloads"] == json!([]),
        "Fresh history must be empty",
    )?;
    check(
        initial["downloadHistoryDamaged"] == false,
        "Fresh history must be healthy",
    )?;
    let older = record(1, 10.0);
    let newer = record(2, 20.0);
    let saved = core.save(vec![older.clone(), newer.clone()])?;
    check(
        saved["downloads"] == json!([newer.clone(), older]),
        "History must be newest first",
    )?;
    drop(core);
    let core = fixture.open()?;
    check(
        core.snapshot()? == saved,
        "All metadata must survive reopening",
    )?;
    let mut completed = newer;
    completed["status"] = json!("completed");
    completed["resumeKey"] = Value::Null;
    completed["receivedBytes"] = json!(100);
    let replacement = core.save(vec![completed.clone()])?;
    check(
        replacement["downloads"] == json!([completed]),
        "Saving must replace, not append",
    )?;
    check(
        core.save(vec![])?["downloads"] == json!([]),
        "Empty history must clear metadata",
    )
}

// Catches trusting decoded payloads or deleting valid history before full validation.
#[test]
fn malformed_records_and_duplicates_leave_all_existing_profile_data_unchanged() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let original = core.save(vec![record(1, 1.0)])?;
    let invalid_fields = [
        ("id", json!("../record")),
        ("id", json!("00000000-0000-0000-0000-00000000000z")),
        ("filename", json!("")),
        ("filename", json!("../Report.pdf")),
        ("filename", json!("Report\n.pdf")),
        ("filename", json!("x".repeat(1025))),
        ("destinationURL", json!("https://example.test/file")),
        ("destinationURL", json!("file://remote.test/tmp/file")),
        ("destinationURL", json!("file:relative")),
        ("sourceURL", json!("file:///tmp/file")),
        (
            "sourceURL",
            json!("https://user:password@example.test/file"),
        ),
        (
            "sourceURL",
            json!("https://example.test\\@elsewhere.test/file"),
        ),
        ("sourceURL", json!("https://example.test:0/file")),
        (
            "sourceURL",
            json!("https://example.test/".to_owned() + &"x".repeat(8192)),
        ),
        ("receivedBytes", json!(-1)),
        ("receivedBytes", json!(0.5)),
        ("totalBytes", json!(-1)),
        ("totalBytes", json!("100")),
        ("status", json!("unknown")),
        ("resumeKey", json!("../resume.data")),
        ("updatedAt", json!(-1.0)),
        ("updatedAt", Value::Null),
        ("resumeData", json!("opaque-blob-must-never-enter-sqlite")),
    ];
    for (field, value) in invalid_fields {
        let mut invalid = record(2, 2.0);
        invalid[field] = value;
        let response = core
            .envelope(json!({"op":"download_history_save","downloads":[record(3, 3.0),invalid]}))?;
        check(
            response["ok"] == false,
            format!("Invalid {field} was accepted: {response}"),
        )?;
        check(
            core.snapshot()? == original,
            format!("Invalid {field} mutated profile"),
        )?;
    }
    let duplicate = core.envelope(
        json!({"op":"download_history_save","downloads":[record(2, 2.0),record(2, 3.0)]}),
    )?;
    check(duplicate["ok"] == false, "Duplicate download IDs must fail")?;
    let mut alternate_case = record(10, 3.0);
    alternate_case["id"] = json!("00000000-0000-4000-8000-00000000000A");
    check(
        core.envelope(
            json!({"op":"download_history_save","downloads":[record(10, 2.0),alternate_case]}),
        )?["ok"]
            == false,
        "UUID identity must ignore hex letter case",
    )?;
    let overflow = br#"{"op":"download_history_save","downloads":[{"id":"00000000-0000-4000-8000-000000000002","filename":"Report.pdf","receivedBytes":0,"status":"failed","updatedAt":1e999}]}"#;
    check(
        core.bytes(overflow)?["ok"] == false,
        "Infinite timestamps must fail",
    )?;
    check(
        core.snapshot()? == original,
        "Rejected payloads must preserve existing profile",
    )
}

// Catches unbounded persistent history and accidental loss at the maximum boundary.
#[test]
fn history_accepts_two_hundred_records_and_rejects_larger_replacements_atomically() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let records = (0..200).map(|index| record(index, index as f64)).collect();
    let saved = core.save(records)?;
    check(
        saved["downloads"].as_array().map(Vec::len) == Some(200),
        "History must retain 200 records",
    )?;
    let oversized = (0..201)
        .map(|index| record(index, index as f64))
        .collect::<Vec<_>>();
    check(
        core.envelope(json!({"op":"download_history_save","downloads":oversized}))?["ok"] == false,
        "History must reject more than 200 records",
    )?;
    check(
        core.snapshot()? == saved,
        "Oversized replacement must preserve history",
    )
}

// Catches status drift or requiring optional metadata for downloads lacking a replay URL.
#[test]
fn all_lifecycle_states_and_absent_optional_metadata_are_valid() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let states = [
        "choosingLocation",
        "downloading",
        "pausing",
        "paused",
        "completed",
        "cancelled",
        "failed",
    ];
    let records = states
        .iter()
        .enumerate()
        .map(|(index, state)| {
            json!({
                "id":format!("00000000-0000-4000-8000-{index:012x}"),
                "filename":"Документ.pdf", "receivedBytes":0, "status":state, "updatedAt":1.0
            })
        })
        .collect();
    let saved = core.save(records)?;
    let downloads = saved["downloads"].as_array().ok_or("Missing history")?;
    check(
        downloads.len() == states.len(),
        "Every lifecycle state must round trip",
    )?;
    for row in downloads {
        for key in ["destinationURL", "sourceURL", "totalBytes", "resumeKey"] {
            check(
                row[key].is_null(),
                format!("Absent optional {key} must remain null"),
            )?;
        }
    }
    Ok(())
}

// Catches schema upgrades that recreate a profile or rerun schema-10 ALTER statements.
#[test]
fn version_ten_migration_adds_empty_history_and_preserves_profile() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    core.call(json!({"op":"save_session","pages":[{"id":"kept","title":"Kept","url":"https://kept.test","pinned":true}],"activeID":"kept"}))?;
    core.call(json!({"op":"complete_setup","preferences":{"theme":"dark","searchEngine":"yandex","motionDuration":0.5,"palette":"graphite","language":"ru","blockAds":false,"adBlockExceptions":["https://kept.test"]}}))?;
    let original = core.snapshot()?;
    drop(core);
    fixture
        .connection()?
        .execute_batch("DROP TABLE IF EXISTS download_history; ALTER TABLE pages DROP COLUMN scroll_x; ALTER TABLE pages DROP COLUMN scroll_y; ALTER TABLE session_state DROP COLUMN split_groups; ALTER TABLE preferences DROP COLUMN home_background; PRAGMA user_version=10;")
        .map_err(|error| error.to_string())?;
    let migrated = fixture.open()?.snapshot()?;
    for key in [
        "pages",
        "activeID",
        "splitLayout",
        "preferences",
        "bookmarks",
        "history",
        "setupCompleted",
        "siteZoom",
        "sitePermissions",
    ] {
        check(
            migrated[key] == original[key],
            format!("Migration changed {key}"),
        )?;
    }
    check(
        migrated["downloads"] == json!([]),
        "Migration must initialize empty history",
    )?;
    let version: i64 = fixture
        .connection()?
        .query_row("PRAGMA user_version", [], |row| row.get(0))
        .map_err(|error| error.to_string())?;
    check(version == 22, format!("Expected schema 22; got {version}"))
}

// Catches whole-browser restoration failing for one damaged download, or silent data deletion.
#[test]
fn corrupt_download_rows_are_skipped_and_preserved_without_hiding_valid_profile_data() -> TestResult
{
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    core.call(json!({"op":"save_session","pages":[{"id":"kept","title":"Kept","url":"https://kept.test"}],"activeID":"kept"}))?;
    core.save(vec![record(1, 1.0), record(2, 2.0), record(3, 3.0)])?;
    drop(core);
    fixture.connection()?.execute_batch("PRAGMA ignore_check_constraints=ON; UPDATE download_history SET status='invalid' WHERE id='00000000-0000-4000-8000-000000000002'; UPDATE download_history SET received_bytes='corrupt' WHERE id='00000000-0000-4000-8000-000000000003';")
        .map_err(|error| error.to_string())?;
    let snapshot = fixture.open()?.snapshot()?;
    check(
        snapshot["downloads"] == json!([record(1, 1.0)]),
        "Valid downloads must remain available",
    )?;
    check(
        snapshot["downloadHistoryDamaged"] == true,
        "Damage must be reported",
    )?;
    check(
        snapshot["activeID"] == "kept",
        "Damaged history must preserve browser restoration",
    )?;
    let count: i64 = fixture
        .connection()?
        .query_row("SELECT count(*) FROM download_history", [], |row| {
            row.get(0)
        })
        .map_err(|error| error.to_string())?;
    check(
        count == 3,
        "Reading damaged metadata must preserve original rows",
    )
}

// Catches delete-and-partial-insert mutations surviving an SQLite insertion failure.
#[test]
fn sqlite_write_failures_roll_back_the_entire_replacement() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let original = core.save(vec![record(1, 1.0)])?;
    fixture.connection()?.execute_batch("CREATE TRIGGER reject_download BEFORE INSERT ON download_history WHEN NEW.filename='reject.pdf' BEGIN SELECT RAISE(ABORT,'test write failure'); END;")
        .map_err(|error| error.to_string())?;
    let mut rejected = record(3, 3.0);
    rejected["filename"] = json!("reject.pdf");
    check(
        core.envelope(json!({"op":"download_history_save","downloads":[record(2, 2.0),rejected]}))?
            ["ok"]
            == false,
        "SQLite insertion failure must report an error",
    )?;
    check(
        core.snapshot()? == original,
        "Failed replacement must roll back deletion and every insert",
    )
}
