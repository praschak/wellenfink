import SwiftUI
import UniformTypeIdentifiers

struct AddStationView: View {
    @EnvironmentObject private var store: StationStore
    @Environment(\.dismiss) private var dismiss
    let station: Station?
    @State private var name: String
    @State private var source: String
    @State private var summary: String
    @State private var artwork: Data?
    @State private var id: UUID
    @State private var errorMessage: String?
    @State private var confirmChange = false
    @State private var confirmRemove = false

    init(station: Station?) {
        self.station = station
        _name = State(initialValue: station?.name ?? "")
        _summary = State(initialValue: station?.overrides?.summary ?? "")
        _artwork = State(initialValue: station?.artwork)
        _source = State(initialValue: station?.url.absoluteString ?? "")
        _id = State(initialValue: station?.id ?? UUID())
    }
    private var clients: Int { store.sharingState.listenerCounts[id] ?? 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                StationPrint(seed: id.uuidString, artwork: artwork, size: 72)
                VStack(alignment: .leading, spacing: 4) {
                    Text(station == nil ? L10n.radio("Add Station") : L10n.radio("Edit Station")).font(.title2.weight(.semibold))
                    Text(name.isEmpty ? L10n.radio("Enter a name and a direct stream URL.") : name).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Form {
                TextField(L10n.radio("Name"), text: $name, prompt: Text(L10n.radio("My radio"))).accessibilityIdentifier("stationName")
                TextField(L10n.radio("Source URL"), text: $source, prompt:
                    Text(verbatim: "https://example.com/live.mp3")
                        .foregroundColor(Color(nsColor: .placeholderTextColor)))
                    .accessibilityIdentifier("stationSource")
                TextField(L10n.radio("Description"), text: $summary, prompt: Text(station?.discovered?.descriptionText ?? L10n.radio("Optional")))
                    .accessibilityIdentifier("stationDescription")
                LabeledContent(L10n.radio("Artwork")) {
                    HStack(spacing: 8) {
                        Button(artwork == nil ? L10n.radio("Choose Image…") : L10n.radio("Change Image…")) { chooseArtwork() }
                        if artwork != nil {
                            Button(L10n.radio("Remove Image")) { artwork = nil }
                                .accessibilityIdentifier("removeArtwork")
                        }
                    }
                }
            }
            if let errorMessage { Text(L10n.error(errorMessage)).foregroundStyle(.red) }
            HStack {
                if station != nil {
                    Button(L10n.radio("Remove Station…"), role: .destructive) { confirmRemove = true }
                }
                Spacer()
                Button(L10n.common("Cancel"), role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(station == nil ? L10n.radio("Add Station") : L10n.radio("Save")) {
                    if let station, source != station.url.absoluteString && (clients > 0 || store.playingStationID == id) {
                        confirmChange = true
                    } else { save() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 502)
        .alert(L10n.radio("Replace the source?"), isPresented: $confirmChange) {
            Button(L10n.common("Cancel"), role: .cancel) {}
            Button(L10n.radio("Replace"), role: .destructive) { save() }
        } message: { Text(clients == 0 ? L10n.radio("This stops the current preview.")
                              : L10n.radio("This stops any preview and disconnects %@.", L10n.listeners(clients))) }
        .alert(L10n.radio("Remove this station?"), isPresented: $confirmRemove) {
            Button(L10n.common("Cancel"), role: .cancel) {}
            Button(L10n.radio("Remove"), role: .destructive) { if let station { store.remove(station); dismiss() } }
        } message: { Text(clients == 0 ? L10n.radio("This retires its address.")
                              : L10n.radio("This retires its address and disconnects %@.", L10n.listeners(clients))) }
    }

    private func save() {
        do {
            try store.saveStation(station, name: name, source: source,
                                  overrides: StationInfo(summary: summary, artwork: artwork), newID: id)
            dismiss()
        } catch { errorMessage = error.localizedDescription }
    }

    private func chooseArtwork() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.jpeg, .png]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            let image = await Task.detached(priority: .userInitiated) { () -> Data? in
                guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 8_388_608,
                      let data = try? Data(contentsOf: url) else { return nil }
                return StationInfo.jpeg(data)
            }.value
            guard let image else { errorMessage = L10n.radio("Choose a PNG or JPEG up to 8 MB and 32 megapixels."); return }
            errorMessage = nil
            artwork = image
        }
    }
}

struct PreviewPlayer: View {
    static let height: CGFloat = 80
    @EnvironmentObject private var store: StationStore
    let station: Station

    private var subtitle: String {
        switch store.radioState.phase {
        case .connecting: return L10n.radio("Preview · Connecting…")
        case .buffering: return L10n.radio("Preview · Buffering…")
        case .reconnecting: return L10n.radio("Preview · Reconnecting…")
        case .failed: return L10n.radio("Preview unavailable")
        case .original where store.monitoringMode == .restored: return L10n.radio("Preview · Using original")
        default:
            guard let title = store.radioState.title?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty, title.localizedCaseInsensitiveCompare(station.name) != .orderedSame
            else { return L10n.radio("Preview") }
            return L10n.radio("Preview · %@", title)
        }
    }

    var body: some View {
        GeometryReader { geometry in
            controls(compact: geometry.size.width < 620)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: 712)
        .frame(height: Self.height)
        .modifier(FloatingMaterial())
    }

    private func controls(compact: Bool) -> some View {
        HStack(spacing: compact ? 10 : 16) {
            StationPrint(seed: station.id.uuidString, artwork: station.artwork, size: 48)
                .equatable().id(station.id)
            VStack(alignment: .leading, spacing: 2) {
                Text(station.name).font(.body.weight(.semibold)).help(station.name)
                Text(subtitle).font(.callout).foregroundStyle(.secondary)
                    .help(subtitle).accessibilityIdentifier("previewSubtitle")
            }
            .lineLimit(1).truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)

            PreviewModeControl(selection: $store.monitoringMode)
                .fixedSize().layoutPriority(1)
            HStack(spacing: 5) {
                Image(systemName: store.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.caption).foregroundStyle(.secondary).frame(width: 16)
                    .accessibilityHidden(true)
                Slider(value: $store.volume, in: 0...1)
                    .controlSize(.small).frame(width: compact ? 64 : 96)
                    .accessibilityLabel(L10n.radio("Preview volume")).accessibilityIdentifier("volumeSlider")
            }
            .padding(.leading, 6)
            Button { store.stopPlayback() } label: {
                Image(systemName: "xmark").frame(width: 24, height: 24).contentShape(Rectangle())
            }
            .buttonStyle(.borderless).buttonBorderShape(.circle)
            .accessibilityLabel(L10n.radio("Close Preview")).help(L10n.radio("Close Preview")).accessibilityIdentifier("closePreview")
        }
        .padding(.horizontal, 16)
    }
}

private struct PreviewModeControl: View {
    @Binding var selection: MonitoringMode

    var body: some View {
        Toggle(isOn: Binding(
            get: { selection == .restored },
            set: { selection = $0 ? .restored : .original }
        )) {
            ZStack(alignment: .trailing) {
                Text(L10n.radio("Restored")).opacity(selection == .restored ? 1 : 0)
                Text(L10n.radio("Original")).opacity(selection == .original ? 1 : 0)
            }.font(.body).frame(minWidth: 62, alignment: .trailing)
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .accessibilityLabel(L10n.radio("Preview restoration"))
        .accessibilityValue(selection == .restored ? L10n.radio("Restored") : L10n.radio("Original"))
        .accessibilityIdentifier("previewRestoration")
        .help(selection == .restored ? L10n.radio("Preview original audio") : L10n.radio("Preview restored audio"))
    }
}
