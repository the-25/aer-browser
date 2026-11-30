use aer_core::{aer_core_buffer_free, aer_core_call, aer_core_close, aer_core_open};
use rusqlite::{params, Connection};
use serde_json::{json, Value};
use std::{
    ffi::c_void,
    fs,
    path::PathBuf,
    sync::atomic::{AtomicU64, Ordering},
    time::{SystemTime, UNIX_EPOCH},
};

static NEXT_FIXTURE: AtomicU64 = AtomicU64::new(0);

struct Fixture {
    directory: PathBuf,
    path: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let nonce = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let directory = std::env::temp_dir().join(format!(
            "aer-split-session-{}-{nonce}-{}",
            std::process::id(),
            NEXT_FIXTURE.fetch_add(1, Ordering::Relaxed)
        ));
        fs::create_dir_all(&directory).unwrap();
        Self {
            path: directory.join("browser.sqlite3"),
            directory,
        }
    }

    fn open(&self) -> Core {
        let path = self.path.to_string_lossy();
        let handle = unsafe { aer_core_open(path.as_bytes().as_ptr(), path.len()) };
        assert!(
            !handle.is_null(),
            "Core open must provide an error-capable handle"
        );
        Core(handle)
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.directory);
    }
}

struct Core(*mut c_void);

impl Core {
    fn bytes(&self, bytes: &[u8]) -> Value {
        let buffer = unsafe { aer_core_call(self.0, bytes.as_ptr(), bytes.len()) };
        assert!(
            !buffer.data.is_null(),
            "Core must return an owned JSON response"
        );
        let response = unsafe { std::slice::from_raw_parts(buffer.data, buffer.len) }.to_vec();
        unsafe { aer_core_buffer_free(buffer) };
        serde_json::from_slice(&response).unwrap()
    }

    fn envelope(&self, command: Value) -> Value {
        self.bytes(&serde_json::to_vec(&command).unwrap())
    }

    fn success(&self, command: Value) -> Value {
        let envelope = self.envelope(command);
        assert_eq!(envelope["ok"], true, "Unexpected core error: {envelope}");
        envelope["data"].clone()
    }

    fn snapshot(&self) -> Value {
        self.success(json!({"op":"snapshot"}))
    }
}

impl Drop for Core {
    fn drop(&mut self) {
        unsafe { aer_core_close(self.0) };
    }
}

fn pages() -> Value {
    json!([
        {"id":"a","title":"Alpha","url":"https://alpha.test","pinned":true,"pinnedURL":"https://alpha.test"},
        {"id":"b","title":"Beta","url":"https://beta.test","pinned":false},
        {"id":"c","title":"Gamma","url":"https://gamma.test","pinned":false}
    ])
}

fn two_pane_layout() -> Value {
    json!({"nodes":[
        {"kind":"page","pageID":"b"},
        {"kind":"page","pageID":"a"},
        {"kind":"branch","id":"divider-root","axis":"horizontal","fraction":0.42,"first":0,"second":1}
    ]})
}

fn three_pane_layout() -> Value {
    json!({"nodes":[
        {"kind":"page","pageID":"b"},
        {"kind":"page","pageID":"a"},
        {"kind":"branch","id":"divider-inner","axis":"vertical","fraction":0.75,"first":0,"second":1},
        {"kind":"page","pageID":"c"},
        {"kind":"branch","id":"divider-root","axis":"horizontal","fraction":0.25,"first":2,"second":3}
    ]})
}

fn command(layout: Value) -> Value {
    json!({"op":"save_session","pages":pages(),"activeID":"a","splitLayout":layout})
}

fn assert_error(envelope: &Value) {
    assert_eq!(envelope["ok"], false, "Expected rejection: {envelope}");
    assert!(
        envelope["data"].is_null(),
        "Errors must have no snapshot: {envelope}"
    );
    assert!(!envelope["error"].as_str().unwrap_or("").is_empty());
}

// Dropping layout from the ABI or limiting trees to four panes loses real sessions.
#[test]
fn nested_mixed_axis_tree_beyond_four_pages_survives_reopen_with_divider_fractions() {
    let fixture = Fixture::new();
    let core = fixture.open();
    let saved_pages: Vec<Value> = (0..12)
        .map(|index| {
            let mut page = json!({"id":format!("p{index}"),"title":format!("Page {index}"),"url":format!("https://page{index}.test"),"pinned":index == 1});
            if index == 1 {
                page["pinnedURL"] = page["url"].clone();
            }
            page
        })
        .collect();
    let mut nodes = vec![json!({"kind":"page","pageID":"p0"})];
    for index in 1..12 {
        let first = nodes.len() - 1;
        let second = nodes.len();
        nodes.push(json!({"kind":"page","pageID":format!("p{index}")}));
        nodes.push(json!({"kind":"branch","id":format!("divider-{index}"),"axis":if index % 2 == 0 {"horizontal"} else {"vertical"},"fraction":if index % 2 == 0 {0.25} else {0.75},"first":first,"second":second}));
    }
    let layout = json!({"nodes":nodes});
    let saved = core.success(
        json!({"op":"save_session","pages":saved_pages,"activeID":"p11","splitLayout":layout}),
    );
    assert_eq!(saved["pages"], json!(saved_pages));
    assert_eq!(saved["activeID"], "p11");
    assert_eq!(saved["splitLayout"], layout);
    assert_eq!(saved["splitLayout"]["nodes"].as_array().unwrap().len(), 23);
    drop(core);
    assert_eq!(fixture.open().snapshot(), saved);
}

// Older clients must keep working, and an unsplit save must remove stale geometry.
#[test]
fn omitted_and_null_layouts_clear_saved_layout_and_preserve_ordinary_session_compatibility() {
    let fixture = Fixture::new();
    let core = fixture.open();
    assert_eq!(core.snapshot().get("splitLayout"), Some(&Value::Null));
    for explicit_null in [false, true] {
        core.success(command(two_pane_layout()));
        let mut unsplit = json!({"op":"save_session","pages":[{"id":"blank","title":"New tab","url":""}],"activeID":"blank"});
        if explicit_null {
            unsplit["splitLayout"] = Value::Null;
        }
        let saved = core.success(unsplit);
        assert_eq!(saved["splitLayout"], Value::Null);
        assert_eq!(saved["pages"][0]["id"], "blank");
        assert_eq!(fixture.open().snapshot(), saved);
    }
    let empty = core.success(json!({"op":"save_session","pages":[],"activeID":null}));
    assert_eq!(empty["splitLayout"], Value::Null);
    assert_eq!(empty["pages"], json!([]));
}

// Any malformed graph must reject the whole replacement, including changed tabs.
#[test]
fn invalid_layout_graphs_and_node_fields_leave_previous_complete_session_unchanged() {
    let fixture = Fixture::new();
    let core = fixture.open();
    let original = core.success(command(two_pane_layout()));
    let mut invalid_layouts = vec![
        json!({}),
        json!({"nodes":[]}),
        json!({"nodes":[{"kind":"page","pageID":"a"}]}),
        json!({"nodes":two_pane_layout()["nodes"],"extra":true}),
        json!({"nodes":[{"kind":"page","pageID":"a"},{"kind":"page","pageID":"b"}]}),
    ];
    for (node, field, value) in [
        (0, "pageID", json!("a")),
        (0, "pageID", json!("missing")),
        (0, "pageID", json!("")),
        (0, "fraction", json!(0.5)),
        (0, "id", json!("invalid-on-leaf")),
        (0, "kind", json!("unknown")),
        (2, "pageID", json!("a")),
        (2, "unknown", json!(true)),
        (2, "id", json!("")),
        (2, "id", json!("  ")),
        (2, "axis", json!("diagonal")),
        (2, "fraction", json!(0.249)),
        (2, "fraction", json!(0.751)),
        (2, "fraction", json!(null)),
        (2, "fraction", json!("0.5")),
        (2, "first", json!(2)),
        (2, "first", json!(99)),
        (2, "first", json!(-1)),
        (2, "first", json!(1)),
        (2, "second", json!(2)),
    ] {
        let mut layout = two_pane_layout();
        layout["nodes"][node][field] = value;
        invalid_layouts.push(layout);
    }
    for (node, field) in [
        (0, "pageID"),
        (2, "first"),
        (2, "id"),
        (2, "axis"),
        (2, "fraction"),
    ] {
        let mut layout = two_pane_layout();
        layout["nodes"][node].as_object_mut().unwrap().remove(field);
        invalid_layouts.push(layout);
    }
    let mut duplicate_branch = three_pane_layout();
    duplicate_branch["nodes"][4]["id"] = json!("divider-inner");
    invalid_layouts.push(duplicate_branch);
    let mut shared_child = three_pane_layout();
    shared_child["nodes"][4]["second"] = json!(1);
    invalid_layouts.push(shared_child);
    let mut orphan = two_pane_layout();
    orphan["nodes"]
        .as_array_mut()
        .unwrap()
        .insert(0, json!({"kind":"page","pageID":"c"}));
    orphan["nodes"][3]["first"] = json!(1);
    orphan["nodes"][3]["second"] = json!(2);
    invalid_layouts.push(orphan);
    for layout in invalid_layouts {
        let mut replacement = command(layout.clone());
        replacement["pages"][0]["title"] = json!("This must not be saved");
        assert_error(&core.envelope(replacement));
        assert_eq!(
            core.snapshot(),
            original,
            "Rejected graph changed the saved session: {layout}"
        );
    }
    for field in ["", " "] {
        let mut replacement = command(two_pane_layout());
        replacement["pages"][0]["url"] = json!(field);
        assert_error(&core.envelope(replacement));
        assert_eq!(core.snapshot(), original);
    }
    let mut active_outside_tree = command(two_pane_layout());
    active_outside_tree["activeID"] = json!("c");
    assert_error(&core.envelope(active_outside_tree));
    assert_eq!(core.snapshot(), original);
    let nonfinite = serde_json::to_string(&command(two_pane_layout()))
        .unwrap()
        .replace("0.42", "1e999");
    assert_error(&core.bytes(nonfinite.as_bytes()));
    assert_eq!(core.snapshot(), original);
    drop(core);
    assert_eq!(fixture.open().snapshot(), original);
}

// A bad optional blob must never block valid tabs from restoring.
#[test]
fn malformed_or_stale_persisted_layout_falls_back_to_tabs_without_rewriting_it() {
    let fixture = Fixture::new();
    let core = fixture.open();
    let original = core.success(command(two_pane_layout()));
    drop(core);
    let connection = Connection::open(&fixture.path).unwrap();
    let mut stale_page = two_pane_layout();
    stale_page["nodes"][0]["pageID"] = json!("deleted");
    let mut wrong_fraction = two_pane_layout();
    wrong_fraction["nodes"][2]["fraction"] = json!(0.9);
    let mut unknown_field = two_pane_layout();
    unknown_field["nodes"][0]["extra"] = json!(true);
    for blob in [
        "{".to_string(),
        "null".into(),
        "[]".into(),
        "{\"nodes\":[]}".into(),
        stale_page.to_string(),
        wrong_fraction.to_string(),
        unknown_field.to_string(),
    ] {
        connection
            .execute("UPDATE session_state SET split_layout=?1", [&blob])
            .unwrap();
        // Exercise the legacy migration path; schema-12 collections are authoritative.
        connection
            .execute_batch(
                "ALTER TABLE pages DROP COLUMN scroll_x; ALTER TABLE pages DROP COLUMN scroll_y; ALTER TABLE session_state DROP COLUMN split_groups; ALTER TABLE preferences DROP COLUMN home_background; PRAGMA user_version=11;",
            )
            .unwrap();
        let recovered = fixture.open().snapshot();
        let mut expected = original.clone();
        expected["homeSites"] = json!([{"id":"home-a","title":"Alpha","url":"https://alpha.test"}]);
        expected["splitLayout"] = Value::Null;
        expected["splitGroups"] = json!([]);
        assert_eq!(
            recovered, expected,
            "Invalid layout blocked tab recovery: {blob}"
        );
        assert_eq!(
            connection
                .query_row("SELECT split_layout FROM session_state", [], |row| row
                    .get::<_, String>(
                    0
                ))
                .unwrap(),
            blob
        );
    }
    connection
        .execute("UPDATE session_state SET split_layout=?1", [vec![0xff_u8]])
        .unwrap();
    connection
        .execute_batch(
            "ALTER TABLE pages DROP COLUMN scroll_x; ALTER TABLE pages DROP COLUMN scroll_y; ALTER TABLE session_state DROP COLUMN split_groups; ALTER TABLE preferences DROP COLUMN home_background; PRAGMA user_version=11;",
        )
        .unwrap();
    let recovered = fixture.open().snapshot();
    let mut expected = original.clone();
    expected["homeSites"] = json!([{"id":"home-a","title":"Alpha","url":"https://alpha.test"}]);
    expected["splitLayout"] = Value::Null;
    expected["splitGroups"] = json!([]);
    assert_eq!(recovered, expected, "A non-text layout must not block tabs");
    assert_eq!(
        connection
            .query_row("SELECT split_layout FROM session_state", [], |row| row
                .get::<_, Vec<u8>>(0))
            .unwrap(),
        vec![0xff_u8]
    );
    connection
        .execute(
            "UPDATE session_state SET split_layout=?1, active_id='c'",
            [two_pane_layout().to_string()],
        )
        .unwrap();
    connection
        .execute_batch(
            "ALTER TABLE pages DROP COLUMN scroll_x; ALTER TABLE pages DROP COLUMN scroll_y; ALTER TABLE session_state DROP COLUMN split_groups; ALTER TABLE preferences DROP COLUMN home_background; PRAGMA user_version=11;",
        )
        .unwrap();
    assert_eq!(fixture.open().snapshot()["splitLayout"], Value::Null);
    connection
        .execute("UPDATE session_state SET active_id='a'", [])
        .unwrap();
    connection
        .execute("UPDATE pages SET url='' WHERE id='b'", [])
        .unwrap();
    connection
        .execute_batch(
            "ALTER TABLE pages DROP COLUMN scroll_x; ALTER TABLE pages DROP COLUMN scroll_y; ALTER TABLE session_state DROP COLUMN split_groups; ALTER TABLE preferences DROP COLUMN home_background; PRAGMA user_version=11;",
        )
        .unwrap();
    let recovered = fixture.open().snapshot();
    assert_eq!(recovered["splitLayout"], Value::Null);
    assert_eq!(recovered["pages"].as_array().unwrap().len(), 3);
}

// Failure after deleting/reinserting pages must roll back tabs, focus, and geometry.
#[test]
fn session_state_write_failure_rolls_back_tabs_active_page_and_split_layout() {
    let fixture = Fixture::new();
    let core = fixture.open();
    let original = core.success(command(two_pane_layout()));
    let connection = Connection::open(&fixture.path).unwrap();
    connection.execute_batch("CREATE TRIGGER reject_session_state BEFORE UPDATE ON session_state BEGIN SELECT RAISE(ABORT, 'deliberate session state failure'); END;").unwrap();
    let mut replacement = command(three_pane_layout());
    replacement["pages"][0]["title"] = json!("New title");
    replacement["activeID"] = json!("c");
    let failed = core.envelope(replacement);
    assert_error(&failed);
    assert!(failed["error"]
        .as_str()
        .unwrap()
        .contains("deliberate session state failure"));
    assert_eq!(core.snapshot(), original);
    drop(core);
    assert_eq!(fixture.open().snapshot(), original);
}

fn create_version_eight_database(fixture: &Fixture) {
    let connection = Connection::open(&fixture.path).unwrap();
    connection.execute_batch(
        "CREATE TABLE pages (id TEXT PRIMARY KEY NOT NULL, position INTEGER NOT NULL UNIQUE, title TEXT NOT NULL, url TEXT NOT NULL, pinned INTEGER NOT NULL DEFAULT 0 CHECK(pinned IN (0,1)));
        INSERT INTO pages VALUES('a',0,'Alpha','https://alpha.test',1),('b',1,'Beta','https://beta.test',0);
        CREATE TABLE session_state (singleton INTEGER PRIMARY KEY CHECK(singleton=1), active_id TEXT);
        INSERT INTO session_state VALUES(1,'b');
        CREATE TABLE app_state (singleton INTEGER PRIMARY KEY CHECK(singleton=1), setup_completed INTEGER NOT NULL CHECK(setup_completed IN (0,1)));
        INSERT INTO app_state VALUES(1,1);
        CREATE TABLE preferences (singleton INTEGER PRIMARY KEY CHECK(singleton=1), theme TEXT NOT NULL CHECK(theme IN ('system','light','dark')), search_engine TEXT NOT NULL CHECK(search_engine IN ('google','yandex')), motion_duration REAL NOT NULL CHECK(motion_duration>=0), palette TEXT NOT NULL DEFAULT 'sage' CHECK(palette IN ('milk','graphite','sage')), language TEXT NOT NULL DEFAULT 'en' CHECK(language IN ('en','ru')));
        INSERT INTO preferences VALUES(1,'dark','yandex',0.67,'graphite','ru');
        CREATE TABLE bookmarks (sequence INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE, title TEXT NOT NULL, url TEXT NOT NULL UNIQUE, created_at REAL NOT NULL);
        INSERT INTO bookmarks VALUES(1,'kept-bookmark','Saved','https://saved.test',1700000000);
        CREATE TABLE visits (sequence INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE, title TEXT NOT NULL, url TEXT NOT NULL, visited_at REAL NOT NULL);
        INSERT INTO visits VALUES(1,'kept-visit','Visited','https://visited.test',1700000001);
        CREATE TABLE site_zoom (host TEXT PRIMARY KEY NOT NULL CHECK(length(host) BETWEEN 1 AND 253), factor REAL NOT NULL CHECK(factor BETWEEN 0.25 AND 5.0 AND factor<>1.0));
        INSERT INTO site_zoom VALUES('alpha.test',1.25);
        CREATE TABLE site_permissions (origin TEXT PRIMARY KEY NOT NULL CHECK(length(origin) BETWEEN 1 AND 512), camera TEXT NOT NULL CHECK(camera IN ('ask','allow','block')), microphone TEXT NOT NULL CHECK(microphone IN ('ask','allow','block')), CHECK(camera<>'ask' OR microphone<>'ask'));
        INSERT INTO site_permissions VALUES('https://alpha.test','ask','block');
        CREATE TABLE local_profile (value TEXT);
        INSERT INTO local_profile VALUES('preserve-profile');
        PRAGMA user_version=8;"
    ).unwrap();
}

// Schema migration must preserve all profile data while adding optional layout.
#[test]
fn version_eight_migration_preserves_profile_and_initializes_null_layout() {
    let fixture = Fixture::new();
    create_version_eight_database(&fixture);
    let core = fixture.open();
    let migrated = core.snapshot();
    assert_eq!(
        migrated["pages"],
        json!([
            {"id":"a","title":"Alpha","url":"https://alpha.test","pinned":true,"pinnedURL":"https://alpha.test"},
            {"id":"b","title":"Beta","url":"https://beta.test","pinned":false}
        ])
    );
    assert_eq!(migrated["activeID"], "b");
    assert_eq!(migrated.get("splitLayout"), Some(&Value::Null));
    assert_eq!(
        migrated["preferences"],
        json!({"theme":"dark","searchEngine":"yandex","motionDuration":0.67,"palette":"graphite","language":"ru","blockAds":true,"adBlockExceptions":[],"homeBackground":"none","downloadDirectory":"","askDownloadLocation":true,"confirmBeforeQuitting":false})
    );
    assert_eq!(migrated["setupCompleted"], true);
    assert_eq!(migrated["bookmarks"][0]["id"], "kept-bookmark");
    assert_eq!(migrated["history"][0]["id"], "kept-visit");
    assert_eq!(migrated["siteZoom"], json!({"alpha.test":1.25}));
    assert_eq!(
        migrated["sitePermissions"],
        json!({"https://alpha.test":{"camera":"ask","microphone":"block"}})
    );
    let connection = Connection::open(&fixture.path).unwrap();
    assert_eq!(
        connection
            .query_row("PRAGMA user_version", [], |row| row.get::<_, i64>(0))
            .unwrap(),
        22
    );
    assert_eq!(
        connection
            .query_row("SELECT value FROM local_profile", [], |row| row
                .get::<_, String>(0))
            .unwrap(),
        "preserve-profile"
    );
    assert_eq!(
        connection
            .query_row("SELECT split_layout FROM session_state", [], |row| row
                .get::<_, Option<
                String,
            >>(
                0
            ))
            .unwrap(),
        None
    );
    let saved = core.success(json!({"op":"save_session","pages":migrated["pages"],"activeID":"b","splitLayout":two_pane_layout()}));
    drop(core);
    assert_eq!(fixture.open().snapshot(), saved);
}

// Failed legacy validation must not leave a partially migrated profile behind.
#[test]
fn failed_version_eight_migration_rolls_back_column_version_and_original_rows() {
    let fixture = Fixture::new();
    create_version_eight_database(&fixture);
    let connection = Connection::open(&fixture.path).unwrap();
    connection
        .execute("UPDATE session_state SET active_id='missing'", [])
        .unwrap();
    assert_error(&fixture.open().envelope(json!({"op":"snapshot"})));
    assert_eq!(
        connection
            .query_row("PRAGMA user_version", [], |row| row.get::<_, i64>(0))
            .unwrap(),
        8
    );
    let columns = connection
        .prepare("PRAGMA table_info(session_state)")
        .unwrap()
        .query_map([], |row| row.get::<_, String>(1))
        .unwrap()
        .collect::<Result<Vec<_>, _>>()
        .unwrap();
    assert!(!columns.contains(&"split_layout".into()));
    assert_eq!(
        connection
            .query_row("SELECT active_id FROM session_state", [], |row| row
                .get::<_, String>(0))
            .unwrap(),
        "missing"
    );
    assert_eq!(
        connection
            .query_row("SELECT count(*) FROM pages", [], |row| row.get::<_, i64>(0))
            .unwrap(),
        2
    );
    connection
        .execute("UPDATE session_state SET active_id=?1", params!["a"])
        .unwrap();
    assert_eq!(fixture.open().snapshot()["activeID"], "a");
}
