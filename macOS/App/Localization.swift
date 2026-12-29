import Foundation
import Observation

/// Each translation ships as a set of String Catalog tables in a language resource directory.
/// The English source text is also the fallback for individual missing translations.
@MainActor @Observable
final class AppLanguage {
    static let shared = AppLanguage()
    static let system = "system"
    static let preferenceKey = "interfaceLanguage"

    let languages: [String]
    private let defaults: UserDefaults
    private let bundles: [String: Bundle]
    private(set) var selection: String
    private(set) var code: String

    init(bundle: Bundle = .main, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        var resources: [String: Bundle] = [:]
        for id in bundle.localizations where id != "Base" {
            guard let path = bundle.path(forResource: id, ofType: "lproj"),
                  let localized = Bundle(path: path) else { continue }
            resources[id] = localized
        }
        bundles = resources
        languages = resources.keys.sorted()
        let saved = defaults.string(forKey: Self.preferenceKey) ?? Self.system
        let selection = languages.contains(saved) ? saved : Self.system
        self.selection = selection
        code = Self.resolve(selection, systemLanguage: Locale.preferredLanguages.first, available: languages)
    }

    static func resolve(_ selection: String, systemLanguage: String?, available: [String]) -> String {
        let requested = selection == system ? (systemLanguage ?? "en") : selection
        let language = Locale.Language(identifier: requested).languageCode
        let candidates = available.filter { Locale.Language(identifier: $0).languageCode == language }
        guard !candidates.isEmpty else { return "en" }
        return Bundle.preferredLocalizations(from: candidates, forPreferences: [requested]).first ?? "en"
    }

    func select(_ value: String) {
        selection = languages.contains(value) ? value : Self.system
        if selection == Self.system { defaults.removeObject(forKey: Self.preferenceKey) }
        else { defaults.set(selection, forKey: Self.preferenceKey) }
        refresh()
    }

    func refresh() {
        code = Self.resolve(selection, systemLanguage: Locale.preferredLanguages.first, available: languages)
    }

    func name(_ identifier: String) -> String {
        let locale = Locale(identifier: identifier)
        return locale.localizedString(forIdentifier: identifier) ?? identifier
    }

    func text(_ key: String, table: String, arguments: [String] = []) -> String {
        let translated = bundles[code]?.localizedString(forKey: key, value: key, table: table) ?? key
        guard !arguments.isEmpty else { return translated }
        return String(format: translated, arguments: arguments)
    }
}

@MainActor
enum L10n {
    static func common(_ key: String, _ values: String...) -> String {
        AppLanguage.shared.text(key, table: "Common", arguments: values)
    }
    static func settings(_ key: String, _ values: String...) -> String {
        AppLanguage.shared.text(key, table: "Settings", arguments: values)
    }
    static func files(_ key: String, _ values: String...) -> String {
        AppLanguage.shared.text(key, table: "Files", arguments: values)
    }
    static func radio(_ key: String, _ values: String...) -> String {
        AppLanguage.shared.text(key, table: "Radio", arguments: values)
    }
    static func error(_ key: String, _ values: String...) -> String {
        AppLanguage.shared.text(key, table: "Errors", arguments: values)
    }
    static func fileFailure(_ failure: any Error) -> String {
        switch failure {
        case NativeFileError.openFailed(let code):
            error("The audio file could not be opened natively (status %@).", String(code))
        case NativeFileError.readFailed(let code):
            error("The audio file could not be decoded natively (status %@).", String(code))
        case NativeFileError.converterFailed(let code):
            error("The native audio converter failed (status %@).", String(code))
        case NativeFileWriterError.validationFailed(let reason):
            error("The completed FLAC file is invalid: %@", reason)
        case NativeFileWriterError.finalizationFailed(let reason):
            error("The FLAC file could not be finalized: %@", reason)
        default: error(failure.localizedDescription)
        }
    }
    static func listeners(_ count: Int) -> String {
        count == 1 ? radio("1 listener") : radio("%@ listeners", String(count))
    }
}
