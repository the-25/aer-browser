import Foundation

@main
enum TabOverviewShortcutTests {
    static func main() throws {
        let id = AerKeyboardShortcuts.tabOverviewID
        let optionTab = AerKeyBinding("⌥Tab")
        let function = AerKeyBinding("F8")
        let next = AerKeyBinding("⌃Tab")
        let reserved = AerKeyBinding("⌘Tab")
        let original = AerKeyboardShortcuts.bindings(for: id, overrides: nil)
        let option = try AerKeyboardShortcuts.changing(id, to: optionTab, overrides: nil).get()
        let single = try AerKeyboardShortcuts.changing(id, to: function, overrides: option).get()
        guard original.first?.displayValue == "⇧⌘O",
              optionTab?.key == "tab", option[id] == "⌥tab",
              function?.displayValue == "F8", single[id] == "f8",
              reserved == nil, AerKeyBinding("a") == nil, AerKeyBinding("Tab") == nil,
              case .failure = AerKeyboardShortcuts.changing(id, to: next, overrides: nil),
              case .failure = AerKeyboardShortcuts.changing("search", to: function, overrides: nil)
        else {
            FileHandle.standardError.write(Data("FAIL: overview shortcut validation\n".utf8))
            exit(1)
        }
        print("PASS: overview default, Option+Tab, standalone function key, and reserved conflicts")
    }
}
