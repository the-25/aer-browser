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
            "aer-scroll-session-{}-{nonce}-{}",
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
    fn bytes(&self, bytes: &[u8]) -> TestResult<Value> {
        let buffer = unsafe { aer_core_call(self.0, bytes.as_ptr(), bytes.len()) };
        check(!buffer.data.is_null(), "Core returned no response")?;
        let bytes = unsafe { std::slice::from_raw_parts(buffer.data, buffer.len) }.to_vec();
        unsafe {
            aer_core_buffer_free(buffer);
        }
        serde_json::from_slice(&bytes).map_err(|error| error.to_string())
    }

    fn envelope(&self, command: Value) -> TestResult<Value> {
        self.bytes(&serde_json::to_vec(&command).map_err(|error| error.to_string())?)
    }

    fn success(&self, command: Value) -> TestResult<Value> {
        let envelope = self.envelope(command)?;
        check(
            envelope["ok"] == true,
            format!("Unexpected core failure: {envelope}"),
        )?;
        Ok(envelope["data"].clone())
    }

    fn snapshot(&self) -> TestResult<Value> {
        self.success(json!({"op":"snapshot"}))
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

fn pages() -> Value {
    json!([
        {"id":"a","title":"First pane","url":"https://example.test/first?document=1#part","pinned":true,"pinnedURL":"https://example.test/first?document=1#part","scrollPosition":{"x":12.5,"y":9876.25}},
        {"id":"b","title":"Second pane","url":"http://other.test/second","pinned":false,"scrollPosition":{"x":0.0,"y":100000000.0}},
        {"id":"c","title":"No capture yet","url":"about:blank","pinned":false}
    ])
}

fn save_command(pages: Value) -> Value {
    json!({"op":"save_session","pages":pages,"activeID":"a"})
}

// Catches storing coordinates only in memory, losing per-pane identity, or changing page URLs.
#[test]
fn per_page_scroll_round_trips_across_restart_and_keeps_legacy_pages_optional() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let saved = core.success(save_command(pages()))?;
    check(
        saved["pages"] == pages(),
        "Every page must retain its own scroll position",
    )?;
    drop(core);
    let core = fixture.open()?;
    check(
        core.snapshot()? == saved,
        "Coordinates and session must survive a fresh core open",
    )?;
    let legacy =
        json!([{"id":"a","title":"Legacy","url":"file:///tmp/legacy.html","pinned":false}]);
    let saved = core.success(save_command(legacy.clone()))?;
    check(
        saved["pages"] == legacy,
        "Pages without a capture must remain backwards compatible",
    )?;
    drop(core);
    check(
        fixture.open()?.snapshot()? == saved,
        "Legacy pages must reopen without optional coordinates",
    )
}

// Catches validating after deleting pages, accepting partial/unbounded coordinates, or capture on local URLs.
#[test]
fn invalid_scroll_payloads_leave_the_entire_session_unchanged() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let original = core.success(save_command(pages()))?;
    let invalid = [
        json!({"x":-0.25,"y":0.0}),
        json!({"x":0.0,"y":-1.0}),
        json!({"x":100000000.25,"y":1.0}),
        json!({"x":1.0,"y":100000001.0}),
        json!({"x":1.0}),
        json!({"y":1.0}),
        json!({"x":null,"y":1.0}),
        json!({"x":"12","y":1.0}),
        json!({"x":1.0,"y":2.0,"document":"untrusted"}),
        json!([1.0, 2.0]),
    ];
    for position in invalid {
        let mut replacement = pages();
        replacement[0]["title"] = json!("must roll back");
        replacement[1]["scrollPosition"] = position.clone();
        check(
            core.envelope(save_command(replacement))?["ok"] == false,
            format!("Invalid scroll capture was accepted: {position}"),
        )?;
        check(
            core.snapshot()? == original,
            "Rejected capture changed the existing session",
        )?;
    }
    for url in [
        "about:blank",
        "file:///tmp/private.html",
        "data:text/html,local",
        "javascript:window.scrollY",
    ] {
        let mut replacement = pages();
        replacement[1]["url"] = json!(url);
        check(
            core.envelope(save_command(replacement))?["ok"] == false,
            format!("Scroll capture on unsupported URL was accepted: {url}"),
        )?;
        check(
            core.snapshot()? == original,
            "Unsupported URL changed the existing session",
        )?;
    }
    for field in ["x", "y"] {
        let coordinates = if field == "x" {
            r#"{"x":1e999,"y":2}"#
        } else {
            r#"{"x":1,"y":1e999}"#
        };
        let overflow = format!(
            r#"{{"op":"save_session","pages":[{{"id":"a","title":"Overflow","url":"https://example.test","scrollPosition":{coordinates}}}],"activeID":"a"}}"#
        );
        check(
            core.bytes(overflow.as_bytes())?["ok"] == false,
            "Nonfinite JSON coordinates must be rejected",
        )?;
    }
    check(
        core.snapshot()? == original,
        "Nonfinite capture changed the session",
    )
}

// Catches replacing existing pages during import or clearing a matched page's optional capture.
#[test]
fn browser_import_retains_existing_coordinates_and_new_pages_start_without_capture() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    core.success(save_command(pages()))?;
    let saved = core.success(json!({
        "op":"import_browser","history":[],"sites":[],"tabs":[
            {"title":"Imported match","url":"http://other.test/second","pinned":true},
            {"title":"New imported page","url":"https://new.test","pinned":true}
        ]
    }))?;
    let rows = saved["pages"].as_array().ok_or("Missing pages")?;
    check(rows.len() == 4, "Import must add only unmatched pages")?;
    check(
        rows[0] == pages()[0] && rows[2] == pages()[2],
        "Import must leave unrelated pages unchanged",
    )?;
    check(
        rows[1]["scrollPosition"] == json!({"x":0.0,"y":100000000.0}) && rows[1]["pinned"] == true,
        "Matching import must pin the existing page and retain its capture",
    )?;
    check(
        rows[3]["scrollPosition"].is_null(),
        "New imports must have no scroll capture",
    )?;
    drop(core);
    check(
        fixture.open()?.snapshot()? == saved,
        "Imported session must remain durable",
    )
}

// Catches coordinates escaping the same transaction as titles, order, focus, and page replacement.
#[test]
fn failed_session_state_write_rolls_back_page_coordinates() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let original = core.success(save_command(pages()))?;
    fixture.connection()?.execute_batch("CREATE TRIGGER reject_session BEFORE UPDATE ON session_state BEGIN SELECT RAISE(ABORT,'test session failure'); END;")
        .map_err(|error| error.to_string())?;
    let mut replacement = pages();
    replacement[0]["scrollPosition"] = json!({"x":345.0,"y":678.0});
    check(
        core.envelope(save_command(replacement))?["ok"] == false,
        "SQLite failure must reject the save",
    )?;
    check(
        core.snapshot()? == original,
        "Failed transaction must restore original coordinates and pages",
    )?;
    drop(core);
    check(
        fixture.open()?.snapshot()? == original,
        "Rollback must survive reopening",
    )
}

// Catches schema-12 ALTER errors, skipped migrations, and overwriting unrelated profile tables.
#[test]
fn schema_twelve_migration_keeps_old_pages_and_adds_durable_scroll_storage() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let legacy =
        json!([{"id":"a","title":"Old session","url":"https://legacy.test/page","pinned":true}]);
    let mut old = core.success(save_command(legacy.clone()))?;
    old["homeSites"] = json!([{"id":"home-a","title":"Old session","url":"https://legacy.test/page"}]);
    drop(core);
    let connection = fixture.connection()?;
    let columns = connection
        .prepare("PRAGMA table_info(pages)")
        .map_err(|error| error.to_string())?
        .query_map([], |row| row.get::<_, String>(1))
        .map_err(|error| error.to_string())?
        .collect::<Result<Vec<_>, _>>()
        .map_err(|error| error.to_string())?;
    for column in ["scroll_x", "scroll_y"] {
        if columns.iter().any(|name| name == column) {
            connection
                .execute_batch(&format!("ALTER TABLE pages DROP COLUMN {column};"))
                .map_err(|error| error.to_string())?;
        }
    }
    connection.execute_batch("CREATE TABLE profile_sentinel(value TEXT); INSERT INTO profile_sentinel VALUES('keep'); ALTER TABLE preferences DROP COLUMN home_background; PRAGMA user_version=12;")
        .map_err(|error| error.to_string())?;
    let core = fixture.open()?;
    check(
        core.snapshot()? == old,
        "Migration must retain the complete old session",
    )?;
    let mut captured = legacy;
    captured[0]["scrollPosition"] = json!({"x":0.0,"y":5432.125});
    let saved = core.success(save_command(captured))?;
    drop(core);
    check(
        fixture.open()?.snapshot()? == saved,
        "Migrated tables must persist new captures",
    )?;
    let sentinel: String = connection
        .query_row("SELECT value FROM profile_sentinel", [], |row| row.get(0))
        .map_err(|error| error.to_string())?;
    check(
        sentinel == "keep",
        "Migration must preserve unrelated profile tables",
    )?;
    let version: i64 = connection
        .query_row("PRAGMA user_version", [], |row| row.get(0))
        .map_err(|error| error.to_string())?;
    check(
        version == 22,
        format!("Expected migrated schema 22, got {version}"),
    )
}

// Catches optional corrupt coordinates blocking session restoration or silently rewriting profile rows.
#[test]
fn damaged_optional_coordinates_are_ignored_without_losing_tabs_or_rewriting_rows() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    core.success(save_command(pages()))?;
    drop(core);
    let connection = fixture.connection()?;
    for damaged in [
        "scroll_x='bad',scroll_y=30",
        "scroll_x=X'ff',scroll_y=30",
        "scroll_x=NULL,scroll_y=30",
        "scroll_x=4,scroll_y=NULL",
        "scroll_x=-1,scroll_y=30",
        "scroll_x=4,scroll_y=100000001",
        "scroll_x=4,scroll_y=1e999",
    ] {
        connection
            .execute_batch(&format!("UPDATE pages SET {damaged} WHERE id='a';"))
            .map_err(|error| error.to_string())?;
        let stored: (String, String) = connection
            .query_row(
                "SELECT typeof(scroll_x),quote(scroll_x) FROM pages WHERE id='a'",
                [],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .map_err(|error| error.to_string())?;
        let snapshot = fixture.open()?.snapshot()?;
        let mut expected = pages();
        expected[0]
            .as_object_mut()
            .ok_or("Invalid fixture page")?
            .remove("scrollPosition");
        check(
            snapshot["pages"] == expected && snapshot["activeID"] == "a",
            format!("Damaged coordinates hid or altered tabs: {damaged}"),
        )?;
        let retained: (String, String) = connection
            .query_row(
                "SELECT typeof(scroll_x),quote(scroll_x) FROM pages WHERE id='a'",
                [],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .map_err(|error| error.to_string())?;
        check(
            retained == stored,
            "Snapshot recovery must not rewrite stored coordinates",
        )?;
    }
    connection
        .execute_batch(
            "UPDATE pages SET url='file:///tmp/local.html',scroll_x=2,scroll_y=3 WHERE id='a';",
        )
        .map_err(|error| error.to_string())?;
    let snapshot = fixture.open()?.snapshot()?;
    check(
        snapshot["pages"][0]["scrollPosition"].is_null(),
        "Stored coordinates on unsupported URLs must be ignored",
    )?;
    check(
        snapshot["pages"][0]["url"] == "file:///tmp/local.html",
        "Recovery must preserve the tab URL",
    )
}
