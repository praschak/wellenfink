import AppKit
import Observation

/// SwiftUI uses the process language for the standard macOS commands. Keep the native
/// items (including their targets, validation and shortcuts) when the app language differs.
@MainActor
final class MainMenuLocalizer: NSObject {
    private var titles: [String: String] = [:]
    private var languageChanged = false
    private var scheduled = false
    private var applying = false

    func start() {
        let center = NotificationCenter.default
        for name in [NSMenu.didAddItemNotification, NSMenu.didChangeItemNotification] {
            center.addObserver(self, selector: #selector(menuChanged), name: name, object: nil)
        }
        center.addObserver(self, selector: #selector(schedule), name: NSApplication.didBecomeActiveNotification, object: nil)
        observeLanguage()
    }

    private func observeLanguage() {
        let code = withObservationTracking {
            AppLanguage.shared.code
        } onChange: { [weak self] in
            DispatchQueue.main.async { self?.observeLanguage() }
        }
        titles = Self.replacements(for: code)
        languageChanged = true
        schedule()
    }

    // SwiftUI can rebuild individual menus on focus changes. Recognize both the system
    // titles and a previous in-app translation using only the shipped menu catalog.
    static func replacements(for code: String, bundle: Bundle = .main) -> [String: String] {
        var tables: [String: [String: String]] = [:]
        for language in bundle.localizations {
            guard let url = bundle.resourceURL?.appendingPathComponent(language + ".lproj/Menus.strings"),
                  let data = try? Data(contentsOf: url),
                  let table = try? PropertyListDecoder().decode([String: String].self, from: data) else { continue }
            tables[language] = table
        }
        var result: [String: String] = [:]
        for table in tables.values {
            for (key, title) in table {
                let translated = tables[code]?[key] ?? key
                let source = title.replacingOccurrences(of: "%@", with: Product.name)
                let target = translated.replacingOccurrences(of: "%@", with: Product.name)
                result[source] = target
            }
        }
        return result
    }

    @objc private func menuChanged(_ notification: Notification) {
        guard !applying, !scheduled, var menu = notification.object as? NSMenu else { return }
        while let parent = menu.supermenu {
            if menu === NSApp.servicesMenu { return }
            menu = parent
        }
        if menu === NSApp.mainMenu { schedule() }
    }

    @objc private func schedule() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scheduled = false
            guard let menu = NSApp.mainMenu else { return }
            self.applying = true
            self.translate(menu)
            self.languageChanged = false
            self.applying = false
        }
    }

    private func translate(_ menu: NSMenu) {
        for item in menu.items where !item.isSeparatorItem {
            if let title = titles[item.title] {
                let changed = item.title != title
                if changed { item.title = title }
                if let submenu = item.submenu {
                    if submenu.title != title { submenu.title = title }
                } else if changed || languageChanged {
                    // SwiftUI can restore the system title before we see the language
                    // change. Refresh the spoken label independently of the title.
                    item.setAccessibilityTitle(title)
                    item.setAccessibilityLabel(title)
                }
            }
            if let submenu = item.submenu, submenu !== NSApp.servicesMenu {
                translate(submenu)
            }
        }
    }
}
