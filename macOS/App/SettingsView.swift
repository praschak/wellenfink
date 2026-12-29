import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

private struct CreditsView: View {
    @Environment(\.dismiss) private var dismiss
    private let texts = ["Notices", "Wellenfink-MIT", "MPASCNet-Apache-2.0", "NOTICE", "LICENSE", "MLX-Swift-MIT", "MLX-Apple-MIT",
                         "MLX-C-MIT", "metal-cpp-Apache-2.0", "swift-numerics-Apache-2.0",
                         "nlohmann-json-MIT", "fmt-MIT"]
    @State private var selection = "Notices"
    private var notice: String {
        let ext = ["LICENSE", "NOTICE"].contains(selection) ? nil : "txt"
        guard let url = Bundle.main.url(forResource: selection, withExtension: ext),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return L10n.settings("Notice unavailable.") }
        return text
    }

    var body: some View {
        VStack(spacing: 16) {
            Picker(L10n.settings("Licenses & Credits"), selection: $selection) {
                ForEach(texts, id: \.self) { Text($0) }
            }
            ScrollView {
                Text(notice).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(selection)
            Button(L10n.common("Done")) { dismiss() }.keyboardShortcut(.defaultAction)
        }.padding(24).frame(width: 600, height: 480)
    }
}

private enum SettingsPage: String, CaseIterable {
    case general = "General", models = "Models", network = "Network", support = "Support"

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .models: "cpu"
        case .network: "network"
        case .support: "lifepreserver"
        }
    }
}

struct NativeSettingsView: View {
    @EnvironmentObject private var store: StationStore
    @AppStorage(DockVisibility.key) private var showInDock = true
    @State private var page: SettingsPage? = .general
    @State private var dockError = false
    @State private var showNotices = false
    @State private var port = ""
    @State private var pendingChange: PlaybackChange?

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            List(SettingsPage.allCases, id: \.self, selection: $page) { item in
                Label(L10n.settings(item.rawValue), systemImage: item.symbol)
                    .accessibilityIdentifier("settings" + item.rawValue)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(178)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            Form {
                switch page ?? .general {
                case .general: general
                case .models: ModelSettings()
                case .network: network
                case .support: SupportSettings(log: store.supportLog)
                }
            }
            .formStyle(.grouped)
            .scrollBounceBehavior(.basedOnSize)
            .navigationTitle(L10n.settings((page ?? .general).rawValue))
        }
        .frame(width: 696, height: 496)
        .alert(L10n.settings("Couldn’t change Dock visibility"), isPresented: $dockError) { Button(L10n.common("OK")) {} }
        .sheet(isPresented: $showNotices) { CreditsView() }
        .alert(changeTitle, isPresented: Binding(
            get: { pendingChange != nil }, set: { if !$0 { pendingChange = nil } }
        ), presenting: pendingChange) { change in
            Button(L10n.common("Cancel"), role: .cancel) {}
            Button(L10n.settings("Stop & Apply"), role: .destructive) { apply(change, confirmed: true) }
                .accessibilityIdentifier("confirmPlaybackChange")
        } message: { change in
            let impact = store.impact(of: change)
            if case .port = change {
                Text(L10n.settings("All network listeners will disconnect. Update the station URLs in your players. Local previews will continue."))
            } else if impact.preview && impact.listeners > 0 {
                Text(L10n.settings("This closes the preview and disconnects listeners using the affected model. Players can reconnect with the same URL."))
            } else if impact.preview {
                Text(L10n.settings("This closes the current preview."))
            } else {
                Text(L10n.settings("This disconnects listeners on the affected stations. Players can reconnect with the same URL."))
            }
        }
    }

    private var changeTitle: String {
        switch pendingChange {
        case .port(let number): L10n.settings("Change port to %@?", String(number))
        case .defaultModel(let id): L10n.settings("Change default model to %@?", ModelCatalog.resolve(id).name)
        case .stationModel(let id, _):
            L10n.settings("Change model for %@?", store.stations.first { $0.id == id }?.name ?? L10n.settings("station"))
        case nil: L10n.settings("Change settings?")
        }
    }

    private func request(_ change: PlaybackChange) {
        let impact = store.impact(of: change)
        if impact.listeners > 0 || impact.preview { pendingChange = change }
        else { apply(change, confirmed: false) }
    }

    private func apply(_ change: PlaybackChange, confirmed: Bool) {
        switch change {
        case .port(let number): store.changePort(number, disconnect: confirmed)
        case .defaultModel(let id): store.selectModel(id, disconnect: confirmed)
        case .stationModel(let id, let model):
            if let station = store.stations.first(where: { $0.id == id }) {
                store.setModel(model, for: station, disconnect: confirmed)
            }
        }
    }

    @ViewBuilder private var general: some View {
        Section {
            Picker(L10n.settings("Language"), selection: Binding(
                get: { AppLanguage.shared.selection }, set: { AppLanguage.shared.select($0) }
            )) {
                Text(L10n.settings("System Language")).tag(AppLanguage.system)
                Divider()
                ForEach(AppLanguage.shared.languages, id: \.self) { id in
                    Text(AppLanguage.shared.name(id)).tag(id)
                }
            }
            .accessibilityIdentifier("interfaceLanguage")
            Toggle(L10n.settings("Show in Dock"), isOn: Binding(
                get: { showInDock },
                set: { show in
                    if DockVisibility.apply(show) { showInDock = show }
                    else { dockError = true }
                }
            ))
            .toggleStyle(.switch)
            .accessibilityIdentifier("showInDock")
            .help(L10n.settings("%@ remains available in the menu bar.", Product.name))
            LoginOptions()
        }
        Section {
            Picker(L10n.settings("Default model"), selection: Binding(
                get: { store.selectedModel.id }, set: { if $0 == ModelOptions.manage { page = .models } else { request(.defaultModel($0)) } }
            )) {
                ModelOptions()
            }
            .disabled(store.files.isRunning)
            .accessibilityIdentifier("restorationModel")
            ForEach(store.stations) { station in
                Picker(selection: Binding(
                    get: { station.modelID ?? "" },
                    set: {
                        if $0 == ModelOptions.manage { page = .models }
                        else { request(.stationModel(station.id, $0.isEmpty ? nil : $0)) }
                    }
                )) {
                    Text(L10n.settings("Use default")).tag("")
                    if let id = station.modelID, !store.models.installed.contains(where: { $0.id == id }) {
                        Text(L10n.settings("%@ unavailable · MPASCNet", ModelCatalog.resolve(id).name)).tag(id).disabled(true)
                    }
                    ModelOptions()
                } label: {
                    Text(station.name).lineLimit(1).help(station.name)
                }
                .accessibilityLabel(station.name)
                .accessibilityIdentifier("stationModel.\(station.id.uuidString)")
            }
        } header: {
            Text(L10n.settings("Restoration"))
        } footer: {
            if store.files.isRunning {
                Text(L10n.settings("Finish converting files before changing the default model."))
            }
        }
        Section {
            LabeledContent("\(Product.name) \(Product.version)") {
                Button(L10n.settings("Licenses & Credits…")) { showNotices = true }
                    .accessibilityIdentifier("licenses")
            }
        }
    }

    @ViewBuilder private var network: some View {
        Section {
            Picker(L10n.settings("Link address"), selection: $store.sharingHost) {
                ForEach(SharingHost.allCases, id: \.self) { mode in Text(L10n.settings(mode.label)).tag(mode) }
            }
            .accessibilityIdentifier("linkAddress")
        } footer: {
            if store.sharingHost == .nip {
                Text(L10n.settings("DNS lookups share your private IP address with nip.io."))
            }
        }
        Section {
            LabeledContent(L10n.settings("Port")) {
                TextField(L10n.settings("Port"), text: $port)
                    .labelsHidden().frame(width: 76).monospacedDigit()
                    .accessibilityIdentifier("stationPort")
                    .textFieldStyle(.roundedBorder)
                    .onAppear { port = String(store.streamPort) }
                    .onChange(of: store.streamPort) { port = String(store.streamPort) }
                Button(L10n.settings("Apply")) {
                    if let number = UInt16(port) { request(.port(number)) }
                }
                .accessibilityIdentifier("applyPort")
                .disabled((UInt16(port) ?? 0) == 0 || UInt16(port) == store.streamPort)
            }
            .disabled(store.pendingPort != nil)
        } footer: {
            if store.pendingPort != nil {
                Text(L10n.settings("Checking port…"))
            } else if let error = store.portError {
                Text(error).foregroundStyle(.red)
            } else {
                Text(L10n.settings("Changing the port changes every station URL."))
            }
        }
    }
}

private struct LoginOptions: View {
    @AppStorage(LaunchPolicy.hiddenKey) private var startHidden = false
    @State private var status: SMAppService.Status = .notRegistered
    @State private var errorMessage: String?

    private var registered: Bool { status == .enabled || status == .requiresApproval }

    var body: some View {
        Toggle(L10n.settings("Launch at Login"), isOn: Binding(get: { registered }, set: changeRegistration))
            .toggleStyle(.switch)
            .accessibilityIdentifier("launchAtLogin")
            .onAppear(perform: refresh)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                refresh()
            }
            .alert(L10n.settings("Couldn’t change login settings"), isPresented: Binding(
                get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
            )) { Button(L10n.common("OK")) {} } message: { Text(errorMessage ?? "") }
        if status == .requiresApproval {
            LabeledContent(L10n.settings("Approval required")) {
                Button(L10n.settings("Open Login Items…")) { SMAppService.openSystemSettingsLoginItems() }
                    .accessibilityIdentifier("loginApproval")
            }
        }
        Toggle(L10n.settings("Start Hidden"), isOn: $startHidden)
            .toggleStyle(.switch)
            .disabled(!registered)
            .accessibilityIdentifier("startHidden")
            .help(L10n.settings("Keep the main window closed at login. Open it from the menu bar."))
    }

    private func refresh() {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-uitesting") {
            if arguments.contains("-approval-fixture") { status = .requiresApproval }
            return
        }
        #endif
        status = SMAppService.mainApp.status
    }

    private func changeRegistration(_ enabled: Bool) {
        #if DEBUG
        // UI tests must never change the Mac's login items.
        if ProcessInfo.processInfo.arguments.contains("-uitesting") {
            status = enabled ? .enabled : .notRegistered
            return
        }
        #endif
        let service = SMAppService.mainApp
        do {
            if enabled { try service.register() }
            else { try service.unregister() }
        } catch {
            errorMessage = error.localizedDescription
        }
        refresh()
    }
}

private struct SupportSettings: View {
    @EnvironmentObject private var store: StationStore
    let log: SupportLog
    @State private var report: LogReport?
    @State private var confirmClear = false
    @State private var failed = false
    @State private var busy = false
    @State private var marked: Date?
    @State private var showPrivacy = false

    var body: some View {
        Section {
            Toggle(L10n.settings("Diagnostic logging"), isOn: Binding(get: { log.enabled }, set: store.setDiagnosticLogging))
                .toggleStyle(.switch).accessibilityIdentifier("diagnosticLogging")
            if log.enabled {
                LabeledContent {
                    Button(L10n.settings("Mark Issue")) {
                        log.record(.issueMarked)
                        store.diagnosticSnapshot()
                        marked = Date()
                    }
                    .accessibilityIdentifier("markIssue")
                } label: {
                    if let marked {
                        Text(L10n.settings("Marked at %@", marked.formatted(date: .omitted, time: .standard)))
                    } else {
                        Text(L10n.settings("Heard a dropout?"))
                    }
                }
            }
        } footer: {
            Text(L10n.settings("Turn on logging, reproduce the issue, then turn logging off. Nothing is sent automatically."))
        }
        Section {
            HStack {
                Button(L10n.settings("Review Log…")) {
                    busy = true
                    Task {
                        defer { busy = false }
                        do { report = LogReport(text: try await log.report()) }
                        catch { failed = true }
                    }
                }
                .accessibilityIdentifier("reviewLog")
                Spacer()
                Button(L10n.settings("Clear Log…"), role: .destructive) { confirmClear = true }
                    .accessibilityIdentifier("clearLog")
            }
            .disabled(!log.hasLog || busy)
        } footer: {
            Text(L10n.settings("Includes app and macOS versions, playback events and performance data. Excludes audio, station names, file paths and network addresses. Up to 512 KiB."))
        }
        .sheet(item: $report) { LogReview(report: $0) }
        .alert(L10n.settings("Clear the diagnostic log?"), isPresented: $confirmClear) {
            Button(L10n.common("Cancel"), role: .cancel) {}
            Button(L10n.settings("Clear Log"), role: .destructive) {
                busy = true
                Task {
                    defer { busy = false }
                    do { try await log.clear(); marked = nil }
                    catch { failed = true }
                }
            }
        } message: {
            Text(L10n.settings("This deletes the local log. Exported copies are kept."))
        }
        .alert(L10n.settings("Couldn’t access the log"), isPresented: $failed) { Button(L10n.common("OK")) {} }
        Section {
            Button(L10n.settings("Privacy…")) { showPrivacy = true }
                .accessibilityIdentifier("privacy")
                .sheet(isPresented: $showPrivacy) { PrivacyView() }
        }
        if log.writeFailed {
            Text(L10n.settings("Couldn’t write the log. Check available disk space.")).foregroundStyle(.red)
        }
    }
}

struct LogReport: FileDocument, Identifiable {
    static var readableContentTypes: [UTType] { [.plainText] }
    let id = UUID()
    let text: String
    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        text = String(decoding: data, as: UTF8.self)
    }
    var file: FileWrapper { FileWrapper(regularFileWithContents: Data(text.utf8)) }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { file }
}

private struct LogReview: View {
    @Environment(\.dismiss) private var dismiss
    let report: LogReport
    @State private var exporting = false
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.settings("Diagnostic Log")).font(.headline)
            LogText(text: report.text)
            HStack {
                Button(L10n.settings("Export Log…")) { exporting = true }
                    .accessibilityIdentifier("exportLog")
                    .disabled(report.text.isEmpty)
                Spacer()
                Button(L10n.common("Done")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 625, height: 366)
        .fileExporter(isPresented: $exporting, document: report, contentType: .plainText,
                      defaultFilename: "Wellenfink-Diagnostics.txt") { result in
            if case .failure = result { failed = true }
        }
        .alert(L10n.settings("Couldn’t export the log"), isPresented: $failed) { Button(L10n.common("OK")) {} }
    }
}

private struct LogText: NSViewRepresentable {
    let text: String
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let editor = scroll.documentView as? NSTextView
        editor?.isEditable = false
        editor?.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        editor?.textContainerInset = NSSize(width: 8, height: 8)
        editor?.string = text
        editor?.scrollToEndOfDocument(nil)
        scroll.borderType = .bezelBorder
        return scroll
    }
    func updateNSView(_ view: NSScrollView, context: Context) {}
}

private struct PrivacyView: View {
    @Environment(\.dismiss) private var dismiss

    private var policy: URL? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "WellenfinkPrivacyPolicyURL") as? String,
              let url = URL(string: value), url.scheme == "https", url.host != nil else { return nil }
        return url
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L10n.settings("Privacy")).font(.title2.bold())
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.settings("Radio")).font(.headline)
                Text(L10n.settings("Station URLs, including query parameters, descriptions and artwork, stay on this Mac until you remove the station. When you listen, your Mac connects directly to the source, which receives your IP address and request."))
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.settings("Local network")).font(.headline)
                Text(L10n.settings("Anyone on your network with the link can play the stream and see its metadata over unencrypted HTTP. Connected players and addresses appear in the app. With nip.io, DNS lookups reveal your local IP address. Choose an IP address in Network settings to avoid this."))
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.settings("Files and diagnostics")).font(.headline)
                Text(L10n.settings("Audio stays on your Mac during conversion. Temporary files are used for export. Downloading a model sends your IP address and request to GitHub. Optional logs stay local until you export them. Delete logs in Support."))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if let policy { Link(L10n.settings("Privacy Policy"), destination: policy) }
                Spacer()
                Button(L10n.common("Done")) { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("closePrivacy")
            }
        }
        .padding(24)
        .frame(width: 520)
    }
}
