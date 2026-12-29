import Foundation
import Observation

/// Only compiled catalog entries can install data. The download never provides code,
/// the expected digest, a file name or a model architecture.
@MainActor @Observable
final class ModelLibrary {
    enum Status: Equatable {
        case available, downloading(Double), verifying, installed, failed
    }

    let directory: URL
    private var states: [String: Status] = [:]
    @ObservationIgnored private var transfers: [String: (id: UUID, task: URLSessionDownloadTask)] = [:]
    @ObservationIgnored var changed: (() -> Void)?

    init(directory: URL) {
        self.directory = directory
        for model in ModelCatalog.all where model.downloadURL != nil {
            let file = model.file(in: directory)
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            guard Self.matchesSize(file, model) else { states[model.id] = .failed; continue }
            // Engines always verify the archive again before constructing any tensors.
            states[model.id] = .installed
            Task.detached(priority: .utility) { [weak self] in
                do { _ = try model.verifiedArchive(at: file) }
                catch { await self?.invalidate(model) }
            }
        }
    }

    private func invalidate(_ model: RestorationModel) {
        guard states[model.id] == .installed else { return }
        states[model.id] = .failed
        changed?()
    }

    nonisolated private static func matchesSize(_ file: URL, _ model: RestorationModel) -> Bool {
        guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true && values.fileSize == Int(model.byteCount)
    }

    func status(_ model: RestorationModel) -> Status {
        model.downloadURL == nil ? .installed : states[model.id] ?? .available
    }

    var installed: [RestorationModel] { ModelCatalog.all.filter { status($0) == .installed } }

    func download(_ model: RestorationModel) {
        guard let url = model.downloadURL, transfers[model.id] == nil, status(model) != .installed else { return }
        let token = UUID()
        let delegate = WeightTransfer(model: model, directory: directory) { [weak self] event in
            guard let self, self.transfers[model.id]?.id == token else {
                if case .verified(let file) = event { try? FileManager.default.removeItem(at: file) }
                return
            }
            switch event {
            case .progress(let percent):
                if case .downloading(let current) = self.states[model.id], percent > current {
                    self.states[model.id] = .downloading(percent)
                }
            case .checking:
                self.states[model.id] = .verifying
            case .verified(let file):
                self.transfers[model.id] = nil
                defer { try? FileManager.default.removeItem(at: file) }
                do {
                    let target = model.file(in: self.directory)
                    if FileManager.default.fileExists(atPath: target.path) {
                        _ = try FileManager.default.replaceItemAt(target, withItemAt: file)
                    } else {
                        try FileManager.default.moveItem(at: file, to: target)
                    }
                    self.states[model.id] = .installed
                    self.changed?()
                } catch { self.states[model.id] = .failed }
            case .failed:
                self.transfers[model.id] = nil
                self.states[model.id] = .failed
            }
        }
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 1800
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let task = session.downloadTask(with: url)
        transfers[model.id] = (token, task)
        states[model.id] = .downloading(0)
        task.resume()
        session.finishTasksAndInvalidate()
    }

    func cancel(_ model: RestorationModel) {
        guard let transfer = transfers.removeValue(forKey: model.id) else { return }
        transfer.task.cancel()
        states[model.id] = .available
    }

    func remove(_ model: RestorationModel) throws {
        guard model.downloadURL != nil, status(model) == .installed else { return }
        let target = model.file(in: directory)
        if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
        states[model.id] = .available
        changed?()
    }

    #if DEBUG
    func simulateInstalled(_ model: RestorationModel) {
        states[model.id] = .installed
    }
    #endif
}

/// Each transfer owns a Foundation serial delegate queue. All hashing and parsing
/// happens there, and the main actor performs only the final same-volume rename.
private final class WeightTransfer: NSObject, URLSessionDownloadDelegate {
    enum Event: Sendable {
        case progress(Double), checking, verified(URL), failed
    }

    let model: RestorationModel
    let directory: URL
    let report: @MainActor @Sendable (Event) -> Void

    init(model: RestorationModel, directory: URL, report: @escaping @MainActor @Sendable (Event) -> Void) {
        self.model = model
        self.directory = directory
        self.report = report
    }

    private func emit(_ event: Event) {
        DispatchQueue.main.async { self.report(event) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let host = request.url?.host?.lowercased() ?? ""
        let allowed = host == "github.com" || host.hasSuffix(".githubusercontent.com")
        completionHandler(allowed && request.url?.scheme == "https" ? request : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten total: Int64, totalBytesExpectedToWrite expected: Int64) {
        guard total <= model.byteCount, expected <= model.byteCount else { downloadTask.cancel(); return }
        let step = max(model.byteCount / 200, 1)
        if total / step != (total - bytesWritten) / step {
            emit(.progress(Double(total) / Double(model.byteCount)))
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard (downloadTask.response as? HTTPURLResponse)?.statusCode == 200 else { emit(.failed); return }
        emit(.checking)
        let staging = directory.appendingPathComponent(UUID().uuidString + ".partial")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: location, to: staging)
            _ = try model.verifiedArchive(at: staging)
            emit(.verified(staging))
        } catch {
            try? FileManager.default.removeItem(at: staging)
            emit(.failed)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if error != nil { emit(.failed) }
    }
}
