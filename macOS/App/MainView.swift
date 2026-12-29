import SwiftUI
import UniformTypeIdentifiers

enum Workspace: String, CaseIterable { case radio = "Radio", files = "Files" }

struct MainView: View {
    @EnvironmentObject private var store: StationStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingDetails = false
    @FocusState private var detailsFocus: Bool

    // Keep the player out of the action row while it is moving.
    private var playerTransition: AnyTransition {
        if reduceMotion { return .identity }
        let lift = AnyTransition.opacity.combined(with: .offset(y: 10))
        return .asymmetric(
            insertion: lift.animation(.easeOut(duration: 0.16).delay(0.15)),
            removal: lift.animation(.easeIn(duration: 0.11))
        )
    }

    var body: some View {
        @Bindable var monitor = store.monitor
        let face = monitor.face
        let radio = monitor.navigation == .radio
        let preview = store.previewStation
        ZStack(alignment: .bottom) {
            Group {
                if radio { RadioStage(face: face) }
                else { ConversionView() }
            }
            .padding(.bottom, preview == nil ? 0 : PreviewPlayer.height + 12)
            if let preview {
                PreviewPlayer(station: preview)
                    .padding(.horizontal, 16).padding(.bottom, 18)
                    .transition(playerTransition)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18).delay(preview == nil ? 0.10 : 0),
                   value: preview != nil)
        .background(TitlebarStyle())
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                if radio && face.phase != .empty {
                    if store.stations.count > 1 {
                        Menu { StationSelector() } label: {
                            Label(L10n.radio("Stations"), systemImage: "list.bullet")
                        }.help(L10n.radio("Switch Station")).accessibilityIdentifier("stationSelector")
                    }
                    Button(L10n.radio("Add Station"), systemImage: "plus") { store.presentAddStation() }
                        .labelStyle(.iconOnly).help(L10n.radio("Add Station")).accessibilityIdentifier("addStationToolbar")
                }
            }
            ToolbarItem(placement: .principal) {
                Picker(L10n.radio("Workspace"), selection: $monitor.navigation) {
                    ForEach(Workspace.allCases, id: \.self) { Text(L10n.common($0.rawValue)).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .id(AppLanguage.shared.code)
                .accessibilityIdentifier("workspace")
            }
            if radio && face.phase != .empty {
                ToolbarItem(placement: .primaryAction) {
                    Button(L10n.radio("Stream Details"), systemImage: "info.circle") { showingDetails.toggle() }
                        .labelStyle(.iconOnly).help(L10n.radio("Stream Details")).keyboardShortcut("i")
                        .accessibilityIdentifier("streamDetails").focused($detailsFocus)
                        .popover(isPresented: $showingDetails, arrowEdge: .bottom) {
                            StreamDetails(face: store.monitor.face)
                        }
                }
                // Keep the gear in its own glass group when the radio tools disappear.
                if #available(macOS 26, *) {
                    ToolbarSpacer(.fixed, placement: .primaryAction)
                }
            }
            ToolbarItem(placement: .primaryAction) {
                SettingsLink {
                    Label(L10n.common("Settings"), systemImage: "gearshape").labelStyle(.iconOnly)
                }
                .help(L10n.common("Settings")).accessibilityIdentifier("openSettings")
            }
        }
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .navigationTitle(Product.name)
        .onChange(of: showingDetails) { _, shown in if !shown { detailsFocus = true } }
        .onChange(of: radio) { showingDetails = false }
        .onChange(of: face.seed) { showingDetails = false }
        .onAppear { monitor.visible("radio", true) }
        .onDisappear { showingDetails = false; monitor.visible("radio", false) }
        .sheet(isPresented: $store.isAddingStation) { AddStationView(station: store.editingStation) }
        .alert(Product.name, isPresented: Binding(
            get: { store.libraryError != nil }, set: { if !$0 { store.libraryError = nil } }
        )) { Button(L10n.common("OK")) {} } message: { Text(L10n.error(store.libraryError ?? "")) }
    }
}

struct RadioStage: View {
    let face: StreamFace

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 18) {
                    if face.phase == .empty {
                        StationPrint(seed: "", artwork: nil, size: proxy.size.height < 445 ? 112 : 160)
                        VStack(spacing: 8) {
                            Text(L10n.radio("Add your first station")).font(.system(size: 28, weight: .semibold))
                            Text(L10n.radio("Paste a radio stream URL to share it with players on your network."))
                                .foregroundStyle(.secondary).multilineTextAlignment(.center)
                                .frame(maxWidth: 340)
                        }
                        StreamAction(face: face)
                    } else {
                        StationComposition(face: face, width: proxy.size.width)
                    }
                }
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity)
                .frame(minHeight: max(0, proxy.size.height - (face.phase == .empty ? 0 : 88)))
            }
            .scrollBounceBehavior(.basedOnSize)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if face.phase != .empty {
                    HandoffGroup(face: face).padding(.top, 12).padding(.bottom, 24)
                }
            }
        }
    }
}

struct StationSelector: View {
    var onSelect: (() -> Void)?
    @EnvironmentObject private var store: StationStore
    var body: some View {
        ForEach(store.stations) { station in
            Button {
                store.selectedStationID = station.id
                onSelect?()
            } label: {
                let selected = station.id == store.currentStation?.id
                let count = store.sharingState.listenerCounts[station.id] ?? 0
                let detail = count > 0 ? " · " + L10n.listeners(count) : ""
                Label(station.name + detail, systemImage: selected ? "checkmark" : "radio")
            }
        }
    }
}

struct StationCommands: View {
    @EnvironmentObject private var store: StationStore
    let face: StreamFace
    var body: some View {
        if let station = store.currentStation {
            Button(store.playingStationID == station.id ? L10n.radio("Close Preview") : L10n.radio("Preview")) {
                store.togglePlayback(station)
            }.accessibilityIdentifier("previewButton")
            Button(L10n.radio("Edit Station…")) { store.presentAddStation(editing: station) }
        }
        if let playlist = face.playlist {
            Divider()
            Button(L10n.radio("Copy Playlist URL")) { StreamClipboard.copy(playlist) }
        }
        if let station = store.currentStation {
            let info = station.info
            if info.artwork != nil || info.descriptionText != nil {
                Menu(L10n.radio("Station Details")) {
                    if let description = info.descriptionText {
                        Button(L10n.radio("Copy Description")) {
                            NSPasteboard.general.clearContents()
                            if !NSPasteboard.general.setString(description, forType: .string) {
                                store.libraryError = L10n.radio("Couldn’t copy the description.")
                            }
                        }
                    }
                    if let image = info.artwork {
                        if let base = store.sharingState.baseURL(store.sharingHost), let route = station.route {
                            Button(L10n.radio("Copy Artwork URL")) { StreamClipboard.copy(base + route.artworkPath) }
                        }
                        Button(L10n.radio("Save Artwork…")) { saveArtwork(image, name: station.name) }
                    }
                }
            }
        }
    }

    private func saveArtwork(_ data: Data, name: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.jpeg]
        panel.nameFieldStringValue = name.replacingOccurrences(of: "/", with: "-") + ".jpg"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do { try data.write(to: url, options: .atomic) }
            catch { store.libraryError = error.localizedDescription }
        }
    }
}

/// Remove the unified toolbar hairline without replacing the system toolbar.
struct TitlebarStyle: NSViewRepresentable {
    final class Anchor: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.titlebarSeparatorStyle = .none
        }
    }
    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {}
}
