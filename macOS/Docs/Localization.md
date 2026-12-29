# Translating Wellenfink

Xcode builds the String Catalogs in `Resources/Localization` into localized resources. English is the development language. The picker in Settings → General lists each bundled localization in its own language. System Language follows the first preferred language, including regional variants. An unsupported system language falls back to English. The app saves explicit selections under `interfaceLanguage`. Selecting System Language removes that override.

## Adding a language

1. Open the project in Xcode and add the language to the localization settings. Translate the catalogs with the String Catalog editor, or use Xcode’s localization export and import workflow.
2. Translate **Common** for shared actions, **Radio** for station controls, diagnostics and preview, **Files** for conversion, **Settings** for preferences, **Menus** for standard macOS menu commands, **Errors** for app-owned messages and **InfoPlist** for the local network permission prompt. Keep the English source keys stable. Keep each `%@` substitution, using positional substitutions when a sentence needs a different order.
3. Run `python3 Tools/generate_xcodeproj.py` from the macOS directory. The generator discovers catalogs and regions. Verify the new language in the picker, check the compact window and test switching back to System Language.
4. Run the native language tests and the UI language picker test. Check the German and English screenshots for regressions if you change a shared layout.

## Adding interface text

Use the feature-specific methods in `App/Localization.swift` from SwiftUI, commands and AppKit panel setup. Add the complete English phrase to the corresponding catalog with manual extraction. Pass dynamic content as an argument. Keep names, file paths, station metadata, technical logs and license texts out of the translation tables. An untranslated phrase falls back to its English key. System-owned controls and permission dialogs follow macOS language preferences.

Resolve messages at display time where possible. The audio and streaming workers should emit typed values or errors independent of the current user interface language.

## Standard macOS menus

The **Menus** catalog pairs the standard English titles with their equivalents in each language. Use `%@` for the product name. Keep the translations distinct so a live language switch can map them back to the corresponding commands. The app updates existing menu items and their accessibility labels in place. The Services submenu, window names and unrecognized system commands keep their original titles. The accessibility title supplied by SwiftUI can retain the system language, so tests of the localized text check the accessibility label and visible menu.
