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
            "aer-browser-migration-{}-{nonce}-{}",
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
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.directory);
    }
}

struct Core(*mut c_void);

impl Core {
    fn call(&self, command: Value) -> TestResult<Value> {
        let bytes = serde_json::to_vec(&command).map_err(|error| error.to_string())?;
        let buffer = unsafe { aer_core_call(self.0, bytes.as_ptr(), bytes.len()) };
        check(!buffer.data.is_null(), "Core returned no response")?;
        let bytes = unsafe { std::slice::from_raw_parts(buffer.data, buffer.len) }.to_vec();
        unsafe { aer_core_buffer_free(buffer) };
        serde_json::from_slice(&bytes).map_err(|error| error.to_string())
    }

    fn success(&self, command: Value) -> TestResult<Value> {
        let envelope = self.call(command)?;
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
        unsafe { aer_core_close(self.0) };
    }
}

fn check(condition: bool, message: impl Into<String>) -> TestResult {
    if condition {
        Ok(())
    } else {
        Err(message.into())
    }
}

// Catches treating saved bookmarks as open/pinned tabs and replacing local bookmark metadata.
#[test]
fn imported_bookmarks_are_distinct_from_tabs_and_keep_local_bookmarks() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let original = core.success(json!({
        "op":"bookmark_toggle","title":"Local bookmark","url":"https://saved.test"
    }))?;
    let payload = json!({"op":"import_browser","history":[],"sites":[
        {"title":"Source title","url":"https://saved.test"},
        {"title":"New bookmark","url":"https://new-bookmark.test"},
        {"title":"Duplicate bookmark","url":"https://new-bookmark.test"}
    ]});
    let imported = core.success(payload.clone())?;
    check(
        imported["pages"] == json!([]) && imported["activeID"].is_null(),
        "Saved bookmarks must not become open or pinned tabs",
    )?;
    let bookmarks = imported["bookmarks"]
        .as_array()
        .ok_or("Missing bookmarks")?;
    check(bookmarks.len() == 2, "Bookmarks must merge uniquely by URL")?;
    check(
        bookmarks
            .iter()
            .any(|bookmark| *bookmark == original["bookmarks"][0]),
        "Import must preserve the local bookmark title and identity",
    )?;
    check(
        bookmarks
            .iter()
            .any(|bookmark| bookmark["title"] == "New bookmark"),
        "The first source occurrence must provide a new bookmark title",
    )?;
    check(
        core.success(payload)? == imported,
        "Reimport must keep bookmark identities stable",
    )?;
    drop(core);
    check(
        fixture.open()?.snapshot()? == imported,
        "Imported bookmarks must survive restart",
    )
}

// Catches flattening normal and pinned tabs into bookmarks, reordering tabs, or losing active selection.
#[test]
fn imports_real_normal_and_pinned_tabs_in_source_order() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let imported = core.success(
        json!({"op":"import_browser","history":[],"sites":[],"tabs":[
            {"title":"First regular","url":"https://first.test","pinned":false},
            {"title":"Pinned second","url":"https://second.test","pinned":true},
            {"title":"Third regular","url":"https://third.test","pinned":false}
        ]}),
    )?;
    let pages = imported["pages"].as_array().ok_or("Missing pages")?;
    check(pages.len() == 3, "Every open source tab must become a page")?;
    check(
        pages[0]["title"] == "First regular"
            && pages[0]["pinned"] == false
            && pages[1]["title"] == "Pinned second"
            && pages[1]["pinned"] == true
            && pages[2]["title"] == "Third regular"
            && pages[2]["pinned"] == false,
        "Open tabs must retain source order, title, and individual pin flags",
    )?;
    check(
        imported["activeID"] == pages[0]["id"],
        "An empty session must select its first imported tab",
    )?;
    check(
        imported["bookmarks"] == json!([]),
        "Open tabs must not create bookmarks",
    )?;
    drop(core);
    check(
        fixture.open()?.snapshot()? == imported,
        "Imported tabs must survive restart",
    )
}

// Catches rewriting the active local session or pinning every page with the same URL.
#[test]
fn matching_tabs_keep_local_identity_title_scroll_and_active_selection() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let original = core.success(json!({"op":"save_session","pages":[
        {"id":"active","title":"Local blank","url":"about:blank","pinned":false},
        {"id":"duplicate-first","title":"Local first","url":"https://same.test","pinned":false,"scrollPosition":{"x":1.0,"y":99.0}},
        {"id":"duplicate-second","title":"Local second","url":"https://same.test","pinned":false},
        {"id":"already-pinned","title":"Keep pin","url":"https://pinned.test","pinned":true}
    ],"activeID":"active","splitGroups":[{
        "id":"duplicate-first","activeID":"duplicate-second","layout":{"nodes":[
            {"kind":"page","pageID":"duplicate-first"},
            {"kind":"page","pageID":"duplicate-second"},
            {"kind":"branch","id":"local-divider","axis":"horizontal","fraction":0.4,"first":0,"second":1}
        ]}
    }]}))?;
    let imported = core.success(
        json!({"op":"import_browser","history":[],"sites":[],"tabs":[
            {"title":"Source first","url":"https://same.test","pinned":false},
            {"title":"Source second","url":"https://same.test","pinned":true},
            {"title":"Source unpinned","url":"https://pinned.test","pinned":false},
            {"title":"New tab","url":"https://new.test","pinned":false}
        ]}),
    )?;
    check(
        imported["activeID"] == "active",
        "Import must keep the existing active page",
    )?;
    check(
        imported["pages"][0] == original["pages"][0],
        "Import must preserve local blank pages",
    )?;
    check(
        imported["pages"][1] == original["pages"][1],
        "An unpinned occurrence must keep title, identity, and scroll",
    )?;
    check(
        imported["pages"][2]
            == json!({"id":"duplicate-second","title":"Local second","url":"https://same.test","pinned":true,"pinnedURL":"https://same.test"}),
        "Only the matching pinned occurrence must gain a pin",
    )?;
    check(
        imported["pages"][3] == original["pages"][3],
        "Import must not unpin an existing page",
    )?;
    check(
        imported["pages"][4]["title"] == "New tab",
        "New pages must append after existing pages",
    )?;
    check(
        imported["splitGroups"] == original["splitGroups"],
        "Import must preserve session group metadata",
    )
}

// Catches set-based URL dedupe losing legitimate duplicate tabs, or repeat imports multiplying them.
#[test]
fn repeated_import_preserves_duplicate_tab_occurrences_without_multiplying_them() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    core.success(json!({"op":"save_session","pages":[
        {"id":"local","title":"Local duplicate","url":"https://repeat.test","pinned":false}
    ],"activeID":"local"}))?;
    let payload = json!({"op":"import_browser","history":[],"sites":[],"tabs":[
        {"title":"First occurrence","url":"https://repeat.test","pinned":false},
        {"title":"Other URL","url":"https://other.test","pinned":false},
        {"title":"Second occurrence","url":"https://repeat.test","pinned":true},
        {"title":"Third occurrence","url":"https://repeat.test","pinned":false}
    ]});
    let imported = core.success(payload.clone())?;
    let pages = imported["pages"].as_array().ok_or("Missing pages")?;
    check(
        pages.len() == 4,
        "Import must retain three occurrences of the repeated URL",
    )?;
    check(
        pages[0]["id"] == "local"
            && pages[0]["title"] == "Local duplicate"
            && pages[1]["title"] == "Other URL"
            && pages[2]["title"] == "Second occurrence"
            && pages[2]["pinned"] == true
            && pages[3]["title"] == "Third occurrence"
            && pages[3]["pinned"] == false,
        "Missing duplicate occurrences must append in source order with their own metadata",
    )?;
    check(
        core.success(payload)? == imported,
        "Repeated imports must keep occurrence counts and IDs stable",
    )?;
    let fewer = core.success(
        json!({"op":"import_browser","history":[],"sites":[],"tabs":[
            {"title":"Only one now","url":"https://repeat.test","pinned":false}
        ]}),
    )?;
    check(
        fewer == imported,
        "A smaller source session must not delete existing duplicate occurrences",
    )
}

// Catches retaining the old saved-site limit for real browser sessions.
#[test]
fn accepts_and_reimports_a_large_open_tab_session() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let tabs: Vec<_> = (0..2048)
        .map(|i| json!({"title":format!("Tab {i}"),"url":format!("https://large.test/{i}"),"pinned":i == 2047}))
        .collect();
    let payload = json!({"op":"import_browser","history":[],"sites":[],"tabs":tabs});
    let imported = core.success(payload.clone())?;
    let pages = imported["pages"].as_array().ok_or("Missing pages")?;
    check(
        pages.len() == 2048,
        "A large browser session must import all open tabs",
    )?;
    check(
        pages[0]["title"] == "Tab 0"
            && pages[0]["pinned"] == false
            && pages[2047]["title"] == "Tab 2047"
            && pages[2047]["pinned"] == true,
        "Large sessions must keep source order and pin flags",
    )?;
    check(
        core.success(payload)? == imported,
        "Large session reimports must keep all page identities stable",
    )
}

// Catches committing earlier valid rows before validating a later invalid tab URL/title/count.
#[test]
fn invalid_tab_payloads_leave_every_import_collection_unchanged() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let original = core.success(json!({"op":"save_session","pages":[
        {"id":"local","title":"Keep local","url":"about:blank","pinned":false}
    ],"activeID":"local"}))?;
    for url in [
        "",
        "javascript:alert(1)",
        "file:///tmp/source",
        "https://",
        "https://bad.test/ path",
    ] {
        let envelope = core.call(json!({"op":"import_browser",
            "history":[{"title":"Visit","url":"https://visit.test","visitedAt":1700000000.0}],
            "sites":[{"title":"Bookmark","url":"https://bookmark.test"}],
            "tabs":[{"title":"Valid tab","url":"https://valid.test","pinned":true},
                {"title":"Invalid tab","url":url,"pinned":false}]
        }))?;
        check(
            envelope["ok"] == false,
            format!("Invalid tab URL must fail: {url:?}"),
        )?;
        check(
            core.snapshot()? == original,
            "Invalid URL must roll back tabs, bookmarks, and history",
        )?;
    }
    let tabs: Vec<_> = (0..2049)
        .map(|i| json!({"title":"Tab","url":format!("https://many.test/{i}"),"pinned":false}))
        .collect();
    check(
        core.call(json!({"op":"import_browser","history":[],"sites":[],"tabs":tabs}))?["ok"]
            == false,
        "Oversized tab imports must be rejected",
    )?;
    check(
        core.call(json!({"op":"import_browser","history":[],"sites":[],"tabs":[{"title":"x".repeat(513),"url":"https://valid.test","pinned":false}]}))?["ok"] == false,
        "Oversized imported tab titles must be rejected",
    )?;
    check(
        core.snapshot()? == original,
        "Invalid tab metadata must not change the profile",
    )
}

// Catches partial commits when a tab insertion fails after history, bookmarks, and pin changes.
#[test]
fn database_failure_rolls_back_imported_tabs_bookmarks_history_and_pin_changes() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let original = core.success(json!({"op":"save_session","pages":[
        {"id":"local","title":"Keep local","url":"https://local.test","pinned":false}
    ],"activeID":"local"}))?;
    let connection = Connection::open(&fixture.path).map_err(|error| error.to_string())?;
    connection.execute_batch("CREATE TRIGGER reject_migration BEFORE INSERT ON pages WHEN NEW.url='https://bad.test' BEGIN SELECT RAISE(ABORT, 'deliberate tab migration failure'); END;")
        .map_err(|error| error.to_string())?;
    let failed = core.call(json!({"op":"import_browser",
        "history":[{"title":"Visit","url":"https://visit.test","visitedAt":1700000000.0}],
        "sites":[{"title":"Bookmark","url":"https://bookmark.test"}],
        "tabs":[{"title":"Pin local","url":"https://local.test","pinned":true},
            {"title":"Good","url":"https://good.test","pinned":false},
            {"title":"Rejected","url":"https://bad.test","pinned":false}]
    }))?;
    check(
        failed["ok"] == false
            && failed["error"]
                .as_str()
                .is_some_and(|error| error.contains("deliberate tab migration failure")),
        format!("The fixture insertion trigger must reject the import: {failed}"),
    )?;
    check(
        core.snapshot()? == original,
        "Failed SQL must roll back the entire import",
    )?;
    drop(connection);
    drop(core);
    check(
        fixture.open()?.snapshot()? == original,
        "Rollback must remain intact after restart",
    )
}
