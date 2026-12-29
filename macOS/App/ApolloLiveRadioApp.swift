import AppKit
import SwiftUI

enum Product {
    static let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Wellenfink"
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
}

@main
struct ApolloLiveRadioApp: App {
    @NSApplicationDelegateAdaptor(RadioAppDelegate.self) private var delegate
    @Environment(\.openWindow) private var openWindow
    @StateObject private var store = StationStore()

    init() {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-ui-dark") {
            NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        } else if ProcessInfo.processInfo.arguments.contains("-ui-light") {
            NSApplication.shared.appearance = NSAppearance(named: .aqua)
        }
        #endif
    }

    private var initialPosition: UnitPoint {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-uitesting") { return UnitPoint(x: 0.12, y: 0.80) }
        #endif
        return .center
    }

    private var compactFixture: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("-design-small")
        #else
        return false
        #endif
    }

    var body: some Scene {
        let locale = Locale(identifier: AppLanguage.shared.code)
        let _ = delegate.configure(openWindow: openWindow, store: store)
        Window(Product.name, id: "main") {
            MainView()
                .environment(\.locale, locale)
                .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in
                    AppLanguage.shared.refresh()
                }
                .environmentObject(store)
                .frame(minWidth: 540, minHeight: 440)
        }
        .windowToolbarStyle(.unified)
        .restorationBehavior(.disabled)
        // The login Apple event becomes available during app launch. Present explicitly
        // once the delegate has decided whether this launch should have a window.
        .defaultLaunchBehavior(.suppressed)
        .defaultPosition(initialPosition)
        .defaultSize(width: compactFixture ? 540 : 880, height: compactFixture ? 440 : 570)
        .commands {
            CommandGroup(replacing: .newItem) {
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("-design-fixture") {
                    Button("Fixture Preparing") { store.monitor.simulate(.fixture(.preparing)) }
                        .keyboardShortcut("2", modifiers: [.command, .option])
                    Button("Fixture Streaming") { store.monitor.simulate(.fixture(.streaming)) }
                        .keyboardShortcut("3", modifiers: [.command, .option])
                }
                #endif
                Button(L10n.common("Show Main Window")) { openWindow(id: "main") }
                    .keyboardShortcut("1", modifiers: [.command])
                Button(L10n.radio("Add Station")) {
                    openWindow(id: "main")
                    store.presentAddStation()
                }
                .keyboardShortcut("n", modifiers: [.command])

                Button(L10n.common("Open Audio Files…")) {
                    openWindow(id: "main")
                    store.presentOpenPanel()
                }
                .keyboardShortcut("o", modifiers: [.command])
                .disabled(store.files.isRunning)
            }
        }

        MenuBarExtra {
            RadioMenu().environmentObject(store).environment(\.locale, locale)
        } label: {
            let face = store.monitor.face
            let glyph = face.glyph == .idle && store.sharingState.listeners > 0 ? RadioGlyph.active : face.glyph
            let count = L10n.listeners(face.listeners)
            let status = face.phase == .streaming || face.phase == .unavailable || face.phase == .checking
                ? "\(face.name) · \(face.status)" : "\(face.name) · \(face.status) · \(count)"
            Image(nsImage: RadioGlyph.images[glyph]!)
                .accessibilityLabel(status).help(status)
                .accessibilityIdentifier("radioStatus")
        }
        .menuBarExtraStyle(.window)

        Settings {
            NativeSettingsView()
                .environment(\.locale, locale)
                .environmentObject(store)
        }
    }
}

@MainActor
private final class RadioAppDelegate: NSObject, NSApplicationDelegate {
    private var openWindow: OpenWindowAction?
    private weak var store: StationStore?
    private let menuLocalizer = MainMenuLocalizer()

    func configure(openWindow: OpenWindowAction, store: StationStore) {
        self.openWindow = openWindow
        self.store = store
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        PanelTiming.begin()
        #endif
        menuLocalizer.start()
        DockVisibility.restore()
        let notifications = NSWorkspace.shared.notificationCenter
        notifications.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        notifications.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        guard !LaunchPolicy.startHidden else { return }
        // A previous session may have ended with all windows closed.
        DispatchQueue.main.async { [weak self] in
            self?.openWindow?(id: "main")
            if NSApp.activationPolicy() == .accessory { NSApp.activate(ignoringOtherApps: true) }
        }
    }

    @objc private func willSleep() {
        store?.supportLog.record(.sleep)
        store?.monitor.sleep(true)
    }
    @objc private func didWake() {
        store?.supportLog.record(.wake)
        store?.monitor.sleep(false)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        openWindow?(id: "main")
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        store?.stopAll()
    }
}


@MainActor
enum LaunchPolicy {
    static let hiddenKey = "startHiddenAtLogin"

    static func isLoginEvent(_ event: NSAppleEventDescriptor?) -> Bool {
        event?.eventID == kAEOpenApplication &&
            event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    static var startHidden: Bool {
        guard UserDefaults.standard.bool(forKey: hiddenKey) else { return false }
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-uitesting") { return arguments.contains("-simulate-login") }
        #endif
        return isLoginEvent(NSAppleEventManager.shared().currentAppleEvent)
    }
}

@MainActor
enum DockVisibility {
    static let key = "showInDock"

    static func preference(in defaults: UserDefaults) -> Bool {
        defaults.register(defaults: [key: true])
        return defaults.bool(forKey: key)
    }

    static func restore() {
        if !preference(in: .standard) { _ = apply(false) }
    }

    static func apply(_ show: Bool) -> Bool {
        let policy: NSApplication.ActivationPolicy = show ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return true }
        let focused = NSApp.keyWindow
        guard NSApp.setActivationPolicy(policy) else { return false }
        if let focused {
            DispatchQueue.main.async {
                guard focused.isVisible else { return }
                NSApp.activate(ignoringOtherApps: true)
                focused.makeKeyAndOrderFront(nil)
            }
        }
        return true
    }
}
