import AppKit
import SwiftUI

struct RadioMenu: View {
    @EnvironmentObject private var store: StationStore
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        PanelContent(face: store.monitor.face) {
            dismiss()
            store.monitor.navigation = .radio
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        .onAppear {
            store.monitor.visible("panel", true)
            #if DEBUG
            PanelTiming.presented()
            #endif
        }
        .onDisappear { store.monitor.visible("panel", false) }
        .onExitCommand { dismiss() }
    }
}

private struct PanelHighlight: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme
    @State private var hovered = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        content
            .contentShape(shape)
            .background {
                if hovered {
                    let color = scheme == .dark ? Color.white : Color.black
                    shape.fill(color.opacity(contrast == .increased ? 0.20 : 0.10))
                }
            }
            .onHover { hovered = $0 }
            .onDisappear { hovered = false }
    }
}

struct PanelContent: View {
    static let width: CGFloat = 300
    @EnvironmentObject private var store: StationStore
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast
    let face: StreamFace
    let open: () -> Void

    var body: some View {
        let active = store.audibleStations
        VStack(alignment: .leading, spacing: 4) {
            if active.isEmpty {
                stationRow(name: face.name, seed: face.seed, artwork: face.artwork, title: face.track,
                           destination: face.playerSummary, action: open)
            } else {
                ForEach(active) { station in
                    let clients = store.sharingState.connections.filter { $0.stationID == station.id }
                    let preview = store.playingStationID == station.id
                    let title = clients.compactMap(\.title).first ?? store.status(for: station).title
                    stationRow(name: station.name, seed: station.id.uuidString, artwork: station.artwork,
                               title: title, destination: StreamListener.summary(clients, preview: preview, playerLabel: L10n.radio("Player"),
                                                                   previewLabel: L10n.radio("Preview"), connecting: L10n.radio("Connecting…"))) {
                        store.selectedStationID = station.id
                        open()
                    }
                }
            }
            Divider().padding(.horizontal, 8)
            HStack(spacing: 4) {
                Button(action: open) {
                    Text(L10n.common("Open %@", Product.name))
                        .padding(.horizontal, 8)
                        .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).modifier(PanelHighlight())
                .accessibilityIdentifier("openApollo")
                Menu {
                    if active.count > 1 {
                        Menu(L10n.radio("Copy Stream URL")) {
                            ForEach(active) { station in
                                if let address = store.sharingURL(for: station) {
                                    Button(station.name) { StreamClipboard.copy(address) }
                                }
                            }
                        }
                    } else if let station = active.first ?? store.currentStation,
                              let address = store.sharingURL(for: station) {
                        Button(L10n.radio("Copy Stream URL")) { StreamClipboard.copy(address) }
                    }
                    if store.stations.count > 1 {
                        Menu(L10n.radio("Stations")) { StationSelector(onSelect: open) }
                    }
                    if let station = store.previewStation {
                        Button(L10n.radio("Close Preview · %@", station.name)) { store.stopPlayback() }
                    }
                    SettingsLink { Text(L10n.common("Settings…")) }
                    Divider()
                    Button(L10n.common("Quit %@", Product.name)) { NSApp.terminate(nil) }.keyboardShortcut("q")
                } label: {
                    Image(systemName: "ellipsis").frame(width: 32, height: 28).contentShape(Rectangle())
                }
                .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain)
                .modifier(PanelHighlight())
                .accessibilityLabel(L10n.common("More")).accessibilityIdentifier("panelMore")
            }
        }
        .font(Font(NSFont.menuFont(ofSize: 0)))
        .padding(6).frame(width: Self.width)
        .background(opaque || contrast == .increased ? Color(nsColor: .windowBackgroundColor) : .clear)
        .accessibilityElement(children: .contain).accessibilityIdentifier("panelContent")
    }

    private func stationRow(name: String, seed: String, artwork: Data?, title: String?,
                            destination: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                StationPrint(seed: seed, artwork: artwork, size: 40).equatable().id(seed)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(name).fontWeight(.semibold)
                        Spacer(minLength: 0)
                        Text(destination).foregroundStyle(.secondary)
                            .layoutPriority(1)
                    }
                    if let title, !title.isEmpty, title.localizedCaseInsensitiveCompare(name) != .orderedSame {
                        Text(title).foregroundStyle(.secondary).help(title)
                    }
                }
                .lineLimit(1)
            }
            .padding(.horizontal, 8).padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).modifier(PanelHighlight())
        .help(L10n.radio("Open Radio")).accessibilityIdentifier("panelStation")
    }
}

private extension StreamFace {
    @MainActor var playerSummary: String {
        if reconnectPaused { return L10n.radio("Paused") }
        if phase == .streaming, !clients.isEmpty {
            return clients.map { $0.player ?? $0.address }.joined(separator: ", ")
        }
        return switch phase {
        case .empty: L10n.radio("No stations")
        case .ready: L10n.radio("Idle")
        case .checking: L10n.radio("Connecting…")
        case .preparing: L10n.radio("Buffering…")
        case .streaming: L10n.listeners(listeners)
        case .stalled: L10n.radio("Reconnecting…")
        case .unavailable: L10n.radio("Unavailable")
        }
    }
}

#if DEBUG
/// Instrument the real panel while UI testing. No timers or event monitors in Release.
@MainActor
enum PanelTiming {
    static var down: TimeInterval?
    static var delivered: TimeInterval?
    static var up: TimeInterval?
    static var observer: Any?
    static func begin() {
        guard ProcessInfo.processInfo.arguments.contains("-panel-profile") else { return }
        observer = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { event in
            MainActor.assumeIsolated {
                if event.type == .leftMouseDown {
                    down = event.timestamp
                    delivered = ProcessInfo.processInfo.systemUptime
                    up = nil
                } else { up = event.timestamp }
            }
            return event
        }
    }
    static func presented() {
        guard ProcessInfo.processInfo.arguments.contains("-panel-profile") else { return }
        let click = down ?? NSApp.currentEvent?.timestamp
        let appear = ProcessInfo.processInfo.systemUptime
        DispatchQueue.main.async {
            guard let click else { print("PANEL_TIMING no event"); return }
            let panel = NSApp.windows.first { $0.isVisible && abs($0.frame.width - PanelContent.width) < 4 }
            panel?.contentView?.layoutSubtreeIfNeeded()
            let ready = ProcessInfo.processInfo.systemUptime
            let timings = [click, delivered ?? .nan, up ?? .nan, appear, ready].map { String(format: "%.3f", ($0 - click) * 1000) }
            print("PANEL_TIMING \(timings.joined(separator: ",")) visible=\(panel != nil)")
        }
    }
}
#endif
