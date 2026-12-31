import Foundation

struct SettingsSearchEntry: Identifiable {
    let section: SettingsSection
    let titleKey: String
    var anchor: String? = nil
    var keywords = ""
    var regularOnly = false
    var shortcutKeys: String? = nil
    var advancedTabOption = false

    var id: String {
        guard let anchor else { return "section-\(section.rawValue)" }
        return shortcutKeys == nil ? anchor : "shortcut-\(anchor)"
    }
    var title: String { AerL10n.string(titleKey) }

    fileprivate func rank(for terms: [String]) -> Int? {
        let titles = [titleKey, AerL10n.translated(titleKey, language: "ru")].map(SettingsSearchIndex.words)
        if titles.contains(terms) { return 0 }
        let titleWords = titles.flatMap { $0 }
        if terms.allSatisfy({ term in titleWords.contains { $0.hasPrefix(term) } }) { return 1 }
        let context = titleWords + SettingsSearchIndex.words(keywords) + SettingsSearchIndex.words(section.titleKey)
            + SettingsSearchIndex.words(AerL10n.translated(section.titleKey, language: "ru"))
        return terms.allSatisfy { term in context.contains { $0.hasPrefix(term) } } ? 2 : nil
    }
}

enum SettingsSearchIndex {
    static let tabStripVisibility = SettingsSearchEntry(
        section: .search, titleKey: HomeChromeItem.tabs.titleKey, anchor: "home-tabs",
        keywords: "open tabs открытые вкладки hide tab strip tab bar скрыть полосу вкладок",
        regularOnly: true
    )

    static func results(for query: String, isPrivate: Bool, hasExtensions: Bool = false, hasCustomSpaces: Bool = false,
                        shortcutOverrides: [String: String]? = nil, tabLayout: TabLayout = .top) -> [SettingsSearchEntry] {
        let terms = words(query)
        guard !terms.isEmpty else { return [] }
        let sections = SettingsSection.available(isPrivate: isPrivate, hasExtensions: hasExtensions)
        let options = settingEntries(hasCustomSpaces: hasCustomSpaces, shortcutOverrides: shortcutOverrides, tabLayout: tabLayout)
        let candidates = sections.map {
            SettingsSearchEntry(section: $0, titleKey: $0.titleKey, keywords: sectionKeywords[$0] ?? "")
        } + options.filter { sections.contains($0.section) && !(isPrivate && $0.regularOnly) }
        return ranked(candidates, for: terms)
    }

    static func settingEntries(hasCustomSpaces: Bool, shortcutOverrides: [String: String]?,
                               tabLayout: TabLayout) -> [SettingsSearchEntry] {
        var options = entries + homeEntries(hasCustomSpaces: hasCustomSpaces)
        if tabLayout.hasResizableSidebar { options.removeAll { $0.anchor == "navigation-left" } }
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
        options += [
            .init(section: .island, titleKey: "Enable aer Island", anchor: "island-enabled", keywords: "островок dynamic island"),
            .init(section: .island, titleKey: "Open on hover", anchor: "island-hover"),
            .init(section: .island, titleKey: "Hover delay", anchor: "island-delay"),
            .init(section: .island, titleKey: "Island animations", anchor: "island-motion"),
            .init(section: .island, titleKey: "Temporary pocket", anchor: "island-pocket", keywords: "карман файлы перетаскивание files drag drop"),
            .init(section: .island, titleKey: "Music and media", anchor: "island-music", keywords: "player плеер"),
            .init(section: .island, titleKey: "Show on the aer home page", anchor: "island-show-on-home", keywords: "новая вкладка плеер островок new tab player"),
            .init(section: .island, titleKey: "Tint player with artwork", anchor: "island-tint", keywords: "обложка")
        ]
        #endif
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
        options.append(.init(section: .tabs, titleKey: "Trackpad gestures", anchor: "trackpad-gestures",
                             keywords: "trackpad gesture two fingers pinch tab overview жесты трекпада щипок сведение двух пальцев обзор вкладок"))
        #endif
        if !tabLayout.hasResizableSidebar {
            options.append(.init(section: .tabs, titleKey: "Soften the toolbar edge", anchor: "soften-toolbar-edge",
                                 keywords: "blend blur border seam граница размытие стык край", regularOnly: true, advancedTabOption: true))
        }
        if hasCustomSpaces { options += spaceEntries }
        return options + shortcutEntries(overrides: shortcutOverrides)
    }

    static func ranked(_ candidates: [SettingsSearchEntry], for terms: [String]) -> [SettingsSearchEntry] {
        candidates.enumerated().compactMap { index, entry in
            entry.rank(for: terms).map { (rank: $0, index: index, entry: entry) }
        }
        .sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }
        .map(\.entry)
    }

    static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US"))
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
    }

    private static let sectionKeywords: [SettingsSection: String] = [
        .appearance: "theme colors тема цвета",
        .activity: "visits days stats postcard certificate сертификат first flight итоги статистика посещения открытка первый полёт",
        .about: "version updates licenses версия обновления лицензии",
        .tabs: "tab вкладка вкладок toolbar тулбар",
        .spaces: "manage edit rename reorder delete emoji color icon значок эмодзи цвет управление изменить переименовать порядок сортировать удалить",
        .passwords: "logins keychain логин вход связка ключей",
        .extensions: "chrome web store add-ons расширение магазин",
        .shortcuts: "keyboard hotkeys горячие клавиши"
    ]

    private static let shortcutKeywords = [
        AerKeyboardShortcuts.reopenPageID: "restore вернуть восстановление",
        "new-page": "open create открыть создать",
        "find-page": "find text поиск текста искать",
        "tabs-activate": "switch переключить вкладку",
        "settings": "preferences параметры",
        "downloads": "download files скачать файлы скачанные загрузок"
    ]

    private static func shortcutEntries(overrides: [String: String]?) -> [SettingsSearchEntry] {
        AerKeyboardShortcuts.sections.flatMap(\.shortcuts).map { shortcut in
            SettingsSearchEntry(section: .shortcuts, titleKey: shortcut.actionKey, anchor: shortcut.id,
                                keywords: shortcutKeywords[shortcut.id] ?? "", regularOnly: shortcut.id == "history",
                                shortcutKeys: AerKeyboardShortcuts.displayKeys(for: shortcut.id, overrides: overrides))
        }
    }

    private static let entries: [SettingsSearchEntry] = [
        .init(section: .general, titleKey: "Let it snow", anchor: "winter-snow", keywords: "зима снег winter", regularOnly: true),
        .init(section: .general, titleKey: "String lights", anchor: "winter-garland",
              keywords: "зима гирлянда огоньки лампочки winter garland", regularOnly: true),
        .init(section: .general, titleKey: "Default browser", anchor: "default-browser", regularOnly: true),
        .init(section: .general, titleKey: "Language", anchor: "language", keywords: "English русский перевод", regularOnly: true),
        .init(section: .general, titleKey: "Confirm before quitting", anchor: "confirm-quit", keywords: "exit выход", regularOnly: true),
        .init(section: .general, titleKey: "Save downloads to", anchor: "download-directory", keywords: "folder папка загрузки скачивание", regularOnly: true),
        .init(section: .general, titleKey: "Ask where to save each file", anchor: "ask-download-location", keywords: "downloads загрузки скачивание", regularOnly: true),
        .init(section: .general, titleKey: "Downloads", anchor: "downloads", keywords: "скачивание", regularOnly: true),
        .init(section: .general, titleKey: "Import from another browser…", anchor: "import",
              keywords: "import transfer bookmarks history passwords перенос импорт закладки история пароли", regularOnly: true),
        .init(section: .general, titleKey: "Download controls", anchor: "download-controls", regularOnly: true),
        .init(section: .general, titleKey: "Open downloads in", anchor: "downloads-presentation",
              keywords: "download history separate tab compact panel история загрузок отдельная вкладка компактная панель", regularOnly: true),
        .init(section: .general, titleKey: "Show the downloads button", anchor: "download-button-visibility", keywords: "hide visibility кнопка скрыть видимость", regularOnly: true),
        .init(section: .general, titleKey: "Enable the downloads button", anchor: "new-tab-download-button",
              keywords: "кнопка", regularOnly: true),
        .init(section: .passwords, titleKey: "Saved logins", anchor: "saved-logins", keywords: "password manager keychain менеджер паролей связка ключей", regularOnly: true),
        .init(section: .passwords, titleKey: "Offer to save passwords", anchor: "password-saving", keywords: "saving credentials сохранение паролей", regularOnly: true),
        .init(section: .passwords, titleKey: "Offer password autofill", anchor: "password-filling", keywords: "fill login автозаполнение паролей", regularOnly: true),
        .init(section: .passwords, titleKey: "Confirm password autofill", anchor: "password-confirmation",
              keywords: "touch id fingerprint biometrics биометрия отпечаток пальца подтверждать автозаполнение", regularOnly: true),
        .init(section: .passwords, titleKey: "Password save exceptions", anchor: "password-save-exceptions", keywords: "never ask site исключения не спрашивать", regularOnly: true),

        .init(section: .appearance, titleKey: "App icon", anchor: "app-icon",
              keywords: "dock bird avatar logo color значок аватар логотип птица цвет", regularOnly: true),
        .init(section: .appearance, titleKey: "Theme", anchor: "theme",
              keywords: "dark light system тёмная темная светлая системная", regularOnly: true),
        .init(section: .appearance, titleKey: "Liquid Glass", anchor: "glass-surfaces",
              keywords: "стекло стеклянный прозрачность материал"),
        .init(section: .appearance, titleKey: "Glass style", anchor: "glass-style",
              keywords: "liquid frosted matte матовый матовое стиль стекла"),
        .init(section: .appearance, titleKey: "Glass intensity", anchor: "glass-strength",
              keywords: "liquid slider toolbar buttons search field address bar ползунок прозрачность стеклянные кнопки панели строка поиска адресная"),
        .init(section: .appearance, titleKey: "Adaptive Liquid Glass", anchor: "adaptive-glass",
              keywords: "site color tint toolbar sidebar адаптивное стекло цвет сайта оттенок панели", regularOnly: true),
        .init(section: .appearance, titleKey: "Glass in Settings", anchor: "settings-glass", keywords: "liquid sidebar menu боковая панель меню"),
        .init(section: .appearance, titleKey: "Start page background", anchor: "home-background", keywords: "presets background aer automatic subtle colorful snowflake bird silhouette palette side left right птица силуэт палитра сторона слева справа winter holiday иконка сдержанный авто цветной снежинка готовые фоны обои зима зимние новогодние", regularOnly: true),
        .init(section: .appearance, titleKey: "My wallpapers", anchor: "home-wallpapers", keywords: "wallpaper add remove image live video mp4 mov gif zoom scale масштаб обои живые видео добавить удалить изображение", regularOnly: true),
        .init(section: .appearance, titleKey: "Wallpaper transparency", anchor: "wallpaper-transparency",
              keywords: "liquid glass opacity background slider прозрачность обоев фон стекло ползунок", regularOnly: true),
        .init(section: .appearance, titleKey: "Sidebar on custom wallpapers", anchor: "home-photo-sidebar-style",
              keywords: "liquid glass transparent sidebar photo боковая панель прозрачность стекло фотографии", regularOnly: true),
        .init(section: .appearance, titleKey: "Color and gradient", anchor: "home-colors", keywords: "custom color gradient solid свой цвет градиент однотонный", regularOnly: true),
        .init(section: .appearance, titleKey: "Darken light pages", anchor: "darken-light-pages", keywords: "dark mode тёмная тема"),
        .init(section: .appearance, titleKey: "Default page zoom", anchor: "default-page-zoom", keywords: "scale size масштаб размер страницы"),
        .init(section: .appearance, titleKey: "Interface animations", anchor: "interface-animations",
              keywords: "toolbar hover press анимация кнопки панели наведение нажатие"),
        .init(section: .appearance, titleKey: "Save power in Low Power Mode", anchor: "save-power", keywords: "battery energy батарея энергосбережение"),

        .init(section: .tabs, titleKey: "Advanced", anchor: "tabs-advanced", keywords: "more дополнительные", advancedTabOption: true),
        .init(section: .tabs, titleKey: "New tab position", anchor: "new-tab-position", keywords: "open новая вкладка открытие"),
        .init(section: .tabs, titleKey: "Load background tabs on selection", anchor: "load-background-tabs-on-selection",
              keywords: "lazy load deferred background command click middle фоновые отложенная загрузка средняя кнопка", advancedTabOption: true),
        .init(section: .tabs, titleKey: "After closing the active tab", anchor: "close-tab-selection", keywords: "previous recent закрытие последняя просмотренная"),
        .init(section: .tabs, titleKey: "Open a new tab when closing the last regular tab", anchor: "new-tab-after-last", keywords: "closing pinned закрытие закреплённые", advancedTabOption: true),
        .init(section: .tabs, titleKey: "Icon sidebar position", anchor: "icon-side", keywords: "icons only left right только значки слева справа"),
        .init(section: .tabs, titleKey: "Tab position", anchor: "tab-layout", keywords: "layout sidebar раскладка положение слева справа значки сверху"),
        .init(section: .tabs, titleKey: "Tab density", anchor: "tab-density", keywords: "compact height компактные высота"),
        .init(section: .tabs, titleKey: "Put inactive tabs to sleep", anchor: "tab-sleep-interval", keywords: "memory timeout память интервал сон усыплять", advancedTabOption: true),
        .init(section: .tabs, titleKey: "Dim sleeping tabs", anchor: "dim-sleeping-tabs", keywords: "opacity сон приглушение спящие", advancedTabOption: true),
        .init(section: .tabs, titleKey: "Close unused tabs", anchor: "tab-auto-close-interval", keywords: "auto close idle автозакрытие неактивные вкладки", regularOnly: true, advancedTabOption: true),
        .init(section: .tabs, titleKey: "Sites that stay awake", anchor: "tab-sleep-exceptions", keywords: "tab sleep exclusions память исключения сон", advancedTabOption: true),
        .init(section: .tabs, titleKey: "Show tab numbers while holding ⌘", anchor: "show-tab-numbers", keywords: "command shortcut numbers номера цифры", advancedTabOption: true),
        .init(section: .tabs, titleKey: "Show domain on active tab", anchor: "active-tab-domain", keywords: "active tab domain address title hover домен активной вкладки адрес заголовок наведение", advancedTabOption: true),
        .init(section: .tabs, titleKey: "Show unread count on pinned tabs", anchor: "pinned-unread-count", keywords: "unread count badge pin счетчик счётчик непрочитанных закрепления сообщения", advancedTabOption: true),
        .init(section: .tabs, titleKey: "Window material", anchor: "sidebar-material", keywords: "glass frosted liquid стекло матовый материал"),
        .init(section: .tabs, titleKey: "Sidebar transparency", anchor: "sidebar-transparency", keywords: "opacity intensity прозрачность стекло"),
        .init(section: .tabs, titleKey: "Auto-hide sidebar", anchor: "sidebar-auto-hide", keywords: "overlay pin hover наведение край скрывать закрепить"),
        .init(section: .tabs, titleKey: "Reveal delay", anchor: "sidebar-reveal", keywords: "hover delay появление задержка"),
        .init(section: .tabs, titleKey: "Hide delay", anchor: "sidebar-hide", keywords: "hide delay скрытие задержка"),
        .init(section: .tabs, titleKey: "Navigation buttons on the left", anchor: "navigation-left", keywords: "back forward reload назад вперёд обновить", advancedTabOption: true),
        .init(section: .tabs, titleKey: "Always show the top tab bar", anchor: "always-show-tabs", keywords: "always show tabs всегда показывать вкладки", advancedTabOption: true),
        .init(section: .tabs, titleKey: "Tab icons", anchor: "tab-icons", keywords: "favicon letters фавикон буквы"),
        .init(section: .tabs, titleKey: "Show reading progress", anchor: "reading-progress", keywords: "scroll прокрутка", advancedTabOption: true),

        .init(section: .spaces, titleKey: "Ask which space to use for external links", anchor: "ask-external-link-space",
              keywords: "prompt routing chooser выбор запрос спрашивать ссылки других приложений", regularOnly: true),
        .init(section: .spaces, titleKey: "Create Space…", anchor: "create-space",
              keywords: "add new spaces добавить новое пространства", regularOnly: true),
        .init(section: .search, titleKey: "Search engine", anchor: "search-engine", keywords: "Google Yandex гугл яндекс поисковик"),
        .init(section: .search, titleKey: "Browser controls", anchor: "home-controls", keywords: "hide toolbar minimal search field only скрыть панель только строка поиска", regularOnly: true),
        .init(section: .search, titleKey: "Show the aer. logo", anchor: "home-logo", keywords: "логотип", regularOnly: true),
        .init(section: .search, titleKey: "Settings button when new tab controls are hidden", anchor: "home-settings-button",
              keywords: "gear шестерёнка шестеренка", regularOnly: true),
        .init(section: .search, titleKey: "Site information button in the address bar", anchor: "address-site-information",
              keywords: "site controls domain permissions домен разрешения сайта", regularOnly: true),
        .init(section: .search, titleKey: "Always show the address bar", anchor: "always-show-address-bar",
              keywords: "url hostname omnibox full path permanent адресная строка полный адрес постоянная", regularOnly: true),
        .init(section: .search, titleKey: "Animate search field movement", anchor: "search-field-motion", regularOnly: true),

        .init(section: .websites, titleKey: "Block ads and trackers", anchor: "content-blocking", keywords: "adblock реклама трекеры"),
        .init(section: .websites, titleKey: "Site permissions", anchor: "site-permissions", keywords: "camera microphone location камера микрофон геолокация"),
        .init(section: .websites, titleKey: "Website data", anchor: "website-data", keywords: "cookies cache куки кеш кэш очистка"),
        .init(section: .websites, titleKey: "Location", anchor: "location", keywords: "macOS privacy system конфиденциальность")
    ]

    static let spaceWallpaper = SettingsSearchEntry(
        section: .appearance, titleKey: "Space wallpaper", anchor: "space-wallpaper",
        keywords: "spaces shared individual background обои пространств общие свои фон", regularOnly: true
    )

    private static let spaceEntries: [SettingsSearchEntry] = [
        spaceWallpaper,
        .init(section: .spaces, titleKey: "Show individual space buttons", anchor: "space-buttons",
              keywords: "spaces switcher quick switch toolbar пространства переключение панель", regularOnly: true),
        .init(section: .spaces, titleKey: "Show Spaces in the toolbar", anchor: "spaces-on-new-tabs",
              keywords: "show switcher новая вкладка кнопка пространства", regularOnly: true),
        .init(section: .spaces, titleKey: "Open external links in spaces", anchor: "space-link-rules",
              keywords: "domain rules пространства правило домена маршрутизация", regularOnly: true)
    ]

    private static func homeEntries(hasCustomSpaces: Bool) -> [SettingsSearchEntry] {
        HomeChromeItem.available(hasCustomSpaces: hasCustomSpaces).map { item in
            if item == .tabs { return tabStripVisibility }
            if item == .bookmarksBar {
                return SettingsSearchEntry(section: .search, titleKey: item.titleKey, anchor: "home-bookmarksBar",
                                           keywords: "bookmarks bar on new tabs панель закладок на новой вкладке", regularOnly: true)
            }
            return SettingsSearchEntry(section: .search, titleKey: item.titleKey, anchor: "home-\(item.rawValue)",
                                       keywords: "hide toolbar new tab скрыть панель новая вкладка", regularOnly: true)
        }
    }
}
