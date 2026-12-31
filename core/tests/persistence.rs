use aer_core::{aer_core_buffer_free, aer_core_call, aer_core_close, aer_core_open, AerBuffer};
use rusqlite::Connection;
use serde_json::{json, Value};
use std::{
    ffi::c_void,
    fs,
    path::PathBuf,
    ptr,
    sync::atomic::{AtomicU64, Ordering},
    time::{SystemTime, UNIX_EPOCH},
};

static NEXT_TEMP: AtomicU64 = AtomicU64::new(0);

#[test]
fn history_snapshot_bounds_metadata_from_legacy_rows() {
    let fixture = DatabaseFixture::new();
    drop(fixture.open());
    let connection = Connection::open(&fixture.path).unwrap();
    connection.execute(
        "INSERT INTO visits(id,url,title,visited_at) VALUES(?1,?2,?3,?4)",
        rusqlite::params!["legacy", "https://example.org/", "é".repeat(4096), 1.0],
    ).unwrap();
    let snapshot = fixture.open().snapshot();
    assert_eq!(snapshot["history"][0]["url"], "https://example.org/");
    assert!(snapshot["history"][0]["title"].as_str().unwrap().len() <= 2048);
}

#[test]
fn shortcut_overrides_survive_reopen_and_can_be_removed() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let mut preferences = core.snapshot()["preferences"].clone();
    preferences["appearance"] = json!({
        "tabLayout":"top", "navigationOnLeft":true, "showSiteIcons":true,
        "showReadingProgress":false, "tabPressEffect":false, "showBookmarksBar":false,
        "savePower":false, "alwaysShowTabs":false, "shortcutOverrides":{"search":"⌥⌘k"}
    });
    core.success(json!({"op":"preferences_save", "preferences":preferences}));
    drop(core);
    let reopened = fixture.open();
    assert_eq!(reopened.snapshot()["preferences"]["appearance"]["shortcutOverrides"]["search"], "⌥⌘k");
    preferences["appearance"]["shortcutOverrides"] = json!({});
    reopened.success(json!({"op":"preferences_save", "preferences":preferences}));
    assert!(reopened.snapshot()["preferences"]["appearance"].get("shortcutOverrides").is_none());
}

#[test]
fn pinned_origin_survives_a_changed_address_and_reopen() {
    let fixture = DatabaseFixture::new();
    let origin = "https://example.org/start";
    let current = "https://example.org/other";
    let core = fixture.open();
    let saved = core.success(json!({
        "op": "save_session", "activeID": "pin",
        "pages": [{"id": "pin", "title": "Other", "url": current, "pinned": true, "pinnedURL": origin}]
    }));
    assert_eq!(saved["pages"][0]["pinnedURL"], origin, "{saved}");
    drop(core);
    assert_eq!(fixture.open().snapshot()["pages"][0]["pinnedURL"], origin);
}

#[test]
fn schema_21_pins_use_their_last_saved_web_address() {
    let fixture = DatabaseFixture::new();
    fixture.open().success(json!({
        "op": "save_session", "activeID": "pin",
        "pages": [
            {"id":"pin", "title":"Pin", "url":"https://example.org/last", "pinned":true},
            {"id":"blank", "title":"Blank", "url":"", "pinned":true},
            {"id":"ordinary", "title":"Ordinary", "url":"https://example.org/"}
        ]
    }));
    let connection = Connection::open(&fixture.path).unwrap();
    connection.execute_batch("ALTER TABLE pages DROP COLUMN pinned_url; PRAGMA user_version=21;").unwrap();
    drop(connection);
    let snapshot = fixture.open().snapshot();
    assert_eq!(snapshot["pages"][0]["pinnedURL"], "https://example.org/last");
    assert!(snapshot["pages"][1].get("pinnedURL").is_none());
    assert!(snapshot["pages"][2].get("pinnedURL").is_none());
}

struct DatabaseFixture {
    directory: PathBuf,
    path: PathBuf,
}

impl DatabaseFixture {
    fn new() -> Self {
        let nonce = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let directory = std::env::temp_dir().join(format!(
            "aer-core-{}-{nonce}-{}",
            std::process::id(),
            NEXT_TEMP.fetch_add(1, Ordering::Relaxed)
        ));
        fs::create_dir_all(&directory).unwrap();
        let path = directory.join("browser.sqlite3");
        Self { directory, path }
    }

    fn open(&self) -> Core {
        Core::open(self.path.to_str().unwrap().as_bytes())
    }
}

impl Drop for DatabaseFixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.directory);
    }
}

struct Core(*mut c_void);

impl Core {
    fn open(path: &[u8]) -> Self {
        let handle = unsafe { aer_core_open(path.as_ptr(), path.len()) };
        assert!(
            !handle.is_null(),
            "open must yield a handle with accessible result"
        );
        Self(handle)
    }

    fn bytes(&self, input: &[u8]) -> Value {
        let buffer = unsafe { aer_core_call(self.0, input.as_ptr(), input.len()) };
        decode_buffer(buffer)
    }

    fn call(&self, command: Value) -> Value {
        self.bytes(&serde_json::to_vec(&command).unwrap())
    }

    fn success(&self, command: Value) -> Value {
        let envelope = self.call(command);
        assert_eq!(envelope["ok"], true, "unexpected error: {envelope}");
        assert!(envelope["error"].is_null(), "{envelope}");
        for key in [
            "pages",
            "activeID",
            "splitLayout",
            "splitGroups",
            "bookmarks",
            "history",
            "preferences",
            "setupCompleted",
            "siteZoom",
            "sitePermissions",
        ] {
            assert!(
                envelope["data"].get(key).is_some(),
                "full snapshot missing {key}: {envelope}"
            );
        }
        envelope["data"].clone()
    }

    fn snapshot(&self) -> Value {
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

fn decode_buffer(buffer: AerBuffer) -> Value {
    assert!(
        !buffer.data.is_null(),
        "call must return an owned JSON buffer"
    );
    let bytes = unsafe { std::slice::from_raw_parts(buffer.data, buffer.len) }.to_vec();
    unsafe {
        aer_core_buffer_free(buffer);
    }
    serde_json::from_slice(&bytes).expect("valid JSON envelope")
}

fn assert_error(envelope: &Value) {
    assert_eq!(envelope["ok"], false, "{envelope}");
    assert!(envelope["data"].is_null(), "{envelope}");
    assert!(
        !envelope["error"].as_str().unwrap_or("").is_empty(),
        "{envelope}"
    );
}

#[test]
fn appearance_options_survive_reopen_and_reject_unknown_layouts() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let original = core.snapshot();
    drop(core);
    let connection = Connection::open(&fixture.path).unwrap();
    connection.execute_batch("ALTER TABLE preferences DROP COLUMN appearance; PRAGMA user_version=19;").unwrap();
    drop(connection);
    let core = fixture.open();
    assert_eq!(core.snapshot(), original, "Migration must preserve the version 19 profile");
    let appearance = json!({"tabLayout":"right","navigationOnLeft":false,"showSiteIcons":false,
        "showReadingProgress":true,"tabPressEffect":true,"showBookmarksBar":true,
        "savePower":true,"alwaysShowTabs":true,"settingsGlass":false,
        "frostedGlass":true,"adaptiveGlass":true,"glassStrength":45,"wallpaperTransparency":67,"settingsBackground":6841293,"tabSidebarWidth":244,
        "brandWallpaper":"frost"});
    let mut preferences = core.snapshot()["preferences"].clone();
    preferences["appearance"] = appearance.clone();
    core.success(json!({"op":"preferences_save","preferences":preferences}));
    drop(core);
    let reopened = fixture.open();
    assert_eq!(reopened.snapshot()["preferences"]["appearance"], appearance);
    for invalid_width in [155, 321] {
        preferences["appearance"]["tabSidebarWidth"] = json!(invalid_width);
        assert_error(&reopened.call(json!({"op":"preferences_save","preferences":preferences})));
    }
    preferences["appearance"]["tabSidebarWidth"] = json!(244);
    preferences["appearance"]["glassStrength"] = json!(101);
    assert_error(&reopened.call(json!({"op":"preferences_save","preferences":preferences})));
    preferences["appearance"]["glassStrength"] = json!(45);
    preferences["appearance"]["wallpaperTransparency"] = json!(101);
    assert_error(&reopened.call(json!({"op":"preferences_save","preferences":preferences})));
    preferences["appearance"]["wallpaperTransparency"] = json!(67);
    preferences["appearance"]["settingsBackground"] = json!(0x1000000);
    assert_error(&reopened.call(json!({"op":"preferences_save","preferences":preferences})));
    preferences["appearance"]["settingsBackground"] = json!(6841293);
    preferences["appearance"]["settingsWallpaper"] = json!("custom");
    reopened.success(json!({"op":"preferences_save","preferences":preferences}));
    assert_eq!(reopened.snapshot()["preferences"]["appearance"], appearance);
    preferences["appearance"]["tabLayout"] = json!("diagonal");
    assert_error(&reopened.call(json!({"op":"preferences_save","preferences":preferences})));
    assert_eq!(reopened.snapshot()["preferences"]["appearance"], appearance);

    preferences["appearance"] = appearance;
    preferences["appearance"]["wallpaperTransparency"] = json!(0);
    reopened.success(json!({"op":"preferences_save","preferences":preferences}));
    assert_eq!(reopened.snapshot()["preferences"]["appearance"]["wallpaperTransparency"], 0);
    preferences["appearance"]["wallpaperTransparency"] = json!(100);
    reopened.success(json!({"op":"preferences_save","preferences":preferences}));
    drop(reopened);
    let restored = fixture.open();
    assert_eq!(restored.snapshot()["preferences"]["appearance"]["wallpaperTransparency"], 100);
    preferences["appearance"].as_object_mut().unwrap().remove("wallpaperTransparency");
    restored.success(json!({"op":"preferences_save","preferences":preferences}));
    assert!(restored.snapshot()["preferences"]["appearance"].get("wallpaperTransparency").is_none());
}

#[test]
fn icon_sidebar_side_survives_layout_changes_and_reopen() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let mut preferences = core.snapshot()["preferences"].clone();
    preferences["appearance"] = json!({"tabLayout":"icons","navigationOnLeft":true,"showSiteIcons":true,
        "showReadingProgress":false,"tabPressEffect":false,"showBookmarksBar":false,
        "savePower":false,"alwaysShowTabs":false});
    core.success(json!({"op":"preferences_save","preferences":preferences}));
    assert!(core.snapshot()["preferences"]["appearance"].get("iconsOnRight").is_none());

    preferences["appearance"]["iconsOnRight"] = json!(true);
    core.success(json!({"op":"preferences_save","preferences":preferences}));
    preferences = core.snapshot()["preferences"].clone();
    preferences["appearance"]["tabLayout"] = json!("left");
    core.success(json!({"op":"preferences_save","preferences":preferences}));
    drop(core);

    let reopened = fixture.open();
    preferences = reopened.snapshot()["preferences"].clone();
    assert_eq!(preferences["appearance"]["tabLayout"], "left");
    assert_eq!(preferences["appearance"]["iconsOnRight"], true);
    preferences["appearance"]["tabLayout"] = json!("icons");
    preferences["appearance"]["iconsOnRight"] = json!(false);
    reopened.success(json!({"op":"preferences_save","preferences":preferences}));
    assert!(reopened.snapshot()["preferences"]["appearance"].get("iconsOnRight").is_none());
}

#[test]
fn sidebar_toolbar_opt_in_survives_reopen_without_changing_legacy_profiles() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let mut preferences = core.snapshot()["preferences"].clone();
    preferences["appearance"] = json!({"tabLayout":"left","navigationOnLeft":true,"showSiteIcons":true,
        "showReadingProgress":false,"tabPressEffect":false,"showBookmarksBar":false,
        "savePower":false,"alwaysShowTabs":false});
    core.success(json!({"op":"preferences_save","preferences":preferences}));
    assert!(core.snapshot()["preferences"]["appearance"].get("moveToolbarButtonsWithTabs").is_none());
    assert!(core.snapshot()["preferences"]["appearance"].get("moveAddressBarWithTabs").is_none());
    for key in ["moveMusicIslandWithTabs", "fullHeightPage", "fillWindow", "leftSidebar", "rightSidebar"] {
        assert!(core.snapshot()["preferences"]["appearance"].get(key).is_none());
    }
    preferences["appearance"]["moveMusicIslandWithTabs"] = json!(true);
    preferences["appearance"]["fullHeightPage"] = json!(false);
    preferences["appearance"]["moveAddressBarWithTabs"] = json!(true);
    preferences["appearance"]["moveToolbarButtonsWithTabs"] = json!(true);
    core.success(json!({"op":"preferences_save","preferences":preferences}));
    drop(core);
    let reopened = fixture.open();
    assert_eq!(reopened.snapshot()["preferences"]["appearance"]["moveToolbarButtonsWithTabs"], true);
    assert_eq!(reopened.snapshot()["preferences"]["appearance"]["moveMusicIslandWithTabs"], true);
    assert_eq!(reopened.snapshot()["preferences"]["appearance"]["fullHeightPage"], false);
    assert_eq!(reopened.snapshot()["preferences"]["appearance"]["moveAddressBarWithTabs"], true);
    assert_eq!(reopened.snapshot()["preferences"]["appearance"]["tabLayout"], "left");
    preferences["appearance"]["tabLayout"] = json!("icons");
    reopened.success(json!({"op":"preferences_save","preferences":preferences}));
    assert_eq!(reopened.snapshot()["preferences"]["appearance"]["moveToolbarButtonsWithTabs"], true,
               "Inapplicable layouts remember the preference");
    preferences["appearance"]["moveToolbarButtonsWithTabs"] = json!(false);
    reopened.success(json!({"op":"preferences_save","preferences":preferences}));
    assert!(reopened.snapshot()["preferences"]["appearance"].get("moveToolbarButtonsWithTabs").is_none());
    assert_eq!(reopened.snapshot()["preferences"]["appearance"]["moveAddressBarWithTabs"], true);
    preferences["appearance"]["moveAddressBarWithTabs"] = json!(false);
    reopened.success(json!({"op":"preferences_save","preferences":preferences}));
    assert!(reopened.snapshot()["preferences"]["appearance"].get("moveAddressBarWithTabs").is_none());
}

#[test]
fn sidebar_presets_survive_reopen_and_validate_inactive_widths() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let mut preferences = core.snapshot()["preferences"].clone();
    let appearance = json!({
        "tabLayout":"top", "navigationOnLeft":true, "showSiteIcons":true,
        "showReadingProgress":false, "tabPressEffect":false, "showBookmarksBar":false,
        "savePower":false, "alwaysShowTabs":false, "fillWindow":true,
        "sidebarStyle":{"material":"liquid","intensity":74,"autoHide":true,"revealDelay":150,"hideDelay":350},
        "leftSidebar":{"tabSidebarWidth":156, "moveToolbarButtonsWithTabs":true,
            "sidebarStyle":{"material":"frosted","intensity":45,"autoHide":false,"revealDelay":0,"hideDelay":0},
            "moveAddressBarWithTabs":true, "moveMusicIslandWithTabs":true,
            "fullHeightPage":true, "fillWindow":true},
        "rightSidebar":{"moveToolbarButtonsWithTabs":false, "moveAddressBarWithTabs":false,
            "moveMusicIslandWithTabs":false, "fullHeightPage":false, "fillWindow":false}
    });
    preferences["appearance"] = appearance.clone();
    core.success(json!({"op":"preferences_save","preferences":preferences}));
    drop(core);
    let reopened = fixture.open();
    assert_eq!(reopened.snapshot()["preferences"]["appearance"], appearance);
    for (field, value) in [("intensity", json!(101)), ("revealDelay", json!(1001)),
                           ("hideDelay", json!(2001)), ("material", json!("unknown"))] {
        preferences["appearance"] = appearance.clone();
        preferences["appearance"]["leftSidebar"]["sidebarStyle"][field] = value;
        assert_error(&reopened.call(json!({"op":"preferences_save","preferences":preferences})));
        assert_eq!(reopened.snapshot()["preferences"]["appearance"], appearance);
    }
    for (side, width) in [("leftSidebar", 155), ("rightSidebar", 321)] {
        preferences["appearance"] = appearance.clone();
        preferences["appearance"][side]["tabSidebarWidth"] = json!(width);
        assert_error(&reopened.call(json!({"op":"preferences_save","preferences":preferences})));
        assert_eq!(reopened.snapshot()["preferences"]["appearance"], appearance);
    }
}

#[test]
fn profile_ignores_unknown_appearance_fields_and_drops_them_on_save() {
    let fixture = DatabaseFixture::new();
    drop(fixture.open());
    let appearance = json!({
        "tabLayout": "right", "tabSidebarWidth": 244, "navigationOnLeft": false,
        "showSiteIcons": false, "showReadingProgress": true, "tabPressEffect": true,
        "showBookmarksBar": true, "savePower": true, "alwaysShowTabs": true
    });
    let mut stored_appearance = appearance.clone();
    stored_appearance["spaceAppearance"] = json!({"x": 1});
    let connection = Connection::open(&fixture.path).unwrap();
    connection.execute("UPDATE preferences SET appearance=?1", [stored_appearance.to_string()]).unwrap();
    drop(connection);

    let core = fixture.open();
    let preferences = core.snapshot()["preferences"].clone();
    assert_eq!(preferences["appearance"], appearance);
    let saved = core.success(json!({"op":"preferences_save","preferences":preferences}));
    assert_eq!(saved["preferences"]["appearance"], appearance);
    drop(core);

    let connection = Connection::open(&fixture.path).unwrap();
    let saved_appearance: String = connection
        .query_row("SELECT appearance FROM preferences WHERE singleton=1", [], |row| row.get(0))
        .unwrap();
    assert_eq!(serde_json::from_str::<Value>(&saved_appearance).unwrap(), appearance);
}

#[test]
fn profile_rejects_invalid_values_for_known_appearance_fields() {
    let fixture = DatabaseFixture::new();
    drop(fixture.open());
    let appearance = json!({
        "tabLayout": "right", "tabSidebarWidth": 244, "navigationOnLeft": false,
        "showSiteIcons": false, "showReadingProgress": true, "tabPressEffect": true,
        "showBookmarksBar": true, "savePower": true, "alwaysShowTabs": true
    });
    for (field, invalid_value, expected_error) in [
        ("tabLayout", json!("diagonal"), "unknown variant `diagonal`"),
        ("tabSidebarWidth", json!(155), "Tab sidebar width must be between 156 and 320"),
    ] {
        let mut stored_appearance = appearance.clone();
        stored_appearance[field] = invalid_value;
        let connection = Connection::open(&fixture.path).unwrap();
        connection.execute("UPDATE preferences SET appearance=?1", [stored_appearance.to_string()]).unwrap();
        drop(connection);

        let response = fixture.open().call(json!({"op":"snapshot"}));
        assert_error(&response);
        assert!(response["error"].as_str().unwrap().contains(expected_error), "{response}");
    }
}

#[test]
fn legacy_page_card_is_ignored_without_losing_other_appearance_options() {
    let fixture = DatabaseFixture::new();
    drop(fixture.open());
    let legacy = json!({"tabLayout":"right","navigationOnLeft":true,"showSiteIcons":true,
        "showReadingProgress":false,"tabPressEffect":false,"showBookmarksBar":false,
        "savePower":false,"alwaysShowTabs":false,"darkenLightPages":true,"pageAsCard":true});
    let connection = Connection::open(&fixture.path).unwrap();
    connection.execute("UPDATE preferences SET appearance=?1", [legacy.to_string()]).unwrap();
    drop(connection);

    let core = fixture.open();
    let preferences = core.snapshot()["preferences"].clone();
    let mut expected = legacy;
    expected.as_object_mut().unwrap().remove("pageAsCard");
    assert_eq!(preferences["appearance"], expected);
    core.success(json!({"op":"preferences_save","preferences":preferences}));
    drop(core);
    assert_eq!(fixture.open().snapshot()["preferences"]["appearance"], expected);
}

#[test]
fn tab_behavior_survives_reopen_and_rejects_invalid_choices() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let mut preferences = core.snapshot()["preferences"].clone();
    let behavior = json!({"newTabPosition":"afterCurrent","closeSelection":"recent","newTabAfterLast":true});
    preferences["appearance"] = json!({"tabLayout":"top","navigationOnLeft":true,"showSiteIcons":true,
        "showReadingProgress":false,"tabPressEffect":false,"showBookmarksBar":false,
        "savePower":false,"alwaysShowTabs":false,"tabBehavior":behavior});
    core.success(json!({"op":"preferences_save","preferences":preferences}));
    drop(core);
    let reopened = fixture.open();
    assert_eq!(reopened.snapshot()["preferences"]["appearance"]["tabBehavior"], behavior);
    preferences["appearance"]["tabBehavior"]["newTabPosition"] = json!("invalid");
    assert_error(&reopened.call(json!({"op":"preferences_save","preferences":preferences})));
    assert_eq!(reopened.snapshot()["preferences"]["appearance"]["tabBehavior"], behavior);
}

#[test]
fn search_field_and_toolbar_options_survive_reopen() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let mut preferences = core.snapshot()["preferences"].clone();
    let appearance = json!({"tabLayout":"top","navigationOnLeft":true,"showSiteIcons":true,
        "showReadingProgress":false,"tabPressEffect":false,"showBookmarksBar":false,
        "savePower":false,"alwaysShowTabs":false,"showHomeLogo":false,
        "searchFieldGlass":true,"animateSearchField":false,"toolbarGlass":false,"interfaceAnimations":false});
    preferences["appearance"] = appearance.clone();
    core.success(json!({"op":"preferences_save","preferences":preferences}));
    drop(core);
    assert_eq!(fixture.open().snapshot()["preferences"]["appearance"], appearance);
}

#[test]
fn version_eighteen_defaults_to_quitting_without_confirmation_and_saves_opt_in() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let mut preferences = core.snapshot()["preferences"].clone();
    preferences["downloadDirectory"] = json!("/tmp/aer-downloads");
    preferences["askDownloadLocation"] = json!(false);
    core.success(json!({"op":"preferences_save", "preferences":preferences}));
    drop(core);
    let connection = Connection::open(&fixture.path).unwrap();
    let has_confirmation: bool = connection.query_row(
        "SELECT EXISTS(SELECT 1 FROM pragma_table_info('preferences') WHERE name='confirm_before_quitting')",
        [], |row| row.get(0),
    ).unwrap();
    if has_confirmation {
        connection.execute_batch("ALTER TABLE preferences DROP COLUMN confirm_before_quitting;").unwrap();
    }
    connection.execute_batch("PRAGMA user_version=18;").unwrap();
    drop(connection);
    let core = fixture.open();
    let mut preferences = core.snapshot()["preferences"].clone();
    assert_eq!(preferences["confirmBeforeQuitting"], false);
    assert_eq!(preferences["downloadDirectory"], "/tmp/aer-downloads");
    assert_eq!(preferences["askDownloadLocation"], false);
    preferences["confirmBeforeQuitting"] = json!(true);
    core.success(json!({"op":"preferences_save", "preferences":preferences}));
    drop(core);
    assert_eq!(fixture.open().snapshot()["preferences"]["confirmBeforeQuitting"], true);
}

#[test]
fn download_preferences_survive_reopening() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let mut preferences = core.snapshot()["preferences"].clone();
    preferences["downloadDirectory"] = json!("/tmp/aer-downloads");
    preferences["askDownloadLocation"] = json!(false);
    core.success(json!({"op":"preferences_save", "preferences":preferences}));
    drop(core);
    let restored = fixture.open().snapshot();
    assert_eq!(restored["preferences"]["downloadDirectory"], "/tmp/aer-downloads");
    assert_eq!(restored["preferences"]["askDownloadLocation"], false);
}

// A default/missing snapshot would leave Swift unable to bootstrap a new session.
#[test]
fn first_open_returns_empty_session_and_complete_defaults() {
    let fixture = DatabaseFixture::new();
    let snapshot = fixture.open().snapshot();
    assert_eq!(
        snapshot,
        json!({"pages":[],"activeID":null,"homeSites":[],"bookmarks":[],"history":[],"preferences":{"theme":"system","searchEngine":"google","motionDuration":0.24,"palette":"sage","language":"en","blockAds":true,"adBlockExceptions":[],"homeBackground":"none","downloadDirectory":"","askDownloadLocation":true,"confirmBeforeQuitting":false},"setupCompleted":false,"siteZoom":{},"sitePermissions":{},"splitLayout":null,"splitGroups":[],"downloads":[],"downloadHistoryDamaged":false})
    );
}

#[test]
fn tab_customization_persists_and_validates_sleep_exceptions() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let mut preferences = core.snapshot()["preferences"].clone();
    preferences["appearance"] = json!({
        "tabLayout":"top","navigationOnLeft":true,"showSiteIcons":true,
        "showReadingProgress":false,"tabPressEffect":false,"showBookmarksBar":true,
        "savePower":false,"alwaysShowTabs":false,
        "tabSleepInterval":"thirtyMinutes","tabSleepExceptions":["https://chat.example"],
        "downloadButtonVisibility":"whileDownloading","tabDensity":"compact","showTabNumbers":true,
        "showActiveTabDomain":true,"showPinnedUnreadCount":true,"downloadsPresentation":"tab",
        "showSiteInformationInAddress":true,"showSpaceButtons":true,
        "hiddenHomeItems":["tabs","spaces","menu","bookmarksBar","bookmarks"],"showHomeSettingsButton":false
    });
    core.success(json!({"op":"preferences_save","preferences":preferences}));
    for invalid in [json!(["https://chat.example/path"]), json!(["https://chat.example:444"]),
                    json!(["https://chat.example", "https://chat.example"])] {
        let mut rejected = preferences.clone();
        rejected["appearance"]["tabSleepExceptions"] = invalid;
        assert_error(&core.call(json!({"op":"preferences_save","preferences":rejected})));
    }
    let mut rejected = preferences.clone();
    rejected["appearance"]["hiddenHomeItems"] = json!(["tabs", "tabs"]);
    assert_error(&core.call(json!({"op":"preferences_save","preferences":rejected})));
    drop(core);
    assert_eq!(fixture.open().snapshot()["preferences"], preferences);
}

#[test]
fn version_twenty_zoom_migration_keeps_overrides_and_accepts_explicit_actual_size() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    core.success(json!({"op":"site_zoom_set","host":"old.test","factor":1.25}));
    drop(core);
    let connection = Connection::open(&fixture.path).unwrap();
    connection.execute_batch(
        "CREATE TABLE old_zoom(host TEXT PRIMARY KEY NOT NULL CHECK(length(host) BETWEEN 1 AND 253),
             factor REAL NOT NULL CHECK(factor BETWEEN 0.25 AND 5.0 AND factor<>1.0));
         INSERT INTO old_zoom SELECT host,factor FROM site_zoom;
         DROP TABLE site_zoom;
         ALTER TABLE old_zoom RENAME TO site_zoom;
         PRAGMA user_version=20;"
    ).unwrap();
    drop(connection);

    let core = fixture.open();
    let migrated = core.snapshot();
    assert_eq!(migrated["siteZoom"], json!({"old.test":1.25}));
    let mut preferences = migrated["preferences"].clone();
    preferences["appearance"] = json!({"tabLayout":"top","navigationOnLeft":true,"showSiteIcons":true,
        "showReadingProgress":false,"tabPressEffect":false,"showBookmarksBar":false,
        "savePower":false,"alwaysShowTabs":false,"defaultPageZoom":1.1});
    core.success(json!({"op":"preferences_save","preferences":preferences}));
    preferences["appearance"]["defaultPageZoom"] = json!(0.1);
    assert_error(&core.call(json!({"op":"preferences_save","preferences":preferences})));
    core.success(json!({"op":"site_zoom_set","host":"actual.test","factor":1,"keepActualSize":true}));
    drop(core);

    let reopened = fixture.open();
    assert_eq!(reopened.snapshot()["preferences"]["appearance"]["defaultPageZoom"], 1.1);
    assert_eq!(reopened.snapshot()["siteZoom"], json!({"old.test":1.25,"actual.test":1.0}));
    let reset = reopened.success(json!({"op":"site_zoom_set","host":"actual.test","factor":1}));
    assert_eq!(reset["siteZoom"], json!({"old.test":1.25}));
}

// A missing snapshot map or an in-memory-only setting would lose a site's zoom on restart.
#[test]
fn site_zoom_is_durable_and_reset_removes_only_the_selected_host() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    assert_eq!(core.snapshot()["siteZoom"], json!({}));
    let saved = core.success(json!({"op":"site_zoom_set","host":"Example.COM","factor":1.25}));
    assert_eq!(saved["siteZoom"], json!({"example.com":1.25}));
    core.success(json!({"op":"site_zoom_set","host":"other.test","factor":0.8}));
    assert_eq!(
        core.success(json!({"op":"site_zoom_set","host":"EXAMPLE.COM.","factor":1.25}))["siteZoom"],
        json!({"example.com":1.25,"other.test":0.8})
    );
    drop(core);
    let reopened = fixture.open();
    assert_eq!(
        reopened.snapshot()["siteZoom"],
        json!({"example.com":1.25,"other.test":0.8})
    );
    let updated = reopened.success(json!({"op":"site_zoom_set","host":"example.com","factor":1.5}));
    assert_eq!(
        updated["siteZoom"],
        json!({"example.com":1.5,"other.test":0.8})
    );
    let reset = reopened.success(json!({"op":"site_zoom_set","host":"example.com","factor":1.0}));
    assert_eq!(reset["siteZoom"], json!({"other.test":0.8}));
    drop(reopened);
    assert_eq!(
        fixture.open().snapshot()["siteZoom"],
        json!({"other.test":0.8})
    );
}

// Invalid host/factor payloads must not overwrite valid site settings.
#[test]
fn site_zoom_validates_hosts_and_factors_without_mutating_existing_settings() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    core.success(json!({"op":"site_zoom_set","host":"localhost","factor":0.25}));
    core.success(json!({"op":"site_zoom_set","host":"xn--e1afmkfd.xn--p1ai","factor":5.0}));
    core.success(json!({"op":"site_zoom_set","host":"[2001:DB8::1]","factor":1.1}));
    let original = core.success(json!({"op":"site_zoom_set","host":"2001:db8::1","factor":1.2}));
    assert_eq!(
        original["siteZoom"],
        json!({"localhost":0.25,"xn--e1afmkfd.xn--p1ai":5.0,"[2001:db8::1]":1.2})
    );
    for host in [
        "",
        " ",
        "example.com/path",
        "example.com?x",
        "example.com#x",
        "user@example.com",
        "https://example.com",
        "example.com:8080",
        "example.com\n",
        "пример.рф",
        "[invalid]",
        "[]",
        ".",
        "a..test",
        "-bad.test",
        "bad-.test",
        "example.com\\path",
    ] {
        assert_error(&core.call(json!({"op":"site_zoom_set","host":host,"factor":1.5})));
        assert_eq!(
            core.snapshot(),
            original,
            "invalid host mutated settings: {host:?}"
        );
    }
    for host in ["x".repeat(254), format!("{}.test", "x".repeat(64))] {
        assert_error(&core.call(json!({"op":"site_zoom_set","host":host,"factor":1.5})));
        assert_eq!(core.snapshot(), original);
    }
    for factor in [
        json!(0.0),
        json!(-1.0),
        json!(0.249),
        json!(5.01),
        json!(null),
        json!("1.25"),
    ] {
        assert_error(&core.call(json!({"op":"site_zoom_set","host":"localhost","factor":factor})));
        assert_eq!(core.snapshot(), original);
    }
    assert_error(&core.bytes(br#"{"op":"site_zoom_set","host":"localhost","factor":1e999}"#));
    assert_eq!(core.snapshot(), original);
}

// Zoom migration adds one independent setting without recreating a person's profile.
#[test]
fn version_six_zoom_migration_preserves_session_history_preferences_and_setup() {
    let fixture = DatabaseFixture::new();
    create_version_five_database(&fixture, true);
    let connection = Connection::open(&fixture.path).unwrap();
    connection.execute_batch("ALTER TABLE preferences ADD COLUMN language TEXT NOT NULL DEFAULT 'en' CHECK(language IN ('en','ru')); UPDATE preferences SET language='ru'; PRAGMA user_version=6;").unwrap();
    drop(connection);
    let migrated = fixture.open().snapshot();
    assert_eq!(migrated["siteZoom"], json!({}));
    assert_eq!(migrated["activeID"], "page-a");
    assert_eq!(
        migrated["pages"][0],
        json!({"id":"page-z","title":"Первый","url":"https://first.test","pinned":true,"pinnedURL":"https://first.test"})
    );
    assert_eq!(migrated["bookmarks"][0]["id"], "bookmark-legacy");
    assert_eq!(migrated["history"][0]["id"], "visit-legacy");
    assert_eq!(
        migrated["preferences"],
        json!({"theme":"dark","searchEngine":"yandex","motionDuration":0.67,"palette":"graphite","language":"ru","blockAds":true,"adBlockExceptions":[],"homeBackground":"none","downloadDirectory":"","askDownloadLocation":true,"confirmBeforeQuitting":false})
    );
    assert_eq!(migrated["setupCompleted"], true);
    assert_eq!(fixture.open().snapshot(), migrated);
    let core = fixture.open();
    assert_eq!(
        core.success(json!({"op":"site_zoom_set","host":"first.test","factor":1.25}))["siteZoom"],
        json!({"first.test":1.25})
    );
}

#[test]
fn language_defaults_to_english_and_russian_survives_reopen() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    assert_eq!(core.snapshot()["preferences"]["language"], "en");
    let saved = core.success(json!({"op":"preferences_save","preferences":{"theme":"dark","searchEngine":"yandex","motionDuration":0.4,"palette":"graphite","language":"ru","blockAds":true,"adBlockExceptions":[],"homeBackground":"none","downloadDirectory":"","askDownloadLocation":true,"confirmBeforeQuitting":false}}));
    assert_eq!(saved["preferences"]["language"], "ru");
    drop(core);
    assert_eq!(fixture.open().snapshot(), saved);
}

#[test]
fn invalid_language_preferences_roll_back_including_setup_completion() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let original = core.snapshot();
    for language in [json!("de"), json!("RU"), json!(""), json!(null), json!(7)] {
        for op in ["preferences_save", "complete_setup"] {
            assert_error(&core.call(json!({"op":op,"preferences":{"theme":"dark","searchEngine":"yandex","motionDuration":0.4,"palette":"graphite","language":language}})));
            assert_eq!(core.snapshot(), original);
        }
    }
}

#[test]
fn setup_completion_saves_preferences_and_flag_durably() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    assert_eq!(core.snapshot()["setupCompleted"], false);
    let preferences = json!({"theme":"light","searchEngine":"google","motionDuration":0.3,"palette":"milk","language":"en","blockAds":true,"adBlockExceptions":[],"homeBackground":"none","downloadDirectory":"","askDownloadLocation":true,"confirmBeforeQuitting":false});
    let completed = core.success(json!({"op":"complete_setup","preferences":preferences}));
    assert_eq!(completed["setupCompleted"], true);
    assert_eq!(completed["preferences"], preferences);
    assert_eq!(completed["pages"], json!([]));
    drop(core);
    assert_eq!(fixture.open().snapshot(), completed);
}

#[test]
fn setup_failure_does_not_save_preferences_or_mark_setup_complete() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let original = core.snapshot();
    assert_error(&core.call(json!({"op":"complete_setup","preferences":{"theme":"light","searchEngine":"invalid","motionDuration":0.3,"palette":"milk","language":"en","blockAds":true,"adBlockExceptions":[],"homeBackground":"none","downloadDirectory":"","askDownloadLocation":true,"confirmBeforeQuitting":false}})));
    assert_eq!(core.snapshot(), original);
    let connection = Connection::open(&fixture.path).unwrap();
    connection.execute_batch("CREATE TRIGGER reject_setup BEFORE UPDATE ON app_state BEGIN SELECT RAISE(ABORT, 'deliberate setup failure'); END;").unwrap();
    let failed = core.call(json!({"op":"complete_setup","preferences":{"theme":"light","searchEngine":"google","motionDuration":0.3,"palette":"milk","language":"en","blockAds":true,"adBlockExceptions":[],"homeBackground":"none","downloadDirectory":"","askDownloadLocation":true,"confirmBeforeQuitting":false}}));
    assert_error(&failed);
    assert!(failed["error"]
        .as_str()
        .unwrap()
        .contains("deliberate setup failure"));
    assert_eq!(core.snapshot(), original);
    drop(connection);
    drop(core);
    assert_eq!(fixture.open().snapshot(), original);
}

fn create_version_three_database(fixture: &DatabaseFixture) {
    create_version_two_database(fixture);
    let connection = Connection::open(&fixture.path).unwrap();
    connection.execute_batch("ALTER TABLE preferences ADD COLUMN palette TEXT NOT NULL DEFAULT 'sage' CHECK(palette IN ('milk','graphite','sage')); UPDATE preferences SET palette='graphite'; PRAGMA user_version=3;").unwrap();
}

fn create_version_four_database(fixture: &DatabaseFixture, engine: &str, setup_completed: bool) {
    create_version_three_database(fixture);
    let connection = Connection::open(&fixture.path).unwrap();
    connection
        .execute_batch(
            "CREATE TABLE app_state (
        singleton INTEGER PRIMARY KEY CHECK(singleton=1),
        setup_completed INTEGER NOT NULL CHECK(setup_completed IN (0,1))
    ); PRAGMA user_version=4;",
        )
        .unwrap();
    connection
        .execute("INSERT INTO app_state VALUES(1,?1)", [setup_completed])
        .unwrap();
    connection
        .execute("UPDATE preferences SET search_engine=?1", [engine])
        .unwrap();
}

fn create_version_five_database(fixture: &DatabaseFixture, setup_completed: bool) {
    create_version_four_database(fixture, "google", setup_completed);
    let connection = Connection::open(&fixture.path).unwrap();
    connection
        .execute_batch(
            "CREATE TABLE preferences_next (
            singleton INTEGER PRIMARY KEY CHECK(singleton=1),
            theme TEXT NOT NULL CHECK(theme IN ('system','light','dark')),
            search_engine TEXT NOT NULL CHECK(search_engine IN ('google','yandex')),
            motion_duration REAL NOT NULL CHECK(motion_duration>=0),
            palette TEXT NOT NULL DEFAULT 'sage' CHECK(palette IN ('milk','graphite','sage'))
        );
        INSERT INTO preferences_next SELECT * FROM preferences;
        DROP TABLE preferences;
        ALTER TABLE preferences_next RENAME TO preferences;
        UPDATE preferences SET search_engine='yandex';
        PRAGMA user_version=5;",
        )
        .unwrap();
}

#[test]
fn version_five_language_migration_preserves_profile_preferences_and_setup() {
    for setup_completed in [false, true] {
        let fixture = DatabaseFixture::new();
        create_version_five_database(&fixture, setup_completed);
        let migrated = fixture.open().snapshot();
        assert_eq!(
            migrated["preferences"],
            json!({"theme":"dark","searchEngine":"yandex","motionDuration":0.67,"palette":"graphite","language":"en","blockAds":true,"adBlockExceptions":[],"homeBackground":"none","downloadDirectory":"","askDownloadLocation":true,"confirmBeforeQuitting":false})
        );
        assert_eq!(migrated["setupCompleted"], setup_completed);
        assert_eq!(migrated["activeID"], "page-a");
        assert_eq!(migrated["pages"][0]["title"], "Первый");
        assert_eq!(migrated["pages"][0]["pinned"], true);
        assert_eq!(migrated["bookmarks"][0]["id"], "bookmark-legacy");
        assert_eq!(migrated["history"][0]["id"], "visit-legacy");
        let connection = Connection::open(&fixture.path).unwrap();
        assert_eq!(
            connection
                .query_row("PRAGMA user_version", [], |row| row.get::<_, i64>(0))
                .unwrap(),
            22
        );
        assert!(connection
            .execute("UPDATE preferences SET language='de'", [])
            .is_err());
        assert_eq!(fixture.open().snapshot(), migrated);
    }
}

#[test]
fn failed_version_five_language_migration_rolls_back_schema_and_profile() {
    let fixture = DatabaseFixture::new();
    create_version_five_database(&fixture, false);
    let connection = Connection::open(&fixture.path).unwrap();
    connection
        .execute_batch(
            "PRAGMA ignore_check_constraints=ON; UPDATE preferences SET palette='invalid';",
        )
        .unwrap();
    let failed = fixture.open().call(json!({"op":"snapshot"}));
    assert_error(&failed);
    assert_eq!(
        connection
            .query_row("PRAGMA user_version", [], |row| row.get::<_, i64>(0))
            .unwrap(),
        5
    );
    let columns = connection
        .prepare("PRAGMA table_info(preferences)")
        .unwrap()
        .query_map([], |row| row.get::<_, String>(1))
        .unwrap()
        .collect::<Result<Vec<_>, _>>()
        .unwrap();
    assert!(!columns.contains(&"language".to_string()));
    assert_eq!(
        connection
            .query_row("SELECT palette FROM preferences", [], |row| row
                .get::<_, String>(0))
            .unwrap(),
        "invalid"
    );
    assert_eq!(
        connection
            .query_row("SELECT setup_completed FROM app_state", [], |row| row
                .get::<_, i64>(0))
            .unwrap(),
        0
    );
    assert_eq!(
        connection
            .query_row("SELECT count(*) FROM pages", [], |row| row.get::<_, i64>(0))
            .unwrap(),
        2
    );
}

#[test]
fn invalid_persisted_language_is_rejected_without_rewriting_data() {
    let fixture = DatabaseFixture::new();
    assert_eq!(fixture.open().snapshot()["preferences"]["language"], "en");
    let connection = Connection::open(&fixture.path).unwrap();
    connection
        .execute_batch("PRAGMA ignore_check_constraints=ON; UPDATE preferences SET language='de';")
        .unwrap();
    assert_error(&fixture.open().call(json!({"op":"snapshot"})));
    assert_eq!(
        connection
            .query_row("SELECT language FROM preferences", [], |row| row
                .get::<_, String>(0))
            .unwrap(),
        "de"
    );
    assert_eq!(
        connection
            .query_row("PRAGMA user_version", [], |row| row.get::<_, i64>(0))
            .unwrap(),
        22
    );
}

// Replacing engine choices must not reset profile data, pins, or completed setup.
#[test]
fn version_four_search_engine_migration_preserves_profile_and_normalizes_retired_engines() {
    for (engine, setup_completed) in [("duckduckgo", false), ("bing", true), ("google", true)] {
        let fixture = DatabaseFixture::new();
        create_version_four_database(&fixture, engine, setup_completed);
        let core = fixture.open();
        let migrated = core.snapshot();
        assert_eq!(
            migrated,
            json!({
                "pages":[
                    {"id":"page-z","title":"Первый","url":"https://first.test","pinned":true,"pinnedURL":"https://first.test"},
                    {"id":"page-a","title":"Second","url":"https://second.test","pinned":false}
                ],
                "activeID":"page-a",
                "homeSites":[{"id":"home-page-z","title":"Первый","url":"https://first.test"}],
                "bookmarks":[{"id":"bookmark-legacy","title":"Keep bookmark","url":"https://bookmark.test"}],
                "history":[{"id":"visit-legacy","title":"Keep history","url":"https://history.test","visitedAt":1700000000.0}],
                "preferences":{"theme":"dark","searchEngine":"google","motionDuration":0.67,"palette":"graphite","language":"en","blockAds":true,"adBlockExceptions":[],"homeBackground":"none","downloadDirectory":"","askDownloadLocation":true,"confirmBeforeQuitting":false},
                "setupCompleted":setup_completed,
                "siteZoom":{},"sitePermissions":{},"splitLayout":null,"splitGroups":[],"downloads":[],"downloadHistoryDamaged":false
            })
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
        for invalid in ["bing", "duckduckgo", "unknown"] {
            assert!(connection
                .execute("UPDATE preferences SET search_engine=?1", [invalid])
                .is_err());
        }
        drop(connection);
        drop(core);
        assert_eq!(fixture.open().snapshot(), migrated);
        let core = fixture.open();
        let preferences = json!({"theme":"dark","searchEngine":"yandex","motionDuration":0.67,"palette":"graphite","language":"en","blockAds":true,"adBlockExceptions":[],"homeBackground":"none","downloadDirectory":"","askDownloadLocation":true,"confirmBeforeQuitting":false});
        let saved = core.success(json!({"op":"preferences_save","preferences":preferences}));
        assert_eq!(saved["preferences"], preferences);
        assert_eq!(saved["pages"], migrated["pages"]);
        drop(core);
        assert_eq!(fixture.open().snapshot(), saved);
    }
}

// Invalid old profile fields must roll back the engine table rebuild and normalization.
#[test]
fn version_four_search_engine_migration_rolls_back_corrupt_preferences() {
    for (column, value) in [
        ("theme", "invalid"),
        ("palette", "invalid"),
        ("search_engine", "unknown"),
    ] {
        let fixture = DatabaseFixture::new();
        create_version_four_database(&fixture, "bing", false);
        let connection = Connection::open(&fixture.path).unwrap();
        connection
            .execute_batch("PRAGMA ignore_check_constraints=ON;")
            .unwrap();
        connection
            .execute(&format!("UPDATE preferences SET {column}=?1"), [value])
            .unwrap();
        let schema: String = connection
            .query_row(
                "SELECT sql FROM sqlite_master WHERE name='preferences'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        drop(connection);
        assert_error(&fixture.open().call(json!({"op":"snapshot"})));
        let connection = Connection::open(&fixture.path).unwrap();
        assert_eq!(
            connection
                .query_row("PRAGMA user_version", [], |row| row.get::<_, i64>(0))
                .unwrap(),
            4
        );
        assert_eq!(
            connection
                .query_row(
                    "SELECT sql FROM sqlite_master WHERE name='preferences'",
                    [],
                    |row| row.get::<_, String>(0)
                )
                .unwrap(),
            schema
        );
        assert_eq!(
            connection
                .query_row(&format!("SELECT {column} FROM preferences"), [], |row| {
                    row.get::<_, String>(0)
                })
                .unwrap(),
            value
        );
        assert_eq!(
            connection
                .query_row("SELECT search_engine FROM preferences", [], |row| row
                    .get::<_, String>(0))
                .unwrap(),
            if column == "search_engine" {
                "unknown"
            } else {
                "bing"
            }
        );
        assert_eq!(
            connection
                .query_row("SELECT count(*) FROM pages", [], |row| row.get::<_, i64>(0))
                .unwrap(),
            2
        );
        assert_eq!(
            connection
                .query_row("SELECT id FROM visits", [], |row| row.get::<_, String>(0))
                .unwrap(),
            "visit-legacy"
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
                .query_row("SELECT setup_completed FROM app_state", [], |row| row
                    .get::<_, i64>(0))
                .unwrap(),
            0
        );
        assert_eq!(
            connection
                .query_row(
                    "SELECT count(*) FROM sqlite_master WHERE name='preferences_next'",
                    [],
                    |row| row.get::<_, i64>(0)
                )
                .unwrap(),
            0
        );
    }
}

#[test]
fn version_three_migration_keeps_existing_profile_and_skips_setup() {
    let fixture = DatabaseFixture::new();
    create_version_three_database(&fixture);
    let core = fixture.open();
    let migrated = core.snapshot();
    assert_eq!(migrated["setupCompleted"], true);
    assert_eq!(
        migrated["pages"],
        json!([
            {"id":"page-z","title":"Первый","url":"https://first.test","pinned":true,"pinnedURL":"https://first.test"},
            {"id":"page-a","title":"Second","url":"https://second.test","pinned":false}
        ])
    );
    assert_eq!(migrated["activeID"], "page-a");
    assert_eq!(
        migrated["preferences"],
        json!({"theme":"dark","searchEngine":"google","motionDuration":0.67,"palette":"graphite","language":"en","blockAds":true,"adBlockExceptions":[],"homeBackground":"none","downloadDirectory":"","askDownloadLocation":true,"confirmBeforeQuitting":false})
    );
    assert_eq!(migrated["bookmarks"][0]["id"], "bookmark-legacy");
    assert_eq!(migrated["history"][0]["id"], "visit-legacy");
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
    assert!(connection
        .execute("UPDATE app_state SET setup_completed=2", [])
        .is_err());
    drop(connection);
    drop(core);
    assert_eq!(fixture.open().snapshot(), migrated);
}

#[test]
fn failed_version_three_migration_rolls_back_setup_state_and_schema() {
    let fixture = DatabaseFixture::new();
    create_version_three_database(&fixture);
    let connection = Connection::open(&fixture.path).unwrap();
    connection
        .execute_batch(
            "PRAGMA ignore_check_constraints=ON; UPDATE preferences SET palette='invalid';",
        )
        .unwrap();
    drop(connection);
    assert_error(&fixture.open().call(json!({"op":"snapshot"})));
    let connection = Connection::open(&fixture.path).unwrap();
    assert_eq!(
        connection
            .query_row("PRAGMA user_version", [], |row| row.get::<_, i64>(0))
            .unwrap(),
        3
    );
    assert_eq!(
        connection
            .query_row(
                "SELECT count(*) FROM sqlite_master WHERE name='app_state'",
                [],
                |row| row.get::<_, i64>(0)
            )
            .unwrap(),
        0
    );
    assert_eq!(
        connection
            .query_row("SELECT palette FROM preferences", [], |row| row
                .get::<_, String>(0))
            .unwrap(),
        "invalid"
    );
    assert_eq!(
        connection
            .query_row("SELECT count(*) FROM pages", [], |row| row.get::<_, i64>(0))
            .unwrap(),
        2
    );
}

#[test]
fn browser_import_merges_history_and_bookmarks_without_replacing_local_data() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    core.success(json!({"op":"save_session","pages":[
        {"id":"active","title":"Active","url":"https://active.test","pinned":false},
        {"id":"keep","title":"Local title","url":"https://saved.test","pinned":false}
    ],"activeID":"active"}));
    core.success(
        json!({"op":"bookmark_toggle","url":"https://bookmark.test","title":"Keep bookmark"}),
    );
    let original =
        core.success(json!({"op":"visit","url":"https://active.test","title":"Local visit"}));
    let payload = json!({"op":"import_browser","history":[
        {"title":"Historical 🌿","url":"https://old.test/path","visitedAt":1700000000.25},
        {"title":"Newer history","url":"https://recent.test","visitedAt":1700000001.5},
        {"title":"Duplicate title","url":"https://old.test/path","visitedAt":1700000000.25}
    ],"sites":[
        {"title":"Imported title","url":"https://saved.test"},
        {"title":"New saved site","url":"https://new.test"},
        {"title":"Duplicate saved site","url":"https://new.test"}
    ]});
    let imported = core.success(payload.clone());
    assert_eq!(imported["activeID"], original["activeID"]);
    assert_eq!(imported["preferences"], original["preferences"]);
    assert_eq!(imported["setupCompleted"], original["setupCompleted"]);
    assert_eq!(imported["pages"], original["pages"]);
    assert_eq!(imported["bookmarks"].as_array().unwrap().len(), 3);
    assert_eq!(imported["bookmarks"][2], original["bookmarks"][0]);
    assert_eq!(imported["bookmarks"][1]["title"], "Imported title");
    assert_eq!(imported["bookmarks"][1]["url"], "https://saved.test");
    assert_eq!(imported["bookmarks"][0]["title"], "New saved site");
    assert_eq!(imported["bookmarks"][0]["url"], "https://new.test");
    assert!(!imported["bookmarks"][0]["id"].as_str().unwrap().is_empty());
    assert_eq!(imported["history"].as_array().unwrap().len(), 3);
    assert_eq!(imported["history"][0], original["history"][0]);
    assert_eq!(imported["history"][1]["visitedAt"], 1700000001.5);
    assert_eq!(imported["history"][2]["visitedAt"], 1700000000.25);
    assert_eq!(imported["history"][2]["title"], "Historical 🌿");
    assert_eq!(
        core.success(payload),
        imported,
        "re-import must retain stable IDs and timestamps"
    );
    drop(core);
    assert_eq!(fixture.open().snapshot(), imported);
}

#[test]
fn browser_import_bookmarks_leave_an_empty_session_without_active_page() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let imported = core.success(json!({"op":"import_browser","history":[],"sites":[{"title":"First","url":"https://first.test"},{"title":"Second","url":"https://second.test"}]}));
    assert!(imported["activeID"].is_null());
    assert_eq!(imported["pages"], json!([]));
    assert_eq!(imported["bookmarks"].as_array().unwrap().len(), 2);
    assert_eq!(imported["bookmarks"][0]["title"], "Second");
    assert_eq!(imported["bookmarks"][1]["title"], "First");
}

#[test]
fn browser_import_validation_rejects_whole_payload_without_mutation() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let original = core.success(json!({"op":"save_session","pages":[{"id":"keep","title":"Keep","url":"https://keep.test","pinned":false}],"activeID":"keep"}));
    for url in [
        "",
        "file:///tmp/a",
        "javascript:alert(1)",
        "https://",
        "https:///missing",
        "http://user:pass@example.test",
        "https://@example.test",
        "https://example.test/\npath",
        "https://example.test/ path",
        "http://:443/path",
        "http://example.test:wrong",
        "http://example.test:65536",
        "http://[invalid]/",
        "https://example.test\\@evil.test/",
    ] {
        assert_error(&core.call(json!({"op":"import_browser","history":[{"title":"Valid first","url":"https://valid.test","visitedAt":1700000000.0}],"sites":[{"title":"Invalid","url":url}]})));
        assert_error(&core.call(json!({"op":"import_browser","history":[{"title":"Invalid","url":url,"visitedAt":1700000000.0}],"sites":[{"title":"Valid site","url":"https://valid.test"}]})));
        assert_eq!(core.snapshot(), original, "invalid URL: {url:?}");
    }
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs_f64();
    for timestamp in [-0.1, now + 86401.0, 1e100] {
        assert_error(&core.call(json!({"op":"import_browser","history":[{"title":"Invalid time","url":"https://valid.test","visitedAt":timestamp}],"sites":[]})));
        assert_eq!(core.snapshot(), original);
    }
    for title in ["x".repeat(513), "🌿".repeat(513)] {
        for command in [
            json!({"op":"import_browser","history":[{"title":title,"url":"https://valid.test","visitedAt":1700000000.0}],"sites":[]}),
            json!({"op":"import_browser","history":[],"sites":[{"title":title,"url":"https://valid.test"}]}),
        ] {
            assert_error(&core.call(command));
            assert_eq!(core.snapshot(), original);
        }
    }
    let visits: Vec<_> = (0..501).map(|i| json!({"title":"Visit","url":format!("https://example.test/{i}"),"visitedAt":1700000000.0})).collect();
    assert_error(&core.call(json!({"op":"import_browser","history":visits,"sites":[]})));
    let sites: Vec<_> = (0..257)
        .map(|i| json!({"title":"Site","url":format!("https://example.test/{i}")}))
        .collect();
    assert_error(&core.call(json!({"op":"import_browser","history":[],"sites":sites})));
    assert_eq!(core.snapshot(), original);
}

#[test]
fn browser_import_accepts_unicode_titles_and_valid_http_authorities() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let sites: Vec<_> = [
        "https://пример.рф/путь",
        "HTTP://localhost:8080/",
        "https://[::1]:443/",
        "https://127.0.0.1/",
    ]
    .iter()
    .map(|url| json!({"title":"🌿".repeat(512),"url":url}))
    .collect();
    let imported = core.success(json!({"op":"import_browser","history":[],"sites":sites}));
    assert_eq!(imported["bookmarks"].as_array().unwrap().len(), 4);
    assert_eq!(imported["pages"], json!([]));
}

#[test]
fn browser_import_sql_failure_rolls_back_visits_and_earlier_bookmarks() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let original = core.success(json!({"op":"save_session","pages":[{"id":"keep","title":"Keep","url":"https://keep.test","pinned":false}],"activeID":"keep"}));
    let connection = Connection::open(&fixture.path).unwrap();
    connection.execute_batch("CREATE TRIGGER reject_import BEFORE INSERT ON bookmarks WHEN NEW.url='https://bad.test' BEGIN SELECT RAISE(ABORT, 'deliberate import failure'); END;").unwrap();
    let failed = core.call(json!({"op":"import_browser","history":[{"title":"Imported visit","url":"https://visit.test","visitedAt":1700000000.0}],"sites":[{"title":"Bookmark existing URL","url":"https://keep.test"},{"title":"Inserted before failure","url":"https://good.test"},{"title":"Rejected","url":"https://bad.test"}]}));
    assert_error(&failed);
    assert!(failed["error"]
        .as_str()
        .unwrap()
        .contains("deliberate import failure"));
    assert_eq!(core.snapshot(), original);
    drop(connection);
    drop(core);
    assert_eq!(fixture.open().snapshot(), original);
}

#[test]
fn browser_import_and_visit_keep_latest_500_by_timestamp_not_insert_order() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let recent: Vec<_> = (0..500).map(|i| json!({"title":format!("Recent {i}"),"url":format!("https://recent.test/{i}"),"visitedAt":1700001000.0+i as f64})).collect();
    let original = core.success(json!({"op":"import_browser","history":recent,"sites":[]}));
    let older: Vec<_> = (0..500).map(|i| json!({"title":format!("Older {i}"),"url":format!("https://older.test/{i}"),"visitedAt":1700000000.0+i as f64})).collect();
    assert_eq!(
        core.success(json!({"op":"import_browser","history":older,"sites":[]})),
        original
    );
    assert_eq!(original["history"][0]["title"], "Recent 499");
    assert_eq!(original["history"][499]["title"], "Recent 0");
    let visited = core.success(json!({"op":"visit","url":"https://today.test","title":"Today"}));
    assert_eq!(visited["history"].as_array().unwrap().len(), 500);
    assert_eq!(visited["history"][0]["title"], "Today");
    assert_eq!(visited["history"][499]["title"], "Recent 1");
    let connection = Connection::open(&fixture.path).unwrap();
    assert_eq!(
        connection
            .query_row("SELECT count(*) FROM visits", [], |row| row
                .get::<_, i64>(0))
            .unwrap(),
        500
    );
    drop(connection);
    drop(core);
    assert_eq!(fixture.open().snapshot(), visited);
}

#[test]
fn browser_import_preserves_a_local_visit_when_url_and_timestamp_match() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let original =
        core.success(json!({"op":"visit","url":"https://local.test","title":"Local title"}));
    let timestamp = original["history"][0]["visitedAt"].clone();
    let imported = core.success(json!({"op":"import_browser","history":[
        {"title":"Imported title","url":"https://local.test","visitedAt":timestamp},
        {"title":"Distinct visit","url":"https://local.test","visitedAt":0.0},
        {"title":"Same time later insertion","url":"https://different.test","visitedAt":0.0}
    ],"sites":[]}));
    assert_eq!(imported["history"].as_array().unwrap().len(), 3);
    assert_eq!(imported["history"][0], original["history"][0]);
    assert_eq!(imported["history"][1]["title"], "Same time later insertion");
    assert_eq!(imported["history"][2]["title"], "Distinct visit");
}

#[test]
fn browser_import_accepts_256_sites_and_keeps_them_stable_on_reimport() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let sites: Vec<_> = (0..256)
        .map(|i| json!({"title":format!("Site {i}"),"url":format!("https://example.test/{i}")}))
        .collect();
    let payload = json!({"op":"import_browser","history":[],"sites":sites});
    let original = core.success(payload.clone());
    assert_eq!(original["bookmarks"].as_array().unwrap().len(), 256);
    assert_eq!(original["bookmarks"][0]["title"], "Site 255");
    assert_eq!(original["bookmarks"][255]["title"], "Site 0");
    assert_eq!(original["pages"], json!([]));
    assert_eq!(core.success(payload), original);
}

#[test]
fn invalid_persisted_setup_state_is_rejected_without_rewriting_profile() {
    let fixture = DatabaseFixture::new();
    assert_eq!(fixture.open().snapshot()["setupCompleted"], false);
    let connection = Connection::open(&fixture.path).unwrap();
    connection
        .execute_batch(
            "PRAGMA ignore_check_constraints=ON; UPDATE app_state SET setup_completed=2;",
        )
        .unwrap();
    drop(connection);
    let failed = fixture.open().call(json!({"op":"snapshot"}));
    assert_error(&failed);
    assert!(failed["error"]
        .as_str()
        .unwrap()
        .contains("invalid setup state"));
    let connection = Connection::open(&fixture.path).unwrap();
    assert_eq!(
        connection
            .query_row("SELECT setup_completed FROM app_state", [], |row| row
                .get::<_, i64>(0))
            .unwrap(),
        2
    );
    assert_eq!(
        connection
            .query_row("PRAGMA user_version", [], |row| row.get::<_, i64>(0))
            .unwrap(),
        22
    );
}

// Reordering pages or losing activeID on close would restore the wrong session.
#[test]
fn session_order_active_page_and_unicode_survive_reopen() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let pages = json!([
        {"id":"page-z","title":"Привет 🌿","url":"https://пример.рф/путь?q=кошка","pinned":true,"pinnedURL":"https://пример.рф/путь?q=кошка"},
        {"id":"page-a","title":"Новая страница","url":"","pinned":false},
        {"id":"page-c","title":"Quote ' and SQL ;","url":"https://example.org/","pinned":true,"pinnedURL":"https://example.org/"}
    ]);
    core.success(json!({"op":"save_session","pages":pages,"activeID":"page-a"}));
    drop(core);
    let snapshot = fixture.open().snapshot();
    assert_eq!(snapshot["pages"], pages);
    assert_eq!(snapshot["activeID"], "page-a");
}

// Commands written before tab pins existed must still restore as unpinned tabs.
#[test]
fn legacy_session_json_defaults_pages_to_unpinned() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let saved = core.success(json!({"op":"save_session","pages":[{"id":"legacy","title":"Legacy","url":"https://legacy.test"}],"activeID":"legacy"}));
    assert_eq!(
        saved["pages"],
        json!([{"id":"legacy","title":"Legacy","url":"https://legacy.test","pinned":false}])
    );
    drop(core);
    assert_eq!(fixture.open().snapshot(), saved);
}

// A malformed pin value must not clear a previously saved pinned tab.
#[test]
fn non_boolean_pin_values_are_rejected_without_changing_session() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let original = core.success(json!({"op":"save_session","pages":[{"id":"saved","title":"Saved","url":"https://saved.test","pinned":true}],"activeID":"saved"}));
    for invalid in [json!(null), json!(0), json!(1), json!("true")] {
        assert_error(&core.call(json!({"op":"save_session","pages":[{"id":"replacement","title":"Replacement","url":"","pinned":invalid}],"activeID":"replacement"})));
        assert_eq!(core.snapshot(), original);
    }
    drop(core);
    assert_eq!(fixture.open().snapshot(), original);
}

fn create_version_one_database(fixture: &DatabaseFixture) {
    let connection = Connection::open(&fixture.path).unwrap();
    connection.execute_batch(
        "CREATE TABLE pages (
            id TEXT PRIMARY KEY NOT NULL,
            position INTEGER NOT NULL UNIQUE,
            title TEXT NOT NULL,
            url TEXT NOT NULL
        );
        INSERT INTO pages VALUES('page-z',0,'Первый','https://first.test');
        INSERT INTO pages VALUES('page-a',1,'Second','https://second.test');
        CREATE TABLE session_state (
            singleton INTEGER PRIMARY KEY CHECK(singleton=1),
            active_id TEXT
        );
        INSERT INTO session_state VALUES(1,'page-a');
        CREATE TABLE preferences (
            singleton INTEGER PRIMARY KEY CHECK(singleton=1),
            theme TEXT NOT NULL CHECK(theme IN ('system','light','dark')),
            search_engine TEXT NOT NULL CHECK(search_engine IN ('duckduckgo','google','bing')),
            motion_duration REAL NOT NULL CHECK(motion_duration>=0)
        );
        INSERT INTO preferences VALUES(1,'dark','bing',0.67);
        CREATE TABLE bookmarks (
            sequence INTEGER PRIMARY KEY AUTOINCREMENT,
            id TEXT NOT NULL UNIQUE,
            title TEXT NOT NULL,
            url TEXT NOT NULL UNIQUE,
            created_at REAL NOT NULL
        );
        INSERT INTO bookmarks(id,title,url,created_at) VALUES('bookmark-legacy','Keep bookmark','https://bookmark.test',1700000000);
        CREATE TABLE visits (
            sequence INTEGER PRIMARY KEY AUTOINCREMENT,
            id TEXT NOT NULL UNIQUE,
            title TEXT NOT NULL,
            url TEXT NOT NULL,
            visited_at REAL NOT NULL
        );
        INSERT INTO visits(id,title,url,visited_at) VALUES('visit-legacy','Keep history','https://history.test',1700000000);
        CREATE TABLE local_profile(value TEXT);
        INSERT INTO local_profile VALUES('preserve-profile');
        PRAGMA user_version=1;",
    ).unwrap();
}

// A real version-one database must migrate without rewriting the user's data.
#[test]
fn version_one_migration_preserves_session_profile_bookmarks_history_and_preferences() {
    let fixture = DatabaseFixture::new();
    create_version_one_database(&fixture);
    let core = fixture.open();
    let snapshot = core.snapshot();
    assert_eq!(
        snapshot,
        json!({
            "pages":[
                {"id":"page-z","title":"Первый","url":"https://first.test","pinned":false},
                {"id":"page-a","title":"Second","url":"https://second.test","pinned":false}
            ],
            "activeID":"page-a",
                "homeSites":[],
            "bookmarks":[{"id":"bookmark-legacy","title":"Keep bookmark","url":"https://bookmark.test"}],
            "history":[{"id":"visit-legacy","title":"Keep history","url":"https://history.test","visitedAt":1700000000.0}],
            "preferences":{"theme":"dark","searchEngine":"google","motionDuration":0.67,"palette":"sage","language":"en","blockAds":true,"adBlockExceptions":[],"homeBackground":"none","downloadDirectory":"","askDownloadLocation":true,"confirmBeforeQuitting":false},
            "setupCompleted":true,
            "siteZoom":{},"sitePermissions":{},"splitLayout":null,"splitGroups":[],"downloads":[],"downloadHistoryDamaged":false
        })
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
    drop(connection);
    drop(core);
    assert_eq!(fixture.open().snapshot(), snapshot);
}

// A malformed legacy database must not retain half of the migration.
#[test]
fn failed_version_one_migration_rolls_back_schema_version_and_existing_data() {
    let fixture = DatabaseFixture::new();
    create_version_one_database(&fixture);
    let connection = Connection::open(&fixture.path).unwrap();
    connection.execute_batch("DROP TABLE preferences;").unwrap();
    drop(connection);
    assert_error(&fixture.open().call(json!({"op":"snapshot"})));
    let connection = Connection::open(&fixture.path).unwrap();
    assert_eq!(
        connection
            .query_row("PRAGMA user_version", [], |row| row.get::<_, i64>(0))
            .unwrap(),
        1
    );
    let columns = connection
        .prepare("PRAGMA table_info(pages)")
        .unwrap()
        .query_map([], |row| row.get::<_, String>(1))
        .unwrap()
        .collect::<Result<Vec<_>, _>>()
        .unwrap();
    assert_eq!(columns, ["id", "position", "title", "url"]);
    assert_eq!(
        connection
            .query_row("SELECT count(*) FROM pages", [], |row| row.get::<_, i64>(0))
            .unwrap(),
        2
    );
    assert_eq!(
        connection
            .query_row("SELECT id FROM bookmarks", [], |row| row
                .get::<_, String>(0))
            .unwrap(),
        "bookmark-legacy"
    );
    assert_eq!(
        connection
            .query_row("SELECT value FROM local_profile", [], |row| row
                .get::<_, String>(0))
            .unwrap(),
        "preserve-profile"
    );
}

fn create_version_two_database(fixture: &DatabaseFixture) {
    create_version_one_database(fixture);
    let connection = Connection::open(&fixture.path).unwrap();
    connection
        .execute_batch(
            "ALTER TABLE pages ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0 CHECK(pinned IN (0,1));
        UPDATE pages SET pinned=1 WHERE id='page-z';
        PRAGMA user_version=2;",
        )
        .unwrap();
}

// Palette migration must preserve the pinned session and all pre-existing user data.
#[test]
fn version_two_migration_adds_sage_and_preserves_existing_data() {
    let fixture = DatabaseFixture::new();
    create_version_two_database(&fixture);
    let core = fixture.open();
    let snapshot = core.snapshot();
    assert_eq!(
        snapshot,
        json!({
            "pages":[
                {"id":"page-z","title":"Первый","url":"https://first.test","pinned":true,"pinnedURL":"https://first.test"},
                {"id":"page-a","title":"Second","url":"https://second.test","pinned":false}
            ],
            "activeID":"page-a",
                "homeSites":[{"id":"home-page-z","title":"Первый","url":"https://first.test"}],
            "bookmarks":[{"id":"bookmark-legacy","title":"Keep bookmark","url":"https://bookmark.test"}],
            "history":[{"id":"visit-legacy","title":"Keep history","url":"https://history.test","visitedAt":1700000000.0}],
            "preferences":{"theme":"dark","searchEngine":"google","motionDuration":0.67,"palette":"sage","language":"en","blockAds":true,"adBlockExceptions":[],"homeBackground":"none","downloadDirectory":"","askDownloadLocation":true,"confirmBeforeQuitting":false},
            "setupCompleted":true,
            "siteZoom":{},"sitePermissions":{},"splitLayout":null,"splitGroups":[],"downloads":[],"downloadHistoryDamaged":false
        })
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
    assert!(connection
        .execute("UPDATE preferences SET palette='invalid'", [])
        .is_err());
    drop(connection);
    drop(core);
    assert_eq!(fixture.open().snapshot(), snapshot);
}

// Invalid legacy values must roll back every migration step, including tab pins.
#[test]
fn palette_migration_rolls_back_invalid_legacy_preferences_for_both_versions() {
    for version in [1, 2] {
        let fixture = DatabaseFixture::new();
        if version == 1 {
            create_version_one_database(&fixture);
        } else {
            create_version_two_database(&fixture);
        }
        let connection = Connection::open(&fixture.path).unwrap();
        connection
            .execute_batch(
                "PRAGMA ignore_check_constraints=ON; UPDATE preferences SET theme='invalid';",
            )
            .unwrap();
        drop(connection);
        assert_error(&fixture.open().call(json!({"op":"snapshot"})));
        let connection = Connection::open(&fixture.path).unwrap();
        assert_eq!(
            connection
                .query_row("PRAGMA user_version", [], |row| row.get::<_, i64>(0))
                .unwrap(),
            version
        );
        let preference_columns = connection
            .prepare("PRAGMA table_info(preferences)")
            .unwrap()
            .query_map([], |row| row.get::<_, String>(1))
            .unwrap()
            .collect::<Result<Vec<_>, _>>()
            .unwrap();
        assert_eq!(
            preference_columns,
            ["singleton", "theme", "search_engine", "motion_duration"]
        );
        let page_columns = connection
            .prepare("PRAGMA table_info(pages)")
            .unwrap()
            .query_map([], |row| row.get::<_, String>(1))
            .unwrap()
            .collect::<Result<Vec<_>, _>>()
            .unwrap();
        assert_eq!(page_columns.contains(&"pinned".to_string()), version == 2);
        assert_eq!(
            connection
                .query_row("SELECT theme FROM preferences", [], |row| row
                    .get::<_, String>(0))
                .unwrap(),
            "invalid"
        );
        assert_eq!(
            connection
                .query_row("SELECT count(*) FROM pages", [], |row| row.get::<_, i64>(0))
                .unwrap(),
            2
        );
        assert_eq!(
            connection
                .query_row("SELECT value FROM local_profile", [], |row| row
                    .get::<_, String>(0))
                .unwrap(),
            "preserve-profile"
        );
    }
}

// Duplicate IDs or an active page outside the list must not erase the old session.
#[test]
fn invalid_session_is_rejected_without_changing_saved_session() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let original = core.success(json!({"op":"save_session","pages":[{"id":"old","title":"Saved","url":"https://saved.test","pinned":true}],"activeID":"old"}));
    for command in [
        json!({"op":"save_session","pages":[{"id":"x","title":"A","url":""},{"id":"x","title":"B","url":""}],"activeID":"x"}),
        json!({"op":"save_session","pages":[{"id":"x","title":"A","url":""}],"activeID":"missing"}),
        json!({"op":"save_session","pages":[{"id":"x","title":"A","url":""}],"activeID":null}),
        json!({"op":"save_session","pages":[],"activeID":"old"}),
        json!({"op":"save_session","pages":[{"id":"","title":"A","url":""}],"activeID":""}),
    ] {
        assert_error(&core.call(command));
        assert_eq!(core.snapshot(), original);
    }
    drop(core);
    assert_eq!(fixture.open().snapshot(), original);
}

// A SQLite failure halfway through insertion must roll back both pages and activeID.
#[test]
fn session_sql_error_rolls_back_the_whole_transaction() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let original = core.success(
        json!({"op":"save_session","pages":[{"id":"old","title":"Old","url":"","pinned":true}],"activeID":"old"}),
    );
    let connection = Connection::open(&fixture.path).unwrap();
    connection.execute_batch("CREATE TRIGGER reject_bad_page BEFORE INSERT ON pages WHEN NEW.id = 'bad' BEGIN SELECT RAISE(ABORT, 'deliberate test failure'); END;").unwrap();
    assert_error(&core.call(json!({"op":"save_session","pages":[{"id":"good","title":"First","url":"","pinned":false},{"id":"bad","title":"Rejected","url":"","pinned":true}],"activeID":"good"})));
    assert_eq!(core.snapshot(), original);
    drop(connection);
    drop(core);
    assert_eq!(fixture.open().snapshot(), original);
}

// Removing the last page must persist the empty/null session.
#[test]
fn empty_session_replaces_previous_session_atomically() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    core.success(
        json!({"op":"save_session","pages":[{"id":"old","title":"Old","url":""}],"activeID":"old"}),
    );
    core.success(json!({"op":"save_session","pages":[],"activeID":null}));
    drop(core);
    let snapshot = fixture.open().snapshot();
    assert_eq!(snapshot["pages"], json!([]));
    assert!(snapshot["activeID"].is_null());
}

// Bound parameters must retain Unicode and quotes, and visits must be durable/newest first.
#[test]
fn visits_survive_reopen_with_real_timestamps_and_distinct_ids() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let before = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs_f64();
    core.success(json!({"op":"visit","url":"https://пример.рф/кошка","title":"Кошка ' 🌿"}));
    core.success(json!({"op":"visit","url":"https://second.test","title":"Second"}));
    drop(core);
    let history = fixture.open().snapshot()["history"].clone();
    assert_eq!(history.as_array().unwrap().len(), 2);
    assert_eq!(history[0]["url"], "https://second.test");
    assert_eq!(history[1]["title"], "Кошка ' 🌿");
    assert_eq!(history[1]["url"], "https://пример.рф/кошка");
    assert_ne!(history[0]["id"], history[1]["id"]);
    for visit in history.as_array().unwrap() {
        assert!(!visit["id"].as_str().unwrap().is_empty());
        assert!(visit["visitedAt"].as_f64().unwrap() >= before);
        assert!(
            visit["visitedAt"].as_f64().unwrap()
                <= SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .unwrap()
                    .as_secs_f64()
        );
    }
}

// Without trimming, browsing accumulates unbounded durable history.
#[test]
fn history_is_limited_to_the_latest_500_visits() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    for index in 0..505 {
        core.success(json!({"op":"visit","url":format!("https://example.test/{index}"),"title":format!("Visit {index}")}));
    }
    drop(core);
    let history = fixture.open().snapshot()["history"].clone();
    assert_eq!(history.as_array().unwrap().len(), 500);
    assert_eq!(history[0]["title"], "Visit 504");
    assert_eq!(history[499]["title"], "Visit 5");
}

// Toggle must remove the existing URL rather than insert a duplicate row.
#[test]
fn bookmarks_are_unique_by_url_and_toggle_is_durable() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let first =
        core.success(json!({"op":"bookmark_toggle","url":"https://пример.рф/🌿","title":"Лист '"}));
    assert_eq!(first["bookmarks"].as_array().unwrap().len(), 1);
    let bookmark_id = first["bookmarks"][0]["id"].clone();
    assert!(!bookmark_id.as_str().unwrap().is_empty());
    drop(core);
    let core = fixture.open();
    assert_eq!(core.snapshot()["bookmarks"][0]["id"], bookmark_id);
    assert_eq!(core.snapshot()["bookmarks"][0]["title"], "Лист '");
    let removed = core
        .success(json!({"op":"bookmark_toggle","url":"https://пример.рф/🌿","title":"Changed"}));
    assert_eq!(removed["bookmarks"], json!([]));
    drop(core);
    assert_eq!(fixture.open().snapshot()["bookmarks"], json!([]));
}

// Explicit removal must stay removed when a UI repeats the same deletion.
#[test]
fn bookmark_remove_is_idempotent_and_preserves_other_bookmarks() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let first =
        core.success(json!({"op":"bookmark_toggle","url":"https://first.test","title":"First"}));
    let id = first["bookmarks"][0]["id"].clone();
    core.success(json!({"op":"bookmark_toggle","url":"https://other.test","title":"Other"}));
    for _ in 0..2 {
        let snapshot = core.success(json!({"op":"bookmark_remove","id":id}));
        assert_eq!(snapshot["bookmarks"].as_array().unwrap().len(), 1);
        assert_eq!(snapshot["bookmarks"][0]["title"], "Other");
    }
    core.success(json!({"op":"bookmark_remove","id":"nonexistent"}));
    drop(core);
    let snapshot = fixture.open().snapshot();
    assert_eq!(snapshot["bookmarks"].as_array().unwrap().len(), 1);
    assert_eq!(snapshot["bookmarks"][0]["title"], "Other");
}

// Invalid settings must not overwrite last known good preferences.
#[test]
fn preferences_persist_and_reject_invalid_values() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let preferences = json!({"theme":"dark","searchEngine":"google","motionDuration":0.25,"palette":"graphite","language":"en","blockAds":true,"adBlockExceptions":[],"homeBackground":"none","downloadDirectory":"","askDownloadLocation":true,"confirmBeforeQuitting":false});
    core.success(json!({"op":"preferences_save","preferences":preferences}));
    for invalid in [
        json!({"theme":"unknown","searchEngine":"google","motionDuration":0.25,"palette":"graphite","language":"en","blockAds":true,"adBlockExceptions":[],"homeBackground":"none","downloadDirectory":"","askDownloadLocation":true,"confirmBeforeQuitting":false}),
        json!({"theme":"dark","searchEngine":"unknown","motionDuration":0.25,"palette":"graphite","language":"en","blockAds":true,"adBlockExceptions":[],"homeBackground":"none","downloadDirectory":"","askDownloadLocation":true,"confirmBeforeQuitting":false}),
        json!({"theme":"dark","searchEngine":"bing","motionDuration":0.25,"palette":"graphite","language":"en","blockAds":true,"adBlockExceptions":[],"homeBackground":"none","downloadDirectory":"","askDownloadLocation":true,"confirmBeforeQuitting":false}),
        json!({"theme":"dark","searchEngine":"duckduckgo","motionDuration":0.25,"palette":"graphite","language":"en","blockAds":true,"adBlockExceptions":[],"homeBackground":"none","downloadDirectory":"","askDownloadLocation":true,"confirmBeforeQuitting":false}),
        json!({"theme":"dark","searchEngine":"google","motionDuration":-0.1,"palette":"graphite","language":"en","blockAds":true,"adBlockExceptions":[],"homeBackground":"none","downloadDirectory":"","askDownloadLocation":true,"confirmBeforeQuitting":false}),
        json!({"theme":"light","searchEngine":"yandex","motionDuration":0.8,"palette":"invalid","language":"en","blockAds":true,"adBlockExceptions":[],"homeBackground":"none","downloadDirectory":"","askDownloadLocation":true,"confirmBeforeQuitting":false}),
    ] {
        assert_error(&core.call(json!({"op":"preferences_save","preferences":invalid})));
        assert_eq!(core.snapshot()["preferences"], preferences);
    }
    drop(core);
    assert_eq!(fixture.open().snapshot()["preferences"], preferences);
}

#[test]
fn both_search_engines_save_and_survive_reopen() {
    let fixture = DatabaseFixture::new();
    for engine in ["google", "yandex"] {
        let core = fixture.open();
        let preferences = json!({"theme":"system","searchEngine":engine,"motionDuration":0.24,"palette":"sage","language":"en","blockAds":true,"adBlockExceptions":[],"homeBackground":"none","downloadDirectory":"","askDownloadLocation":true,"confirmBeforeQuitting":false});
        assert_eq!(
            core.success(json!({"op":"preferences_save","preferences":preferences}))["preferences"],
            preferences
        );
        drop(core);
        assert_eq!(fixture.open().snapshot()["preferences"], preferences);
    }
}

#[test]
fn invalid_persisted_engine_is_rejected_without_rewriting_profile() {
    let fixture = DatabaseFixture::new();
    let original = fixture.open().snapshot();
    let connection = Connection::open(&fixture.path).unwrap();
    connection
        .execute_batch(
            "PRAGMA ignore_check_constraints=ON; UPDATE preferences SET search_engine='bing';",
        )
        .unwrap();
    drop(connection);
    let failed = fixture.open().call(json!({"op":"snapshot"}));
    assert_error(&failed);
    assert!(failed["error"].as_str().unwrap().contains("Search engine"));
    let connection = Connection::open(&fixture.path).unwrap();
    assert_eq!(
        connection
            .query_row("SELECT search_engine FROM preferences", [], |row| row
                .get::<_, String>(0))
            .unwrap(),
        "bing"
    );
    assert_eq!(
        connection
            .query_row("PRAGMA user_version", [], |row| row.get::<_, i64>(0))
            .unwrap(),
        22
    );
    assert_eq!(
        connection
            .query_row("SELECT count(*) FROM pages", [], |row| row.get::<_, i64>(0))
            .unwrap(),
        original["pages"].as_array().unwrap().len() as i64
    );
}

// Each palette is durable and must not change the independent appearance/search/motion settings.
#[test]
fn all_palettes_round_trip_and_survive_reopen() {
    let fixture = DatabaseFixture::new();
    for palette in ["milk", "graphite", "sage"] {
        let core = fixture.open();
        let preferences = json!({"theme":"light","searchEngine":"yandex","motionDuration":0.72,"palette":palette,"language":"en","blockAds":true,"adBlockExceptions":[],"homeBackground":"none","downloadDirectory":"","askDownloadLocation":true,"confirmBeforeQuitting":false});
        let saved = core.success(json!({"op":"preferences_save","preferences":preferences}));
        assert_eq!(saved["preferences"], preferences);
        drop(core);
        assert_eq!(fixture.open().snapshot()["preferences"], preferences);
    }
}

// Older Swift preference-save payloads must still work and acquire the default palette.
#[test]
fn legacy_preferences_json_defaults_to_sage_without_losing_other_values() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let saved = core.success(json!({"op":"preferences_save","preferences":{"theme":"light","searchEngine":"google","motionDuration":0.5}}));
    assert_eq!(
        saved["preferences"],
        json!({"theme":"light","searchEngine":"google","motionDuration":0.5,"palette":"sage","language":"en","blockAds":true,"adBlockExceptions":[],"homeBackground":"none","downloadDirectory":"","askDownloadLocation":true,"confirmBeforeQuitting":false})
    );
    drop(core);
    assert_eq!(fixture.open().snapshot(), saved);
}

// Corrupt persisted palettes must be rejected on open, preserving the row for recovery.
#[test]
fn invalid_persisted_palette_is_rejected_without_rewriting_data() {
    let fixture = DatabaseFixture::new();
    assert_eq!(fixture.open().snapshot()["preferences"]["palette"], "sage");
    let connection = Connection::open(&fixture.path).unwrap();
    connection
        .execute_batch(
            "PRAGMA ignore_check_constraints=ON; UPDATE preferences SET palette='invalid';",
        )
        .unwrap();
    drop(connection);
    assert_error(&fixture.open().call(json!({"op":"snapshot"})));
    let connection = Connection::open(&fixture.path).unwrap();
    assert_eq!(
        connection
            .query_row("SELECT palette FROM preferences", [], |row| row
                .get::<_, String>(0))
            .unwrap(),
        "invalid"
    );
    assert_eq!(
        connection
            .query_row("PRAGMA user_version", [], |row| row.get::<_, i64>(0))
            .unwrap(),
        22
    );
}

// Clear must only delete the intended data and survive restarting.
#[test]
fn clearing_history_and_bookmarks_preserves_session_and_preferences() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    core.success(json!({"op":"save_session","pages":[{"id":"p","title":"Page","url":"https://example.test"}],"activeID":"p"}));
    core.success(json!({"op":"visit","url":"https://example.test","title":"Page"}));
    core.success(json!({"op":"bookmark_toggle","url":"https://example.test","title":"Page"}));
    let cleared = core.success(json!({"op":"history_clear"}));
    assert_eq!(cleared["history"], json!([]));
    assert_eq!(cleared["bookmarks"].as_array().unwrap().len(), 1);
    let cleared = core.success(json!({"op":"bookmarks_clear"}));
    assert_eq!(cleared["bookmarks"], json!([]));
    assert_eq!(cleared["pages"][0]["id"], "p");
    assert_eq!(cleared["activeID"], "p");
    assert_eq!(cleared["preferences"]["theme"], "system");
    drop(core);
    assert_eq!(fixture.open().snapshot(), cleared);
}

// Invalid commands and raw UTF-8 must return errors without mutating the store.
#[test]
fn malformed_commands_return_errors_and_leave_existing_data_unchanged() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let original =
        core.success(json!({"op":"bookmark_toggle","url":"https://saved.test","title":"Saved"}));
    for bytes in [
        b"{".as_slice(),
        b"null",
        b"{}",
        b"{\"op\":\"missing\"}",
        b"{\"op\":\"visit\",\"url\":3,\"title\":\"x\"}",
        b"{\"op\":\"snapshot\",\"extra\":true}",
        &[0xff, 0xfe],
        b"",
    ] {
        let envelope = core.bytes(bytes);
        assert_eq!(envelope["ok"], false, "accepted invalid bytes: {bytes:?}");
        assert_error(&envelope);
        assert_eq!(core.snapshot(), original);
    }
    assert_error(&core.call(json!({"op":"visit","url":"","title":"Empty"})));
    assert_error(&core.call(json!({"op":"bookmark_toggle","url":"","title":"Empty"})));
    assert_eq!(core.snapshot(), original);
}

// An attacker-sized length or null pointer must be rejected before dereferencing bytes.
#[test]
fn abi_rejects_null_handles_null_inputs_and_oversized_lengths() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    unsafe {
        assert_error(&decode_buffer(aer_core_call(
            ptr::null_mut(),
            ptr::null(),
            0,
        )));
        assert_error(&decode_buffer(aer_core_call(core.0, ptr::null(), 8)));
        assert_error(&decode_buffer(aer_core_call(
            core.0,
            ptr::null(),
            usize::MAX,
        )));
        aer_core_buffer_free(AerBuffer {
            data: ptr::null_mut(),
            len: 0,
        });
        aer_core_close(ptr::null_mut());
    }
    assert_eq!(core.snapshot()["history"], json!([]));
}

// Failure to open a directory must be reported through the normal JSON envelope.
#[test]
fn open_failure_yields_meaningful_error_from_snapshot() {
    let fixture = DatabaseFixture::new();
    let core = Core::open(fixture.directory.to_str().unwrap().as_bytes());
    let envelope = core.call(json!({"op":"snapshot"}));
    assert_error(&envelope);
    assert!(envelope["error"]
        .as_str()
        .unwrap()
        .to_lowercase()
        .contains("database"));
}

// Corrupt input must not be deleted/replaced with a fresh database.
#[test]
fn corrupt_database_is_preserved_on_open_failure() {
    let fixture = DatabaseFixture::new();
    let original = b"not a SQLite database; preserve these bytes";
    fs::write(&fixture.path, original).unwrap();
    assert_error(&fixture.open().call(json!({"op":"snapshot"})));
    assert_eq!(fs::read(&fixture.path).unwrap(), original);
}

// Opening a future schema must refuse migration without resetting data/version.
#[test]
fn unsupported_schema_version_is_rejected_without_destroying_data() {
    let fixture = DatabaseFixture::new();
    let connection = Connection::open(&fixture.path).unwrap();
    connection.execute_batch("CREATE TABLE future_data(value TEXT); INSERT INTO future_data VALUES('keep'); PRAGMA user_version=77;").unwrap();
    drop(connection);
    let envelope = fixture.open().call(json!({"op":"snapshot"}));
    assert_error(&envelope);
    assert!(envelope["error"].as_str().unwrap().contains("77"));
    let connection = Connection::open(&fixture.path).unwrap();
    assert_eq!(
        connection
            .query_row("PRAGMA user_version", [], |row| row.get::<_, i64>(0))
            .unwrap(),
        77
    );
    assert_eq!(
        connection
            .query_row("SELECT value FROM future_data", [], |row| row
                .get::<_, String>(0))
            .unwrap(),
        "keep"
    );
}

// An unrelated database with version 0 must not silently become the browser store.
#[test]
fn existing_unversioned_database_is_not_modified() {
    let fixture = DatabaseFixture::new();
    let connection = Connection::open(&fixture.path).unwrap();
    connection
        .execute_batch("CREATE TABLE unrelated(value TEXT); INSERT INTO unrelated VALUES('keep');")
        .unwrap();
    drop(connection);
    assert_error(&fixture.open().call(json!({"op":"snapshot"})));
    let connection = Connection::open(&fixture.path).unwrap();
    assert_eq!(
        connection
            .query_row("PRAGMA user_version", [], |row| row.get::<_, i64>(0))
            .unwrap(),
        0
    );
    assert_eq!(
        connection
            .query_row(
                "SELECT count(*) FROM sqlite_master WHERE type='table'",
                [],
                |row| row.get::<_, i64>(0)
            )
            .unwrap(),
        1
    );
}

// SQL LIKE's underscore wildcard must not mistake user objects for SQLite internals.
#[test]
fn unfamiliar_schema_objects_are_not_misidentified_as_empty_database() {
    for schema in [
        "CREATE TABLE sqlitex_user_data(value TEXT); INSERT INTO sqlitex_user_data VALUES('keep');",
        "CREATE VIEW user_view AS SELECT 'keep' AS value;",
    ] {
        let fixture = DatabaseFixture::new();
        let connection = Connection::open(&fixture.path).unwrap();
        connection.execute_batch(schema).unwrap();
        drop(connection);
        assert_error(&fixture.open().call(json!({"op":"snapshot"})));
        let connection = Connection::open(&fixture.path).unwrap();
        assert_eq!(
            connection
                .query_row("PRAGMA user_version", [], |row| row.get::<_, i64>(0))
                .unwrap(),
            0
        );
        assert_eq!(
            connection
                .query_row("SELECT count(*) FROM sqlite_master", [], |row| row
                    .get::<_, i64>(0))
                .unwrap(),
            1
        );
    }
}

#[test]
fn home_background_defaults_saves_and_survives_reopen() {
    let fixture = DatabaseFixture::new();
    {
        let core = fixture.open();
        let mut prefs = core.snapshot()["preferences"].clone();
        assert_eq!(prefs["homeBackground"], "none");
        prefs["homeBackground"] = json!("dune");
        core.success(json!({"op":"preferences_save","preferences":prefs}));
        let mut bad = core.snapshot()["preferences"].clone();
        bad["homeBackground"] = json!("unknown");
        assert_eq!(core.call(json!({"op":"preferences_save","preferences":bad}))["ok"], false);
    }
    let core = fixture.open();
    assert_eq!(core.snapshot()["preferences"]["homeBackground"], "dune");
}

#[test]
fn version_fourteen_background_migration_keeps_profile() {
    let fixture = DatabaseFixture::new();
    let original = {
        let core = fixture.open();
        core.success(json!({"op":"bookmark_add","url":"https://kept.example/","title":"Kept"}));
        core.snapshot()
    };
    let connection = Connection::open(&fixture.path).unwrap();
    connection.execute_batch("ALTER TABLE preferences DROP COLUMN home_background; PRAGMA user_version=14;").unwrap();
    drop(connection);
    let migrated = fixture.open().snapshot();
    assert_eq!(migrated, original);
}

#[test]
fn new_background_choices_survive_reopen() {
    let fixture = DatabaseFixture::new();
    for background in ["sunrise", "coast", "custom"] {
        let core = fixture.open();
        let mut prefs = core.snapshot()["preferences"].clone();
        prefs["homeBackground"] = json!(background);
        core.success(json!({"op":"preferences_save","preferences":prefs}));
        drop(core);
        assert_eq!(fixture.open().snapshot()["preferences"]["homeBackground"], background);
    }
}

#[test]
fn password_prompt_preferences_survive_reopen() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let mut prefs = core.snapshot()["preferences"].clone();
    prefs["appearance"] = json!({
        "tabLayout":"top","navigationOnLeft":true,"showSiteIcons":true,"showReadingProgress":false,
        "tabPressEffect":false,"showBookmarksBar":false,"savePower":false,"alwaysShowTabs":false,
        "passwordOptions":{"offerSaving":false,"offerFilling":true,"saveExceptions":["https://login.example:8443"]}
    });
    core.success(json!({"op":"preferences_save","preferences":prefs}));
    let mut invalid = prefs.clone();
    invalid["appearance"]["passwordOptions"]["saveExceptions"] = json!(["https://login.example/path"]);
    assert_error(&core.call(json!({"op":"preferences_save","preferences":invalid})));
    drop(core);
    let reopened = fixture.open();
    assert_eq!(reopened.snapshot()["preferences"], prefs);
    prefs["appearance"]["passwordOptions"]["requireFillConfirmation"] = json!(true);
    reopened.success(json!({"op":"preferences_save","preferences":prefs}));
    drop(reopened);
    assert_eq!(fixture.open().snapshot()["preferences"], prefs);
}

#[test]
fn custom_home_colors_survive_reopen_and_validate_rgb() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let mut prefs = core.snapshot()["preferences"].clone();
    prefs["appearance"] = json!({
        "tabLayout":"top","navigationOnLeft":true,"showSiteIcons":true,"showReadingProgress":false,
        "tabPressEffect":false,"showBookmarksBar":false,"savePower":false,"alwaysShowTabs":false,
        "homeColors":{"mode":"gradient","solid":16777215,"start":0,"end":1973790,"direction":"horizontal"},
        "homeWallpaperID":"EA1F77EA-452F-4F47-B57A-A4855D9158C9",
        "homePhotoSidebarLiquidGlass":true
    });
    core.success(json!({"op":"preferences_save","preferences":prefs}));
    let mut invalid = prefs.clone();
    invalid["appearance"]["homeColors"]["end"] = json!(16777216);
    assert_error(&core.call(json!({"op":"preferences_save","preferences":invalid})));
    invalid = prefs.clone();
    invalid["appearance"]["homeWallpaperID"] = json!("../wallpaper");
    assert_error(&core.call(json!({"op":"preferences_save","preferences":invalid})));
    drop(core);
    let core = fixture.open();
    assert_eq!(core.snapshot()["preferences"], prefs);
    prefs["appearance"]["homeColors"]["mode"] = json!("preset");
    prefs["appearance"].as_object_mut().unwrap().remove("homePhotoSidebarLiquidGlass");
    core.success(json!({"op":"preferences_save","preferences":prefs}));
    drop(core);
    assert_eq!(fixture.open().snapshot()["preferences"], prefs);
}

#[test]
fn space_wallpapers_survive_a_legacy_preferences_save() -> Result<(), Box<dyn std::error::Error>> {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let mut preferences = core.snapshot()["preferences"].clone();
    let mut legacy = json!({
        "tabLayout":"top","navigationOnLeft":true,"showSiteIcons":true,"showReadingProgress":false,
        "tabPressEffect":false,"showBookmarksBar":false,"savePower":false,"alwaysShowTabs":false
    });
    let wallpapers = json!({"work":{
        "background":"opal","artwork":{"selection":"dive-polar","onRight":true},
        "colors":{"mode":"preset","solid":16777215,"start":0,"end":1973790,"direction":"horizontal"}
    }});
    preferences["appearance"] = legacy.clone();
    preferences["appearance"]["spaceWallpapers"] = wallpapers.clone();
    preferences["appearance"]["brandWallpaper"] = json!("frost");
    preferences["appearance"]["wallpaperTransparency"] = json!(70);
    preferences["appearance"]["adaptiveGlass"] = json!(true);
    preferences["appearance"]["iconsOnRight"] = json!(true);
    core.success(json!({"op":"preferences_save","preferences":preferences}));
    drop(core);

    // 1.3.4 re-encodes only the keys it knows, even for an unrelated edit.
    legacy["savePower"] = json!(true);
    let db = Connection::open(&fixture.path)?;
    db.execute("UPDATE preferences SET appearance=?1", [legacy.to_string()])?;
    let reopened = fixture.open();
    let updated = reopened.snapshot()["preferences"].clone();
    preferences["appearance"]["savePower"] = json!(true);
    if updated != preferences {
        return Err("A 1.3.4 edit must preserve per-Space artwork and other new appearance fields".into());
    }
    drop(reopened);
    legacy["winterWallpaper"] = json!("pearl");
    db.execute("UPDATE preferences SET appearance=?1", [legacy.to_string()])?;
    let reopened = fixture.open();
    let edited = reopened.snapshot()["preferences"]["appearance"].clone();
    if edited.get("brandWallpaper").is_some() || edited["winterWallpaper"] != "pearl" ||
        edited["spaceWallpapers"] != wallpapers {
        return Err("A new shared winter preset must win without losing individual wallpapers".into());
    }
    preferences["appearance"] = legacy.clone();
    reopened.success(json!({"op":"preferences_save","preferences":preferences}));
    drop(reopened);
    legacy["savePower"] = json!(false);
    db.execute("UPDATE preferences SET appearance=?1", [legacy.to_string()])?;
    if fixture.open().snapshot()["preferences"]["appearance"] != legacy {
        return Err("A deliberate reset must survive a later 1.3.4 save".into());
    }
    Ok(())
}

#[test]
fn inline_space_wallpapers_migrate_before_a_legacy_save() -> Result<(), Box<dyn std::error::Error>> {
    let fixture = DatabaseFixture::new();
    drop(fixture.open());
    let db = Connection::open(&fixture.path)?;
    db.execute_batch("ALTER TABLE preferences DROP COLUMN appearance_extras")?;
    let mut appearance = json!({
        "tabLayout":"top","navigationOnLeft":true,"showSiteIcons":true,"showReadingProgress":false,
        "tabPressEffect":false,"showBookmarksBar":false,"savePower":false,"alwaysShowTabs":false
    });
    let legacy = appearance.to_string();
    appearance["spaceWallpapers"] = json!({"work":{
        "background":"custom","wallpaperID":"EA1F77EA-452F-4F47-B57A-A4855D9158C9",
        "colors":{"mode":"preset","solid":16777215,"start":0,"end":1973790,"direction":"horizontal"}
    }});
    let mut invalid = appearance.clone();
    invalid["spaceWallpapers"]["work"]["wallpaperID"] = json!("../invalid");
    db.execute("UPDATE preferences SET appearance=?1", [invalid.to_string()])?;
    if fixture.open().call(json!({"op":"snapshot"}))["ok"] != false {
        return Err("Invalid inline wallpaper must fail migration".into());
    }
    let original: String = db.query_row("SELECT appearance FROM preferences", [], |row| row.get(0))?;
    let added: bool = db.query_row(
        "SELECT EXISTS(SELECT 1 FROM pragma_table_info('preferences') WHERE name='appearance_extras')",
        [], |row| row.get(0),
    )?;
    if added || original != invalid.to_string() {
        return Err("Failed migration must leave the original profile untouched".into());
    }
    db.execute("UPDATE preferences SET appearance=?1", [appearance.to_string()])?;
    if fixture.open().snapshot()["preferences"]["appearance"] != appearance {
        return Err("Opening a lab profile must migrate inline wallpapers".into());
    }
    db.execute("UPDATE preferences SET appearance=?1", [legacy])?;
    if fixture.open().snapshot()["preferences"]["appearance"] != appearance {
        return Err("Migrated wallpaper IDs must survive a 1.3.4 save before any new edits".into());
    }
    db.execute("UPDATE preferences SET appearance=NULL", [])?;
    if fixture.open().snapshot()["preferences"].get("appearance").is_some() {
        return Err("A legacy appearance reset must leave the profile readable with defaults".into());
    }
    Ok(())
}

#[test]
fn space_wallpapers_round_trip_and_validate_independently_of_the_shared_background() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let mut prefs = core.snapshot()["preferences"].clone();
    prefs["appearance"] = json!({
        "tabLayout":"top","navigationOnLeft":true,"showSiteIcons":true,"showReadingProgress":false,
        "tabPressEffect":false,"showBookmarksBar":false,"savePower":false,"alwaysShowTabs":false,
        "brandWallpaper":"opal"
    });
    let shared = prefs.clone();
    let colors = json!({"mode":"preset","solid":16777215,"start":0,"end":1973790,"direction":"horizontal"});
    let mut gradient = colors.clone();
    gradient["mode"] = json!("gradient");
    gradient["brightness"] = json!(-30);
    prefs["appearance"]["spaceWallpapers"] = json!({
        "personal":{"background":"aer","colors":colors,"artwork":{"selection":"swallow-silver","onRight":false}},
        "reading":{"background":"opal","colors":colors,"artwork":{"selection":"dive-polar","onRight":true}},
        "auto":{"background":"frost","colors":colors,"artwork":{"selection":""}},
        "default":{"background":"gradient","colors":gradient},
        "work":{"background":"custom","colors":colors,"wallpaperID":"EA1F77EA-452F-4F47-B57A-A4855D9158C9"},
        "legacy":{"background":"custom","colors":colors},
        "study":{"background":"frost","colors":colors},
        "sky":{"background":"dayCycle","colors":colors}
    });
    core.success(json!({"op":"preferences_save","preferences":prefs}));
    drop(core);
    let core = fixture.open();
    assert_eq!(core.snapshot()["preferences"], prefs);
    for (path, value) in [
        ("/personal/artwork/selection", json!("unknown-pearl")),
        ("/personal/artwork/selection", json!("bird-unknown")),
        ("/personal/artwork/selection", json!("bird-pearl-extra")),
        ("/personal/artwork/onRight", json!(1)),
        ("/personal/artwork", json!({"onRight":false})),
        ("/work/background", json!("unknown")),
        ("/work/wallpaperID", json!("../photo")),
        ("/default/colors/brightness", json!(101)),
        ("/default/colors/start", json!(16777216)),
    ] {
        let mut invalid = prefs.clone();
        *invalid["appearance"]["spaceWallpapers"].pointer_mut(path).unwrap() = value;
        assert_error(&core.call(json!({"op":"preferences_save","preferences":invalid})));
    }
    for ids in [vec![String::new()], vec!["a".repeat(129)], (0..10).map(|n| n.to_string()).collect()] {
        let mut invalid = shared.clone();
        for id in ids {
            invalid["appearance"]["spaceWallpapers"][id] = prefs["appearance"]["spaceWallpapers"]["work"].clone();
        }
        assert_error(&core.call(json!({"op":"preferences_save","preferences":invalid})));
    }
    assert_eq!(core.snapshot()["preferences"], prefs);
    prefs["appearance"]["spaceWallpapers"] = json!({});
    core.success(json!({"op":"preferences_save","preferences":prefs}));
    drop(core);
    assert_eq!(fixture.open().snapshot()["preferences"], shared);
}

#[test]
fn home_color_adjustments_preserve_sources_and_round_trip() {
    let fixture = DatabaseFixture::new();
    let core = fixture.open();
    let mut prefs = core.snapshot()["preferences"].clone();
    prefs["appearance"] = json!({
        "tabLayout":"top","navigationOnLeft":true,"showSiteIcons":true,"showReadingProgress":false,
        "tabPressEffect":false,"showBookmarksBar":false,"savePower":false,"alwaysShowTabs":false,
        "homeColors":{"mode":"gradient","solid":14608111,"start":3368601,"end":10066329,
                      "direction":"vertical","brightness":-36,"saturation":59,"contrast":-73}
    });
    let response = core.call(json!({"op":"preferences_save","preferences":prefs}));
    assert_eq!(response["ok"], true, "Signed adjustment offsets must be accepted alongside the color sources: {response}");
    for (field, value) in [("brightness", 101), ("saturation", -101), ("contrast", 101)] {
        let mut invalid = prefs.clone();
        invalid["appearance"]["homeColors"][field] = json!(value);
        assert_error(&core.call(json!({"op":"preferences_save","preferences":invalid})));
    }
    drop(core);
    let core = fixture.open();
    assert_eq!(core.snapshot()["preferences"], prefs);
    for key in ["brightness", "saturation", "contrast"] {
        prefs["appearance"]["homeColors"][key] = json!(0);
    }
    core.success(json!({"op":"preferences_save","preferences":prefs}));
    for key in ["brightness", "saturation", "contrast"] {
        prefs["appearance"]["homeColors"].as_object_mut().unwrap().remove(key);
    }
    drop(core);
    assert_eq!(fixture.open().snapshot()["preferences"], prefs, "Reset must preserve legacy RGB/direction and omit neutral offsets");
}

#[test]
fn version_fifteen_background_migration_keeps_profile() {
    let fixture = DatabaseFixture::new();
    let original = {
        let core = fixture.open();
        core.success(json!({"op":"bookmark_add","url":"https://kept.example/","title":"Kept"}));
        let mut prefs = core.snapshot()["preferences"].clone();
        prefs["homeBackground"] = json!("mist");
        core.success(json!({"op":"preferences_save","preferences":prefs}));
        core.snapshot()
    };
    let connection = Connection::open(&fixture.path).unwrap();
    connection.execute_batch("ALTER TABLE preferences RENAME TO preferences_new;
        CREATE TABLE preferences (singleton INTEGER PRIMARY KEY CHECK(singleton=1), theme TEXT NOT NULL,
        search_engine TEXT NOT NULL, motion_duration REAL NOT NULL, palette TEXT NOT NULL,
        language TEXT NOT NULL, block_ads INTEGER NOT NULL, ad_block_exceptions TEXT NOT NULL,
        home_background TEXT NOT NULL CHECK(home_background IN ('none','dune','mist','twilight')));
        INSERT INTO preferences SELECT singleton,theme,search_engine,motion_duration,palette,language,block_ads,ad_block_exceptions,home_background FROM preferences_new; DROP TABLE preferences_new;
        PRAGMA user_version=15;").unwrap();
    drop(connection);
    let core = fixture.open();
    assert_eq!(core.snapshot(), original);
    let mut prefs = core.snapshot()["preferences"].clone();
    prefs["homeBackground"] = json!("custom");
    core.success(json!({"op":"preferences_save","preferences":prefs}));
}
