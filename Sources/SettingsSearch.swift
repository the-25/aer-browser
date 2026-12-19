import Foundation

struct SettingsSearchEntry: Identifiable {
    let section: SettingsSection
    let titleKey: String
    var anchor: String? = nil
    var keywords = ""
    var regularOnly = false
    var shortcutKeys: String? = nil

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
    #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
    static let tabStripVisibility = SettingsSearchEntry(
        section: .search, titleKey: HomeChromeItem.tabs.titleKey, anchor: "home-tabs",
        keywords: "open tabs открытые вкладки hide tab strip tab bar скрыть полосу вкладок",
        regularOnly: true
    )
    #endif

    static func results(for query: String, isPrivate: Bool, hasExtensions: Bool = false, hasCustomSpaces: Bool = false,
                        shortcutOverrides: [String: String]? = nil) -> [SettingsSearchEntry] {
        let terms = words(query)
        guard !terms.isEmpty else { return [] }
        let sections = SettingsSection.available(isPrivate: isPrivate, hasExtensions: hasExtensions)
        var options = entries + homeEntries(hasCustomSpaces: hasCustomSpaces)
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
        options.append(.init(section: .tabs, titleKey: "Trackpad gestures", anchor: "trackpad-gestures",
                             keywords: "trackpad gesture two fingers pinch tab overview жесты трекпада щипок сведение двух пальцев обзор вкладок"))
        #endif
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW
        options.append(.init(section: .tabs, titleKey: "Soften the toolbar edge", anchor: "soften-toolbar-edge",
                             keywords: "blend blur border seam граница размытие стык край", regularOnly: true))
        #endif
        if hasCustomSpaces { options += spaceEntries }
        options += shortcutEntries(overrides: shortcutOverrides)
        let candidates = sections.map {
            SettingsSearchEntry(section: $0, titleKey: $0.titleKey, keywords: sectionKeywords[$0] ?? "")
        } + options.filter { sections.contains($0.section) && !(isPrivate && $0.regularOnly) }
        return candidates.enumerated().compactMap { index, entry in
            entry.rank(for: terms).map { (rank: $0, index: index, entry: entry) }
        }
        .sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }
        .map(\.entry)
    }

    fileprivate static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US"))
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
    }

    private static let sectionKeywords: [SettingsSection: String] = [
        .appearance: "theme colors тема цвета",
        .glass: "стекло стеклянный прозрачность материал",
        .tabs: "tab вкладка вкладок toolbar тулбар",
        .spaces: "manage edit rename reorder delete управление изменить переименовать порядок сортировать удалить",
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
        .init(section: .general, titleKey: "Open downloads in", anchor: "downloads-presentation",
              keywords: "download history separate tab compact panel история загрузок отдельная вкладка компактная панель", regularOnly: true),
        .init(section: .general, titleKey: "Show the downloads button", anchor: "download-button-visibility", keywords: "hide visibility кнопка скрыть видимость", regularOnly: true),
        .init(section: .general, titleKey: "Show the downloads button on new tabs", anchor: "new-tab-download-button",
              keywords: "кнопка", regularOnly: true),
        .init(section: .passwords, titleKey: "Saved logins", anchor: "saved-logins", keywords: "password manager keychain менеджер паролей связка ключей", regularOnly: true),
        .init(section: .passwords, titleKey: "Offer to save passwords", anchor: "password-saving", keywords: "saving credentials сохранение паролей", regularOnly: true),
        .init(section: .passwords, titleKey: "Offer password autofill", anchor: "password-filling", keywords: "fill login автозаполнение паролей", regularOnly: true),
        .init(section: .passwords, titleKey: "Confirm password autofill", anchor: "password-confirmation",
              keywords: "touch id fingerprint biometrics биометрия отпечаток пальца подтверждать автозаполнение", regularOnly: true),
        .init(section: .passwords, titleKey: "Password save exceptions", anchor: "password-save-exceptions", keywords: "never ask site исключения не спрашивать", regularOnly: true),

        .init(section: .glass, titleKey: "Glass intensity", anchor: "glass-strength",
              keywords: "slider toolbar buttons search field address bar ползунок прозрачность стеклянные кнопки панели строка поиска адресная"),
        .init(section: .glass, titleKey: "Glass in Settings", anchor: "settings-glass", keywords: "sidebar menu боковая панель меню"),
        .init(section: .appearance, titleKey: "Start page background", anchor: "home-background", keywords: "presets background winter holiday pearl polar night scarlet ribbon готовые фоны обои зима зимние новогодние жемчуг полярная ночь алая лента", regularOnly: true),
        .init(section: .appearance, titleKey: "My wallpapers", anchor: "home-wallpapers", keywords: "wallpaper add remove image обои добавить удалить изображение", regularOnly: true),
        .init(section: .appearance, titleKey: "Sidebar on custom wallpapers", anchor: "home-photo-sidebar-style",
              keywords: "liquid glass transparent sidebar photo боковая панель прозрачность стекло фотографии", regularOnly: true),
        .init(section: .appearance, titleKey: "Color and gradient", anchor: "home-colors", keywords: "custom color gradient solid свой цвет градиент однотонный", regularOnly: true),
        .init(section: .appearance, titleKey: "Darken light pages", anchor: "darken-light-pages", keywords: "dark mode тёмная тема"),
        .init(section: .appearance, titleKey: "Default page zoom", anchor: "default-page-zoom", keywords: "scale size масштаб размер страницы"),
        .init(section: .appearance, titleKey: "Interface animations", anchor: "interface-animations",
              keywords: "toolbar hover press анимация кнопки панели наведение нажатие"),
        .init(section: .appearance, titleKey: "Save power in Low Power Mode", anchor: "save-power", keywords: "battery energy батарея энергосбережение"),

        .init(section: .tabs, titleKey: "New tab position", anchor: "new-tab-position", keywords: "open новая вкладка открытие"),
        .init(section: .tabs, titleKey: "Load background tabs on selection", anchor: "load-background-tabs-on-selection",
              keywords: "lazy load deferred background command click middle фоновые отложенная загрузка средняя кнопка"),
        .init(section: .tabs, titleKey: "After closing the active tab", anchor: "close-tab-selection", keywords: "previous recent закрытие последняя просмотренная"),
        .init(section: .tabs, titleKey: "Open a new tab when closing the last regular tab", anchor: "new-tab-after-last", keywords: "closing pinned закрытие закреплённые"),
        .init(section: .tabs, titleKey: "Tab position", anchor: "tab-layout", keywords: "layout sidebar раскладка слева справа"),
        .init(section: .tabs, titleKey: "Move toolbar buttons with tabs", anchor: "toolbar-with-tabs", keywords: "dock sidebar left right toolbar панель кнопки перенести слева справа"),
        .init(section: .tabs, titleKey: "Tab density", anchor: "tab-density", keywords: "compact height компактные высота"),
        .init(section: .tabs, titleKey: "Put inactive tabs to sleep", anchor: "tab-sleep-interval", keywords: "memory timeout память интервал сон усыплять"),
        .init(section: .tabs, titleKey: "Dim sleeping tabs", anchor: "dim-sleeping-tabs", keywords: "opacity сон приглушение спящие"),
        .init(section: .tabs, titleKey: "Close unused tabs", anchor: "tab-auto-close-interval", keywords: "auto close idle автозакрытие неактивные вкладки", regularOnly: true),
        .init(section: .tabs, titleKey: "Sites that stay awake", anchor: "tab-sleep-exceptions", keywords: "tab sleep exclusions память исключения сон"),
        .init(section: .tabs, titleKey: "Show tab numbers while holding ⌘", anchor: "show-tab-numbers", keywords: "command shortcut numbers номера цифры"),
        .init(section: .tabs, titleKey: "Show domain on active tab", anchor: "active-tab-domain", keywords: "active tab domain address title hover домен активной вкладки адрес заголовок наведение"),
        .init(section: .tabs, titleKey: "Show unread count on pinned tabs", anchor: "pinned-unread-count", keywords: "unread count badge pin счетчик счётчик непрочитанных закрепления сообщения"),
        .init(section: .tabs, titleKey: "Navigation buttons on the left", anchor: "navigation-left", keywords: "back forward reload назад вперёд обновить"),
        .init(section: .tabs, titleKey: "Always show the top tab bar", anchor: "always-show-tabs", keywords: "always show tabs всегда показывать вкладки"),
        .init(section: .tabs, titleKey: "Tab icons", anchor: "tab-icons", keywords: "favicon letters фавикон буквы"),
        .init(section: .tabs, titleKey: "Show reading progress", anchor: "reading-progress", keywords: "scroll прокрутка"),
        .init(section: .tabs, titleKey: "Animate tab presses", anchor: "tab-press-effect"),

        .init(section: .spaces, titleKey: "Ask which space to use for external links", anchor: "ask-external-link-space",
              keywords: "prompt routing chooser выбор запрос спрашивать ссылки других приложений", regularOnly: true),
        .init(section: .spaces, titleKey: "Create Space…", anchor: "create-space",
              keywords: "add new spaces добавить новое пространства", regularOnly: true),
        .init(section: .search, titleKey: "Search engine", anchor: "search-engine", keywords: "Google Yandex гугл яндекс поисковик"),
        .init(section: .search, titleKey: "Toolbar and new tab controls", anchor: "home-controls", keywords: "new tab controls bookmarks hide toolbar minimal search field only элементы новой вкладки закладки скрыть панель только строка поиска", regularOnly: true),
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

    private static let spaceEntries: [SettingsSearchEntry] = [
        .init(section: .spaces, titleKey: "Show individual space buttons", anchor: "space-buttons",
              keywords: "spaces switcher quick switch toolbar пространства переключение панель", regularOnly: true),
        .init(section: .spaces, titleKey: "Show Spaces on new tabs", anchor: "spaces-on-new-tabs",
              keywords: "show switcher новая вкладка кнопка пространства", regularOnly: true),
        .init(section: .spaces, titleKey: "Open external links in spaces", anchor: "space-link-rules",
              keywords: "domain rules пространства правило домена маршрутизация", regularOnly: true)
    ]

    private static func homeEntries(hasCustomSpaces: Bool) -> [SettingsSearchEntry] {
        HomeChromeItem.available(hasCustomSpaces: hasCustomSpaces).map { item in
            #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
            if item == .tabs { return tabStripVisibility }
            #endif
            return SettingsSearchEntry(section: .search, titleKey: item.titleKey, anchor: "home-\(item.rawValue)",
                                keywords: "hide toolbar new tab скрыть панель новая вкладка" +
                                    (item == .bookmarksBar ? " bookmarks bar on new tabs панель закладок на новой вкладке" : ""),
                                regularOnly: true)
        }
    }
}
