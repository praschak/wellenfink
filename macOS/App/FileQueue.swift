import AppKit
import Observation
import UniformTypeIdentifiers

@MainActor @Observable
final class FileQueue {
    // A progress update invalidates its row without rewriting the whole array.
    @Observable final class Entry: Identifiable {
        let source: URL
        var id: URL { source }
        var state = FileConversionState()

        init(source: URL) { self.source = source }
    }

    private let executor: ModelExecutor
    private let log: SupportLog
    private(set) var entries: [Entry] = []
    private(set) var isRunning = false
    private(set) var isCancelling = false
    private(set) var modelOverride: RestorationModel?
    var headroom = false
    private var converter: NativeFileConverter?
    private var activeIndex: Int?
    private var destination: URL?
    private var batchModel = ModelCatalog.mpascnet
    private var batchHeadroom = false

    init(executor: ModelExecutor, log: SupportLog) {
        self.executor = executor
        self.log = log
    }

    var activeSource: URL? { activeIndex.map { entries[$0].source } }
    var complete: Bool { !entries.isEmpty && entries.allSatisfy { $0.state.phase == .succeeded } }

    func clearModelOverride() { modelOverride = nil }

    func selectModel(_ id: String) {
        guard !isRunning, let model = ModelCatalog.all.first(where: { $0.id == id }) else { return }
        modelOverride = model
    }

    @discardableResult
    func add(_ urls: [URL]) -> Bool {
        guard !isRunning else { return false }
        let audio = urls.filter {
            $0.isFileURL && !$0.hasDirectoryPath &&
            UTType(filenameExtension: $0.pathExtension)?.conforms(to: .audio) == true
        }
        guard !audio.isEmpty else { return false }
        if complete { entries.removeAll() }
        var known = Set(entries.map { $0.source.standardizedFileURL })
        let additions = audio.filter { known.insert($0.standardizedFileURL).inserted }
        if !additions.isEmpty { entries.append(contentsOf: additions.map(Entry.init)) }
        return true
    }

    func remove(_ entry: Entry) {
        guard !isRunning else { return }
        entries.removeAll { $0.id == entry.id }
    }

    func clear() {
        guard !isRunning else { return }
        entries.removeAll()
    }

    func revealOutputs() {
        let outputs = entries.compactMap(\.state.output)
        if !outputs.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(outputs) }
    }

    func chooseDestination(model: RestorationModel) {
        guard !isRunning, let first = entries.first, !complete else { return }
        let panel: NSSavePanel
        if entries.count == 1 {
            panel = NSSavePanel()
            panel.allowedContentTypes = [UTType(filenameExtension: "flac")!]
            panel.nameFieldStringValue = model.outputName(for: first.source)
        } else {
            let folder = NSOpenPanel()
            folder.canChooseDirectories = true
            folder.canChooseFiles = false
            folder.allowsMultipleSelection = false
            folder.prompt = L10n.files("Choose Folder")
            panel = folder
        }
        panel.title = L10n.files("Restore to 24-bit FLAC")
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        start(at: url, model: model)
    }

    // The panel grants a single output URL for one file, or a directory for a batch.
    func start(at url: URL, model: RestorationModel) {
        guard !isRunning, !entries.isEmpty, !complete else { return }
        for index in entries.indices where entries[index].state.phase != .succeeded {
            entries[index].state = FileConversionState()
        }
        destination = url
        batchModel = model
        batchHeadroom = headroom
        isRunning = true
        advance(from: 0)
    }

    func cancel() {
        guard isRunning else { return }
        isCancelling = true
        converter?.cancel()
    }

    func logCurrent() {
        if let activeIndex { log.conversion(entries[activeIndex].state, model: batchModel) }
    }

    private func advance(from offset: Int) {
        guard !isCancelling, let destination,
              let index = entries.indices.dropFirst(offset).first(where: { entries[$0].state.phase == .idle }) else {
            converter = nil
            self.destination = nil
            activeIndex = nil
            isRunning = false
            isCancelling = false
            return
        }
        activeIndex = index
        let source = entries[index].source
        let batch = entries.count > 1
        let output = batch ? destination.appendingPathComponent(batchModel.outputName(for: source)) : destination
        let worker = NativeFileConverter(modelExecutor: executor, model: batchModel,
                                         headroom: batchHeadroom) { [weak self] state in
            // The converter delivers ordered snapshots, ending with a single terminal state.
            DispatchQueue.main.async { self?.receive(state, at: index) }
        }
        converter = worker
        do {
            try worker.start(source: source, destination: output, uniqueName: batch)
        } catch {
            receive(FileConversionState(phase: .failed, failure: error), at: index)
        }
    }

    private func receive(_ state: FileConversionState, at index: Int) {
        guard activeIndex == index else { return }
        let previous = entries[index].state.phase
        entries[index].state = state
        if previous != state.phase { logCurrent() }
        if state.phase != .running { advance(from: index + 1) }
    }
}

extension RestorationModel {
    func outputName(for source: URL) -> String {
        source.deletingPathExtension().lastPathComponent + "-" + id + ".flac"
    }
}
