import AVFoundation
import Foundation
import Photos
import SwiftUI

struct DeviceFile: Codable, Identifiable {
    var entry: Entry
    let path: String
    let package: Bool
    var favorite = false
    var id: String { entry.id }
}

struct Transfer: Codable, Identifiable {
    enum State: String, Codable { case active, failed, complete }
    let id: UUID
    let source: Entry
    var attempt: UUID
    var state: State
    var received: Int64 = 0
    var expected: Int64?
    var fraction: Double?
    var localID: String?
    var problem: String?
    var packagePath: String?
}

struct DeviceIndex: Codable {
    var files: [DeviceFile] = []
    var transfers: [Transfer] = []
}

private enum TransferEvent {
    case bytes(UUID, Int64, Int64)
    case fraction(UUID, Double)
    case ordinary(UUID, String)
    case package(UUID, String)
    case finish(UUID)
    case failure(UUID, String)
}

private final class TransferDelegate: NSObject, URLSessionDownloadDelegate, AVAssetDownloadDelegate, @unchecked Sendable
{
    let directory: URL
    let deliver: @MainActor (TransferEvent) -> Void
    init(directory: URL, deliver: @escaping @MainActor (TransferEvent) -> Void) {
        self.directory = directory
        self.deliver = deliver
    }
    private func post(_ event: TransferEvent) { DispatchQueue.main.async { self.deliver(event) } }
    private func attempt(_ task: URLSessionTask) -> UUID? { task.taskDescription.flatMap(UUID.init(uuidString:)) }
    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        if let id = attempt(downloadTask) { post(.bytes(id, totalBytesWritten, totalBytesExpectedToWrite)) }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let id = attempt(downloadTask) else { return }
        do {
            guard let http = downloadTask.response as? HTTPURLResponse, [200, 206].contains(http.statusCode),
                http.url?.scheme == "https"
            else {
                throw Issue("The download did not return a complete file.")
            }
            if http.statusCode == 206 {
                guard let count = try location.resourceValues(forKeys: [.fileSizeKey]).fileSize, count > 0,
                    http.value(forHTTPHeaderField: "Content-Range")?.lowercased() == "bytes 0-\(count-1)/\(count)"
                else {
                    throw Issue("The download did not return a complete file.")
                }
            }
            guard http.mimeType?.lowercased().contains("mpegurl") != true else {
                throw Issue("This download is a streaming playlist.")
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent(id.uuidString)
            try FileManager.default.moveItem(at: location, to: file)
            post(.ordinary(id, file.lastPathComponent))
        } catch { post(.failure(id, error.localizedDescription)) }
    }
    func urlSession(
        _ session: URLSession, assetDownloadTask: AVAssetDownloadTask, didLoad timeRange: CMTimeRange,
        totalTimeRangesLoaded loadedTimeRanges: [NSValue], timeRangeExpectedToLoad: CMTimeRange
    ) {
        guard let id = attempt(assetDownloadTask) else { return }
        let total = timeRangeExpectedToLoad.duration.seconds
        let seconds = loadedTimeRanges.reduce(0) { $0 + $1.timeRangeValue.duration.seconds }
        if total.isFinite, total > 0, seconds.isFinite { post(.fraction(id, min(1, seconds / total))) }
    }
    func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask, didFinishDownloadingTo location: URL)
    {
        if let id = attempt(assetDownloadTask) {
            let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).standardizedFileURL.path + "/"
            let path = location.standardizedFileURL.path
            if path.hasPrefix(home) { post(.package(id, String(path.dropFirst(home.count)))) }
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let id = attempt(task) else { return }
        if let error {
            post(.failure(id, error.localizedDescription))
        } else if task is AVAssetDownloadTask {
            post(.finish(id))
        }
    }
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        if let id = session.configuration.identifier { DispatchQueue.main.async { BackgroundSessions.finish(id) } }
    }
}

@MainActor
final class BackgroundSessions: NSObject, UIApplicationDelegate {
    static var callbacks: [String: () -> Void] = [:]
    static func finish(_ id: String) { callbacks.removeValue(forKey: id)?() }
    func application(
        _ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        Self.callbacks[identifier] = completionHandler
        if !DeviceLibrary.reconnectSession(identifier) { Self.finish(identifier) }
    }
}

@MainActor
final class DeviceLibrary: ObservableObject {
    // URLSession identifiers must match tasks scheduled by earlier versions.
    private static let backgroundSessionPrefix = "Piploft."
    private static var attached: [String: DeviceLibrary] = [:]
    private(set) var drive: Drive
    @Published private(set) var book: DeviceIndex
    @Published var error: String?
    private var readable = true
    private var detached = false
    private var directory: URL { drive.disk.root.appendingPathComponent("Files", isDirectory: true) }
    private lazy var sink = TransferDelegate(directory: directory) { [weak self] event in self?.handle(event) }
    private lazy var filesSession: URLSession = URLSession(
        configuration: config("files"), delegate: sink, delegateQueue: .main)
    private lazy var hlsSession = AVAssetDownloadURLSession(
        configuration: config("streams"), assetDownloadDelegate: sink, delegateQueue: .main)
    static func attach(to drive: Drive) -> DeviceLibrary {
        if let existing = attached[drive.disk.scope], existing.drive.api.session?.id == drive.api.session?.id {
            existing.drive = drive
            return existing
        }
        let library = DeviceLibrary(drive: drive)
        attached[drive.disk.scope] = library
        return library
    }
    static func reconnectSession(_ id: String) -> Bool {
        guard let credentials = try? Vault.read(Credentials.self, name: "session") else { return false }
        let prefix = backgroundSessionPrefix + credentials.scope + "."
        guard id == prefix + "streams" || id == prefix + "files" else { return false }
        let store = attached[credentials.scope] ?? attach(to: Drive(api: API(credentials)))
        if id == prefix + "streams" { _ = store.hlsSession } else { _ = store.filesSession }
        return true
    }
    private init(drive: Drive) {
        self.drive = drive
        do { book = try drive.disk.load(DeviceIndex.self, "device.json") ?? DeviceIndex() } catch {
            book = DeviceIndex()
            readable = false
            self.error = error.localizedDescription
        }
    }
    private func config(_ name: String) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.background(
            withIdentifier: Self.backgroundSessionPrefix + drive.disk.scope + "." + name)
        configuration.sessionSendsLaunchEvents = true
        return configuration
    }
    func reconnect() async {
        let a = await filesSession.allTasks
        let b = await hlsSession.allTasks
        let ids = Set((a + b).compactMap(\.taskDescription))
        for i in book.transfers.indices
        where book.transfers[i].state == .active && !ids.contains(book.transfers[i].attempt.uuidString) {
            book.transfers[i].state = .failed
            book.transfers[i].problem = L("Download interrupted. Retry to continue.")
        }
        for i in book.transfers.indices where book.transfers[i].state == .complete {
            if !book.files.contains(where: {
                $0.id == book.transfers[i].localID && FileManager.default.fileExists(atPath: url($0).path)
            }) {
                book.transfers[i].state = .failed
                book.transfers[i].problem = L("Offline file is unavailable. Download it again.")
            }
        }
        persist()
    }
    func detach() {
        Self.attached.removeValue(forKey: drive.disk.scope)
        detached = true
        for i in book.transfers.indices where book.transfers[i].state == .active {
            book.transfers[i].state = .failed
            book.transfers[i].problem = L("Download interrupted. Retry to continue.")
        }
        persist()
        filesSession.invalidateAndCancel()
        hlsSession.invalidateAndCancel()
    }
    private func persist() {
        guard readable else { return }
        do { try drive.disk.write(book, "device.json") } catch { self.error = error.localizedDescription }
    }
    func url(_ file: DeviceFile) -> URL {
        let base = file.package ? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true) : directory
        return base.appendingPathComponent(file.path)
    }
    func importFiles(_ urls: [URL]) throws {
        try drive.api.check()
        guard readable else { throw Issue("Unlock your device and try again.") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for url in urls {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let attrs = try url.resourceValues(forKeys: [.isRegularFileKey])
            guard attrs.isRegularFile == true else { throw Issue("Select a file to import.") }
            let name = url.lastPathComponent
            let entry = Entry.local(name: name, file: url)
            let filename = entry.id + (url.pathExtension.isEmpty ? "" : "." + url.pathExtension)
            let location = directory.appendingPathComponent(filename)
            try FileManager.default.copyItem(at: url, to: location)
            var next = book
            next.files.insert(DeviceFile(entry: entry, path: filename, package: false), at: 0)
            do {
                try drive.disk.write(next, "device.json")
                book = next
            } catch {
                try? FileManager.default.removeItem(at: location)
                throw error
            }
        }
    }
    func favorite(_ file: DeviceFile) {
        guard let i = book.files.firstIndex(where: { $0.id == file.id }) else { return }
        book.files[i].favorite.toggle()
        persist()
    }
    func clearCompleted() {
        book.transfers.removeAll { $0.state == .complete }
        persist()
    }
    func download(_ source: Entry, retry: UUID? = nil) async throws {
        guard readable else { throw Issue("Unlock your device and try again.") }
        guard case .media(let item, let url) = try await drive.access(source, download: true) else {
            throw Issue("Save this file to your drive first.")
        }
        if book.transfers.contains(where: { $0.source.id == item.id && $0.state == .active }) { return }
        let attempt = UUID()
        let task: URLSessionTask
        if url.pathExtension.lowercased() == "m3u8"
            || (url == item.stream && item.original != url && url.pathExtension.isEmpty)
        {
            let asset = AVURLAsset(url: url)
            let duration = try await asset.load(.duration)
            guard duration.seconds.isFinite, duration.seconds > 0, try await asset.load(.isPlayable) else {
                throw Issue("This stream is unavailable for offline viewing.")
            }
            task = hlsSession.makeAssetDownloadTask(
                downloadConfiguration: AVAssetDownloadConfiguration(asset: asset, title: item.name))
        } else {
            task = filesSession.downloadTask(with: url)
        }
        do {
            try drive.api.check()
            var next = book
            if let retry { next.transfers.removeAll { $0.id == retry } }
            next.transfers.insert(Transfer(id: retry ?? UUID(), source: item, attempt: attempt, state: .active), at: 0)
            try drive.disk.write(next, "device.json")
            book = next
            task.taskDescription = attempt.uuidString
            task.resume()
        } catch {
            task.cancel()
            throw error
        }
    }
    private func handle(_ event: TransferEvent) {
        guard !detached else { return }
        let id: UUID
        switch event {
        case .bytes(let value, _, _), .fraction(let value, _), .ordinary(let value, _), .package(let value, _),
            .finish(let value), .failure(let value, _):
            id = value
        }
        guard let i = book.transfers.firstIndex(where: { $0.attempt == id && $0.state != .complete }) else { return }
        switch event {
        case .bytes(_, let n, let total):
            book.transfers[i].received = n
            book.transfers[i].expected = total > 0 ? total : nil
            return
        case .fraction(_, let f):
            book.transfers[i].fraction = f
            return
        case .package(_, let path): book.transfers[i].packagePath = path
        case .failure(_, let text):
            book.transfers[i].state = .failed
            book.transfers[i].problem = text
        case .ordinary(_, let temp):
            let ext = (book.transfers[i].source.name as NSString).pathExtension
            let name = temp + (ext.isEmpty ? "" : "." + ext)
            do {
                if name != temp {
                    try FileManager.default.moveItem(
                        at: directory.appendingPathComponent(temp), to: directory.appendingPathComponent(name))
                }
                finish(i, path: name, package: false)
            } catch {
                book.transfers[i].state = .failed
                book.transfers[i].problem = error.localizedDescription
            }
        case .finish:
            if let path = book.transfers[i].packagePath {
                finish(i, path: path, package: true)
            } else {
                book.transfers[i].state = .failed
                book.transfers[i].problem = L("The stream did not finish downloading.")
            }
        }
        persist()
    }
    private func finish(_ index: Int, path: String, package: Bool) {
        let origin = book.transfers[index].source
        var entry = Entry(
            id: UUID().uuidString, name: origin.name, kind: origin.kind, size: origin.size, created: Date())
        if !package {
            entry.size = (try? directory.appendingPathComponent(path).resourceValues(forKeys: [.fileSizeKey]).fileSize)
                .map(Int64.init)
        }
        book.files.insert(DeviceFile(entry: entry, path: path, package: package), at: 0)
        book.transfers[index].localID = entry.id
        book.transfers[index].state = .complete
    }
    func saveVideoToPhotos(_ file: DeviceFile) async throws {
        guard try await drive.rights(), file.entry.kind == .video, !file.package else {
            throw Issue("Plus is required to save eligible videos to Photos.")
        }
        let access = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard access == .authorized || access == .limited else {
            throw Issue("Allow access to add a video to Photos, or export it to Files.")
        }
        try drive.api.check()
        let location = url(file)
        try await PHPhotoLibrary.shared().performChanges {
            _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: location)
        }
    }
}
