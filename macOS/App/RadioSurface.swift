import SwiftUI

enum RadioPhase: Equatable {
    case empty, checking, ready, preparing, streaming, stalled, unavailable

    @MainActor func label(_ count: Int) -> String {
        switch self {
        case .empty: L10n.radio("Add a radio station")
        case .checking: L10n.radio("Finding network…")
        case .ready: L10n.radio("Ready · Waiting for a listener")
        case .preparing: L10n.radio("Preparing audio")
        case .streaming: L10n.radio("Streaming · %@", L10n.listeners(count))
        case .stalled: L10n.radio("Checking stream…")
        case .unavailable: L10n.radio("Stream unavailable")
        }
    }
}

struct StreamFace: Equatable {
    var seed = ""
    var artwork: Data?
    var name = Product.name
    var title: String?
    var phase: RadioPhase = .empty
    var listeners = 0
    var model: String?
    var source: String?
    var endpoint: String?
    enum Issue: Equatable {
        case network, port(UInt16), source

        @MainActor var message: String {
            switch self {
            case .network: L10n.radio("Connect to Wi-Fi or Ethernet to share your stations.")
            case .port(let port): L10n.radio("Couldn’t share on port %@. Check network access or change the port in Settings.", String(port))
            case .source: L10n.radio("The source stopped responding.")
            }
        }
    }
    var issue: Issue?
    var history = SignalHistory()
    var clients: [StreamListener] = []
    var peers: [String] { clients.map(\.destination) }
    @MainActor var listenerStatus: String {
        guard !reconnectPaused, !clients.isEmpty else { return status }
        var names: [String] = []
        var counts: [String: Int] = [:]
        for client in clients {
            let name = client.player ?? client.address
            if counts[name] == nil { names.append(name) }
            counts[name, default: 0] += 1
        }
        let destinations = names.map { name in
            let count = counts[name, default: 1]
            return count > 1 ? "\(name) ×\(count)" : name
        }
        return status + " · " + destinations.joined(separator: ", ")
    }
    var counters: Production?
    var lastActive: Date?
    var reconnectPaused = false
    @MainActor var status: String { reconnectPaused ? L10n.radio("Connections paused") : phase.label(listeners) }
    var track: String? {
        guard let text = title?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text.localizedCaseInsensitiveCompare(name) != .orderedSame,
              phase != .ready && phase != .unavailable else { return nil }
        return text
    }
    @MainActor var format: String { [model, L10n.radio("24-bit Ogg FLAC · 44.1 kHz · Stereo")].compactMap { $0 }.joined(separator: " · ") }
    var host: String? {
        guard let endpoint, let url = URL(string: endpoint), let host = url.host else { return nil }
        return url.port.map { "\(host):\($0)" } ?? host
    }
    var playlist: String? {
        guard let endpoint, let stream = URL(string: endpoint), stream.lastPathComponent == "stream.flac" else { return nil }
        return stream.deletingLastPathComponent().appendingPathComponent("station.m3u").absoluteString
    }
    var glyph: RadioGlyph {
        if phase == .unavailable || phase == .stalled || history.warning { return .warning }
        return phase == .streaming ? .active : .idle
    }
}

struct StatusLine: View {
    let face: StreamFace
    var body: some View {
        HStack(spacing: 7) {
            switch face.phase {
            case .preparing, .checking:
                ProgressView().controlSize(.small).accessibilityHidden(true)
            case .unavailable, .stalled:
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            case .streaming:
                Image(systemName: "dot.radiowaves.left.and.right").foregroundStyle(Color.accentColor)
            default:
                Image(systemName: "circle").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
            }
            Text(face.listenerStatus).monospacedDigit().foregroundStyle(.secondary)
                .lineLimit(2).help(face.listenerStatus)
        }
        .font(.system(size: 13, weight: .medium))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("stationStatus")
    }
}

struct StationTitle: View {
    let face: StreamFace
    @Environment(\.accessibilityReduceMotion) private var reduced
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(face.name).font(.system(size: 32, weight: .semibold))
                .lineLimit(2).help(face.name).accessibilityAddTraits(.isHeader)
            if let title = face.track {
                Text(title).font(.system(size: 17))
                    .foregroundStyle(.primary)
                    .lineLimit(2).help(title).contentTransition(.opacity)
                    .animation(reduced ? nil : .easeInOut(duration: 0.12), value: title)
            }
        }
        .opacity(face.phase == .unavailable ? 0.65 : 1)
    }
}

struct StationComposition: View {
    let face: StreamFace
    let width: CGFloat
    var body: some View {
        let compact = width < 724
        let stacked = width < 460
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 24))
                             : AnyLayout(HStackLayout(alignment: .center, spacing: compact ? 24 : 32))
        layout {
            StationPrint(seed: face.seed, artwork: face.artwork, size: compact ? 112 : 240)
                .equatable().id(face.seed)
                .opacity(face.phase == .unavailable ? 0.65 : 1)
            VStack(alignment: .leading, spacing: 16) {
                StatusLine(face: face)
                StationTitle(face: face)
                Text(face.format).font(.system(size: 13)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let message = face.issue?.message {
                    Text(message).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: compact ? 540 : 696, alignment: .leading)
        .padding(.horizontal, compact ? 32 : 48)
    }
}

@MainActor
enum StreamClipboard {
    @discardableResult
    static func copy(_ output: String, to board: NSPasteboard = .general) -> Bool {
        guard let url = URL(string: output), url.scheme == "http", url.host != nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              ["stream.flac", "station.m3u", "artwork.jpg"].contains(url.lastPathComponent) else { return false }
        board.clearContents()
        return board.setString(output, forType: .string)
    }
}

struct CopyStreamButton: View {
    let address: String
    let label: String
    var identifier = "copyStreamingURL"
    @State private var confirmation = 0
    @State private var copied = false
    @State private var failed = false
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        Button {
            copied = StreamClipboard.copy(address)
            failed = !copied
            confirmation += 1
            if copied { AccessibilityNotification.Announcement(L10n.radio("Copied")).post() }
        } label: {
            ZStack {
                Label(label, systemImage: "doc.on.doc").opacity(copied ? 0 : 1)
                Label(L10n.radio("Copied"), systemImage: "checkmark").opacity(copied ? 1 : 0)
            }
            .fontWeight(.medium).padding(.horizontal, 6)
            .animation(reduced ? nil : .easeInOut(duration: 0.12), value: copied)
        }
        .accessibilityLabel(copied ? L10n.radio("Copied") : label)
        .accessibilityIdentifier(identifier)
        .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large)
        .help(address)
        .task(id: confirmation) {
            guard confirmation > 0 else { return }
            do { try await Task.sleep(for: .milliseconds(1400)) } catch { return }
            copied = false
        }
        .onChange(of: address) { copied = false }
        .alert(L10n.radio("Couldn’t copy the address"), isPresented: $failed) { Button(L10n.common("OK")) {} }
    }
}

struct FloatingMaterial: ViewModifier {
    private let radius: CGFloat = 18

    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast
    func body(content: Content) -> some View {
        let surface = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if opaque || contrast == .increased {
            content.background(Color(nsColor: .controlBackgroundColor), in: surface)
                .overlay(surface.stroke(.secondary.opacity(0.4)))
        } else if #available(macOS 26, *) {
            content.glassEffect(.regular, in: surface)
        } else {
            content.background(.regularMaterial, in: surface)
                .shadow(color: .black.opacity(0.1), radius: 8, y: 3)
        }
    }
}

struct StreamAction: View {
    @EnvironmentObject var store: StationStore
    let face: StreamFace
    var body: some View {
        if let address = face.endpoint {
            CopyStreamButton(address: address, label: L10n.radio("Copy Stream URL"))
        } else {
            Button {
                switch face.phase {
                case .empty: store.presentAddStation()
                case .unavailable: store.retrySharing()
                default: break
                }
            } label: {
                Text(actionName).fontWeight(.medium)
            }
            .controlSize(.large).buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
            .disabled(face.phase == .checking)
            .accessibilityIdentifier(face.phase == .empty ? "addStationButton" : "retrySharing")
        }
    }

    private var actionName: String {
        switch face.phase {
        case .empty: L10n.radio("Add Station…")
        case .checking: L10n.radio("Finding network…")
        default: L10n.radio("Retry")
        }
    }
}

private struct MoreButtonStyle: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast
    func body(content: Content) -> some View {
        if #available(macOS 26, *), !opaque, contrast != .increased {
            content.buttonStyle(.glass)
        } else {
            content.buttonStyle(.bordered)
        }
    }
}

struct HandoffGroup: View {
    @EnvironmentObject private var store: StationStore
    @State private var disconnectStation: Station?

    private var disconnectTitle: String {
        guard let station = disconnectStation else { return "" }
        let single = store.sharingState.listenerCounts[station.id] == 1
        return L10n.radio(single ? "Disconnect listener from %@?" : "Disconnect listeners from %@?", station.name)
    }

    let face: StreamFace
    var body: some View {
        HStack(spacing: 12) {
            StreamAction(face: face)
            Menu {
                StationCommands(face: face)
                if let station = store.currentStation {
                    if store.reconnectHolds[station.id] != nil {
                        Divider()
                        Button(L10n.radio("Allow Connections Now")) { store.allowConnections(for: station.id) }
                    } else if let count = store.sharingState.listenerCounts[station.id], count > 0 {
                        Divider()
                        Button(L10n.radio(count == 1 ? "Disconnect Listener…" : "Disconnect Listeners…")) { disconnectStation = station }
                            .accessibilityIdentifier("disconnectListeners")
                    }
                }
            } label: {
                Image(systemName: "ellipsis").font(.body.weight(.semibold))
                    .frame(width: 19, height: 19).contentShape(Circle())
            }
            .menuIndicator(.hidden).menuStyle(.button)
            .controlSize(.large).buttonBorderShape(.circle)
            .modifier(MoreButtonStyle())
            .accessibilityLabel(L10n.common("More")).help(L10n.common("More")).accessibilityIdentifier("radioMore")
        }
        .alert(disconnectTitle,
               isPresented: Binding(get: { disconnectStation != nil },
                                    set: { if !$0 { disconnectStation = nil } }),
               presenting: disconnectStation) { station in
            Button(L10n.common("Cancel"), role: .cancel) {}
            Button(L10n.radio("Disconnect"), role: .destructive) { store.disconnectListeners(for: station.id) }
        } message: { _ in
            Text(L10n.radio("Players can reconnect in 30 seconds. Other stations and previews will keep playing."))
        }
    }
}

#if DEBUG
struct DesignPair: View {
    let face: StreamFace
    var compact = false
    @StateObject private var store = StationStore(preview: true)

    var body: some View {
        HStack(alignment: .top, spacing: 24) {
            RadioStage(face: face)
                .frame(width: compact ? 540 : 880, height: compact ? 440 : 570)
                .background(.background, in: RoundedRectangle(cornerRadius: 20))
            PanelContent(face: face, open: {})
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        }
        .padding(24).environmentObject(store)
    }
}

#Preview("Ready") { DesignPair(face: .fixture(.ready)).preferredColorScheme(.light) }
#Preview("Two listeners") { DesignPair(face: .fixture(.streaming)).preferredColorScheme(.dark) }
#Preview("Long title") { DesignPair(face: .fixture(.streaming, title: "長い曲名 — Un été à Montréal · Ночной эфир · São Paulo à meia-noite"), compact: true) }
#Preview("No metadata") { DesignPair(face: .fixture(.streaming, title: "")) }
#Preview("Source fallback") { DesignPair(face: .fixture(.streaming, fallback: true)) }
#Preview("Unreachable") { DesignPair(face: .fixture(.unavailable), compact: true) }
#endif
