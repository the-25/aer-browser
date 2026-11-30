import Foundation

@main struct LocalizationTests {
    static func main() throws {
        let legacy = try JSONDecoder().decode(Preferences.self, from: Data(#"{"theme":"dark","searchEngine":"yandex","motionDuration":0.4,"palette":"graphite"}"#.utf8))
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as! [String: Any]
        try require(object["language"] as? String == "en", "legacy preferences default to English and encode that preference")
        let russian = Preferences(theme: "dark", searchEngine: "yandex", palette: "graphite", language: "ru")
        try require(try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(russian)) == russian, "Russian survives Codable round trip")
        for value in [#""de""#, #""RU""#, "7"] {
            do {
                _ = try JSONDecoder().decode(Preferences.self, from: Data((#"{"theme":"light","searchEngine":"google","motionDuration":0.24,"language": "# + value + "}").utf8))
                throw TestFailure(description: "Malformed language must fail to decode")
            } catch is DecodingError { }
        }
        AerL10n.language = "en"
        try require(AerL10n.string("Search") == "Search", "default language is English independently of macOS")
        try require(AerText.search == "Search" && AerKeyboardShortcuts.sections[0].title == "Navigation", "UI copy starts in English")
        AerL10n.language = "ru"
        try require(AerL10n.string("Search") == "Поиск", "language switches immediately")
        try require(AerText.search == "Поиск" && AerKeyboardShortcuts.sections[0].title == "Навигация", "UI constants and shortcut sections never cache the previous language")
        try require(AerPaletteStyle.sage.title == "Шалфейная", "palette names follow app language")
        try require(AddressError.invalid.errorDescription == "Проверьте адрес сайта.", "app-owned address errors use selected language")
        try require(AerL10n.format("Step %d of %d: %@", 3, 3, AerL10n.string("Import")) == "Шаг 3 из 3: Импорт", "formatted copy preserves values and translates labels")
        try require(AerL10n.format("Imported %d visits and %d saved sites.", 5, 3) == "Импортировано посещений: 5, сохранённых сайтов: 3.", "import result counts retain their values")
        try require(AerL10n.string("A user's website title") == "A user's website title", "unrecognized website/user content remains untouched")
        AerL10n.language = "en"
        try require(AerL10n.string("Search") == "Search", "switching back restores English immediately")
        try require(AerText.search == "Search" && AerKeyboardShortcuts.sections[0].title == "Navigation", "computed UI copy switches back to English")
        print("PASS: language legacy decoding, validation, Codable round trip, immediate copy and formatted values")
    }
}
