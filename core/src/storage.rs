use rusqlite::{params, Connection, OpenFlags};
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, HashSet},
    net::Ipv6Addr,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

type Result<T> = std::result::Result<T, String>;
const SCHEMA_VERSION: i64 = 22;
const MAX_SPACES: usize = 9;
const MAX_DOWNLOAD_HISTORY: usize = 200;
const MAX_DOWNLOAD_URL_BYTES: usize = 8192;
const MAX_VISIT_URL_BYTES: usize = 8192;
const MAX_VISIT_TITLE_SCALARS: usize = 512;
const MAX_SCROLL_COORDINATE: f64 = 100_000_000.0;

#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct DownloadHistoryRecord {
    id: String,
    filename: String,
    #[serde(rename = "destinationURL")]
    destination_url: Option<String>,
    #[serde(rename = "sourceURL")]
    source_url: Option<String>,
    received_bytes: i64,
    total_bytes: Option<i64>,
    status: String,
    resume_key: Option<String>,
    updated_at: f64,
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct PageRecord {
    id: String,
    title: String,
    url: String,
    #[serde(default)]
    pinned: bool,
    #[serde(default, rename = "pinnedURL", skip_serializing_if = "Option::is_none")]
    pinned_url: Option<String>,
    #[serde(
        default,
        rename = "scrollPosition",
        skip_serializing_if = "Option::is_none"
    )]
    scroll_position: Option<ScrollPosition>,
}

#[derive(Debug, Serialize)]
struct ScrollPosition {
    x: f64,
    y: f64,
}

impl<'de> Deserialize<'de> for ScrollPosition {
    fn deserialize<D: serde::Deserializer<'de>>(
        deserializer: D,
    ) -> std::result::Result<Self, D::Error> {
        struct PositionVisitor;
        impl<'de> serde::de::Visitor<'de> for PositionVisitor {
            type Value = ScrollPosition;

            fn expecting(&self, formatter: &mut std::fmt::Formatter) -> std::fmt::Result {
                formatter.write_str("a scroll position object containing x and y")
            }

            fn visit_map<M: serde::de::MapAccess<'de>>(
                self,
                map: M,
            ) -> std::result::Result<Self::Value, M::Error> {
                #[derive(Deserialize)]
                #[serde(deny_unknown_fields)]
                struct Coordinates {
                    x: f64,
                    y: f64,
                }
                let coordinates =
                    Coordinates::deserialize(serde::de::value::MapAccessDeserializer::new(map))?;
                Ok(ScrollPosition {
                    x: coordinates.x,
                    y: coordinates.y,
                })
            }
        }
        deserializer.deserialize_map(PositionVisitor)
    }
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct SplitLayout {
    nodes: Vec<SplitNode>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(tag = "kind", deny_unknown_fields)]
enum SplitNode {
    #[serde(rename = "page")]
    Page {
        #[serde(rename = "pageID")]
        page_id: String,
    },
    #[serde(rename = "branch")]
    Branch {
        id: String,
        axis: SplitAxis,
        fraction: f64,
        first: usize,
        second: usize,
    },
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
enum SplitAxis {
    Horizontal,
    Vertical,
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct SplitGroup {
    id: String,
    #[serde(rename = "activeID")]
    active_id: String,
    layout: SplitLayout,
}

#[derive(Debug, Serialize)]
pub(crate) struct Bookmark {
    id: String,
    title: String,
    url: String,
}

#[derive(Debug, Serialize)]
pub(crate) struct Visit {
    id: String,
    title: String,
    url: String,
    #[serde(rename = "visitedAt")]
    visited_at: f64,
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Preferences {
    theme: String,
    #[serde(rename = "searchEngine")]
    search_engine: String,
    #[serde(rename = "motionDuration")]
    motion_duration: f64,
    #[serde(default = "default_palette")]
    palette: String,
    #[serde(default = "default_home_background", rename = "homeBackground")]
    home_background: String,
    #[serde(default = "default_language")]
    language: String,
    #[serde(default = "default_block_ads", rename = "blockAds")]
    block_ads: bool,
    #[serde(default, rename = "adBlockExceptions")]
    ad_block_exceptions: Vec<String>,
    #[serde(default, rename = "downloadDirectory")]
    download_directory: String,
    #[serde(default = "default_ask_download_location", rename = "askDownloadLocation")]
    ask_download_location: bool,
    #[serde(default, rename = "confirmBeforeQuitting")]
    confirm_before_quitting: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    appearance: Option<AppearanceOptions>,
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
enum TabLayout { Top, Left, Right, Icons }

#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
enum WinterWallpaper { PolarNight, SatinRibbon, Pearl }

#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
enum BrandWallpaper { Glass, Aer, Opal, Frost, DayCycle }

#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
enum SidebarMaterial { Standard, Frosted, Liquid }

#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct SidebarStyle {
    material: SidebarMaterial,
    intensity: u8,
    auto_hide: bool,
    reveal_delay: u16,
    hide_delay: u16,
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct SidebarPreset {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    tab_sidebar_width: Option<u16>,
    move_toolbar_buttons_with_tabs: bool,
    move_address_bar_with_tabs: bool,
    move_music_island_with_tabs: bool,
    full_height_page: bool,
    fill_window: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    sidebar_style: Option<SidebarStyle>,
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct AppearanceOptions {
    tab_layout: TabLayout,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    icons_on_right: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    tab_sidebar_width: Option<u16>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    move_toolbar_buttons_with_tabs: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    move_address_bar_with_tabs: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    move_music_island_with_tabs: bool,
    #[serde(default = "enabled_by_default", skip_serializing_if = "enabled")]
    full_height_page: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    fill_window: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    sidebar_style: Option<SidebarStyle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    left_sidebar: Option<SidebarPreset>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    right_sidebar: Option<SidebarPreset>,
    navigation_on_left: bool,
    show_site_icons: bool,
    show_reading_progress: bool,
    tab_press_effect: bool,
    #[serde(default = "enabled_by_default", skip_serializing_if = "enabled")]
    interface_animations: bool,
    #[serde(default)]
    show_bookmarks_bar: bool,
    save_power: bool,
    always_show_tabs: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    darken_light_pages: bool,
    // Older profiles can still contain the retired card-layout option.
    #[serde(default, rename = "pageAsCard", skip_serializing)]
    _legacy_page_as_card: bool,
    #[serde(default = "enabled_by_default", skip_serializing_if = "enabled")]
    show_home_logo: bool,
    #[serde(default = "enabled_by_default", skip_serializing_if = "enabled")]
    show_home_settings_button: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    search_field_glass: bool,
    #[serde(default = "enabled_by_default", skip_serializing_if = "enabled")]
    toolbar_glass: bool,
    #[serde(default = "enabled_by_default", skip_serializing_if = "enabled")]
    settings_glass: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    frosted_glass: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    adaptive_glass: bool,
    #[serde(default = "full_glass_strength", skip_serializing_if = "is_full_glass_strength")]
    glass_strength: u8,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    wallpaper_transparency: Option<u8>,
    #[serde(default, rename = "settingsWallpaper", skip_serializing)]
    _legacy_settings_wallpaper: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    settings_background: Option<u32>,
    #[serde(default = "enabled_by_default", skip_serializing_if = "enabled")]
    animate_search_field: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    show_site_information_in_address: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    always_show_address_bar: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    load_background_tabs_on_selection: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    ask_external_link_space: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    tab_behavior: Option<TabBehavior>,
    #[serde(default = "actual_size", skip_serializing_if = "is_actual_size")]
    default_page_zoom: f64,
    #[serde(default, skip_serializing_if = "is_default")]
    tab_sleep_interval: TabSleepInterval,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    dim_sleeping_tabs: bool,
    #[serde(default, skip_serializing_if = "is_default")]
    tab_auto_close_interval: TabAutoCloseInterval,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    tab_sleep_exceptions: Vec<String>,
    #[serde(default, skip_serializing_if = "is_default")]
    download_button_visibility: DownloadButtonVisibility,
    #[serde(default, skip_serializing_if = "is_default")]
    downloads_presentation: DownloadsPresentation,
    #[serde(default, skip_serializing_if = "is_default")]
    home_colors: HomeBackgroundColors,
    #[serde(default, rename = "homeWallpaperID", skip_serializing_if = "Option::is_none")]
    home_wallpaper_id: Option<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    space_wallpapers: BTreeMap<String, SpaceWallpaper>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    winter_wallpaper: Option<WinterWallpaper>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    brand_wallpaper: Option<BrandWallpaper>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    home_photo_sidebar_liquid_glass: bool,
    #[serde(default, skip_serializing_if = "is_default")]
    password_options: PasswordOptions,
    #[serde(default, skip_serializing_if = "is_default")]
    tab_density: TabDensity,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    show_tab_numbers: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    show_active_tab_domain: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    show_pinned_unread_count: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    show_space_buttons: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    hidden_home_items: Vec<HomeChromeItem>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    shortcut_overrides: BTreeMap<String, String>,
}

#[derive(Debug, Deserialize, Serialize, Eq, Hash, PartialEq)]
#[serde(rename_all = "camelCase")]
enum HomeChromeItem { Tabs, Back, Forward, Reload, Spaces, Bookmarks, Downloads, NewTab, Menu, BookmarksBar }

#[derive(Debug, Default, Deserialize, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
enum TabSleepInterval {
    FiveMinutes,
    #[default]
    FifteenMinutes,
    ThirtyMinutes,
    OneHour,
    TwoHours,
    Never,
}

#[derive(Debug, Default, Deserialize, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
enum TabAutoCloseInterval {
    #[default]
    Never,
    TwelveHours,
    OneDay,
    OneWeek,
    OneMonth,
}

#[derive(Debug, Default, Deserialize, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
enum DownloadButtonVisibility {
    #[default]
    Always,
    WhileDownloading,
}

#[derive(Debug, Default, Deserialize, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
enum DownloadsPresentation {
    #[default]
    Panel,
    Tab,
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct WallpaperArtwork {
    selection: String,
    #[serde(default, rename = "onRight", skip_serializing_if = "Option::is_none")]
    on_right: Option<bool>,
}

impl WallpaperArtwork {
    // Match AppBrand.wallpaper: an empty selection follows the app icon.
    fn is_valid(&self) -> bool {
        self.selection.is_empty() || matches!(
            self.selection.split_once('-'),
            Some(("bird" | "swallow" | "dive", "pearl" | "polar" | "sunset" | "silver"))
        )
    }
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct SpaceWallpaper {
    background: String,
    colors: HomeBackgroundColors,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    artwork: Option<WallpaperArtwork>,
    #[serde(default, rename = "wallpaperID", skip_serializing_if = "Option::is_none")]
    wallpaper_id: Option<String>,
}

#[derive(Debug, Deserialize, Serialize, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct HomeBackgroundColors {
    mode: HomeColorMode,
    solid: u32,
    start: u32,
    end: u32,
    direction: HomeGradientDirection,
    #[serde(default, skip_serializing_if = "is_default")]
    brightness: i16,
    #[serde(default, skip_serializing_if = "is_default")]
    saturation: i16,
    #[serde(default, skip_serializing_if = "is_default")]
    contrast: i16,
}

impl Default for HomeBackgroundColors {
    fn default() -> Self {
        Self { mode: HomeColorMode::Preset, solid: 0xDC_E6_EF, start: 0xDC_E6_EF,
               end: 0xC8_DC_CE, direction: HomeGradientDirection::Diagonal,
               brightness: 0, saturation: 0, contrast: 0 }
    }
}

#[derive(Debug, Deserialize, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
enum HomeColorMode { Preset, Solid, Gradient }

#[derive(Debug, Deserialize, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
enum HomeGradientDirection { Diagonal, Horizontal, Vertical }

#[derive(Debug, Deserialize, Serialize, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct PasswordOptions {
    offer_saving: bool,
    offer_filling: bool,
    save_exceptions: Vec<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    require_fill_confirmation: bool,
}

impl Default for PasswordOptions {
    fn default() -> Self {
        Self {
            offer_saving: true,
            offer_filling: true,
            save_exceptions: Vec::new(),
            require_fill_confirmation: false,
        }
    }
}

#[derive(Debug, Default, Deserialize, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
enum TabDensity {
    #[default]
    Standard,
    Compact,
}

fn is_default<T: Default + PartialEq>(value: &T) -> bool { *value == T::default() }

#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct TabBehavior {
    new_tab_position: NewTabPosition,
    close_selection: CloseSelection,
    new_tab_after_last: bool,
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
enum NewTabPosition { End, AfterCurrent, Beginning }

#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
enum CloseSelection { Adjacent, Recent }

fn enabled_by_default() -> bool { true }
fn enabled(value: &bool) -> bool { *value }
fn actual_size() -> f64 { 1.0 }
fn is_actual_size(value: &f64) -> bool { *value == actual_size() }

fn default_ask_download_location() -> bool { true }

fn migrate_preference_columns(connection: &Connection) -> Result<()> {
    let exists: bool = connection.query_row("SELECT EXISTS(SELECT 1 FROM pragma_table_info('preferences') WHERE name='download_directory')", [], |row| row.get(0)).map_err(database_error)?;
    if !exists {
        connection.execute_batch("ALTER TABLE preferences ADD COLUMN download_directory TEXT NOT NULL DEFAULT ''; ALTER TABLE preferences ADD COLUMN ask_download_location INTEGER NOT NULL DEFAULT 1 CHECK(ask_download_location IN (0,1));").map_err(database_error)?;
    }
    let has_quit_confirmation: bool = connection.query_row(
        "SELECT EXISTS(SELECT 1 FROM pragma_table_info('preferences') WHERE name='confirm_before_quitting')",
        [],
        |row| row.get(0),
    ).map_err(database_error)?;
    if !has_quit_confirmation {
        connection.execute_batch(
            "ALTER TABLE preferences ADD COLUMN confirm_before_quitting INTEGER NOT NULL DEFAULT 0 CHECK(confirm_before_quitting IN (0,1));",
        ).map_err(database_error)?;
    }
    let has_appearance: bool = connection.query_row(
        "SELECT EXISTS(SELECT 1 FROM pragma_table_info('preferences') WHERE name='appearance')",
        [],
        |row| row.get(0),
    ).map_err(database_error)?;
    if !has_appearance {
        connection.execute_batch("ALTER TABLE preferences ADD COLUMN appearance TEXT;").map_err(database_error)?;
    }
    prepare_appearance_extras(connection)
}

fn default_palette() -> String {
    "sage".into()
}

fn default_home_background() -> String { "none".into() }
fn full_glass_strength() -> u8 { 100 }
fn is_full_glass_strength(strength: &u8) -> bool { *strength == full_glass_strength() }

fn is_wallpaper(name: &str) -> bool {
    matches!(name, "none" | "dune" | "mist" | "twilight" | "sunrise" | "coast" | "custom")
}

fn default_language() -> String {
    "en".into()
}

fn default_block_ads() -> bool {
    true
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct SpaceRecord {
    id: String,
    name: String,
    symbol: String,
    color: usize,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct SpaceSession {
    #[serde(rename = "activeSpaceID")]
    active_space_id: String,
    spaces: Vec<SpaceRecord>,
    membership: BTreeMap<String, String>,
    last_page: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    external_link_rules: BTreeMap<String, String>,
}

// 1.3.4 reads schema 22 and rejects both unknown fields and colors above 5
// in the session JSON. It leaves additional SQLite columns untouched.
const LEGACY_SPACE_COLOR: usize = 0; // Indigo

fn encode_spaces(mut session: Option<SpaceSession>) -> Result<(Option<String>, Option<String>)> {
    let Some(ref mut session) = session else { return Ok((None, None)) };
    let mut colors = BTreeMap::new();
    for space in &mut session.spaces {
        if matches!(space.color, 6 | 7) {
            colors.insert(space.id.as_str(), space.color);
            space.color = LEGACY_SPACE_COLOR;
        }
    }
    let overrides = if colors.is_empty() {
        None
    } else {
        Some(serde_json::to_string(&colors).map_err(|error| error.to_string())?)
    };
    let base = serde_json::to_string(session).map_err(|error| error.to_string())?;
    Ok((Some(base), overrides))
}

fn prepare_space_colors(connection: &Connection) -> Result<()> {
    let present: bool = connection.query_row(
        "SELECT EXISTS(SELECT 1 FROM pragma_table_info('session_state') WHERE name='space_colors')",
        [], |row| row.get(0),
    ).map_err(database_error)?;
    if !present {
        connection.execute_batch("ALTER TABLE session_state ADD COLUMN space_colors TEXT;")
            .map_err(database_error)?;
    }

    // Older lab builds may write 6 and 7 inline even after the column exists.
    // Project them on open without waiting for another session save.
    let raw: Option<String> = connection.query_row(
        "SELECT spaces FROM session_state WHERE singleton=1", [], |row| row.get(0),
    ).map_err(database_error)?;
    if let Some(raw) = raw {
        let session: SpaceSession = serde_json::from_str(&raw).map_err(|error| format!("Invalid spaces: {error}"))?;
        if session.spaces.iter().any(|space| matches!(space.color, 6 | 7)) {
            let (base, colors) = encode_spaces(Some(session))?;
            connection.execute(
                "UPDATE session_state SET spaces=?1,space_colors=?2 WHERE singleton=1",
                params![base, colors],
            ).map_err(database_error)?;
        }
    }
    Ok(())
}

fn valid_space_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= 128
}

fn validate_spaces(session: &SpaceSession, pages: &[PageRecord], active_id: Option<&str>, groups: &[SplitGroup]) -> Result<()> {
    if session.spaces.is_empty() || session.spaces.len() > MAX_SPACES { return Err("Invalid number of spaces".into()); }
    let mut ids = HashSet::new();
    for space in &session.spaces {
        if !valid_space_id(&space.id) || space.name.trim().is_empty() || space.name.len() > 256 || space.color >= 8 || space.symbol.len() > 128 || !ids.insert(space.id.as_str()) {
            return Err("Invalid space".into());
        }
    }
    if !ids.contains(session.active_space_id.as_str()) { return Err("Invalid active space".into()); }
    if session.external_link_rules.len() > 256 || session.external_link_rules.iter().any(|(host, space)| {
        let origin = format!("https://{host}");
        !ids.contains(space.as_str()) || host.ends_with('.') ||
            (host.contains(':') && !host.ends_with(']')) ||
            !normalize_site_origin(&origin).is_ok_and(|normalized| normalized == origin)
    }) {
        return Err("Invalid external link rules".into());
    }
    let page_ids: HashSet<_> = pages.iter().map(|p| p.id.as_str()).collect();
    if session.membership.len() != pages.len() || session.membership.iter().any(|(page, space)| !page_ids.contains(page.as_str()) || !ids.contains(space.as_str())) {
        return Err("Invalid space membership".into());
    }
    if active_id.is_some_and(|id| session.membership.get(id) != Some(&session.active_space_id)) {
        return Err("Active page belongs to another space".into());
    }
    if session.last_page.iter().any(|(space, page)| !ids.contains(space.as_str()) || session.membership.get(page) != Some(space)) {
        return Err("Invalid remembered space page".into());
    }
    for group in groups {
        let mut members = HashSet::new();
        for node in &group.layout.nodes {
            if let SplitNode::Page { page_id } = node { members.insert(session.membership.get(page_id)); }
        }
        if members.len() > 1 { return Err("Split group crosses spaces".into()); }
    }
    Ok(())
}

#[derive(Debug, Serialize)]
pub(crate) struct Snapshot {
    pages: Vec<PageRecord>,
    #[serde(rename = "activeID")]
    active_id: Option<String>,
    #[serde(rename = "splitLayout")]
    split_layout: Option<SplitLayout>,
    #[serde(rename = "splitGroups")]
    split_groups: Vec<SplitGroup>,
    #[serde(skip_serializing_if = "Option::is_none")]
    spaces: Option<SpaceSession>,
    bookmarks: Vec<Bookmark>,
    #[serde(rename = "homeSites")]
    home_sites: Vec<Bookmark>,
    history: Vec<Visit>,
    preferences: Preferences,
    #[serde(rename = "setupCompleted")]
    setup_completed: bool,
    #[serde(rename = "siteZoom")]
    site_zoom: BTreeMap<String, f64>,
    #[serde(rename = "sitePermissions")]
    site_permissions: BTreeMap<String, SitePermissions>,
    downloads: Vec<DownloadHistoryRecord>,
    #[serde(rename = "downloadHistoryDamaged")]
    download_history_damaged: bool,
}

#[derive(Debug, Serialize)]
pub(crate) struct SitePermissions {
    camera: String,
    microphone: String,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct ImportedVisit {
    title: String,
    url: String,
    #[serde(rename = "visitedAt")]
    visited_at: f64,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct ImportedSite {
    title: String,
    url: String,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct ImportedTab {
    title: String,
    url: String,
    pinned: bool,
}

#[derive(Debug, Deserialize)]
#[serde(tag = "op", deny_unknown_fields)]
pub(crate) enum Command {
    #[serde(rename = "snapshot")]
    Snapshot {},
    #[serde(rename = "save_session")]
    SaveSession {
        pages: Vec<PageRecord>,
        #[serde(rename = "activeID")]
        active_id: Option<String>,
        #[serde(default, rename = "splitLayout")]
        split_layout: Option<SplitLayout>,
        #[serde(default, rename = "splitGroups")]
        split_groups: Option<Vec<SplitGroup>>,
        #[serde(default)]
        spaces: Option<SpaceSession>,
    },
    #[serde(rename = "visit")]
    Visit { url: String, title: String },
    #[serde(rename = "bookmark_toggle")]
    BookmarkToggle { url: String, title: String },
    #[serde(rename = "bookmark_add")]
    BookmarkAdd { url: String, title: String },
    #[serde(rename = "bookmark_remove")]
    BookmarkRemove { id: String },
    #[serde(rename = "home_site_add")]
    HomeSiteAdd { url: String, title: String },
    #[serde(rename = "home_site_remove")]
    HomeSiteRemove { id: String },
    #[serde(rename = "preferences_save")]
    PreferencesSave { preferences: Preferences },
    #[serde(rename = "complete_setup")]
    CompleteSetup { preferences: Preferences },
    #[serde(rename = "import_browser")]
    ImportBrowser {
        history: Vec<ImportedVisit>,
        sites: Vec<ImportedSite>,
        #[serde(default)]
        tabs: Vec<ImportedTab>,
    },
    #[serde(rename = "history_clear")]
    HistoryClear {},
    #[serde(rename = "bookmarks_clear")]
    BookmarksClear {},
    #[serde(rename = "site_zoom_set")]
    SiteZoomSet {
        host: String,
        factor: f64,
        #[serde(default, rename = "keepActualSize")]
        keep_actual_size: bool,
    },
    #[serde(rename = "site_permissions_set")]
    SitePermissionsSet {
        origin: String,
        camera: String,
        microphone: String,
    },
    #[serde(rename = "download_history_save")]
    DownloadHistorySave {
        downloads: Vec<DownloadHistoryRecord>,
    },
}

pub(crate) struct Storage {
    connection: Connection,
}

fn database_error(error: rusqlite::Error) -> String {
    format!("Database error: {error}")
}

fn unix_time() -> Result<f64> {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_secs_f64())
        .map_err(|error| format!("Cannot record visit time: {error}"))
}

fn validate_session(pages: &[PageRecord], active_id: Option<&str>) -> Result<()> {
    let mut ids = HashSet::with_capacity(pages.len());
    for page in pages {
        if page.id.trim().is_empty() {
            return Err("Session page IDs cannot be empty".into());
        }
        if !ids.insert(page.id.as_str()) {
            return Err(format!("Session contains duplicate page ID: {}", page.id));
        }
        if let Some(position) = &page.scroll_position {
            validate_scroll_position(position, &page.url)?;
        }
    }
    if pages.is_empty() {
        if active_id.is_some() {
            return Err("An empty session cannot have an active page".into());
        }
    } else if !active_id.is_some_and(|id| ids.contains(id)) {
        return Err("The active page must be present in the session".into());
    }
    Ok(())
}

fn validate_scroll_position(position: &ScrollPosition, url: &str) -> Result<()> {
    if !position.x.is_finite()
        || !position.y.is_finite()
        || !(0.0..=MAX_SCROLL_COORDINATE).contains(&position.x)
        || !(0.0..=MAX_SCROLL_COORDINATE).contains(&position.y)
    {
        return Err("Scroll coordinates must be finite numbers between 0 and 100000000".into());
    }
    validate_import_url(url).map_err(|_| {
        "Scroll positions require an HTTP or HTTPS page URL without credentials".into()
    })
}

fn validate_split_layout(
    layout: &SplitLayout,
    pages: &[PageRecord],
    active_id: Option<&str>,
) -> Result<()> {
    if layout.nodes.len() < 3
        || layout.nodes.len() > pages.len().saturating_mul(2).saturating_sub(1)
    {
        return Err("Split layout must be a tree containing at least two session pages".into());
    }
    let available_pages: HashSet<&str> = pages
        .iter()
        .filter(|page| !page.url.trim().is_empty())
        .map(|page| page.id.as_str())
        .collect();
    let mut leaves = HashSet::new();
    let mut branch_ids = HashSet::new();
    let mut incoming = vec![0u8; layout.nodes.len()];
    for (index, node) in layout.nodes.iter().enumerate() {
        match node {
            SplitNode::Page { page_id } => {
                if !available_pages.contains(page_id.as_str()) || !leaves.insert(page_id.as_str()) {
                    return Err(
                        "Split pages must be unique session pages with nonempty URLs".into(),
                    );
                }
            }
            SplitNode::Branch {
                id,
                fraction,
                first,
                second,
                ..
            } => {
                if id.trim().is_empty() || !branch_ids.insert(id.as_str()) {
                    return Err("Split divider IDs must be nonempty and unique".into());
                }
                if !fraction.is_finite() || !(0.25..=0.75).contains(fraction) {
                    return Err(
                        "Split divider fractions must be finite numbers between 0.25 and 0.75"
                            .into(),
                    );
                }
                if *first >= index || *second >= index || first == second {
                    return Err("Split branches must reference two distinct earlier nodes".into());
                }
                for child in [*first, *second] {
                    if incoming[child] != 0 {
                        return Err("Split layout nodes cannot have multiple parents".into());
                    }
                    incoming[child] = 1;
                }
            }
        }
    }
    // Earlier-child indices prevent cycles. Exactly one parent for every nonroot
    // node then proves the last node is the only root and there are no orphans.
    if incoming[..incoming.len() - 1]
        .iter()
        .any(|count| *count != 1)
        || incoming.last() != Some(&0)
        || leaves.len() < 2
    {
        return Err("Split layout must form one complete tree without unused nodes".into());
    }
    if !active_id.is_some_and(|id| leaves.contains(id)) {
        return Err("The active page must be visible in the split layout".into());
    }
    Ok(())
}

fn split_page_ids(layout: &SplitLayout) -> impl Iterator<Item = &str> {
    layout.nodes.iter().filter_map(|node| match node {
        SplitNode::Page { page_id } => Some(page_id.as_str()),
        SplitNode::Branch { .. } => None,
    })
}

fn validate_split_group(group: &SplitGroup, pages: &[PageRecord]) -> Result<()> {
    validate_split_layout(&group.layout, pages, Some(&group.active_id))?;
    if !split_page_ids(&group.layout).any(|id| id == group.id) {
        return Err("Split group representatives must be member pages".into());
    }
    Ok(())
}

fn validate_split_groups(groups: &[SplitGroup], pages: &[PageRecord]) -> Result<()> {
    if groups.len() > pages.len() / 2 {
        return Err("Split groups must each own at least two distinct session pages".into());
    }
    let mut ids = HashSet::with_capacity(groups.len());
    let mut owned_pages = HashSet::new();
    let mut node_count = 0usize;
    for group in groups {
        validate_split_group(group, pages)?;
        if !ids.insert(group.id.as_str()) {
            return Err("Split group representatives must be unique".into());
        }
        for id in split_page_ids(&group.layout) {
            if !owned_pages.insert(id) {
                return Err("Session pages cannot belong to multiple split groups".into());
            }
        }
        node_count = node_count.saturating_add(group.layout.nodes.len());
    }
    if node_count > pages.len().saturating_mul(2).saturating_sub(groups.len()) {
        return Err("Split group geometry exceeds the session page bound".into());
    }
    Ok(())
}

fn legacy_split_groups(
    layout: Option<SplitLayout>,
    pages: &[PageRecord],
    active_id: Option<&str>,
) -> Vec<SplitGroup> {
    let Some(layout) = layout else {
        return Vec::new();
    };
    let Some(active_id) = active_id else {
        return Vec::new();
    };
    let members: HashSet<&str> = split_page_ids(&layout).collect();
    let Some(representative) = pages.iter().find(|page| members.contains(page.id.as_str())) else {
        return Vec::new();
    };
    vec![SplitGroup {
        id: representative.id.clone(),
        active_id: active_id.to_owned(),
        layout,
    }]
}

fn active_split_layout(groups: &[SplitGroup], active_id: Option<&str>) -> Option<SplitLayout> {
    let active_id = active_id?;
    groups
        .iter()
        .find(|group| split_page_ids(&group.layout).any(|id| id == active_id))
        .map(|group| group.layout.clone())
}

fn recover_split_groups(serialized: Option<&str>, pages: &[PageRecord]) -> Vec<SplitGroup> {
    let Some(values) =
        serialized.and_then(|blob| serde_json::from_str::<Vec<serde_json::Value>>(blob).ok())
    else {
        return Vec::new();
    };
    // Parse records independently so malformed metadata never hides unrelated
    // physical pages or damages another valid group. Conflicting owners all
    // dissolve; picking one arbitrarily could restore ghost memberships.
    let candidates: Vec<SplitGroup> = values
        .into_iter()
        .filter_map(|value| serde_json::from_value::<SplitGroup>(value).ok())
        .filter(|group| validate_split_group(group, pages).is_ok())
        .collect();
    let mut memberships = BTreeMap::<&str, usize>::new();
    let mut representatives = BTreeMap::<&str, usize>::new();
    for group in &candidates {
        *representatives.entry(&group.id).or_default() += 1;
        for id in split_page_ids(&group.layout) {
            *memberships.entry(id).or_default() += 1;
        }
    }
    let keep: Vec<bool> = candidates
        .iter()
        .map(|group| {
            representatives.get(group.id.as_str()) == Some(&1)
                && split_page_ids(&group.layout).all(|id| memberships.get(id) == Some(&1))
        })
        .collect();
    let recovered: Vec<SplitGroup> = candidates
        .into_iter()
        .zip(keep)
        .filter_map(|(group, keep)| keep.then_some(group))
        .collect();
    if validate_split_groups(&recovered, pages).is_ok() {
        recovered
    } else {
        Vec::new()
    }
}

fn migrate_split_groups(connection: &Connection) -> Result<()> {
    connection
        .execute_batch("ALTER TABLE session_state ADD COLUMN split_groups TEXT;")
        .map_err(database_error)?;
    let snapshot = Storage::read_snapshot_with_legacy_layout(connection, true)?;
    let groups = serde_json::to_string(&snapshot.split_groups)
        .map_err(|error| format!("Cannot encode migrated split groups: {error}"))?;
    connection
        .execute(
            "UPDATE session_state SET split_groups=?1 WHERE singleton=1",
            [groups],
        )
        .map_err(database_error)?;
    connection
        .execute_batch("PRAGMA user_version=12;")
        .map_err(database_error)
}

fn add_scroll_position_columns(connection: &Connection) -> Result<()> {
    connection
        .execute_batch(
            "ALTER TABLE pages ADD COLUMN scroll_x REAL;
            ALTER TABLE pages ADD COLUMN scroll_y REAL;",
        )
        .map_err(database_error)
}

fn add_pinned_url_column(connection: &Connection) -> Result<()> {
    let exists: bool = connection
        .query_row("SELECT EXISTS(SELECT 1 FROM pragma_table_info('pages') WHERE name='pinned_url')", [], |row| row.get(0))
        .map_err(database_error)?;
    if !exists {
        connection
            .execute_batch("ALTER TABLE pages ADD COLUMN pinned_url TEXT;")
            .map_err(database_error)?;
    }
    Ok(())
}

fn validate_home_artwork(colors: &HomeBackgroundColors, wallpaper_id: Option<&str>) -> Result<()> {
    if [colors.solid, colors.start, colors.end].into_iter().any(|color| color > 0xFF_FF_FF) {
        return Err("Home background colors must be 24-bit RGB colors".into());
    }
    if [colors.brightness, colors.saturation, colors.contrast].into_iter().any(|value| !(-100..=100).contains(&value)) {
        return Err("Home color adjustments must be between -100 and 100".into());
    }
    if wallpaper_id.is_some_and(|id| !valid_uuid(id)) {
        return Err("Home wallpaper IDs must be UUIDs".into());
    }
    Ok(())
}

fn validate_preferences(preferences: &Preferences) -> Result<()> {
    if preferences.download_directory.len() > 4096 || preferences.download_directory.contains('\0') || (!preferences.download_directory.is_empty() && !preferences.download_directory.starts_with('/')) {
        return Err("Invalid download directory".into());
    }
    if !matches!(preferences.theme.as_str(), "system" | "light" | "dark") {
        return Err("Theme must be system, light, or dark".into());
    }
    if !matches!(preferences.search_engine.as_str(), "google" | "yandex") {
        return Err("Search engine must be google or yandex".into());
    }
    if !preferences.motion_duration.is_finite() || preferences.motion_duration < 0.0 {
        return Err("Motion duration must be a finite, nonnegative number".into());
    }
    if !matches!(preferences.palette.as_str(), "milk" | "graphite" | "sage") {
        return Err("Palette must be milk, graphite, or sage".into());
    }
    if !is_wallpaper(&preferences.home_background) {
        return Err("Invalid home background".into());
    }
    if !matches!(preferences.language.as_str(), "en" | "ru") {
        return Err("Language must be en or ru".into());
    }
    if let Some(appearance) = &preferences.appearance {
        validate_zoom_factor(appearance.default_page_zoom)?;
        for style in [
            appearance.sidebar_style.as_ref(),
            appearance.left_sidebar.as_ref().and_then(|preset| preset.sidebar_style.as_ref()),
            appearance.right_sidebar.as_ref().and_then(|preset| preset.sidebar_style.as_ref()),
        ].into_iter().flatten() {
            if style.intensity > 100 || style.reveal_delay > 1000 || style.hide_delay > 2000 {
                return Err("Invalid sidebar intensity or delay".into());
            }
        }
        let widths = [
            appearance.tab_sidebar_width,
            appearance.left_sidebar.as_ref().and_then(|preset| preset.tab_sidebar_width),
            appearance.right_sidebar.as_ref().and_then(|preset| preset.tab_sidebar_width),
        ];
        if widths.into_iter().flatten().any(|width| !(156..=320).contains(&width)) {
            return Err("Tab sidebar width must be between 156 and 320".into());
        }
        if appearance.glass_strength > full_glass_strength() {
            return Err("Glass strength must be between 0 and 100".into());
        }
        if appearance.wallpaper_transparency.is_some_and(|value| value > 100) {
            return Err("Wallpaper transparency must be between 0 and 100".into());
        }
        if appearance.settings_background.is_some_and(|color| color > 0xFF_FF_FF) {
            return Err("Settings background must be a 24-bit RGB color".into());
        }
        validate_home_artwork(&appearance.home_colors, appearance.home_wallpaper_id.as_deref())?;
        if appearance.space_wallpapers.len() > MAX_SPACES {
            return Err("Too many space wallpapers".into());
        }
        for (id, wallpaper) in &appearance.space_wallpapers {
            let background = wallpaper.background.as_str();
            if !valid_space_id(id) || !(is_wallpaper(background) || matches!(background,
                "aer" | "opal" | "frost" | "dayCycle" | "solid" | "gradient" | "polarNight" | "satinRibbon" | "pearl"
            )) {
                return Err("Invalid space wallpaper".into());
            }
            validate_home_artwork(&wallpaper.colors, wallpaper.wallpaper_id.as_deref())?;
            if wallpaper.artwork.as_ref().is_some_and(|art| !art.is_valid()) {
                return Err("Invalid space wallpaper artwork".into());
            }
        }
        let password_exceptions = &appearance.password_options.save_exceptions;
        if password_exceptions.len() > 256 || password_exceptions.windows(2).any(|pair| pair[0] >= pair[1])
            || password_exceptions.iter().any(|origin| !normalize_site_origin(origin).is_ok_and(|value| &value == origin)) {
            return Err("Password save exceptions must be sorted, unique site origins".into());
        }
        if appearance.hidden_home_items.iter().collect::<HashSet<_>>().len() != appearance.hidden_home_items.len() {
            return Err("Duplicate hidden new tab controls".into());
        }
        if appearance.shortcut_overrides.len() > 64 || appearance.shortcut_overrides.iter().any(|(id, keys)| {
            id.is_empty() || id.len() > 40 || !id.bytes().all(|byte| byte.is_ascii_lowercase() || byte == b'-')
                || keys.is_empty() || keys.len() > 32 || keys.chars().any(char::is_control)
        }) {
            return Err("Invalid keyboard shortcut overrides".into());
        }
        let exceptions = &appearance.tab_sleep_exceptions;
        if exceptions.len() > 256 || exceptions.windows(2).any(|pair| pair[0] >= pair[1])
            || exceptions.iter().any(|site| !is_tab_sleep_exception(site))
        {
            return Err("Invalid tab sleep exceptions".into());
        }
    }
    if normalize_ad_block_exceptions(&preferences.ad_block_exceptions)?
        != preferences.ad_block_exceptions
    {
        return Err(
            "Ad blocker exceptions must be canonical, sorted, unique HTTP or HTTPS origins".into(),
        );
    }
    Ok(())
}

fn is_tab_sleep_exception(site: &str) -> bool {
    let Some(host) = site.strip_prefix("https://") else { return false };
    normalize_zoom_host(host)
        .and_then(|host| normalize_site_origin(&format!("https://{host}")))
        .is_ok_and(|normalized| normalized == site)
}

fn normalize_ad_block_exceptions(origins: &[String]) -> Result<Vec<String>> {
    if origins.len() > 256 {
        return Err("Ad blocker exceptions are limited to 256 origins".into());
    }
    let mut normalized = origins
        .iter()
        .map(|origin| normalize_site_origin(origin))
        .collect::<Result<Vec<_>>>()?;
    normalized.sort();
    normalized.dedup();
    Ok(normalized)
}

fn normalize_zoom_host(host: &str) -> Result<String> {
    let invalid = || "Site zoom requires a valid ASCII hostname without a port or path".to_string();
    if host.is_empty() || host.len() > 253 || !host.is_ascii() {
        return Err(invalid());
    }
    let ipv6 = host
        .strip_prefix('[')
        .and_then(|value| value.strip_suffix(']'))
        .unwrap_or(host);
    if ipv6.contains(':') {
        return ipv6
            .parse::<Ipv6Addr>()
            .map(|address| format!("[{address}]"))
            .map_err(|_| invalid());
    }
    let hostname = host.strip_suffix('.').unwrap_or(host);
    if hostname.split('.').any(|label| {
        label.is_empty()
            || label.len() > 63
            || label.starts_with('-')
            || label.ends_with('-')
            || !label
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_'))
    }) {
        return Err(invalid());
    }
    Ok(hostname.to_ascii_lowercase())
}

fn validate_zoom_factor(factor: f64) -> Result<()> {
    if !factor.is_finite() || !(0.25..=5.0).contains(&factor) {
        return Err("Zoom must be a finite number between 0.25 and 5".into());
    }
    Ok(())
}

fn format_site_ipv6(address: Ipv6Addr) -> String {
    let octets = address.octets();
    // Match Darwin inet_ntop, which Swift SiteOrigin uses. It prints an IPv4
    // suffix for compatible addresses with exactly six leading zero words,
    // while ::, ::1 and other addresses with seven zero words stay hexadecimal.
    if octets[..12].iter().all(|byte| *byte == 0) && (octets[12] != 0 || octets[13] != 0) {
        format!(
            "::{}.{}.{}.{}",
            octets[12], octets[13], octets[14], octets[15]
        )
    } else {
        address.to_string()
    }
}

fn normalize_site_origin(origin: &str) -> Result<String> {
    let invalid = || {
        "Site permissions require a valid HTTP or HTTPS origin without credentials, path, query, or fragment".to_string()
    };
    if origin.len() > 512
        || !origin.is_ascii()
        || origin
            .bytes()
            .any(|byte| byte.is_ascii_whitespace() || byte.is_ascii_control() || byte == b'\\')
    {
        return Err(invalid());
    }
    let (scheme, authority) = origin.split_once("://").ok_or_else(invalid)?;
    let scheme = scheme.to_ascii_lowercase();
    if !matches!(scheme.as_str(), "http" | "https")
        || authority.is_empty()
        || authority.contains(['/', '?', '#', '@'])
    {
        return Err(invalid());
    }
    let (host, port) = if authority.starts_with('[') {
        let end = authority.find(']').ok_or_else(invalid)?;
        let address = authority[1..end]
            .parse::<Ipv6Addr>()
            .map_err(|_| invalid())?;
        let remainder = &authority[end + 1..];
        let port = if remainder.is_empty() {
            None
        } else {
            Some(remainder.strip_prefix(':').ok_or_else(invalid)?)
        };
        (format!("[{}]", format_site_ipv6(address)), port)
    } else {
        let (host, port) = match authority.split_once(':') {
            Some((host, port)) => (host, Some(port)),
            None => (authority, None),
        };
        // Trailing DNS dots are significant to security origins even though
        // the zoom preference deliberately groups these hostnames together.
        let normalized = normalize_zoom_host(host).map_err(|_| invalid())?;
        let normalized = if host.ends_with('.') {
            format!("{normalized}.")
        } else {
            normalized
        };
        (normalized, port)
    };
    let port = port
        .map(|value| {
            if value.is_empty() || !value.bytes().all(|byte| byte.is_ascii_digit()) {
                return Err(invalid());
            }
            let value = value.parse::<u16>().map_err(|_| invalid())?;
            if value == 0 {
                return Err(invalid());
            }
            Ok(value)
        })
        .transpose()?;
    let default_port = if scheme == "https" { 443 } else { 80 };
    Ok(match port {
        Some(port) if port != default_port => format!("{scheme}://{host}:{port}"),
        _ => format!("{scheme}://{host}"),
    })
}

fn validate_permission_choice(choice: &str) -> Result<()> {
    if matches!(choice, "ask" | "allow" | "block") {
        Ok(())
    } else {
        Err("Site permissions must be ask, allow, or block".into())
    }
}

fn valid_uuid(value: &str) -> bool {
    value.len() == 36
        && value.bytes().enumerate().all(|(index, byte)| {
            if matches!(index, 8 | 13 | 18 | 23) {
                byte == b'-'
            } else {
                byte.is_ascii_hexdigit()
            }
        })
}

fn validate_download_url(url: &str, destination: bool) -> Result<()> {
    let invalid = || {
        "Downloads require bounded local file destinations or HTTP(S) replay URLs without credentials".to_string()
    };
    if url.is_empty()
        || url.len() > MAX_DOWNLOAD_URL_BYTES
        || url
            .chars()
            .any(|character| character.is_control() || character.is_whitespace())
        || url.contains('\\')
    {
        return Err(invalid());
    }
    let (scheme, remainder) = url.split_once("://").ok_or_else(invalid)?;
    let authority = remainder.split(['/', '?', '#']).next().unwrap_or("");
    if destination {
        if !scheme.eq_ignore_ascii_case("file")
            || !(authority.is_empty() || authority.eq_ignore_ascii_case("localhost"))
            || !remainder[authority.len()..].starts_with('/')
            || remainder.contains(['?', '#'])
        {
            return Err(invalid());
        }
    } else {
        // The caller supplies this URL only after confirming the initiating
        // request is safe to replay as GET; request bodies are never persisted.
        normalize_site_origin(&format!("{scheme}://{authority}")).map_err(|_| invalid())?;
    }
    Ok(())
}

fn validate_download(download: &DownloadHistoryRecord) -> Result<()> {
    if !valid_uuid(&download.id) {
        return Err("Download IDs must be UUIDs".into());
    }
    if download.filename.is_empty()
        || download.filename.len() > 1024
        || download
            .filename
            .chars()
            .any(|character| character.is_control() || matches!(character, '/' | '\\'))
    {
        return Err("Download filenames must contain 1 to 1024 UTF-8 bytes without slashes or control characters".into());
    }
    if let Some(url) = &download.destination_url {
        validate_download_url(url, true)?;
    }
    if let Some(url) = &download.source_url {
        validate_download_url(url, false)?;
    }
    if download.received_bytes < 0 || download.total_bytes.is_some_and(|bytes| bytes < 0) {
        return Err("Download byte counts must be nonnegative integers".into());
    }
    if !matches!(
        download.status.as_str(),
        "choosingLocation"
            | "downloading"
            | "pausing"
            | "paused"
            | "completed"
            | "cancelled"
            | "failed"
    ) {
        return Err("Download status is invalid".into());
    }
    if download
        .resume_key
        .as_ref()
        .is_some_and(|key| !valid_uuid(key))
    {
        return Err("Download resume keys must be UUIDs".into());
    }
    if !download.updated_at.is_finite() || download.updated_at < 0.0 {
        return Err("Download timestamps must be finite and nonnegative".into());
    }
    Ok(())
}

fn validate_download_history(downloads: &[DownloadHistoryRecord]) -> Result<()> {
    if downloads.len() > MAX_DOWNLOAD_HISTORY {
        return Err("Download history is limited to 200 records".into());
    }
    let mut ids = HashSet::with_capacity(downloads.len());
    for download in downloads {
        validate_download(download)?;
        if !ids.insert(download.id.to_ascii_lowercase()) {
            return Err("Download history contains duplicate IDs".into());
        }
    }
    Ok(())
}

fn create_download_history(connection: &Connection) -> Result<()> {
    connection.execute_batch(
        "CREATE TABLE download_history (
            id TEXT PRIMARY KEY NOT NULL COLLATE NOCASE,
            filename TEXT NOT NULL CHECK(length(CAST(filename AS BLOB)) BETWEEN 1 AND 1024),
            destination_url TEXT,
            source_url TEXT,
            received_bytes INTEGER NOT NULL CHECK(received_bytes>=0),
            total_bytes INTEGER CHECK(total_bytes>=0),
            status TEXT NOT NULL CHECK(status IN ('choosingLocation','downloading','pausing','paused','completed','cancelled','failed')),
            resume_key TEXT,
            updated_at REAL NOT NULL CHECK(updated_at>=0)
        );
        PRAGMA user_version=11;",
    ).map_err(database_error)
}

fn read_download_history(connection: &Connection) -> Result<(Vec<DownloadHistoryRecord>, bool)> {
    let mut statement = connection.prepare(
        "SELECT id,filename,destination_url,source_url,received_bytes,total_bytes,status,resume_key,updated_at
         FROM download_history ORDER BY updated_at DESC,id COLLATE NOCASE ASC",
    ).map_err(database_error)?;
    let rows = statement
        .query_map([], |row| {
            Ok(DownloadHistoryRecord {
                id: row.get(0)?,
                filename: row.get(1)?,
                destination_url: row.get(2)?,
                source_url: row.get(3)?,
                received_bytes: row.get(4)?,
                total_bytes: row.get(5)?,
                status: row.get(6)?,
                resume_key: row.get(7)?,
                updated_at: row.get(8)?,
            })
        })
        .map_err(database_error)?;
    let mut downloads = Vec::new();
    let mut damaged = false;
    let mut ids = HashSet::new();
    for row in rows {
        match row {
            Ok(download)
                if validate_download(&download).is_ok()
                    && downloads.len() < MAX_DOWNLOAD_HISTORY
                    && ids.insert(download.id.to_ascii_lowercase()) =>
            {
                downloads.push(download)
            }
            _ => damaged = true,
        }
    }
    Ok((downloads, damaged))
}

fn validate_import_url(url: &str) -> Result<()> {
    let invalid =
        || "Imported addresses must be HTTP or HTTPS URLs without credentials".to_string();
    if url
        .chars()
        .any(|character| character.is_control() || character.is_whitespace())
        || url.contains('\\')
    {
        return Err(invalid());
    }
    let (scheme, remainder) = url.split_once("://").ok_or_else(invalid)?;
    if !scheme.eq_ignore_ascii_case("http") && !scheme.eq_ignore_ascii_case("https") {
        return Err(invalid());
    }
    let authority = remainder.split(['/', '?', '#']).next().unwrap_or("");
    if authority.is_empty() || authority.contains('@') {
        return Err(invalid());
    }
    let (host, port) = if authority.starts_with('[') {
        let end = authority.find(']').ok_or_else(invalid)?;
        let host = &authority[1..end];
        host.parse::<Ipv6Addr>().map_err(|_| invalid())?;
        let trailing = &authority[end + 1..];
        let port = if trailing.is_empty() {
            None
        } else {
            Some(trailing.strip_prefix(':').ok_or_else(invalid)?)
        };
        (host, port)
    } else {
        let (host, port) = match authority.rsplit_once(':') {
            Some((host, port)) => (host, Some(port)),
            None => (authority, None),
        };
        if host.trim_matches('.').is_empty()
            || !host.chars().all(|character| {
                character.is_alphanumeric() || matches!(character, '.' | '-' | '_')
            })
        {
            return Err(invalid());
        }
        (host, port)
    };
    if host.is_empty()
        || port.is_some_and(|port| {
            port.is_empty()
                || !port.bytes().all(|byte| byte.is_ascii_digit())
                || port.parse::<u16>().is_err()
        })
    {
        return Err(invalid());
    }
    Ok(())
}

fn pinned_url<'a>(pinned: bool, saved: Option<&'a str>, current: &'a str) -> Option<&'a str> {
    if !pinned {
        return None;
    }
    saved
        .filter(|url| validate_import_url(url).is_ok())
        .or_else(|| (validate_import_url(current).is_ok()).then_some(current))
}

fn validate_import(
    history: &[ImportedVisit],
    sites: &[ImportedSite],
    tabs: &[ImportedTab],
) -> Result<()> {
    if history.len() > 500 {
        return Err("Import up to 500 history entries at a time".into());
    }
    if sites.len() > 256 {
        return Err("Import up to 256 saved sites at a time".into());
    }
    if tabs.len() > 2048 {
        return Err("Import up to 2048 open tabs at a time".into());
    }
    let latest_allowed = unix_time()? + 86400.0;
    for visit in history {
        validate_import_url(&visit.url)?;
        if visit.title.chars().count() > 512 {
            return Err("Imported titles must be 512 characters or fewer".into());
        }
        if !visit.visited_at.is_finite()
            || visit.visited_at < 0.0
            || visit.visited_at > latest_allowed
        {
            return Err("Imported history timestamps must be valid past visit times".into());
        }
    }
    for site in sites {
        validate_import_url(&site.url)?;
        if site.title.chars().count() > 512 {
            return Err("Imported titles must be 512 characters or fewer".into());
        }
    }
    for tab in tabs {
        validate_import_url(&tab.url)?;
        if tab.title.chars().count() > 512 {
            return Err("Imported titles must be 512 characters or fewer".into());
        }
    }
    Ok(())
}

// 1.3.4 re-encodes appearance on every preference save, dropping unknown
// fields. Store only the new keys separately, leaving shared keys editable.
const APPEARANCE_EXTRAS: &[&str] = &[
    "spaceWallpapers", "brandWallpaper", "wallpaperTransparency", "adaptiveGlass", "frostedGlass",
    "iconsOnRight", "moveAddressBarWithTabs", "moveMusicIslandWithTabs", "fullHeightPage",
    "fillWindow", "sidebarStyle", "leftSidebar", "rightSidebar",
];

fn split_appearance(mut appearance: serde_json::Value) -> (String, Option<String>) {
    let mut extras = serde_json::Map::new();
    if let Some(fields) = appearance.as_object_mut() {
        for &key in APPEARANCE_EXTRAS {
            if let Some(value) = fields.remove(key) {
                extras.insert(key.to_owned(), value);
            }
        }
    }
    let extended = (!extras.is_empty()).then(|| serde_json::Value::Object(extras).to_string());
    (appearance.to_string(), extended)
}

fn prepare_appearance_extras(connection: &Connection) -> Result<()> {
    let present: bool = connection.query_row(
        "SELECT EXISTS(SELECT 1 FROM pragma_table_info('preferences') WHERE name='appearance_extras')",
        [], |row| row.get(0),
    ).map_err(database_error)?;
    if present { return Ok(()); }
    connection.execute_batch("ALTER TABLE preferences ADD COLUMN appearance_extras TEXT;")
        .map_err(database_error)?;

    // Migrate inline lab settings before the first downgrade, even if the
    // user opens this version without saving anything.
    let raw: Option<String> = connection.query_row(
        "SELECT appearance FROM preferences WHERE singleton=1", [], |row| row.get(0),
    ).map_err(database_error)?;
    if let Some(raw) = raw {
        let appearance = serde_json::from_str(&raw)
            .map_err(|error| format!("Database contains invalid appearance options: {error}"))?;
        if let (base, Some(extras)) = split_appearance(appearance) {
            connection.execute(
                "UPDATE preferences SET appearance=?1,appearance_extras=?2 WHERE singleton=1",
                params![base, extras],
            ).map_err(database_error)?;
        }
    }
    Ok(())
}

fn read_appearance(raw: &str, extras: Option<&str>, background: &str) -> Result<AppearanceOptions> {
    let invalid = |error| format!("Database contains invalid appearance options: {error}");
    let Some(extras) = extras else { return serde_json::from_str(raw).map_err(invalid) };
    let mut base: serde_json::Map<String, serde_json::Value> = serde_json::from_str(raw).map_err(invalid)?;
    let mut fields: serde_json::Map<String, serde_json::Value> = serde_json::from_str(extras).map_err(invalid)?;
    if fields.keys().any(|key| !APPEARANCE_EXTRAS.contains(&key.as_str())) {
        return Err("Database contains invalid extra appearance fields".into());
    }
    // A winter preset, photo or color chosen in 1.3.4 takes precedence over
    // a newer preset whose fallback was the plain background.
    if background != "none" || base.contains_key("winterWallpaper") ||
        base.get("homeColors").and_then(|colors| colors.get("mode")).is_some_and(|mode| mode != "preset") {
        fields.remove("brandWallpaper");
    }
    base.extend(fields);
    serde_json::from_value(serde_json::Value::Object(base)).map_err(invalid)
}

fn save_preferences(connection: &Connection, preferences: &Preferences) -> Result<()> {
    let exceptions = serde_json::to_string(&preferences.ad_block_exceptions)
        .map_err(|error| format!("Cannot encode ad blocker exceptions: {error}"))?;
    let (appearance, extras) = match &preferences.appearance {
        Some(options) => {
            let value = serde_json::to_value(options)
                .map_err(|error| format!("Cannot encode appearance options: {error}"))?;
            let (base, extras) = split_appearance(value);
            (Some(base), extras)
        }
        None => (None, None),
    };
    connection.execute(
        "UPDATE preferences SET theme=?1,search_engine=?2,motion_duration=?3,palette=?4,language=?5,block_ads=?6,ad_block_exceptions=?7,home_background=?8,download_directory=?9,ask_download_location=?10,confirm_before_quitting=?11,appearance=?12,appearance_extras=?13 WHERE singleton=1",
        params![preferences.theme, preferences.search_engine, preferences.motion_duration, preferences.palette, preferences.language, preferences.block_ads, exceptions, preferences.home_background, preferences.download_directory, preferences.ask_download_location, preferences.confirm_before_quitting, appearance, extras])
        .map_err(database_error)?;
    Ok(())
}

fn migrate_home_sites(connection: &Connection) -> Result<()> {
    connection.execute_batch("CREATE TABLE IF NOT EXISTS home_sites (
        sequence INTEGER PRIMARY KEY AUTOINCREMENT,
        id TEXT NOT NULL UNIQUE, title TEXT NOT NULL, url TEXT NOT NULL UNIQUE
    );
    INSERT OR IGNORE INTO home_sites(id,title,url)
        SELECT 'home-' || id, title, url FROM pages
        WHERE pinned=1 AND (url LIKE 'https://%' OR url LIKE 'http://%') ORDER BY position;")
        .map_err(database_error)?;
    Ok(())
}

fn trim_history(connection: &Connection) -> Result<()> {
    connection.execute(
        "DELETE FROM visits WHERE sequence NOT IN (SELECT sequence FROM visits ORDER BY visited_at DESC,sequence DESC LIMIT 500)", [])
        .map_err(database_error)?;
    Ok(())
}

impl Storage {
    pub(crate) fn open(path: &str) -> Result<Self> {
        let mut connection = Connection::open_with_flags(
            path,
            OpenFlags::SQLITE_OPEN_READ_WRITE
                | OpenFlags::SQLITE_OPEN_CREATE
                | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )
        .map_err(database_error)?;
        connection
            .busy_timeout(Duration::from_secs(2))
            .map_err(database_error)?;
        let version: i64 = connection
            .query_row("PRAGMA user_version", [], |row| row.get(0))
            .map_err(database_error)?;
        if version == 0 {
            let schema_objects: i64 = connection
                .query_row(
                    "SELECT count(*) FROM sqlite_master WHERE name NOT GLOB 'sqlite_*'",
                    [],
                    |row| row.get(0),
                )
                .map_err(database_error)?;
            if schema_objects != 0 {
                return Err(
                    "Database has an unrecognized unversioned schema; existing data was preserved"
                        .into(),
                );
            }
            let transaction = connection.transaction().map_err(database_error)?;
            transaction.execute_batch(
                "CREATE TABLE pages (
                    id TEXT PRIMARY KEY NOT NULL,
                    position INTEGER NOT NULL UNIQUE,
                    title TEXT NOT NULL,
                    url TEXT NOT NULL,
                    pinned INTEGER NOT NULL DEFAULT 0 CHECK(pinned IN (0,1))
                );
                CREATE TABLE session_state (
                    singleton INTEGER PRIMARY KEY CHECK(singleton=1),
                    active_id TEXT,
                    split_layout TEXT,
                    spaces TEXT,
                    space_colors TEXT
                );
                INSERT INTO session_state(singleton,active_id) VALUES(1,NULL);
                CREATE TABLE app_state (
                    singleton INTEGER PRIMARY KEY CHECK(singleton=1),
                    setup_completed INTEGER NOT NULL CHECK(setup_completed IN (0,1))
                );
                INSERT INTO app_state(singleton,setup_completed) VALUES(1,0);
                CREATE TABLE preferences (
                    singleton INTEGER PRIMARY KEY CHECK(singleton=1),
                    theme TEXT NOT NULL CHECK(theme IN ('system','light','dark')),
                    search_engine TEXT NOT NULL CHECK(search_engine IN ('google','yandex')),
                    motion_duration REAL NOT NULL CHECK(motion_duration>=0),
                    palette TEXT NOT NULL DEFAULT 'sage' CHECK(palette IN ('milk','graphite','sage')),
                    language TEXT NOT NULL DEFAULT 'en' CHECK(language IN ('en','ru')),
                    block_ads INTEGER NOT NULL DEFAULT 1 CHECK(block_ads IN (0,1)),
                    ad_block_exceptions TEXT NOT NULL DEFAULT '[]',
                    home_background TEXT NOT NULL DEFAULT 'none' CHECK(home_background IN ('none','dune','mist','twilight','sunrise','coast','custom'))
                );
                INSERT INTO preferences(singleton,theme,search_engine,motion_duration)
                    VALUES(1,'system','google',0.24);
                CREATE TABLE bookmarks (
                    sequence INTEGER PRIMARY KEY AUTOINCREMENT,
                    id TEXT NOT NULL UNIQUE,
                    title TEXT NOT NULL,
                    url TEXT NOT NULL UNIQUE,
                    created_at REAL NOT NULL
                );
                CREATE TABLE visits (
                    sequence INTEGER PRIMARY KEY AUTOINCREMENT,
                    id TEXT NOT NULL UNIQUE,
                    title TEXT NOT NULL,
                    url TEXT NOT NULL,
                    visited_at REAL NOT NULL
                );
                CREATE TABLE site_zoom (
                    host TEXT PRIMARY KEY NOT NULL CHECK(length(host) BETWEEN 1 AND 253),
                    factor REAL NOT NULL CHECK(factor BETWEEN 0.25 AND 5.0)
                );
                CREATE TABLE site_permissions (
                    origin TEXT PRIMARY KEY NOT NULL CHECK(length(origin) BETWEEN 1 AND 512),
                    camera TEXT NOT NULL CHECK(camera IN ('ask','allow','block')),
                    microphone TEXT NOT NULL CHECK(microphone IN ('ask','allow','block')),
                    CHECK(camera<>'ask' OR microphone<>'ask')
                );
                PRAGMA user_version=10;")
                .map_err(database_error)?;
            create_download_history(&transaction)?;
            // Group migration reads pages, including their optional scroll columns.
            add_scroll_position_columns(&transaction)?;
            add_pinned_url_column(&transaction)?;
            migrate_home_sites(&transaction)?;
            migrate_preference_columns(&transaction)?;
            migrate_split_groups(&transaction)?;
            transaction
                .pragma_update(None, "user_version", SCHEMA_VERSION)
                .map_err(database_error)?;
            Self::read_snapshot(&transaction)?;
            transaction.commit().map_err(database_error)?;
        } else if (1..SCHEMA_VERSION).contains(&version) {
            let transaction = connection.transaction().map_err(database_error)?;
            let has_spaces: bool = transaction.query_row("SELECT EXISTS(SELECT 1 FROM pragma_table_info('session_state') WHERE name='spaces')", [], |row| row.get(0)).map_err(database_error)?;
            if !has_spaces { transaction.execute_batch("ALTER TABLE session_state ADD COLUMN spaces TEXT;").map_err(database_error)?; }
            prepare_space_colors(&transaction)?;
            if version == 1 {
                transaction
                    .execute_batch(
                        "ALTER TABLE pages ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0 CHECK(pinned IN (0,1));
                        PRAGMA user_version=2;",
                    )
                    .map_err(database_error)?;
            }
            if version <= 2 {
                transaction.execute_batch(
                    "ALTER TABLE preferences ADD COLUMN palette TEXT NOT NULL DEFAULT 'sage' CHECK(palette IN ('milk','graphite','sage'));
                    PRAGMA user_version=3;",
                )
                .map_err(database_error)?;
            }
            if version <= 3 {
                transaction
                    .execute_batch(
                        "CREATE TABLE app_state (
                    singleton INTEGER PRIMARY KEY CHECK(singleton=1),
                    setup_completed INTEGER NOT NULL CHECK(setup_completed IN (0,1))
                );
                INSERT INTO app_state(singleton,setup_completed) VALUES(1,1);
                PRAGMA user_version=4;",
                    )
                    .map_err(database_error)?;
            }
            if version <= 4 {
                // Rebuild the search constraint without discarding other preferences.
                // Unexpected legacy values fail validation and roll back all steps.
                transaction.execute_batch(
                "CREATE TABLE preferences_next (
                    singleton INTEGER PRIMARY KEY CHECK(singleton=1),
                    theme TEXT NOT NULL CHECK(theme IN ('system','light','dark')),
                    search_engine TEXT NOT NULL CHECK(search_engine IN ('google','yandex')),
                    motion_duration REAL NOT NULL CHECK(motion_duration>=0),
                    palette TEXT NOT NULL DEFAULT 'sage' CHECK(palette IN ('milk','graphite','sage'))
                );
                INSERT INTO preferences_next(singleton,theme,search_engine,motion_duration,palette)
                    SELECT singleton,theme,
                        CASE WHEN search_engine IN ('duckduckgo','bing') THEN 'google' ELSE search_engine END,
                        motion_duration,palette FROM preferences;
                DROP TABLE preferences;
                ALTER TABLE preferences_next RENAME TO preferences;
                PRAGMA user_version=5;",
                ).map_err(database_error)?;
            }
            if version <= 5 {
                transaction.execute_batch(
                    "ALTER TABLE preferences ADD COLUMN language TEXT NOT NULL DEFAULT 'en' CHECK(language IN ('en','ru'));
                    PRAGMA user_version=6;",
                ).map_err(database_error)?;
            }
            if version <= 6 {
                transaction
                    .execute_batch(
                        "CREATE TABLE site_zoom (
                    host TEXT PRIMARY KEY NOT NULL CHECK(length(host) BETWEEN 1 AND 253),
                    factor REAL NOT NULL CHECK(factor BETWEEN 0.25 AND 5.0 AND factor<>1.0)
                );
                PRAGMA user_version=7;",
                    )
                    .map_err(database_error)?;
            }
            if version <= 7 {
                transaction
                    .execute_batch(
                        "CREATE TABLE site_permissions (
                    origin TEXT PRIMARY KEY NOT NULL CHECK(length(origin) BETWEEN 1 AND 512),
                    camera TEXT NOT NULL CHECK(camera IN ('ask','allow','block')),
                    microphone TEXT NOT NULL CHECK(microphone IN ('ask','allow','block')),
                    CHECK(camera<>'ask' OR microphone<>'ask')
                );
                PRAGMA user_version=8;",
                    )
                    .map_err(database_error)?;
            }
            if version <= 8 {
                transaction
                    .execute_batch(
                        "ALTER TABLE session_state ADD COLUMN split_layout TEXT;
                    PRAGMA user_version=9;",
                    )
                    .map_err(database_error)?;
            }
            if version <= 9 {
                transaction.execute_batch(
                "ALTER TABLE preferences ADD COLUMN block_ads INTEGER NOT NULL DEFAULT 1 CHECK(block_ads IN (0,1));
                ALTER TABLE preferences ADD COLUMN ad_block_exceptions TEXT NOT NULL DEFAULT '[]';
                PRAGMA user_version=10;",
                ).map_err(database_error)?;
            }
            if version <= 10 {
                create_download_history(&transaction)?;
            }
            if version <= 12 { add_scroll_position_columns(&transaction)?; }
            add_pinned_url_column(&transaction)?;
            if version <= 13 { migrate_home_sites(&transaction)?; }
            if version <= 14 {
                transaction.execute_batch("ALTER TABLE preferences ADD COLUMN home_background TEXT NOT NULL DEFAULT 'none' CHECK(home_background IN ('none','dune','mist','twilight'));").map_err(database_error)?;
            }
            if version <= 11 { migrate_preference_columns(&transaction)?; }
            if version <= 11 {
                migrate_split_groups(&transaction)?;
            }
            // SQLite cannot alter a CHECK constraint in place. Preserve every
            // preference while extending the allowed home backgrounds.
            if version <= 15 { transaction.execute_batch("CREATE TABLE preferences_v16 (
                singleton INTEGER PRIMARY KEY CHECK(singleton=1),
                theme TEXT NOT NULL CHECK(theme IN ('system','light','dark')),
                search_engine TEXT NOT NULL CHECK(search_engine IN ('google','yandex')),
                motion_duration REAL NOT NULL CHECK(motion_duration>=0),
                palette TEXT NOT NULL DEFAULT 'sage' CHECK(palette IN ('milk','graphite','sage')),
                language TEXT NOT NULL DEFAULT 'en' CHECK(language IN ('en','ru')),
                block_ads INTEGER NOT NULL DEFAULT 1 CHECK(block_ads IN (0,1)),
                ad_block_exceptions TEXT NOT NULL DEFAULT '[]',
                home_background TEXT NOT NULL DEFAULT 'none' CHECK(home_background IN ('none','dune','mist','twilight','sunrise','coast','custom'))
            );
            INSERT INTO preferences_v16 SELECT singleton,theme,search_engine,motion_duration,palette,language,block_ads,ad_block_exceptions,home_background FROM preferences;
            DROP TABLE preferences;
            ALTER TABLE preferences_v16 RENAME TO preferences;").map_err(database_error)?; }
            migrate_preference_columns(&transaction)?;
            // Actual size is a valid override when the browser default differs.
            if version <= 20 { transaction.execute_batch(
                "CREATE TABLE site_zoom_v21 (
                    host TEXT PRIMARY KEY NOT NULL CHECK(length(host) BETWEEN 1 AND 253),
                    factor REAL NOT NULL CHECK(factor BETWEEN 0.25 AND 5.0)
                );
                INSERT INTO site_zoom_v21(host,factor) SELECT host,factor FROM site_zoom;
                DROP TABLE site_zoom;
                ALTER TABLE site_zoom_v21 RENAME TO site_zoom;",
            ).map_err(database_error)?; }
            transaction
                .pragma_update(None, "user_version", SCHEMA_VERSION)
                .map_err(database_error)?;
            // A failed legacy snapshot rolls back all migration steps together.
            Self::read_snapshot(&transaction)?;
            transaction.commit().map_err(database_error)?;
        } else if version != SCHEMA_VERSION {
            return Err(format!("Database schema version {version} is not supported (expected {SCHEMA_VERSION}); existing data was preserved"));
        } else {
            let transaction = connection.transaction().map_err(database_error)?;
            prepare_space_colors(&transaction)?;
            prepare_appearance_extras(&transaction)?;
            // Roll back both optional columns if the existing profile is invalid.
            Self::read_snapshot(&transaction)?;
            transaction.commit().map_err(database_error)?;
        }
        Ok(Self { connection })
    }

    pub(crate) fn execute(&mut self, mut command: Command) -> Result<Snapshot> {
        match &mut command {
            Command::SaveSession {
                pages,
                active_id,
                split_layout,
                split_groups,
                spaces,
            } => {
                validate_session(pages, active_id.as_deref())?;
                if let Some(groups) = split_groups {
                    validate_split_groups(groups, pages)?;
                    *split_layout = active_split_layout(groups, active_id.as_deref());
                } else {
                    if let Some(layout) = split_layout {
                        validate_split_layout(layout, pages, active_id.as_deref())?;
                    }
                    *split_groups = Some(legacy_split_groups(
                        split_layout.clone(),
                        pages,
                        active_id.as_deref(),
                    ));
                }
                if let Some(spaces) = spaces { validate_spaces(spaces, pages, active_id.as_deref(), split_groups.as_deref().unwrap_or_default())?; }
            }
            Command::Visit { url, .. } | Command::BookmarkToggle { url, .. }
                if url.trim().is_empty() =>
            {
                return Err("URL cannot be empty".into());
            }
            Command::Visit { url, title } => {
                if url.len() > MAX_VISIT_URL_BYTES {
                    return Err("Visit URL exceeds the storage limit".into());
                }
                if let Some((end, _)) = title.char_indices().nth(MAX_VISIT_TITLE_SCALARS) {
                    title.truncate(end);
                }
            }
            Command::PreferencesSave { preferences } | Command::CompleteSetup { preferences } => {
                preferences.ad_block_exceptions =
                    normalize_ad_block_exceptions(&preferences.ad_block_exceptions)?;
                validate_preferences(preferences)?
            }
            Command::HomeSiteAdd { url, title } | Command::BookmarkAdd { url, title } => {
                validate_import_url(url)?;
                if url.len() > 4096 || title.trim().is_empty() || title.chars().count() > 512 {
                    return Err("Enter a valid site address and name".into());
                }
            }
            Command::ImportBrowser {
                history,
                sites,
                tabs,
            } => validate_import(history, sites, tabs)?,
            Command::SiteZoomSet { host, factor, .. } => {
                *host = normalize_zoom_host(host)?;
                validate_zoom_factor(*factor)?;
            }
            Command::SitePermissionsSet {
                origin,
                camera,
                microphone,
            } => {
                *origin = normalize_site_origin(origin)?;
                validate_permission_choice(camera)?;
                validate_permission_choice(microphone)?;
            }
            Command::DownloadHistorySave { downloads } => validate_download_history(downloads)?,
            _ => {}
        }

        let transaction = self.connection.transaction().map_err(database_error)?;
        match command {
            Command::Snapshot {} => {}
            Command::SaveSession {
                pages,
                active_id,
                split_layout,
                split_groups,
                spaces,
            } => {
                let (serialized_spaces, space_colors) = encode_spaces(spaces)?;
                let serialized_layout = split_layout
                    .map(|layout| serde_json::to_string(&layout))
                    .transpose()
                    .map_err(|error| format!("Cannot encode split layout: {error}"))?;
                let serialized_groups = serde_json::to_string(&split_groups.unwrap_or_default())
                    .map_err(|error| format!("Cannot encode split groups: {error}"))?;
                transaction
                    .execute("DELETE FROM pages", [])
                    .map_err(database_error)?;
                {
                    let mut insert = transaction
                        .prepare("INSERT INTO pages(id,position,title,url,pinned,scroll_x,scroll_y,pinned_url) VALUES(?1,?2,?3,?4,?5,?6,?7,?8)")
                        .map_err(database_error)?;
                    for (position, page) in pages.iter().enumerate() {
                        insert
                            .execute(params![
                                page.id,
                                position as i64,
                                page.title,
                                page.url,
                                page.pinned,
                                page.scroll_position.as_ref().map(|position| position.x),
                                page.scroll_position.as_ref().map(|position| position.y),
                                pinned_url(page.pinned, page.pinned_url.as_deref(), &page.url)
                            ])
                            .map_err(database_error)?;
                    }
                }
                transaction
                    .execute(
                        "UPDATE session_state SET active_id=?1,split_layout=?2,split_groups=?3,spaces=?4,space_colors=?5 WHERE singleton=1",
                        params![active_id, serialized_layout, serialized_groups, serialized_spaces, space_colors],
                    )
                    .map_err(database_error)?;
            }
            Command::Visit { url, title } => {
                transaction.execute(
                    "INSERT INTO visits(id,url,title,visited_at) VALUES('visit-' || lower(hex(randomblob(16))),?1,?2,?3)",
                    params![url, title, unix_time()?]).map_err(database_error)?;
                trim_history(&transaction)?;
            }
            Command::BookmarkToggle { url, title } => {
                let removed = transaction
                    .execute("DELETE FROM bookmarks WHERE url=?1", params![url])
                    .map_err(database_error)?;
                if removed == 0 {
                    transaction.execute(
                        "INSERT INTO bookmarks(id,url,title,created_at) VALUES('bookmark-' || lower(hex(randomblob(16))),?1,?2,?3)",
                        params![url, title, unix_time()?]).map_err(database_error)?;
                }
            }
            Command::BookmarkRemove { id } => {
                transaction
                    .execute("DELETE FROM bookmarks WHERE id=?1", params![id])
                    .map_err(database_error)?;
            }
            Command::BookmarkAdd { url, title } => {
                transaction.execute(
                    "INSERT INTO bookmarks(id,url,title,created_at) SELECT 'bookmark-' || lower(hex(randomblob(16))),?1,?2,?3 WHERE NOT EXISTS (SELECT 1 FROM bookmarks WHERE url=?1)",
                    params![url, title, unix_time()?]).map_err(database_error)?;
            }
            Command::HomeSiteAdd { url, title } => {
                transaction.execute("INSERT INTO home_sites(id,url,title) VALUES('home-' || lower(hex(randomblob(16))),?1,?2) ON CONFLICT(url) DO UPDATE SET title=excluded.title", params![url, title]).map_err(database_error)?;
            }
            Command::HomeSiteRemove { id } => {
                transaction.execute("DELETE FROM home_sites WHERE id=?1", params![id]).map_err(database_error)?;
            }
            Command::PreferencesSave { preferences } => {
                save_preferences(&transaction, &preferences)?;
            }
            Command::CompleteSetup { preferences } => {
                save_preferences(&transaction, &preferences)?;
                transaction
                    .execute(
                        "UPDATE app_state SET setup_completed=1 WHERE singleton=1",
                        [],
                    )
                    .map_err(database_error)?;
            }
            Command::ImportBrowser {
                history,
                sites,
                tabs,
            } => {
                for visit in history {
                    transaction
                        .execute(
                            "INSERT INTO visits(id,url,title,visited_at)
                         SELECT 'visit-' || lower(hex(randomblob(16))),?1,?2,?3
                         WHERE NOT EXISTS (SELECT 1 FROM visits WHERE url=?1 AND visited_at=?3)",
                            params![visit.url, visit.title, visit.visited_at],
                        )
                        .map_err(database_error)?;
                }
                trim_history(&transaction)?;
                for site in sites {
                    transaction
                        .execute(
                            "INSERT INTO bookmarks(id,url,title,created_at)
                         SELECT 'bookmark-' || lower(hex(randomblob(16))),?1,?2,?3
                         WHERE NOT EXISTS (SELECT 1 FROM bookmarks WHERE url=?1)",
                            params![site.url, site.title, unix_time()?],
                        )
                        .map_err(database_error)?;
                }
                let active_id: Option<String> = transaction
                    .query_row(
                        "SELECT active_id FROM session_state WHERE singleton=1",
                        [],
                        |row| row.get(0),
                    )
                    .map_err(database_error)?;
                let mut next_position: i64 = transaction
                    .query_row("SELECT COALESCE(MAX(position)+1,0) FROM pages", [], |row| {
                        row.get(0)
                    })
                    .map_err(database_error)?;
                let mut first_imported_id = None;
                let mut imported_ids = Vec::new();
                let mut existing_pages = BTreeMap::<String, Vec<String>>::new();
                {
                    let mut select = transaction
                        .prepare("SELECT url,id FROM pages ORDER BY position")
                        .map_err(database_error)?;
                    let rows = select
                        .query_map([], |row| {
                            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
                        })
                        .map_err(database_error)?;
                    for row in rows {
                        let (url, id) = row.map_err(database_error)?;
                        existing_pages.entry(url).or_default().push(id);
                    }
                }
                // Match occurrences, not just URLs: two source tabs at the same
                // address remain two tabs, while repeating an import is stable.
                let mut occurrences = BTreeMap::<String, usize>::new();
                for tab in tabs {
                    let occurrence = occurrences.entry(tab.url.clone()).or_default();
                    let matched_id = existing_pages
                        .get(&tab.url)
                        .and_then(|ids| ids.get(*occurrence));
                    *occurrence += 1;
                    if let Some(id) = matched_id {
                        if tab.pinned {
                            transaction
                                .execute("UPDATE pages SET pinned=1 WHERE id=?1", params![id])
                                .map_err(database_error)?;
                        }
                    } else {
                        let id: String = transaction
                            .query_row("SELECT 'page-' || lower(hex(randomblob(16)))", [], |row| {
                                row.get(0)
                            })
                            .map_err(database_error)?;
                        transaction.execute(
                            "INSERT INTO pages(id,position,title,url,pinned) VALUES(?1,?2,?3,?4,?5)",
                            params![id, next_position, tab.title, tab.url, tab.pinned],
                        ).map_err(database_error)?;
                        imported_ids.push(id.clone());
                        if first_imported_id.is_none() {
                            first_imported_id = Some(id);
                        }
                        next_position += 1;
                    }
                }
                if !imported_ids.is_empty() {
                    let stored: Option<String> = transaction.query_row("SELECT spaces FROM session_state WHERE singleton=1", [], |row| row.get(0)).map_err(database_error)?;
                    if let Some(stored) = stored {
                        let mut spaces: SpaceSession = serde_json::from_str(&stored).map_err(|error| format!("Invalid spaces: {error}"))?;
                        for id in imported_ids { spaces.membership.insert(id, spaces.active_space_id.clone()); }
                        let serialized = serde_json::to_string(&spaces).map_err(|error| error.to_string())?;
                        transaction.execute("UPDATE session_state SET spaces=?1 WHERE singleton=1", [serialized]).map_err(database_error)?;
                    }
                }
                if active_id.is_none() && first_imported_id.is_some() {
                    transaction
                        .execute(
                            "UPDATE session_state SET active_id=?1 WHERE singleton=1",
                            params![first_imported_id],
                        )
                        .map_err(database_error)?;
                }
            }
            Command::HistoryClear {} => {
                transaction
                    .execute("DELETE FROM visits", [])
                    .map_err(database_error)?;
            }
            Command::BookmarksClear {} => {
                transaction
                    .execute("DELETE FROM bookmarks", [])
                    .map_err(database_error)?;
            }
            Command::SiteZoomSet { host, factor, keep_actual_size } => {
                if is_actual_size(&factor) && !keep_actual_size {
                    transaction
                        .execute("DELETE FROM site_zoom WHERE host=?1", params![host])
                        .map_err(database_error)?;
                } else {
                    transaction.execute(
                        "INSERT INTO site_zoom(host,factor) VALUES(?1,?2) ON CONFLICT(host) DO UPDATE SET factor=excluded.factor",
                        params![host, factor],
                    ).map_err(database_error)?;
                }
            }
            Command::SitePermissionsSet {
                origin,
                camera,
                microphone,
            } => {
                if camera == "ask" && microphone == "ask" {
                    transaction
                        .execute(
                            "DELETE FROM site_permissions WHERE origin=?1",
                            params![origin],
                        )
                        .map_err(database_error)?;
                } else {
                    transaction.execute(
                        "INSERT INTO site_permissions(origin,camera,microphone) VALUES(?1,?2,?3) ON CONFLICT(origin) DO UPDATE SET camera=excluded.camera,microphone=excluded.microphone",
                        params![origin, camera, microphone],
                    ).map_err(database_error)?;
                }
            }
            Command::DownloadHistorySave { downloads } => {
                transaction
                    .execute("DELETE FROM download_history", [])
                    .map_err(database_error)?;
                let mut insert = transaction.prepare(
                    "INSERT INTO download_history(id,filename,destination_url,source_url,received_bytes,total_bytes,status,resume_key,updated_at)
                     VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9)",
                ).map_err(database_error)?;
                for download in downloads {
                    insert
                        .execute(params![
                            download.id,
                            download.filename,
                            download.destination_url,
                            download.source_url,
                            download.received_bytes,
                            download.total_bytes,
                            download.status,
                            download.resume_key,
                            download.updated_at
                        ])
                        .map_err(database_error)?;
                }
            }
        }
        // Read before commit so a failed snapshot also rolls back the mutation.
        let snapshot = Self::read_snapshot(&transaction)?;
        transaction.commit().map_err(database_error)?;
        Ok(snapshot)
    }

    fn read_snapshot(connection: &Connection) -> Result<Snapshot> {
        Self::read_snapshot_with_legacy_layout(connection, false)
    }

    fn read_snapshot_with_legacy_layout(
        connection: &Connection,
        restore_legacy_layout: bool,
    ) -> Result<Snapshot> {
        let pages = connection
            .prepare("SELECT id,title,url,pinned,scroll_x,scroll_y,pinned_url FROM pages ORDER BY position")
            .map_err(database_error)?
            .query_map([], |row| {
                let url = row.get::<_, String>(2)?;
                let pinned = row.get(3)?;
                let stored_pinned_url = row.get::<_, Option<String>>(6).ok().flatten();
                let pinned_url = pinned_url(pinned, stored_pinned_url.as_deref(), &url).map(str::to_owned);
                // Scroll metadata is optional recovery data: a corrupt type,
                // partial pair, or stale unsupported URL must not hide a tab.
                let scroll_position = row
                    .get::<_, Option<f64>>(4)
                    .ok()
                    .flatten()
                    .zip(row.get::<_, Option<f64>>(5).ok().flatten())
                    .map(|(x, y)| ScrollPosition { x, y })
                    .filter(|position| validate_scroll_position(position, &url).is_ok());
                Ok(PageRecord {
                    id: row.get(0)?,
                    title: row.get(1)?,
                    url,
                    pinned,
                    pinned_url,
                    scroll_position,
                })
            })
            .map_err(database_error)?
            .collect::<std::result::Result<Vec<_>, _>>()
            .map_err(database_error)?;
        let (active_id, serialized_layout, serialized_groups): (
            Option<String>,
            Option<String>,
            Option<String>,
        ) = connection
            .query_row(
                "SELECT active_id,split_layout,split_groups FROM session_state WHERE singleton=1",
                [],
                |row| {
                    Ok((
                        row.get(0)?,
                        row.get_ref(1)?.as_str().ok().map(str::to_owned),
                        row.get_ref(2)?.as_str().ok().map(str::to_owned),
                    ))
                },
            )
            .map_err(database_error)?;
        validate_session(&pages, active_id.as_deref())?;
        // Geometry is optional recovery data. Corrupt or stale geometry must not
        // make an otherwise valid tab session unavailable, or rewrite its blob.
        let split_groups = if restore_legacy_layout {
            let layout = serialized_layout
                .and_then(|value| serde_json::from_str::<SplitLayout>(&value).ok())
                .filter(|layout| {
                    validate_split_layout(layout, &pages, active_id.as_deref()).is_ok()
                });
            legacy_split_groups(layout, &pages, active_id.as_deref())
        } else {
            recover_split_groups(serialized_groups.as_deref(), &pages)
        };
        let split_layout = active_split_layout(&split_groups, active_id.as_deref());
        let (serialized_spaces, colors): (Option<String>, Option<String>) = connection.query_row(
            "SELECT spaces,space_colors FROM session_state WHERE singleton=1", [],
            |row| Ok((row.get(0)?, row.get(1).ok().flatten())),
        ).map_err(database_error)?;
        let mut spaces: Option<SpaceSession> = serialized_spaces
            .map(|value| serde_json::from_str(&value).map_err(|error| format!("Invalid spaces: {error}")))
            .transpose()?;
        if let Some(session) = &mut spaces {
            validate_spaces(session, &pages, active_id.as_deref(), &split_groups)?;
            // Optional metadata must never prevent recovery of the base session.
            // A different color selected by an older version takes precedence.
            if let Some(colors) = colors.and_then(|raw| serde_json::from_str::<BTreeMap<String, usize>>(&raw).ok()) {
                for space in &mut session.spaces {
                    if let (LEGACY_SPACE_COLOR, Some(&color @ (6 | 7))) = (space.color, colors.get(&space.id)) {
                        space.color = color;
                    }
                }
            }
        }
        let bookmarks = connection
            .prepare("SELECT id,title,url FROM bookmarks ORDER BY sequence DESC")
            .map_err(database_error)?
            .query_map([], |row| {
                Ok(Bookmark {
                    id: row.get(0)?,
                    title: row.get(1)?,
                    url: row.get(2)?,
                })
            })
            .map_err(database_error)?
            .collect::<std::result::Result<Vec<_>, _>>()
            .map_err(database_error)?;
        let home_sites = connection.prepare("SELECT id,title,url FROM home_sites ORDER BY sequence")
            .map_err(database_error)?
            .query_map([], |row| Ok(Bookmark { id: row.get(0)?, title: row.get(1)?, url: row.get(2)? }))
            .map_err(database_error)?
            .collect::<std::result::Result<Vec<_>, _>>().map_err(database_error)?;
        let history: Vec<Visit> = connection
            .prepare("SELECT id,substr(title,1,?1),url,visited_at FROM visits
                WHERE length(CAST(url AS BLOB)) <= ?2 ORDER BY visited_at DESC,sequence DESC LIMIT 500")
            .map_err(database_error)?
            .query_map(params![MAX_VISIT_TITLE_SCALARS as i64, MAX_VISIT_URL_BYTES as i64], |row| {
                Ok(Visit {
                    id: row.get(0)?,
                    title: row.get(1)?,
                    url: row.get(2)?,
                    visited_at: row.get(3)?,
                })
            })
            .map_err(database_error)?
            .collect::<std::result::Result<Vec<_>, _>>()
            .map_err(database_error)?;
        if history
            .iter()
            .any(|visit| !visit.visited_at.is_finite() || visit.visited_at < 0.0)
        {
            return Err("Database contains an invalid visit timestamp".into());
        }
        let (mut preferences, block_ads, serialized_exceptions, serialized_appearance, appearance_extras) = connection
            .query_row(
                "SELECT theme,search_engine,motion_duration,palette,language,block_ads,ad_block_exceptions,home_background,download_directory,ask_download_location,confirm_before_quitting,appearance,appearance_extras FROM preferences WHERE singleton=1",
                [],
                |row| {
                    Ok((Preferences {
                        theme: row.get(0)?,
                        search_engine: row.get(1)?,
                        motion_duration: row.get(2)?,
                        palette: row.get(3)?,
                        home_background: row.get(7)?,
                        language: row.get(4)?,
                        block_ads: false,
                        ad_block_exceptions: Vec::new(),
                        download_directory: row.get(8)?,
                        ask_download_location: row.get(9)?,
                        confirm_before_quitting: row.get(10)?,
                        appearance: None,
                    }, row.get::<_, i64>(5)?, row.get::<_, String>(6)?, row.get::<_, Option<String>>(11)?, row.get::<_, Option<String>>(12)?))
                },
            )
            .map_err(database_error)?;
        if !matches!(block_ads, 0 | 1) {
            return Err("Database contains an invalid ad blocker state".into());
        }
        preferences.block_ads = block_ads == 1;
        preferences.appearance = serialized_appearance.as_deref()
            .map(|raw| read_appearance(raw, appearance_extras.as_deref(), &preferences.home_background))
            .transpose()?;
        preferences.ad_block_exceptions = serde_json::from_str(&serialized_exceptions)
            .map_err(|error| format!("Database contains invalid ad blocker exceptions: {error}"))?;
        validate_preferences(&preferences)?;
        let setup_completed: i64 = connection
            .query_row(
                "SELECT setup_completed FROM app_state WHERE singleton=1",
                [],
                |row| row.get(0),
            )
            .map_err(database_error)?;
        if !matches!(setup_completed, 0 | 1) {
            return Err("Database contains an invalid setup state".into());
        }
        let site_zoom = connection
            .prepare("SELECT host,factor FROM site_zoom")
            .map_err(database_error)?
            .query_map([], |row| {
                Ok((row.get::<_, String>(0)?, row.get::<_, f64>(1)?))
            })
            .map_err(database_error)?
            .collect::<std::result::Result<BTreeMap<_, _>, _>>()
            .map_err(database_error)?;
        for (host, factor) in &site_zoom {
            if normalize_zoom_host(host)? != *host {
                return Err("Database contains an invalid site zoom setting".into());
            }
            validate_zoom_factor(*factor)?;
        }
        let site_permissions = connection
            .prepare("SELECT origin,camera,microphone FROM site_permissions")
            .map_err(database_error)?
            .query_map([], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    SitePermissions {
                        camera: row.get(1)?,
                        microphone: row.get(2)?,
                    },
                ))
            })
            .map_err(database_error)?
            .collect::<std::result::Result<BTreeMap<_, _>, _>>()
            .map_err(database_error)?;
        for (origin, permissions) in &site_permissions {
            if normalize_site_origin(origin)? != *origin
                || (permissions.camera == "ask" && permissions.microphone == "ask")
            {
                return Err("Database contains an invalid site permission setting".into());
            }
            validate_permission_choice(&permissions.camera)?;
            validate_permission_choice(&permissions.microphone)?;
        }
        // Downloads are optional recovery metadata. Preserve damaged rows and
        // keep valid browser/profile state available even if the metadata table
        // itself is damaged. Only a successful explicit save replaces history.
        let (downloads, download_history_damaged) =
            read_download_history(connection).unwrap_or_else(|_| (Vec::new(), true));
        Ok(Snapshot {
            pages,
            active_id,
            split_layout,
            split_groups,
            spaces,
            bookmarks,
            home_sites,
            history,
            preferences,
            setup_completed: setup_completed == 1,
            site_zoom,
            site_permissions,
            downloads,
            download_history_damaged,
        })
    }
}
