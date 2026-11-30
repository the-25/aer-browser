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
            "aer-ad-block-{}-{nonce}-{}",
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
        check(!handle.is_null(), "Core open returned no handle")?;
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
        check(!buffer.data.is_null(), "Core returned no response")?;
        let data = unsafe { std::slice::from_raw_parts(buffer.data, buffer.len) }.to_vec();
        unsafe {
            aer_core_buffer_free(buffer);
        }
        serde_json::from_slice(&data).map_err(|error| error.to_string())
    }
    fn call(&self, command: Value) -> TestResult<Value> {
        let response = self.envelope(command)?;
        check(
            response["ok"] == true,
            format!("Unexpected storage failure: {response}"),
        )?;
        Ok(response["data"].clone())
    }
    fn snapshot(&self) -> TestResult<Value> {
        self.call(json!({"op":"snapshot"}))
    }
    fn save(&self, preferences: Value) -> TestResult<Value> {
        self.call(json!({"op":"preferences_save", "preferences":preferences}))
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
fn preferences() -> Value {
    json!({"theme":"dark","searchEngine":"yandex","motionDuration":0.4,"palette":"graphite","language":"ru","blockAds":false,"adBlockExceptions":[],"homeBackground":"none","downloadDirectory":"","askDownloadLocation":true,"confirmBeforeQuitting":false})
}

#[test]
fn home_sites_are_independent_from_pinned_tabs_and_persist() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let added = core.call(json!({"op":"home_site_add", "url":"https://example.net/", "title":"Example"}))?;
    check(added["homeSites"][0]["title"] == "Example", "A named home site must be saved")?;
    check(added["pages"].as_array().map_or(false, |pages| pages.is_empty()), "Adding a home site must not pin a tab")?;
    let id = added["homeSites"][0]["id"].as_str().ok_or("Missing home site id")?.to_owned();
    let renamed = core.call(json!({"op":"home_site_add", "url":"https://example.net/", "title":"My site"}))?;
    check(renamed["homeSites"].as_array().map_or(false, |sites| sites.len() == 1) && renamed["homeSites"][0]["title"] == "My site", "Adding the same address must update its name without a duplicate")?;
    let invalid = core.envelope(json!({"op":"home_site_add", "url":"javascript:alert(1)", "title":"Bad"}))?;
    check(invalid["ok"] == false, "Unsupported addresses must be rejected")?;
    drop(core);
    let core = fixture.open()?;
    check(core.snapshot()?["homeSites"][0]["title"] == "My site", "Home sites must survive reopening")?;
    let removed = core.call(json!({"op":"home_site_remove", "id":id}))?;
    check(removed["homeSites"] == json!([]), "Removing a home site must remove only its card")
}

#[test]
fn legacy_pinned_tabs_are_copied_to_home_without_unpinning() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    core.call(json!({"op":"save_session", "pages":[{"id":"p", "title":"Kept", "url":"https://example.net/", "pinned":true}], "activeID":"p"}))?;
    drop(core);
    fixture.connection()?.execute_batch("DROP TABLE home_sites; ALTER TABLE preferences DROP COLUMN home_background; PRAGMA user_version=13;").map_err(|e| e.to_string())?;
    let snapshot = fixture.open()?.snapshot()?;
    check(snapshot["pages"][0]["pinned"] == true && snapshot["homeSites"][0]["title"] == "Kept", "Migration must preserve pinned tabs and copy their existing home cards")?;
    check(fixture.open()?.snapshot()? == snapshot, "Migration must not repeat after reopening")
}

#[test]
fn fresh_and_legacy_preferences_enable_blocking_with_no_exceptions() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let initial = core.snapshot()?;
    check(
        initial["preferences"]["blockAds"] == true,
        "Fresh profiles must enable ad blocking",
    )?;
    check(
        initial["preferences"]["adBlockExceptions"] == json!([]),
        "Fresh profiles must have no exceptions",
    )?;
    core.save(preferences())?;
    let legacy =
        core.save(json!({"theme":"light","searchEngine":"google","motionDuration":0.5}))?;
    check(
        legacy["preferences"]["blockAds"] == true
            && legacy["preferences"]["adBlockExceptions"] == json!([]),
        "Legacy preferences must default to enabled and empty exceptions",
    )?;
    check(
        legacy["preferences"]["theme"] == "light" && legacy["preferences"]["palette"] == "sage",
        "Legacy defaults must preserve existing fields",
    )?;
    drop(core);
    check(
        fixture.open()?.snapshot()? == legacy,
        "Legacy preference defaults must persist",
    )
}

#[test]
fn toggle_and_canonical_exact_origin_exceptions_survive_reopen() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    core.call(json!({"op":"save_session","pages":[{"id":"kept","title":"Kept","url":"https://kept.test","pinned":true}],"activeID":"kept"}))?;
    core.call(json!({"op":"site_permissions_set","origin":"https://kept.test","camera":"allow","microphone":"block"}))?;
    let before = core.snapshot()?;
    let mut prefs = preferences();
    prefs["adBlockExceptions"] = json!([
        "HTTPS://Example.NET:443",
        "https://example.net",
        "http://example.net:80",
        "https://example.net:8443",
        "https://example.net.",
        "https://[2001:0DB8:0:0:0:0:0:1]:443",
        "https://XN--E1AFMKFD.XN--P1AI"
    ]);
    let saved = core.save(prefs)?;
    check(
        saved["preferences"]["blockAds"] == false,
        "Disabled preference must save",
    )?;
    check(
        saved["preferences"]["adBlockExceptions"]
            == json!([
                "http://example.net",
                "https://[2001:db8::1]",
                "https://example.net",
                "https://example.net.",
                "https://example.net:8443",
                "https://xn--e1afmkfd.xn--p1ai"
            ]),
        "Exceptions must be canonical sorted unique exact origins",
    )?;
    for key in [
        "pages",
        "activeID",
        "splitLayout",
        "bookmarks",
        "history",
        "sitePermissions",
        "siteZoom",
        "setupCompleted",
    ] {
        check(
            saved[key] == before[key],
            format!("Saving preferences changed {key}"),
        )?;
    }
    drop(core);
    let core = fixture.open()?;
    check(
        core.snapshot()? == saved,
        "Disabled preference and exceptions must survive reopen",
    )?;
    let mut prefs = saved["preferences"].clone();
    prefs["blockAds"] = json!(true);
    prefs["adBlockExceptions"] = json!([]);
    let enabled = core.save(prefs)?;
    drop(core);
    check(
        fixture.open()?.snapshot()? == enabled,
        "Reenabled preference and cleared exceptions must persist",
    )
}

#[test]
fn ipv6_origins_match_darwin_spelling_in_preferences_and_permissions() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    // Literal expectations match Darwin inet_ntop, used by Swift SiteOrigin.
    // Alternate hex and dotted spellings must deduplicate to that same origin.
    for (input, expected) in [
        ("https://[::c000:201]", "https://[::192.0.2.1]"),
        ("https://[::192.0.2.1]", "https://[::192.0.2.1]"),
        ("https://[::1:0]", "https://[::0.1.0.0]"),
        ("https://[::c000:0]:8443", "https://[::192.0.0.0]:8443"),
        ("https://[::ffff:c000:201]", "https://[::ffff:192.0.2.1]"),
        ("https://[::ffff:0:1]", "https://[::ffff:0.0.0.1]"),
        ("https://[::ffff:0:0]", "https://[::ffff:0.0.0.0]"),
        ("https://[::]", "https://[::]"),
        ("https://[::1]", "https://[::1]"),
        ("https://[::2]", "https://[::2]"),
        ("https://[::ffff]", "https://[::ffff]"),
        (
            "https://[2001:db8::c000:201]",
            "https://[2001:db8::c000:201]",
        ),
    ] {
        let mut prefs = preferences();
        prefs["adBlockExceptions"] = json!([input, expected]);
        let saved = core.save(prefs)?;
        check(
            saved["preferences"]["adBlockExceptions"] == json!([expected]),
            format!("Preference origin {input} must canonicalize to Darwin spelling {expected}"),
        )?;
        let saved = core.call(
            json!({"op":"site_permissions_set","origin":input,"camera":"allow","microphone":"ask"}),
        )?;
        check(
            saved["sitePermissions"][expected] == json!({"camera":"allow","microphone":"ask"}),
            format!("Permission origin {input} must canonicalize to Darwin spelling {expected}"),
        )?;
    }
    let saved = core.snapshot()?;
    drop(core);
    check(
        fixture.open()?.snapshot()? == saved,
        "Darwin IPv6 origins must validate and survive database reopen",
    )
}

#[test]
fn invalid_ad_block_values_and_origins_do_not_change_preferences_or_setup() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let original = core.save(preferences())?;
    let invalid_origins = [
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
    ];
    let mut invalid = Vec::new();
    for origin in invalid_origins {
        let mut prefs = preferences();
        prefs["adBlockExceptions"] = json!(["https://valid.test", origin]);
        invalid.push(prefs);
    }
    for value in [json!(null), json!(0), json!(1), json!("true"), json!([])] {
        let mut prefs = preferences();
        prefs["blockAds"] = value;
        invalid.push(prefs);
    }
    for value in [
        json!(null),
        json!(true),
        json!("https://example.net"),
        json!([1]),
        json!([null]),
    ] {
        let mut prefs = preferences();
        prefs["adBlockExceptions"] = value;
        invalid.push(prefs);
    }
    let mut excessive = preferences();
    excessive["adBlockExceptions"] = json!((0..257)
        .map(|index| format!("https://site-{index}.test"))
        .collect::<Vec<_>>());
    invalid.push(excessive);
    for prefs in invalid {
        for op in ["preferences_save", "complete_setup"] {
            let response = core.envelope(json!({"op":op,"preferences":prefs}))?;
            check(
                response["ok"] == false,
                format!("Invalid {op} was accepted: {prefs}"),
            )?;
            check(
                core.snapshot()? == original,
                format!("Invalid {op} changed profile: {prefs}"),
            )?;
        }
    }
    drop(core);
    check(
        fixture.open()?.snapshot()? == original,
        "Invalid inputs must not change persisted preferences",
    )
}

#[test]
fn exactly_256_ad_block_exceptions_are_supported() -> TestResult {
    let fixture = Fixture::new()?;
    let core = fixture.open()?;
    let mut prefs = preferences();
    prefs["adBlockExceptions"] = json!((0..256)
        .map(|index| format!("https://site-{index:03}.test"))
        .collect::<Vec<_>>());
    let saved = core.call(json!({"op":"complete_setup","preferences":prefs}))?;
    check(
        saved["setupCompleted"] == true && saved["preferences"] == prefs,
        "Setup must save all 256 exceptions and the toggle",
    )?;
    drop(core);
    check(
        fixture.open()?.snapshot()? == saved,
        "All 256 exceptions must survive reopen",
    )
}

fn seed_version_nine(fixture: &Fixture) -> TestResult {
    fixture.connection()?.execute_batch("CREATE TABLE pages(id TEXT PRIMARY KEY NOT NULL,position INTEGER NOT NULL UNIQUE,title TEXT NOT NULL,url TEXT NOT NULL,pinned INTEGER NOT NULL DEFAULT 0 CHECK(pinned IN (0,1))); INSERT INTO pages VALUES('kept',0,'Kept','https://kept.test',1);
        CREATE TABLE session_state(singleton INTEGER PRIMARY KEY CHECK(singleton=1),active_id TEXT,split_layout TEXT); INSERT INTO session_state VALUES(1,'kept',NULL);
        CREATE TABLE app_state(singleton INTEGER PRIMARY KEY CHECK(singleton=1),setup_completed INTEGER NOT NULL CHECK(setup_completed IN (0,1))); INSERT INTO app_state VALUES(1,1);
        CREATE TABLE preferences(singleton INTEGER PRIMARY KEY CHECK(singleton=1),theme TEXT NOT NULL CHECK(theme IN ('system','light','dark')),search_engine TEXT NOT NULL CHECK(search_engine IN ('google','yandex')),motion_duration REAL NOT NULL CHECK(motion_duration>=0),palette TEXT NOT NULL DEFAULT 'sage' CHECK(palette IN ('milk','graphite','sage')),language TEXT NOT NULL DEFAULT 'en' CHECK(language IN ('en','ru'))); INSERT INTO preferences VALUES(1,'dark','yandex',0.67,'graphite','ru');
        CREATE TABLE bookmarks(sequence INTEGER PRIMARY KEY AUTOINCREMENT,id TEXT NOT NULL UNIQUE,title TEXT NOT NULL,url TEXT NOT NULL UNIQUE,created_at REAL NOT NULL); INSERT INTO bookmarks VALUES(1,'bookmark','Saved','https://saved.test',4);
        CREATE TABLE visits(sequence INTEGER PRIMARY KEY AUTOINCREMENT,id TEXT NOT NULL UNIQUE,title TEXT NOT NULL,url TEXT NOT NULL,visited_at REAL NOT NULL); INSERT INTO visits VALUES(1,'visit','Visited','https://visited.test',3);
        CREATE TABLE site_zoom(host TEXT PRIMARY KEY NOT NULL CHECK(length(host) BETWEEN 1 AND 253),factor REAL NOT NULL CHECK(factor BETWEEN 0.25 AND 5.0 AND factor<>1.0)); INSERT INTO site_zoom VALUES('kept.test',1.2);
        CREATE TABLE site_permissions(origin TEXT PRIMARY KEY NOT NULL CHECK(length(origin) BETWEEN 1 AND 512),camera TEXT NOT NULL CHECK(camera IN ('ask','allow','block')),microphone TEXT NOT NULL CHECK(microphone IN ('ask','allow','block')),CHECK(camera<>'ask' OR microphone<>'ask')); INSERT INTO site_permissions VALUES('https://kept.test','allow','block'); PRAGMA user_version=9;").map_err(|error| error.to_string())
}

#[test]
fn version_nine_migration_preserves_profile_and_adds_enabled_empty_preferences() -> TestResult {
    let fixture = Fixture::new()?;
    seed_version_nine(&fixture)?;
    let migrated = fixture.open()?.snapshot()?;
    check(
        migrated["preferences"]
            == json!({"theme":"dark","searchEngine":"yandex","motionDuration":0.67,"palette":"graphite","language":"ru","blockAds":true,"adBlockExceptions":[],"homeBackground":"none","downloadDirectory":"","askDownloadLocation":true,"confirmBeforeQuitting":false}),
        "Migration must preserve preferences and add enabled/empty defaults",
    )?;
    check(
        migrated["pages"]
            == json!([{"id":"kept","title":"Kept","url":"https://kept.test","pinned":true,"pinnedURL":"https://kept.test"}])
            && migrated["activeID"] == "kept",
        "Migration must preserve session",
    )?;
    check(
        migrated["bookmarks"][0]["id"] == "bookmark"
            && migrated["history"][0]["id"] == "visit"
            && migrated["siteZoom"] == json!({"kept.test":1.2})
            && migrated["sitePermissions"]
                == json!({"https://kept.test":{"camera":"allow","microphone":"block"}})
            && migrated["setupCompleted"] == true,
        "Migration must preserve profile data",
    )?;
    let version: i64 = fixture
        .connection()?
        .query_row("PRAGMA user_version", [], |row| row.get(0))
        .map_err(|error| error.to_string())?;
    check(
        version == 22,
        format!("Expected migrated schema version 22, received {version}"),
    )?;
    check(
        fixture.open()?.snapshot()? == migrated,
        "Migrated profile must survive reopen",
    )
}

#[test]
fn failed_version_nine_migration_rolls_back_columns_version_and_profile() -> TestResult {
    for corruption in [
        "ALTER TABLE preferences ADD COLUMN ad_block_exceptions TEXT NOT NULL DEFAULT '[]'",
        "PRAGMA ignore_check_constraints=ON; UPDATE preferences SET theme='invalid'",
    ] {
        let fixture = Fixture::new()?;
        seed_version_nine(&fixture)?;
        fixture
            .connection()?
            .execute_batch(corruption)
            .map_err(|error| error.to_string())?;
        let result = fixture.open()?.envelope(json!({"op":"snapshot"}))?;
        check(
            result["ok"] == false,
            "Invalid legacy schema or data must fail migration",
        )?;
        let connection = fixture.connection()?;
        let version: i64 = connection
            .query_row("PRAGMA user_version", [], |row| row.get(0))
            .map_err(|error| error.to_string())?;
        let added_column: i64 = connection
            .query_row(
                "SELECT count(*) FROM pragma_table_info('preferences') WHERE name='block_ads'",
                [],
                |row| row.get(0),
            )
            .map_err(|error| error.to_string())?;
        let title: String = connection
            .query_row("SELECT title FROM pages WHERE id='kept'", [], |row| {
                row.get(0)
            })
            .map_err(|error| error.to_string())?;
        check(
            version == 9 && added_column == 0 && title == "Kept",
            "Failed migration must roll back new columns/version and preserve session",
        )?;
    }
    Ok(())
}

#[test]
fn corrupt_persisted_ad_block_preferences_are_rejected_without_rewriting_data() -> TestResult {
    for (column, value) in [
        ("block_ads", "2"),
        ("ad_block_exceptions", "not-json"),
        ("ad_block_exceptions", "null"),
        ("ad_block_exceptions", "[1]"),
        ("ad_block_exceptions", "[\"https://EXAMPLE.test\"]"),
        (
            "ad_block_exceptions",
            "[\"https://example.test\",\"https://example.test\"]",
        ),
        (
            "ad_block_exceptions",
            "[\"https://z.test\",\"https://a.test\"]",
        ),
    ] {
        let fixture = Fixture::new()?;
        drop(fixture.open()?.snapshot()?);
        let connection = fixture.connection()?;
        if column == "block_ads" {
            check(
                connection
                    .execute("UPDATE preferences SET block_ads=2", [])
                    .is_err(),
                "SQLite must constrain ad blocker boolean",
            )?;
        }
        connection
            .execute_batch("PRAGMA ignore_check_constraints=ON")
            .map_err(|error| error.to_string())?;
        connection
            .execute(&format!("UPDATE preferences SET {column}=?1"), [value])
            .map_err(|error| error.to_string())?;
        drop(connection);
        check(
            fixture.open()?.envelope(json!({"op":"snapshot"}))?["ok"] == false,
            format!("Corrupt persisted {column} was accepted: {value}"),
        )?;
        let stored: String = fixture
            .connection()?
            .query_row(
                &format!("SELECT CAST({column} AS TEXT) FROM preferences"),
                [],
                |row| row.get(0),
            )
            .map_err(|error| error.to_string())?;
        check(
            stored == value,
            "Invalid stored values must remain available for recovery",
        )?;
    }
    Ok(())
}
