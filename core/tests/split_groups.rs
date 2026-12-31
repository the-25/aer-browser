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

fn check(condition: bool, message: impl Into<String>) -> TestResult {
    if condition {
        Ok(())
    } else {
        Err(message.into())
    }
}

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
            "aer-split-groups-{}-{nonce}-{}",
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
        let path = self.path.to_string_lossy();
        let handle = unsafe { aer_core_open(path.as_bytes().as_ptr(), path.len()) };
        check(
            !handle.is_null(),
            "Core must provide an error-capable handle",
        )?;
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
        let buffer = unsafe { aer_core_call(self.0, bytes.as_ptr(), bytes.len()) };
        check(
            !buffer.data.is_null(),
            "Core must return an owned JSON response",
        )?;
        let response = unsafe { std::slice::from_raw_parts(buffer.data, buffer.len) }.to_vec();
        unsafe { aer_core_buffer_free(buffer) };
        serde_json::from_slice(&response).map_err(|error| error.to_string())
    }

    fn success(&self, command: Value) -> TestResult<Value> {
        let response = self.envelope(command)?;
        check(
            response["ok"] == true,
            format!("Unexpected core error: {response}"),
        )?;
        Ok(response["data"].clone())
    }

    fn snapshot(&self) -> TestResult<Value> {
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
        {"id":"c","title":"Gamma","url":"https://gamma.test","pinned":false},
        {"id":"d","title":"Delta","url":"https://delta.test","pinned":false},
        {"id":"e","title":"Epsilon","url":"https://epsilon.test","pinned":false}
    ])
}

fn layout(first: &str, second: &str, divider: &str) -> Value {
    json!({"nodes":[
        {"kind":"page","pageID":first},
        {"kind":"page","pageID":second},
        {"kind":"branch","id":divider,"axis":"horizontal","fraction":0.42,"first":0,"second":1}
    ]})
}

fn groups() -> Value {
    json!([
        {"id":"a","activeID":"b","layout":layout("b","a","ab")},
        {"id":"d","activeID":"c","layout":layout("c","d","cd")}
    ])
}

fn command(active: &str, groups: Value) -> Value {
    json!({"op":"save_session","pages":pages(),"activeID":active,"splitGroups":groups})
}

// Catches saving only the foreground tree or changing stable representative IDs.
#[test]
fn independent_groups_and_remembered_focus_survive_solo_activation_and_reopen() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    check(
        core.snapshot()?["splitGroups"] == json!([]),
        "New profiles must expose an empty group collection",
    )?;
    for (active, expected_layout) in [
        ("b", layout("b", "a", "ab")),
        ("e", Value::Null),
        ("c", layout("c", "d", "cd")),
    ] {
        let saved = core.success(command(active, groups()))?;
        check(
            saved["splitGroups"] == groups(),
            format!("Inactive group or remembered focus was lost: {saved}"),
        )?;
        check(
            saved["splitLayout"] == expected_layout,
            "Legacy geometry must represent the active group only",
        )?;
        check(
            saved["pages"] == pages(),
            "Grouping must preserve every physical page and URL",
        )?;
        check(
            fixture.open()?.snapshot()? == saved,
            "Groups must round-trip through a fresh core",
        )?;
    }
    Ok(())
}

// Catches accidentally using supplied legacy geometry when the collection is explicit.
#[test]
fn explicit_collection_controls_legacy_projection_and_empty_collection_clears_groups() -> TestResult
{
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let mut save = command("e", groups());
    save["splitLayout"] = layout("a", "b", "ignored");
    let saved = core.success(save)?;
    check(
        saved["splitLayout"].is_null() && saved["splitGroups"] == groups(),
        "Explicit groups must determine the legacy projection",
    )?;
    let mut clear = command("a", json!([]));
    clear["splitLayout"] = layout("a", "b", "stale");
    let saved = core.success(clear)?;
    check(
        saved["splitLayout"].is_null() && saved["splitGroups"] == json!([]),
        "An explicit empty collection must remove stale groups and layout",
    )
}

// Catches choosing tree order as the anchor and breaking old clients' clear operation.
#[test]
fn legacy_saves_create_one_group_using_page_order_then_omission_and_null_clear_it() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let old = json!({"op":"save_session","pages":pages(),"activeID":"b","splitLayout":layout("b","a","legacy")});
    let saved = core.success(old.clone())?;
    check(
        saved["splitGroups"]
            == json!([{"id":"a","activeID":"b","layout":layout("b","a","legacy")}]),
        "Legacy layouts must migrate with the first page-order member as representative",
    )?;
    for explicit_null in [false, true] {
        core.success(old.clone())?;
        let mut clear = json!({"op":"save_session","pages":pages(),"activeID":"e"});
        if explicit_null {
            clear["splitLayout"] = Value::Null;
        }
        let saved = core.success(clear)?;
        check(
            saved["splitGroups"] == json!([]) && saved["splitLayout"].is_null(),
            "Legacy unsplit saves must clear the collection",
        )?;
    }
    Ok(())
}

// Catches invalid ownership, malformed trees, or blank leaves replacing a valid session.
#[test]
fn invalid_collection_rejects_entire_replacement_without_changing_pages_or_focus() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let original = core.success(command("b", groups()))?;
    let mut invalid = vec![json!({}), json!([null]), json!([{}])];
    for (path, value) in [
        (vec!["id"], json!("missing")),
        (vec!["id"], json!("")),
        (vec!["activeID"], json!("e")),
        (vec!["activeID"], json!("")),
        (vec!["unknown"], json!(true)),
    ] {
        let mut candidate = groups();
        candidate[0][path[0]] = value;
        invalid.push(candidate);
    }
    let mut overlap = groups();
    overlap[1] = json!({"id":"d","activeID":"d","layout":layout("a","d","overlap")});
    invalid.push(overlap);
    let mut duplicate_id = groups();
    duplicate_id[1]["id"] = json!("a");
    invalid.push(duplicate_id);
    for bad_layout in [
        json!({"nodes":[]}),
        json!({"nodes":[{"kind":"page","pageID":"a"}]}),
        layout("a", "a", "duplicate"),
        layout("a", "missing", "stale"),
    ] {
        let mut candidate = groups();
        candidate[0]["layout"] = bad_layout;
        invalid.push(candidate);
    }
    let mut fraction = groups();
    fraction[0]["layout"]["nodes"][2]["fraction"] = json!(0.9);
    invalid.push(fraction);
    for candidate in invalid {
        let mut replacement = command("e", candidate.clone());
        replacement["pages"][0]["title"] = json!("must roll back");
        let response = core.envelope(replacement)?;
        check(
            response["ok"] == false && response["data"].is_null(),
            format!("Invalid collection was accepted: {candidate}"),
        )?;
        check(
            core.snapshot()? == original,
            "Invalid groups changed the prior session",
        )?;
    }
    let mut blank = command("e", groups());
    blank["pages"][1]["url"] = json!(" ");
    check(
        core.envelope(blank)?["ok"] == false,
        "Blank pages cannot be group members",
    )?;
    check(
        core.snapshot()? == original,
        "Invalid blank leaf changed the prior session",
    )
}

// Catches one damaged group's metadata dropping independent groups or physical pages.
#[test]
fn corrupt_collection_recovers_independent_groups_without_ghost_memberships_or_blob_rewrites(
) -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    core.success(command("b", groups()))?;
    drop(core);
    let connection = fixture.connection()?;
    let valid_second = json!([{"id":"d","activeID":"c","layout":layout("c","d","cd")}]);
    for bad in [
        json!({}),
        json!({"id":"a","activeID":"b","layout":layout("b","missing","broken")}),
        json!({"id":"a","activeID":"e","layout":layout("b","a","ab")}),
    ] {
        let blob = json!([bad, groups()[1]]).to_string();
        connection
            .execute("UPDATE session_state SET split_groups=?1", [&blob])
            .map_err(|error| error.to_string())?;
        let recovered = fixture.open()?.snapshot()?;
        check(
            recovered["splitGroups"] == valid_second,
            format!("Damage must leave independent groups available: {recovered}"),
        )?;
        check(
            recovered["splitLayout"].is_null(),
            "An invalid active group must not reappear from stale legacy geometry",
        )?;
        check(
            recovered["pages"] == pages(),
            "Metadata corruption must not discard physical pages or URLs",
        )?;
        let persisted: String = connection
            .query_row("SELECT split_groups FROM session_state", [], |row| {
                row.get(0)
            })
            .map_err(|error| error.to_string())?;
        check(
            persisted == blob,
            "Recovery must not silently rewrite corrupted metadata",
        )?;
    }
    for blob in ["{", "null", "{}"] {
        connection
            .execute("UPDATE session_state SET split_groups=?1", [blob])
            .map_err(|error| error.to_string())?;
        let recovered = fixture.open()?.snapshot()?;
        check(
            recovered["splitGroups"] == json!([]) && recovered["splitLayout"].is_null(),
            "An unreadable collection must restore as ungrouped pages",
        )?;
        check(
            recovered["pages"] == pages(),
            "Unreadable metadata must retain every page",
        )?;
    }
    connection
        .execute("UPDATE session_state SET split_groups=?1", [vec![0xff_u8]])
        .map_err(|error| error.to_string())?;
    let recovered = fixture.open()?.snapshot()?;
    check(
        recovered["splitGroups"] == json!([]),
        "Non-text collection metadata must recover as ungrouped pages",
    )
}

// Catches stale legacy geometry resurrecting a group after its current metadata is lost.
#[test]
fn null_collection_metadata_does_not_resurrect_stale_legacy_memberships() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    core.success(command("b", groups()))?;
    drop(core);
    fixture
        .connection()?
        .execute("UPDATE session_state SET split_groups=NULL", [])
        .map_err(|error| error.to_string())?;
    let recovered = fixture.open()?.snapshot()?;
    check(
        recovered["splitGroups"] == json!([]) && recovered["splitLayout"].is_null(),
        "Missing current metadata must restore physical pages without stale memberships",
    )?;
    check(
        recovered["pages"] == pages(),
        "Missing metadata must preserve every physical page",
    )
}

// Catches accepting the first of mutually conflicting records and hiding another owner's pages.
#[test]
fn overlapping_persisted_groups_drop_conflicting_owners_and_keep_independent_groups() -> TestResult
{
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    core.success(command("e", groups()))?;
    drop(core);
    let connection = fixture.connection()?;
    let conflicted = json!([
        groups()[0],
        {"id":"b","activeID":"b","layout":layout("a","b","duplicate-owner")},
        groups()[1]
    ]);
    connection
        .execute(
            "UPDATE session_state SET split_groups=?1",
            [conflicted.to_string()],
        )
        .map_err(|error| error.to_string())?;
    let recovered = fixture.open()?.snapshot()?;
    check(
        recovered["splitGroups"] == json!([groups()[1]]),
        "Every conflicting owner must dissolve while independent groups remain",
    )?;
    check(
        recovered["pages"] == pages(),
        "Conflicting membership must not change physical tabs",
    )
}

// Catches group writes outside the pages/focus transaction.
#[test]
fn session_state_failure_rolls_back_collection_pages_focus_and_legacy_projection() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let original = core.success(command("b", groups()))?;
    fixture.connection()?.execute_batch("CREATE TRIGGER reject_group_update BEFORE UPDATE ON session_state BEGIN SELECT RAISE(ABORT, 'deliberate group write failure'); END;").map_err(|error| error.to_string())?;
    let mut replacement = command("e", json!([]));
    replacement["pages"][0]["title"] = json!("must roll back");
    check(
        core.envelope(replacement)?["ok"] == false,
        "Deliberate session-state failure must reject the write",
    )?;
    check(
        core.snapshot()? == original && fixture.open()?.snapshot()? == original,
        "Failed transaction must preserve pages, focus, groups, and legacy geometry",
    )
}

// Catches migrations that discard the old tree or pick the visual-first leaf as its anchor.
#[test]
fn schema_eleven_layout_migrates_once_to_one_group_and_preserves_profile_rows() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let saved = core.success(json!({"op":"save_session","pages":pages(),"activeID":"b","splitLayout":layout("b","a","legacy")}))?;
    drop(core);
    let connection = fixture.connection()?;
    connection.execute_batch("ALTER TABLE pages DROP COLUMN scroll_x; ALTER TABLE pages DROP COLUMN scroll_y; ALTER TABLE session_state DROP COLUMN split_groups; CREATE TABLE profile_sentinel(value TEXT); INSERT INTO profile_sentinel VALUES('keep'); ALTER TABLE preferences DROP COLUMN home_background; PRAGMA user_version=11;").map_err(|error| error.to_string())?;
    let recovered = fixture.open()?.snapshot()?;
    check(
        recovered["pages"] == saved["pages"] && recovered["splitLayout"] == saved["splitLayout"],
        "Migration must preserve legacy pages and geometry",
    )?;
    check(
        recovered["splitGroups"]
            == json!([{"id":"a","activeID":"b","layout":layout("b","a","legacy")}]),
        "Legacy DB layout must become one group",
    )?;
    let sentinel: String = connection
        .query_row("SELECT value FROM profile_sentinel", [], |row| row.get(0))
        .map_err(|error| error.to_string())?;
    check(
        sentinel == "keep",
        "Migration must preserve unrelated profile data",
    )?;
    let version: i64 = connection
        .query_row("PRAGMA user_version", [], |row| row.get(0))
        .map_err(|error| error.to_string())?;
    check(version == 22, "Migration must advance the schema to 22")?;
    check(
        fixture.open()?.snapshot()? == recovered,
        "Group migration must be stable on subsequent reopen",
    )
}

#[test]
fn spaces_and_tab_membership_survive_reopening() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let spaces = json!({"activeSpaceID":"work", "spaces":[
        {"id":"default","name":"Личное","symbol":"house.fill","color":7},
        {"id":"work","name":"Работа","symbol":"","color":6}
    ], "membership":{"a":"default","b":"work"}, "lastPage":{"default":"a","work":"b"},
        "externalLinkRules":{"work.test":"work"}});
    let command = json!({"op":"save_session", "pages":[
        {"id":"a","title":"A","url":"https://a.test","pinned":false},
        {"id":"b","title":"B","url":"https://b.test","pinned":false}
    ], "activeID":"b", "splitGroups":[], "spaces":spaces});
    core.success(command.clone())?;
    let mut invalid = command;
    invalid["spaces"]["spaces"][1]["color"] = json!(8);
    check(core.envelope(invalid)?["ok"] == false, "Space color index 8 must be rejected")?;
    drop(core);
    let reopened = fixture.open()?.snapshot()?;
    check(reopened["spaces"] == spaces, "Spaces and membership must survive reopening")?;
    check(reopened["pages"].as_array().map_or(false, |pages| pages.len() == 2), "Both spaces' tabs must survive")
}

#[test]
fn extended_space_colors_remain_readable_by_legacy_sessions() -> TestResult {
    let fixture = Fixture::new()?;
    let spaces = json!({
        "activeSpaceID":"default",
        "spaces":[
            {"id":"default","name":"Personal","symbol":"","color":6},
            {"id":"work","name":"Work","symbol":"","color":7}
        ],
        "membership":{"a":"default"}, "lastPage":{"default":"a"}
    });
    let save = |session: &Value| -> TestResult {
        let result = fixture.open()?.success(json!({
            "op":"save_session", "spaces":session, "activeID":"a", "splitGroups":[],
            "pages":[{"id":"a","title":"A","url":"https://a.test","pinned":true}]
        }))?;
        check(result["spaces"] == *session, "Saving must return the chosen colors")
    };
    save(&spaces)?;

    // 1.3.4 rejects both unknown JSON fields and color indices above 5.
    let raw: String = fixture.connection()?
        .query_row("SELECT spaces FROM session_state WHERE singleton=1", [], |row| row.get(0))
        .map_err(|error| error.to_string())?;
    let legacy: Value = serde_json::from_str(&raw).map_err(|error| error.to_string())?;
    let mut restored = legacy.clone();
    for index in 0..2 {
        let color = legacy["spaces"][index]["color"].as_u64().ok_or("Missing legacy color")?;
        check(color < 6, "Stored space must use a 1.3.4 color")?;
        restored["spaces"][index]["color"] = spaces["spaces"][index]["color"].clone();
    }
    check(restored == spaces, "Only color indices may differ in legacy JSON")?;
    check(fixture.open()?.snapshot()?["spaces"] == spaces, "Both extended colors must reopen")?;

    // Simulate a 1.3.4 save that only knows the original session_state column.
    let legacy_write = |session: &Value| -> TestResult {
        fixture.connection()?.execute(
            "UPDATE session_state SET spaces=?1 WHERE singleton=1", [session.to_string()]
        ).map_err(|error| error.to_string())?;
        Ok(())
    };
    let mut edited = legacy.clone();
    let base = legacy["spaces"][0]["color"].as_u64().ok_or("Missing base color")?;
    edited["spaces"][0]["color"] = json!((base + 1) % 6);
    legacy_write(&edited)?;
    let reopened = fixture.open()?.snapshot()?;
    check(reopened["spaces"]["spaces"][0] == edited["spaces"][0],
          "A different color selected in 1.3.4 must override the extended color")?;
    check(reopened["spaces"]["spaces"][1] == spaces["spaces"][1],
          "A legacy save must preserve the unchanged space's extended color")?;

    // Selecting the exact fallback and deleting the other space must clear
    // both overrides, even if 1.3.4 later reintroduces the deleted space ID.
    save(&spaces)?;
    let mut reduced = legacy.clone();
    reduced["spaces"] = json!([legacy["spaces"][0]]);
    save(&reduced)?;
    check(fixture.open()?.snapshot()?["spaces"] == reduced, "Explicit base color must reopen")?;
    legacy_write(&legacy)?;
    check(fixture.open()?.snapshot()?["spaces"] == legacy,
          "Deleted or reset space colors must not reappear")
}

#[test]
fn existing_lab_colors_migrate_on_open_and_survive_import() -> TestResult {
    let fixture = Fixture::new()?;
    let spaces = json!({
        "activeSpaceID":"work", "spaces":[{"id":"work","name":"Work","symbol":"","color":7}],
        "membership":{"a":"work"}, "lastPage":{"work":"a"}
    });
    fixture.open()?.success(json!({
        "op":"save_session", "spaces":spaces, "activeID":"a", "splitGroups":[],
        "pages":[{"id":"a","title":"A","url":"https://a.test","pinned":false}]
    }))?;
    let db = fixture.connection()?;
    db.execute_batch("ALTER TABLE session_state DROP COLUMN space_colors")
        .map_err(|error| error.to_string())?;
    db.execute("UPDATE session_state SET spaces=?1", [spaces.to_string()])
        .map_err(|error| error.to_string())?;
    let core = fixture.open()?;
    check(core.snapshot()?["spaces"] == spaces, "Migration must retain the lab color")?;
    let raw: String = db.query_row("SELECT spaces FROM session_state", [], |row| row.get(0))
        .map_err(|error| error.to_string())?;
    let base: Value = serde_json::from_str(&raw).map_err(|error| error.to_string())?;
    check(base["spaces"][0]["color"] == 0, "First open must already allow a downgrade")?;
    drop(core);
    // A pre-fix build can save its inline colors again after migration.
    db.execute("UPDATE session_state SET spaces=?1", [spaces.to_string()])
        .map_err(|error| error.to_string())?;
    let core = fixture.open()?;
    let projected: String = db.query_row("SELECT spaces FROM session_state", [], |row| row.get(0))
        .map_err(|error| error.to_string())?;
    check(projected == raw, "Repeated old lab writes must remain downgradeable")?;
    core.success(json!({"op":"import_browser","history":[],"sites":[],
        "tabs":[{"title":"B","url":"https://b.test","pinned":false}]}))?;
    drop(core);
    let imported = fixture.open()?.snapshot()?;
    check(imported["spaces"]["spaces"][0]["color"] == 7, "Import must preserve the override")?;
    db.execute("UPDATE session_state SET space_colors='bad json'", [])
        .map_err(|error| error.to_string())?;
    let recovered = fixture.open()?.snapshot()?;
    check(recovered["spaces"]["spaces"] == base["spaces"] && recovered["pages"] == imported["pages"],
          "Broken optional colors must not prevent recovery of spaces and tabs")
}

#[test]
fn external_link_rules_reject_ports_and_missing_spaces() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let before = core.snapshot()?;
    for rules in [json!({"example.test:8080":"default"}), json!({"example.test":"missing"})] {
        let command = json!({"op":"save_session", "pages":[
            {"id":"a","title":"A","url":"https://a.test","pinned":false}
        ], "activeID":"a", "splitGroups":[], "spaces": {
            "activeSpaceID":"default", "spaces":[{"id":"default","name":"Personal","symbol":"","color":0}],
            "membership":{"a":"default"}, "lastPage":{"default":"a"}, "externalLinkRules":rules
        }});
        check(core.envelope(command)?["ok"] == false, "Invalid external link rules must be rejected")?;
    }
    check(core.snapshot()? == before, "Rejected rules must leave the session intact")
}

#[test]
fn version_sixteen_migration_preserves_existing_session() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    core.success(json!({"op":"save_session", "pages":pages(), "activeID":"b", "splitGroups":groups()}))?;
    drop(core);
    let db = fixture.connection()?;
    db.execute_batch("ALTER TABLE session_state DROP COLUMN spaces; PRAGMA user_version=16;").map_err(|e| e.to_string())?;
    drop(db);
    let snapshot = fixture.open()?.snapshot()?;
    check(snapshot["pages"] == pages(), "Migration must retain all existing pages")?;
    check(snapshot["activeID"] == "b" && snapshot["splitGroups"] == groups(), "Migration must retain selection and split groups")?;
    let version: i64 = fixture.connection()?.query_row("PRAGMA user_version", [], |row| row.get(0)).map_err(|e| e.to_string())?;
    check(version == 22, "Migration must advance to version 22")
}

#[test]
fn invalid_space_assignment_is_rejected_without_losing_session() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let before = core.success(json!({"op":"save_session", "pages":pages(), "activeID":"b", "splitGroups":groups()}))?;
    let invalid = json!({"activeSpaceID":"default", "spaces":[{"id":"default","name":"Личное","symbol":"house.fill","color":0}], "membership":{"a":"missing"}, "lastPage":{}});
    let result = core.envelope(json!({"op":"save_session", "pages":pages(), "activeID":"b", "splitGroups":groups(), "spaces":invalid}))?;
    check(result["ok"] == false, "Invalid space membership must be rejected")?;
    check(core.snapshot()? == before, "Rejected update must leave session intact")
}

#[test]
fn imported_tabs_are_assigned_to_active_space_atomically() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let spaces = json!({"activeSpaceID":"work", "spaces":[{"id":"work","name":"Work","symbol":"","color":2}], "membership":{"a":"work"}, "lastPage":{"work":"a"}});
    core.success(json!({"op":"save_session", "pages":[{"id":"a","title":"A","url":"https://a.test","pinned":false}], "activeID":"a", "splitGroups":[], "spaces":spaces}))?;
    let imported = core.success(json!({"op":"import_browser","history":[],"sites":[],"tabs":[{"title":"Imported","url":"https://imported.test","pinned":false}]}))?;
    let pages = imported["pages"].as_array().ok_or("Missing imported pages")?;
    let added = pages.iter().find(|page| page["title"] == "Imported").ok_or("Missing imported tab")?;
    let id = added["id"].as_str().ok_or("Missing imported id")?;
    check(imported["spaces"]["membership"][id] == "work", "Imported tab must belong to active space")?;
    drop(core);
    check(fixture.open()?.snapshot()?["spaces"]["membership"][id] == "work", "Imported membership must persist")
}
