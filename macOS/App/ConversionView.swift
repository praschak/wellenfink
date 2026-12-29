import SwiftUI

struct ConversionView: View {
    @EnvironmentObject private var store: StationStore
    @State private var targeted = false
    @State private var showModels = false
    @State private var confirmLive = false
    private var files: FileQueue { store.files }
    private var batch: Bool { files.entries.count > 1 }

    var body: some View {
        GeometryReader { bounds in
            let compact = bounds.size.height < 420
            VStack(spacing: compact ? 10 : 18) {
                if batch {
                    queue
                } else {
                    singleFile(compact: compact)
                }
                if !files.complete {
                    options
                }
                actions
            }
            .frame(maxWidth: 610, maxHeight: batch ? 480 : nil)
            .padding(.horizontal, 26)
            .padding(.top, compact ? 10 : 24)
            .padding(.bottom, compact ? 22 : 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .contentShape(Rectangle())
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.accentColor, lineWidth: 2)
                .background(.tint.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
                .padding(10).opacity(targeted && !files.isRunning ? 1 : 0)
                .allowsHitTesting(false)
        }
        .dropDestination(for: URL.self) { urls, _ in
            files.add(urls)
        } isTargeted: { targeted = $0 }
        #if DEBUG
        .overlay(alignment: .topLeading) {
            if ProcessInfo.processInfo.arguments.contains("-uitesting"),
               ProcessInfo.processInfo.arguments.contains("-files-drag-fixture") {
                DragFixture().frame(width: 90, height: 90).background(.blue)
            }
        }
        #endif
        .sheet(isPresented: $showModels) { ModelSheet() }
        .alert(L10n.files("Radio is active"), isPresented: $confirmLive) {
            Button(L10n.files("Wait"), role: .cancel) {}
            Button(L10n.files("Convert Anyway")) { files.chooseDestination(model: store.fileModel) }
        } message: { Text(L10n.files("Converting files may interrupt live playback.")) }
    }

    private func singleFile(compact: Bool) -> some View {
        let entry = files.entries.first
        return VStack(spacing: compact ? 8 : 14) {
            Image(systemName: files.complete ? "checkmark.circle" : "music.note")
                .font(.system(size: compact ? 32 : 52, weight: .light))
                .foregroundStyle(.tint).accessibilityHidden(true)
            HStack(spacing: 8) {
                Text(entry?.source.lastPathComponent ?? L10n.files("Drop audio files"))
                    .font(.system(size: compact ? 22 : 26, weight: .semibold))
                    .lineLimit(1).truncationMode(.middle)
                if let entry, !files.isRunning { removeButton(entry) }
            }
            if let entry {
                let state = entry.state
                if let output = state.output {
                    Text(L10n.files("Saved as %@", output.lastPathComponent)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(output.path)
                } else {
                    Text(L10n.files("Save as %@", store.fileModel.outputName(for: entry.source)))
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
                if let message = feedback(for: state) {
                    Text(message).foregroundStyle(state.phase == .failed ? Color.red : .secondary)
                        .lineLimit(2).help(message)
                }
            }
        }.multilineTextAlignment(.center)
    }

    private var options: some View {
        @Bindable var files = files
        return VStack(spacing: 12) {
            HStack(spacing: 14) {
                Picker(L10n.common("Model"), selection: Binding(get: { store.fileModel.id }, set: {
                    if $0 == ModelOptions.manage { showModels = true }
                    else { files.selectModel($0) }
                })) {
                    ModelOptions()
                }
                .pickerStyle(.menu).fixedSize().accessibilityIdentifier("fileModel")
                Text(L10n.files("24-bit FLAC · 44.1 kHz · Stereo")).foregroundStyle(.secondary)
            }
            if !files.entries.isEmpty {
                Toggle(L10n.files("Reduce by 3 dB and prevent clipping"), isOn: $files.headroom)
                    .help(L10n.files("Applies one gain to both channels for the entire track. Reduces further if needed to keep sample peaks below 0 dBFS."))
            }
        }.disabled(files.isRunning)
    }

    @ViewBuilder private var actions: some View {
        if files.isRunning {
            if !batch, let entry = files.entries.first {
                ProgressView(value: entry.state.progress).progressViewStyle(.linear)
                    .frame(width: 280).accessibilityLabel(L10n.files("Conversion progress"))
            }
            Button(files.isCancelling ? L10n.files("Cancelling…") : (batch ? L10n.files("Cancel Queue") : L10n.files("Cancel Conversion"))) {
                files.cancel()
            }.disabled(files.isCancelling)
        } else {
            HStack(spacing: 12) {
                Button(files.entries.isEmpty || files.complete ? L10n.files("Choose Audio Files…") : L10n.files("Add Files…")) {
                    store.presentOpenPanel()
                }.accessibilityIdentifier("openAudioFileButton")
                if files.complete {
                    Button(L10n.files("Show in Finder")) { files.revealOutputs() }.buttonStyle(.borderedProminent)
                } else if !files.entries.isEmpty {
                    Button(files.entries.contains { $0.state.output != nil } ? L10n.files("Convert Remaining") : L10n.files("Convert to FLAC")) {
                        if store.audibleStations.isEmpty && store.monitor.face.listeners == 0 {
                            files.chooseDestination(model: store.fileModel)
                        } else {
                            confirmLive = true
                        }
                    }.buttonStyle(.borderedProminent).accessibilityIdentifier("convertFileButton")
                }
            }.controlSize(.large).buttonBorderShape(.capsule)
        }
    }

    private var queue: some View {
        VStack(spacing: 10) {
            HStack {
                Text(L10n.files("Queue")).font(.title2.weight(.semibold))
                Text(L10n.files("%@ files", String(files.entries.count))).foregroundStyle(.secondary)
                Spacer()
                Button(L10n.files("Clear")) { files.clear() }.disabled(files.isRunning)
                    .accessibilityIdentifier("clearQueue")
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(files.entries) { entry in
                            row(entry)
                                .frame(height: 44)
                                .overlay(alignment: .bottom) {
                                    if entry.id != files.entries.last?.id { Divider() }
                                }
                                .id(entry.id)
                        }
                    }.padding(.horizontal, 14)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 44 * CGFloat(files.entries.count))
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
                .onChange(of: files.activeSource, initial: true) { _, source in
                    if let source { proxy.scrollTo(source) }
                }
            }
        }
    }

    private func row(_ entry: FileQueue.Entry) -> some View {
        let state = entry.state
        return HStack(spacing: 12) {
            Image(systemName: "music.note").foregroundStyle(.secondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.source.lastPathComponent).fontWeight(.medium)
                    .lineLimit(1).truncationMode(.middle).help(entry.source.path)
                if let message = feedback(for: state) {
                    Text(message).font(.caption).lineLimit(1).foregroundStyle(.secondary).help(message)
                }
            }
            Spacer(minLength: 0)
            switch state.phase {
            case .idle: Text(L10n.files("Queued")).foregroundStyle(.secondary)
            case .running:
                ProgressView(value: state.progress).progressViewStyle(.linear).frame(width: 104)
                    .accessibilityLabel(L10n.files("Conversion progress"))
            case .cancelled: Text(L10n.files("Cancelled")).foregroundStyle(.secondary)
            case .failed: Text(L10n.files("Failed")).foregroundStyle(.red)
            case .succeeded:
                if let output = state.output {
                    Button(L10n.files("Show in Finder"), systemImage: "magnifyingglass") {
                        NSWorkspace.shared.activateFileViewerSelecting([output])
                    }.labelStyle(.iconOnly).buttonStyle(.borderless).help(output.lastPathComponent)
                }
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel(L10n.files("Saved"))
            }
            if !files.isRunning { removeButton(entry) }
        }
    }

    private func removeButton(_ entry: FileQueue.Entry) -> some View {
        Button(L10n.files("Remove from Queue"), systemImage: "xmark.circle.fill") { files.remove(entry) }
            .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
            .help(L10n.files("Remove from Queue")).accessibilityLabel(L10n.files("Remove %@", entry.source.lastPathComponent))
    }

    private func feedback(for state: FileConversionState) -> String? {
        if let failure = state.failure { return L10n.fileFailure(failure) }
        if state.phase == .cancelled && !batch { return L10n.files("Conversion cancelled.") }
        guard state.phase == .succeeded else { return nil }
        let clipping = state.clippedSamples > 0 ? L10n.files("Peak clipping detected.") : nil
        let warnings = [clipping, state.metadataWarning.map { L10n.error($0) }].compactMap { $0 }
        return warnings.isEmpty ? nil : warnings.joined(separator: " ")
    }
}

#if DEBUG
private struct DragFixture: NSViewRepresentable {
    final class Source: NSView, NSDraggingSource {
        private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        override func mouseDown(with event: NSEvent) {}
        override func mouseDragged(with event: NSEvent) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let items = ["First.mp3", "Second.m4a", "Third.wav"].map { name in
                let url = folder.appendingPathComponent(name)
                try? Data().write(to: url)
                let item = NSDraggingItem(pasteboardWriter: url as NSURL)
                item.setDraggingFrame(bounds, contents: NSImage(systemSymbolName: "music.note", accessibilityDescription: nil))
                return item
            }
            beginDraggingSession(with: items, event: event, source: self)
        }
        func cleanUp() { try? FileManager.default.removeItem(at: folder) }
        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
    }
    func makeNSView(context: Context) -> Source { Source() }
    func updateNSView(_ nsView: Source, context: Context) {}
    static func dismantleNSView(_ nsView: Source, coordinator: ()) {
        nsView.cleanUp()
    }
}
#endif
