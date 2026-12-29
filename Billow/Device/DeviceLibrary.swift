import AVFoundation
import Foundation
import Photos
import SwiftUI

// Coordinate Files/iCloud reads away from the main actor. Each importer owns only
// the temporary directory returned here, never the provider's original URL.
enum FileImport {
    static func stage(_ original: URL, forUpload: Bool) async throws -> URL {
        try Task.checkCancellation()
        let scoped = original.startAccessingSecurityScopedResource()
        defer { if scoped { original.stopAccessingSecurityScopedResource() } }
        guard original.isFileURL, !["", ".", "..", "/"].contains(original.lastPathComponent) else {
            throw Issue("Select a file to import.")
        }
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            let copy = directory.appendingPathComponent(original.lastPathComponent)
            var coordinationError: NSError?
            var copyError: Error?
            NSFileCoordinator().coordinate(readingItemAt: original, options: [], error: &coordinationError) { local in
                do {
                    let values = try local.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                    guard values.isRegularFile == true else { throw Issue("Select a file to import.") }
                    if forUpload, let size = values.fileSize, size <= 0 || size > TransferLimits.partSize * TransferLimits.maxParts {
                        throw UploadFailure.invalidFile
                    }
                    try fm.copyItem(at: local, to: copy)
                } catch { copyError = error }
            }
            if let failure = coordinationError { throw failure }
            if let failure = copyError { throw failure }
            try Task.checkCancellation()
            return copy
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }
}

// Clearing transfer history does not delete an offline file. Keep just enough
// identity to find that same copy again, without retaining a signed URL.
struct DownloadOrigin: Codable, Equatable {
    let node: Int64
    let source: String?
    let name: String
    let created: Date?
    let size: Int64?

    init?(_ entry: Entry) {
        guard let node = entry.node else { return nil }
        self.node = node
        source = entry.source
        name = entry.name
        created = entry.created
        size = entry.size
    }
}

struct DeviceFile: Codable, Identifiable {
    var entry: Entry
    let path: String
    let package: Bool
    var favorite = false
    var origin: DownloadOrigin?
    var folder: String?
    var id: String { entry.id }
}

struct Transfer: Codable, Identifiable {
    enum State: String, Codable { case active, paused, failed, complete }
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
    var streamFinished: Bool?

    // Optional so queues written by earlier versions still decode.
    enum FollowUp: String, Codable { case refresh, playlist, resume, remoteStream }
    var login: UUID?
    var checkpoint: DownloadCheckpoint?
    var whole: Bool?
    var resumedPackage: Bool?
    var restarted: Bool?
    var retryWhenConnected: Bool?
    var requestedAt: Date?
    var plusUntil: Date?
    var followUp: FollowUp?
    var rejected: Set<URL>?
    var address: URL? { fraction != nil ? source.stream ?? source.original : source.original ?? source.stream }
    var filename: String {
        let ext = (source.name as NSString).pathExtension
        return ext.isEmpty || ext.utf8.count > 200 ? attempt.uuidString : attempt.uuidString + "." + ext
    }
    func acceptsFileSize(_ count: Int64) -> Bool {
        guard count > 0 else { return false }
        // A transcoded stream need not have the original object's byte count.
        guard let size = source.size, size > 0, address != source.stream else { return true }
        return size == count
    }
}

struct DeviceIndex: Codable {
    var folders: [String]?
    var files: [DeviceFile] = []
    var transfers: [Transfer] = []
    var nextBackgroundPart: Date?
}

private enum OfflineStream {
    private static var home: URL { URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true) }

    static func reference(to location: URL) -> String? {
        // AVFoundation can return a Library path relative to the app container.
        let relative = location.relativePath
        if relative.hasPrefix("Library/"), !relative.split(separator: "/").contains("..") { return relative }
        guard location.isFileURL else { return nil }
        let url = location.absoluteURL.standardizedFileURL
        let base = home.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let components = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        if components.starts(with: base), components.count > base.count {
            return components.dropFirst(base.count).joined(separator: "/")
        }
        // System-managed locations outside the app container must be reopened at the URL supplied.
        return url.path
    }

    static func url(_ reference: String) -> URL {
        if reference.hasPrefix("/") { return URL(fileURLWithPath: reference, isDirectory: true) }
        return home.appendingPathComponent(reference, isDirectory: true)
    }

    static func isAvailable(_ reference: String) -> Bool {
        let location = url(reference)
        return FileManager.default.fileExists(atPath: location.path)
            && AVURLAsset(url: location).assetCache?.isPlayableOffline == true
    }
}

private enum TransferEvent {
    case bytes(UUID, Int64, Int64)
    case fraction(UUID, Double)
    case missingFile(UUID)
    case playlist(UUID, URL)
    case ordinary(UUID)
    case slice(UUID, DownloadSlice)
    case whole(UUID)
    case interrupted(UUID, String, Bool)
    case package(UUID, String)
    case finish(UUID)
    case failure(UUID, String)
}

private final class TransferDelegate: NSObject, URLSessionDownloadDelegate, AVAssetDownloadDelegate, @unchecked Sendable
{
    // Both sessions deliver on the main serial delegate queue. Only HLS tasks use this map.
    private var earlyLocations: [Int: String] = [:]
    private var results: [UUID: TransferEvent] = [:]
    let directory: URL
    let transfer: @MainActor (UUID) -> Transfer?
    let deliver: @MainActor (TransferEvent) -> Void
    let drained: @MainActor (String) -> Void
    init(directory: URL, transfer: @escaping @MainActor (UUID) -> Transfer?,
         drained: @escaping @MainActor (String) -> Void, deliver: @escaping @MainActor (TransferEvent) -> Void) {
        self.drained = drained
        self.directory = directory
        self.transfer = transfer
        self.deliver = deliver
    }
    // Serialize delivery with reconnect() on the main delegate queue. A staged file
    // still awaiting its terminal callback is not an interrupted download.
    @MainActor func awaitingCompletion(_ id: UUID) -> Bool { results[id] != nil }
    @MainActor func bindPackage(_ task: AVAssetDownloadTask, to id: UUID) {
        // AVFoundation may announce a location before we can set taskDescription.
        if let path = earlyLocations.removeValue(forKey: task.taskIdentifier) { deliver(.package(id, path)) }
    }
    private func post(_ event: TransferEvent) { MainActor.assumeIsolated { self.deliver(event) } }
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
            results[id] = try stage(downloadTask, id: id, location: location)
        } catch { results[id] = .failure(id, error.userMessage) }
    }

    // The URLSession temporary file disappears as soon as this delegate callback returns.
    // Stage only a complete response. Publish it after didCompleteWithError succeeds.
    private func stage(_ task: URLSessionDownloadTask, id: UUID, location: URL) throws -> TransferEvent {
        let incomplete = Issue("The download did not return a complete file.")
        guard let http = task.response as? HTTPURLResponse, let url = http.url, url.scheme?.lowercased() == "https"
        else { throw incomplete }
        guard let row = MainActor.assumeIsolated({ self.transfer(id) }) else { throw Issue.changed }
        if row.whole == false, [400, 416].contains(http.statusCode) { return .whole(id) }
        if [401, 403, 404, 410].contains(http.statusCode) { return .missingFile(id) }
        guard let count = try location.resourceValues(forKeys: [.fileSizeKey]).fileSize else { throw incomplete }
        let response = try DownloadCheckpoint.validate(http, length: Int64(count), previous: row.checkpoint,
                                                       whole: row.whole != false)
        // A middle slice is binary data; only sniff the beginning of a representation.
        if row.checkpoint == nil || http.statusCode == 200 {
            let handle = try FileHandle(forReadingFrom: location)
            defer { try? handle.close() }
            let prefix = String(decoding: try handle.read(upToCount: 128) ?? Data(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}"))).lowercased()
            let type = http.mimeType?.lowercased() ?? ""
            if prefix.hasPrefix("#extm3u") || type.contains("mpegurl") { return .playlist(id, url) }
            let errorPage = type == "text/html" || type == "application/json" || type.hasSuffix("+json")
                || prefix.hasPrefix("<html") || prefix.hasPrefix("<!doctype html") || prefix.hasPrefix("<error")
                || prefix.hasPrefix("{") || prefix.hasPrefix("[")
            let xmlError = prefix.hasPrefix("<?xml") && (prefix.contains("<error") || row.source.kind == .video)
            if (row.source.kind == .video || row.source.kind == .image) && (errorPage || xmlError) {
                return .missingFile(id)
            }
        }
        switch response {
        case .requestWhole: return .whole(id)
        case .segment(let checkpoint):
            guard row.acceptsFileSize(checkpoint.total) else { return .missingFile(id) }
            let slice = try DownloadSlice.stage(location, attempt: id, directory: directory,
                                                previous: row.checkpoint?.offset ?? 0, checkpoint: checkpoint)
            return .slice(id, slice)
        case .complete:
            guard row.acceptsFileSize(Int64(count)) else { return .missingFile(id) }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: location, to: directory.appendingPathComponent(id.uuidString))
            return .ordinary(id)
        }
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
    private func recordPackage(_ task: AVAssetDownloadTask, at location: URL) {
        guard let path = OfflineStream.reference(to: location) else { return }
        if let id = attempt(task) {
            post(.package(id, path))
        } else {
            earlyLocations[task.taskIdentifier] = path
        }
    }
    @available(iOS 18.0, *)
    func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask, willDownloadTo location: URL) {
        recordPackage(assetDownloadTask, at: location)
    }
    func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask, didFinishDownloadingTo location: URL) {
        recordPackage(assetDownloadTask, at: location)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let stream = task as? AVAssetDownloadTask
        let earlyPath = stream.flatMap { earlyLocations.removeValue(forKey: $0.taskIdentifier) }
        guard let id = attempt(task) else { return }
        let result = results.removeValue(forKey: id)
        if let earlyPath { post(.package(id, earlyPath)) }
        else if let stream, stream.urlAsset.url.isFileURL,
                MainActor.assumeIsolated({ self.transfer(id)?.packagePath == nil }) {
            recordPackage(stream, at: stream.urlAsset.url)
        }
        if let error {
            if case .ordinary? = result, MainActor.assumeIsolated({ self.transfer(id) }) != nil {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(id.uuidString))
            }
            if case .slice(_, let slice)? = result { try? FileManager.default.removeItem(at: slice.staged) }
            if let network = error as? URLError,
               [.cancelled, .networkConnectionLost, .notConnectedToInternet, .timedOut, .cannotConnectToHost,
                .cannotFindHost, .dnsLookupFailed].contains(network.code) {
                post(.interrupted(id, error.userMessage, network.code == .cancelled))
            } else {
                post(.failure(id, error.userMessage))
            }
        } else if let result {
            post(result)
        } else if stream != nil {
            post(.finish(id))
        } else {
            post(.failure(id, L("The download did not return a complete file.")))
        }
    }
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        if let id = session.configuration.identifier { MainActor.assumeIsolated { self.drained(id) } }
    }
}

@MainActor
final class BackgroundSessions: NSObject, UIApplicationDelegate {
    static func endLogin(_ credentials: Credentials?) {
        UploadQueue.endLogin(credentials)
        DeviceLibrary.endLogin(credentials)
    }
    static var callbacks: [String: () -> Void] = [:]
    static func finish(_ id: String) { callbacks.removeValue(forKey: id)?() }
    func application(
        _ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        Self.callbacks[identifier] = completionHandler
        if identifier.hasPrefix("Billow."), UploadQueue.reconnectSession(identifier) { return }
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
    private var retryBatch: Task<Void, Never>?
    @Published private(set) var retryingFailures = false
    private var preparing: Set<UUID> = []
    private var paused: [UUID: URLSessionTask] = [:]
    private var appending: Set<UUID> = []
    private var handoffs: Set<UUID> = []
    private var initialSync = false
    private var waitingEvents: Set<String> = []
    private var drainedEvents: Set<String> = []
    private static let writer = DownloadWriter()
    private let login: UUID
    private var lease: UIBackgroundTaskIdentifier = .invalid
    private var reconnecting = false
    private var needsReconnect = false
    private var cleanedFragments = false

    // All foreground transfers for this account share one budget, including HLS.
    private var metered: [UUID: URLSessionTask] = [:]
    private var previousBytes: [UUID: Int64] = [:]
    private var held: Set<UUID> = []
    private var deadline = ContinuousClock.now
    private var ticker: Task<Void, Never>?
    private var deliveries: [UUID: TransferEvent] = [:]

    private func meter(_ task: URLSessionTask, attempt: UUID) {
        guard metered[attempt] == nil else { return }
        metered[attempt] = task
        previousBytes[attempt] = max(0, task.countOfBytesReceived)
        guard ticker == nil else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard let self, !self.detached else { return }
                self.balanceBandwidth()
                if self.metered.isEmpty && self.deliveries.isEmpty {
                    self.ticker = nil
                    return
                }
            }
        }
    }

    func releaseBandwidthHolds() {
        deadline = .now
        previousBytes.removeAll()
        resumeHeldTasks()
    }

    private func resumeHeldTasks() {
        for id in held {
            if let task = metered[id], task.state != .completed && task.state != .canceling { task.resume() }
        }
        held.removeAll()
        let ready = deliveries
        deliveries.removeAll()
        for (id, event) in ready {
            if book.transfers.contains(where: { $0.attempt == id && $0.state == .active }) {
                handle(event, paced: true)
            }
        }
    }

    private func balanceBandwidth() {
        let now = ContinuousClock.now
        let plus = drive.member == true && (drive.membershipExpiration ?? .distantPast) > Date()
        guard !plus, UIApplication.shared.applicationState == .active else {
            releaseBandwidthHolds()
            return
        }
        var bytes = 0.0
        for (id, task) in metered {
            let current = max(0, task.countOfBytesReceived)
            // Never charge a foreground session for data received while the process was suspended.
            if let prior = previousBytes.updateValue(current, forKey: id) { bytes += Double(max(0, current - prior)) }
        }
        if bytes > 0 {
            deadline = max(now.advanced(by: .milliseconds(-50)), deadline)
                .advanced(by: .seconds(bytes / Double(TransferLimits.freeDownloadRate)))
        }
        if deadline > now {
            for (id, task) in metered where task.state == .running {
                if held.insert(id).inserted { task.suspend() }
            }
        } else {
            resumeHeldTasks()
        }
    }

    private func stopMeter(_ id: UUID) {
        guard metered[id] != nil else { return }
        balanceBandwidth()
        metered[id] = nil
        held.remove(id)
        previousBytes[id] = nil
    }
    private var directory: URL { drive.disk.root.appendingPathComponent("Files", isDirectory: true) }
    private lazy var sink = TransferDelegate(directory: directory, transfer: { [weak self] id in
        guard let self, self.currentLogin, self.loadBookIfNeeded() else { return nil }
        return self.book.transfers.first {
            $0.attempt == id && $0.state != .complete && ($0.login == nil || $0.login == self.login)
        }
    }, drained: { [weak self] id in
        guard let self, !self.detached else { BackgroundSessions.finish(id); return }
        self.waitingEvents.remove(id)
        self.drainedEvents.insert(id)
        self.finishEvents()
        if self.needsReconnect { Task { await self.reconnect() } }
    }) { [weak self] event in self?.handle(event) }
    private lazy var filesSession: URLSession = URLSession(
        configuration: config("files"), delegate: sink, delegateQueue: .main)
    private lazy var hlsSession = AVAssetDownloadURLSession(
        configuration: config("streams"), assetDownloadDelegate: sink, delegateQueue: .main)
    static func attach(to drive: Drive) -> DeviceLibrary {
        if let existing = attached[drive.disk.scope] {
            if existing.login == drive.api.session?.id {
                existing.drive = drive
                return existing
            }
            existing.detach()
        }
        let library = DeviceLibrary(drive: drive)
        attached[drive.disk.scope] = library
        return library
    }
    static func reconnectSession(_ id: String) -> Bool {
        guard !Identity.cleanupPending, !UserDefaults.standard.bool(forKey: Settings.namespace + ".clearSession"),
              let credentials = try? Vault.read(Credentials.self, name: "session"),
              !UploadQueue.revoked(credentials) else { return false }
        let prefix = backgroundSessionPrefix + credentials.scope + "."
        guard id == prefix + "streams" || id == prefix + "files" else { return false }
        let store: DeviceLibrary
        if let current = attached[credentials.scope] {
            guard !current.detached, current.login == credentials.id else { return false }
            store = current
        } else {
            store = attach(to: Drive(api: API(credentials)))
        }
        if store.drainedEvents.contains(id) {
            store.finishEvents()
            return true
        }
        store.waitingEvents.insert(id)
        if id == prefix + "streams" { _ = store.hlsSession } else { _ = store.filesSession }
        return true
    }
    private init(drive: Drive) {
        self.drive = drive
        login = drive.api.session!.id
        do { book = try drive.disk.load(DeviceIndex.self, "device.json") ?? DeviceIndex() } catch {
            book = DeviceIndex()
            readable = false
            self.error = error.userMessage
        }
    }
    private func loadBookIfNeeded() -> Bool {
        guard !readable else { return true }
        do {
            book = try drive.disk.load(DeviceIndex.self, "device.json") ?? DeviceIndex()
            readable = true
            error = nil
            return true
        } catch {
            self.error = error.userMessage
            return false
        }
    }

    private func config(_ name: String) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.background(
            withIdentifier: Self.backgroundSessionPrefix + drive.disk.scope + "." + name)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        return configuration
    }
    private var currentLogin: Bool {
        guard !detached, drive.api.active, let credentials = drive.api.session,
              credentials.id == login, !UploadQueue.revoked(credentials) else { return false }
        return !UserDefaults.standard.bool(forKey: Settings.namespace + ".clearSession")
    }

    static func endLogin(_ credentials: Credentials?) {
        guard let credentials else { return }
        if let store = attached[credentials.scope] {
            if store.login == credentials.id { store.detach() }
        } else {
            // A revoked account can still have tasks in the daemon before Desk exists.
            DeviceLibrary(drive: Drive(api: API(credentials))).detach()
        }
    }

    private func beginLease() {
        guard lease == .invalid else { return }
        lease = UIApplication.shared.beginBackgroundTask(withName: "Continue offline download") { [weak self] in
            self?.finishEvents(expired: true)
        }
    }

    private func finishEvents(expired: Bool = false) {
        // Never hold a system completion handler indefinitely for a network refresh.
        // The durable follow-up can be picked up on the next foreground transition.
        let handingOffInBackground = !handoffs.isEmpty && UIApplication.shared.applicationState != .active
        if !expired, lease != .invalid, !appending.isEmpty || handingOffInBackground { return }
        if expired || (handoffs.isEmpty && appending.isEmpty) { endLease() }
        for id in drainedEvents where BackgroundSessions.callbacks[id] != nil {
            drainedEvents.remove(id)
            BackgroundSessions.finish(id)
        }
    }

    private func endLease() {
        guard lease != .invalid else { return }
        UIApplication.shared.endBackgroundTask(lease)
        lease = .invalid
    }

    private func cleanFragments() {
        guard !cleanedFragments, appending.isEmpty else { return }
        let fm = FileManager.default
        let root = DownloadCheckpoint.root(in: directory)
        let keep = Set(book.transfers.compactMap { $0.checkpoint?.file.uuidString })
        for url in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            let name = url.lastPathComponent
            if let id = UUID(uuidString: name), !keep.contains(id.uuidString) {
                try? fm.removeItem(at: url)
            } else if url.pathExtension == "incoming",
                      let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                      !sink.awaitingCompletion(id) {
                try? fm.removeItem(at: url)
            }
        }
        cleanedFragments = true
    }

    func reconnectAfterUnlock() async {
        await reconnect()
    }

    func reconnect() async {
        guard currentLogin, loadBookIfNeeded() else { return }
        guard !reconnecting, waitingEvents.isEmpty else { needsReconnect = true; return }
        reconnecting = true
        needsReconnect = false
        defer {
            reconnecting = false
            if needsReconnect, waitingEvents.isEmpty { Task { await self.reconnect() } }
        }
        cleanFragments()
        let known = Set(book.transfers.map(\.attempt))
        var tasks = await filesSession.allTasks
        tasks.append(contentsOf: await hlsSession.allTasks)
        guard currentLogin else { return }
        // A task can leave allTasks just before its terminal delegate callback.
        // Give the main delegate queue a turn before treating it as lost.
        if !initialSync, book.transfers.contains(where: { row in
            row.state == .active && known.contains(row.attempt) &&
                !tasks.contains { $0.taskDescription == row.attempt.uuidString }
        }) {
            await Task.yield()
            guard currentLogin else { return }
            tasks = await filesSession.allTasks
            tasks.append(contentsOf: await hlsSession.allTasks)
            guard currentLogin else { return }
        }
        guard waitingEvents.isEmpty else { needsReconnect = true; return }
        var live = Set<UUID>()
        for task in tasks where task.state == .running || task.state == .suspended {
            guard let id = task.taskDescription.flatMap(UUID.init(uuidString:)),
                  let row = book.transfers.first(where: { $0.attempt == id }),
                  row.login == nil || row.login == login,
                  row.state == .active || row.state == .paused,
                  live.insert(id).inserted else { task.cancel(); continue }
            guard known.contains(id) else { continue } // Started during allTasks.
            if let stream = task as? AVAssetDownloadTask { sink.bindPackage(stream, to: id) }
            if row.state == .paused {
                if task.state == .running { task.suspend() }
                paused[id] = task
            } else {
                if task.state == .suspended && !held.contains(id) { task.resume() }
                meter(task, attempt: id)
            }
        }
        initialSync = true
        for i in book.transfers.indices {
            let row = book.transfers[i]
            guard known.contains(row.attempt), !live.contains(row.attempt),
                  !preparing.contains(row.attempt), !appending.contains(row.attempt),
                  !sink.awaitingCompletion(row.attempt), deliveries[row.attempt] == nil else { continue }
            if let task = metered[row.attempt], task.state == .running || task.state == .suspended { continue }
            paused[row.attempt] = nil
            switch row.state {
            case .complete:
                if !book.files.contains(where: { $0.id == row.localID && isAvailable($0) }) {
                    fail(i, L("Offline file is unavailable. Download it again."))
                }
            case .paused: break
            case .failed, .active:
                guard row.state == .active || row.retryWhenConnected == true else { continue }
                if recover(i) { continue }
                guard row.login == nil || row.login == login else {
                    book.transfers[i].state = .paused
                    continue
                }
                book.transfers[i].state = .active
                book.transfers[i].problem = nil
                book.transfers[i].followUp = row.followUp ?? .resume
                resumeFollowUp(book.transfers[i])
            }
        }
        persist()
    }
    func detach() {
        guard !detached else { return }
        if Self.attached[drive.disk.scope] === self { Self.attached.removeValue(forKey: drive.disk.scope) }
        detached = true
        retryBatch?.cancel()
        ticker?.cancel()
        metered.removeAll()
        paused.removeAll()
        deliveries.removeAll()
        held.removeAll()
        for i in book.transfers.indices where book.transfers[i].state == .active {
            book.transfers[i].state = .paused
        }
        persist()
        filesSession.invalidateAndCancel()
        hlsSession.invalidateAndCancel()
        endLease()
        for id in waitingEvents.union(drainedEvents) { BackgroundSessions.finish(id) }
    }
    private func commit(_ next: DeviceIndex) throws {
        try drive.disk.write(next, "device.json")
        book = next
        error = nil
    }
    private func persist() {
        guard readable else { return }
        do {
            try drive.disk.write(book, "device.json")
            error = nil
        } catch { self.error = error.userMessage }
    }
    func url(_ file: DeviceFile) -> URL {
        file.package ? OfflineStream.url(file.path) : directory.appendingPathComponent(file.path)
    }
    func requireAvailable(_ file: DeviceFile) throws {
        try drive.api.check()
        guard !detached else { throw Issue.changed }
        guard isAvailable(file) else {
            let issue = Issue("Offline file is unavailable. Download it again.")
            if let index = book.transfers.firstIndex(where: { $0.localID == file.id && $0.state == .complete }),
               book.files.contains(where: { $0.id == file.id && $0.path == file.path }) {
                fail(index, issue.localizedDescription)
                persist()
            }
            throw issue
        }
    }
    private func isAvailable(_ file: DeviceFile) -> Bool {
        if file.package { return OfflineStream.isAvailable(file.path) }
        guard let values = try? url(file).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let count = values.fileSize else { return false }
        return file.entry.size.map { $0 == Int64(count) } ?? true
    }
    // Keep logical folders separate from opaque download paths and HLS package URLs.
    static var space: (total: Int64, free: Int64)? {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        guard let values = try? home.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]),
              let total = values.volumeTotalCapacity, total > 0, let free = values.volumeAvailableCapacityForImportantUsage else { return nil }
        return (Int64(total), max(0, min(Int64(total), free)))
    }
    func makeFolder(_ name: String) throws {
        try drive.api.check()
        guard !detached, loadBookIfNeeded() else { throw Issue.changed }
        var next = book
        var folders = next.folders ?? []
        guard !name.isEmpty, !folders.contains(where: { $0.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
            throw Issue("Choose a different folder name.")
        }
        folders.append(name)
        next.folders = folders
        try commit(next)
    }
    func updateFile(_ file: DeviceFile, edit: (inout DeviceFile) -> Void) throws {
        try drive.api.check()
        guard !detached, readable, let index = book.files.firstIndex(where: { $0.id == file.id && $0.path == file.path })
        else { throw Issue.changed }
        var next = book
        edit(&next.files[index])
        try commit(next)
    }
    func deleteLocal(_ file: DeviceFile) throws {
        try drive.api.check()
        guard !detached, readable, book.files.contains(where: { $0.id == file.id && $0.path == file.path }),
              !book.transfers.contains(where: { $0.localID == file.id && $0.state != .complete }) else {
            throw Issue("Remove the pending transfer first.")
        }
        let target = url(file)
        let fm = FileManager.default
        guard !file.path.isEmpty, file.path != ".", file.path != "..",
              file.package ? target.pathExtension.lowercased() == "movpkg" : (file.path as NSString).lastPathComponent == file.path
        else { throw Issue.invalid }
        var next = book
        next.files.removeAll { $0.id == file.id }
        next.transfers.removeAll { $0.localID == file.id && $0.state == .complete }
        let remove = !next.files.contains { $0.path == file.path }
        let original = book
        try commit(next)
        if remove && fm.fileExists(atPath: target.path) {
            do { try fm.removeItem(at: target) }
            catch { try commit(original); throw error }
        }
        try drive.editIndex { $0.watched.removeAll { $0.id == file.id } }
    }
    func importStagedCopy(_ copy: URL, folder: String? = nil) throws {
        try drive.api.check()
        guard !detached, loadBookIfNeeded() else { throw Issue("Unlock your device and try again.") }
        let fm = FileManager.default
        let parent = copy.deletingLastPathComponent()
        guard UUID(uuidString: parent.lastPathComponent) != nil,
              parent.deletingLastPathComponent().standardizedFileURL.path == fm.temporaryDirectory.standardizedFileURL.path,
              try copy.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        else { throw Issue("Select a file to import.") }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let entry = Entry.local(name: copy.lastPathComponent, file: copy)
        let ext = copy.pathExtension
        let filename = entry.id + (ext.isEmpty || ext.utf8.count > 200 ? "" : "." + ext)
        let location = directory.appendingPathComponent(filename)
        try fm.moveItem(at: copy, to: location)
        var next = book
        next.files.insert(DeviceFile(entry: entry, path: filename, package: false, folder: folder), at: 0)
        do {
            try drive.disk.write(next, "device.json")
            book = next
            error = nil
        } catch {
            try? fm.removeItem(at: location)
            throw error
        }
    }
    func favorite(_ file: DeviceFile) {
        guard let i = book.files.firstIndex(where: { $0.id == file.id }) else { return }
        book.files[i].favorite.toggle()
        persist()
    }
    func clearCompleted(_ ids: Set<UUID>) {
        var next = book
        for row in next.transfers where row.state == .complete && ids.contains(row.id) {
            if let i = next.files.firstIndex(where: { $0.id == row.localID && $0.origin == nil }) {
                next.files[i].origin = DownloadOrigin(row.source)
            }
        }
        next.transfers.removeAll { $0.state == .complete && ids.contains($0.id) }
        do { try commit(next) } catch { self.error = error.userMessage }
    }
    func pause(_ id: UUID) {
        guard currentLogin, let i = book.transfers.firstIndex(where: { $0.id == id && $0.state == .active })
        else { return }
        let attempt = book.transfers[i].attempt
        var next = book
        next.transfers[i].state = .paused
        do { try commit(next) } catch {
            book = next
            self.error = error.userMessage
        }
        if let task = metered.removeValue(forKey: attempt) {
            // A user pause takes ownership of any existing rate-limit suspension.
            if held.remove(attempt) == nil, task.state == .running { task.suspend() }
            previousBytes[attempt] = nil
            paused[attempt] = task
        }
    }

    func remove(_ id: UUID) {
        guard currentLogin, let row = book.transfers.first(where: { $0.id == id }),
              row.state == .paused || row.state == .failed else { return }
        var next = book
        next.transfers.removeAll { $0.id == id }
        do { try commit(next) } catch { self.error = error.userMessage; return }
        paused.removeValue(forKey: row.attempt)?.cancel()
        deliveries[row.attempt] = nil
        if let checkpoint = row.checkpoint { discard(checkpoint) }
        // Only delete this attempt's unindexed staging file. Never remove a user file or a system asset.
        for name in Set([row.attempt.uuidString, row.filename]) where !book.files.contains(where: { $0.path == name }) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    private func discard(_ checkpoint: DownloadCheckpoint) {
        guard !book.transfers.contains(where: { $0.checkpoint?.file == checkpoint.file }) else { return }
        try? FileManager.default.removeItem(at: checkpoint.location(in: directory))
    }

    private func run(_ task: URLSessionTask, attempt: UUID) {
        meter(task, attempt: attempt)
        if deadline > .now, UIApplication.shared.applicationState == .active {
            // New tasks start suspended. Only the budget timer or background transition resumes them.
            held.insert(attempt)
        } else { task.resume() }
    }

    // Keep the batch with the account so navigation does not cancel it. Revalidate
    // each attempt after the previous download may have yielded to user actions.
    func retryFailed(_ rows: [Transfer]) {
        guard currentLogin, !rows.isEmpty, retryBatch == nil else { return }
        retryingFailures = true
        retryBatch = Task {
            defer { retryBatch = nil; retryingFailures = false }
            for row in rows {
                guard !Task.isCancelled, currentLogin else { return }
                guard book.transfers.contains(where: {
                    $0.id == row.id && $0.attempt == row.attempt && $0.state == .failed
                }) else { continue }
                do {
                    _ = try await download(row.source, retry: row.id)
                } catch {
                    guard !Task.isCancelled, currentLogin else { return }
                    if let i = book.transfers.firstIndex(where: {
                        $0.id == row.id && $0.attempt == row.attempt && $0.state == .failed
                    }) {
                        book.transfers[i].problem = error.userMessage
                        persist()
                    }
                }
            }
        }
    }

    func download(_ source: Entry, retry: UUID? = nil, onCreated: () -> Void = {}) async throws -> Transfer.State {
        try drive.api.check()
        guard currentLogin, loadBookIfNeeded() else { throw Issue("Unlock your device and try again.") }
        let handoff = UUID()
        handoffs.insert(handoff)
        beginLease()
        defer { handoffs.remove(handoff); finishEvents() }
        if !initialSync, !reconnecting, waitingEvents.isEmpty { await reconnect() }
        guard currentLogin else { throw Issue.changed }
        func matches(_ row: Transfer) -> Bool {
            if let node = source.node { return row.source.node == node }
            return row.source.id == source.id
        }
        if book.transfers.contains(where: { matches($0) && $0.state == .active }) { return .active }
        let index = book.transfers.firstIndex { row in
            (row.state == .failed || row.state == .paused) && (retry.map { row.id == $0 } ?? matches(row))
        }
        if let retry, index == nil { return book.transfers.first { $0.id == retry }?.state ?? .active }
        if let index {
            let row = book.transfers[index]
            let attempt = row.attempt
            let task = paused[attempt]
            let attached = (task?.state == .suspended || task?.state == .running) && (row.login == nil || row.login == login)
            if attached || appending.contains(attempt) || sink.awaitingCompletion(attempt)
                || deliveries[attempt] != nil || handoffs.contains(attempt) {
                var next = book
                next.transfers[index].state = .active
                next.transfers[index].problem = nil
                try commit(next)
                if let task, attached {
                    paused[attempt] = nil
                    if task.state == .running { meter(task, attempt: attempt) }
                    else { run(task, attempt: attempt) }
                }
                return .active
            }
            // On cold launch a suspended native task may not have been delivered yet.
            // Let reconciliation own it instead of racing it with a second request.
            if row.login == nil || row.login == login, !initialSync || !waitingEvents.isEmpty {
                var next = book
                next.transfers[index].state = .active
                next.transfers[index].problem = nil
                try commit(next)
                needsReconnect = true
                return .active
            }
            if recover(index) { return book.transfers[index].state }
            guard preparing.insert(attempt).inserted else { return .active }
            defer { preparing.remove(attempt) }
            try await start(row.source, replacing: row)
            return book.transfers.first { $0.id == row.id }?.state ?? .active
        }
        if let origin = DownloadOrigin(source) {
            if book.transfers.contains(where: { row in
                row.state == .complete && DownloadOrigin(row.source) == origin
                    && book.files.contains { $0.id == row.localID && isAvailable($0) }
            }) { return .complete }
            if let file = book.files.first(where: { $0.origin == origin && isAvailable($0) }) {
                var next = book
                let record = Transfer(id: UUID(), source: source, attempt: UUID(), state: .complete,
                                      received: file.entry.size ?? 0, expected: file.entry.size,
                                      fraction: file.package ? 1 : nil, localID: file.id,
                                      packagePath: file.package ? file.path : nil, login: login)
                next.transfers.insert(record, at: 0)
                try commit(next)
                return .complete
            }
        }
        try await start(source, replacing: nil, onCreated: onCreated)
        return .active
    }

    private func resolveDownload(_ source: Entry, excluding rejected: Set<URL>) async throws -> Access {
        let revision = drive.revision
        do { return try await drive.access(source, download: true, excluding: rejected) }
        catch {
            // Registering a simultaneous upload invalidates the tree and cancels its old read.
            // Retry the read once, including the ownership and capacity checks.
            try drive.api.check()
            guard currentLogin, drive.revision != revision else { throw error }
            return try await drive.access(source, download: true, excluding: rejected)
        }
    }

    private func start(_ source: Entry, replacing prior: Transfer?, followUp: Transfer.FollowUp? = nil,
                       playlist: URL? = nil, onCreated: () -> Void = {}) async throws {
        try drive.api.check()
        guard currentLogin else { throw Issue.changed }
        var rejected = Set<URL>()
        let task: URLSessionTask
        let item: Entry
        var checkpoint: DownloadCheckpoint?
        var package: String?
        let whole = prior?.whole == true && followUp != .refresh
        if let url = playlist {
            var video = source
            video.kind = .video
            video.stream = url
            item = video
            rejected = prior?.rejected ?? []
            task = try await streamTask(url: url, title: item.name)
        } else {
            if followUp == .refresh || followUp == .remoteStream { rejected = prior?.rejected ?? [] }
            if followUp == .refresh {
                guard let address = prior?.address, rejected.insert(address).inserted, rejected.count <= 4 else {
                    throw Issue("The download did not return a complete file.")
                }
            }
            guard case .media(let node, let url) = try await resolveDownload(source, excluding: rejected) else {
                throw Issue("Save this file to your drive first.")
            }
            guard currentLogin, url.scheme?.lowercased() == "https", node.node != nil else { throw Issue.changed }
            item = node
            if let expected = item.size, let free = Self.space?.free, url != item.stream,
               expected - min(expected, prior?.checkpoint?.offset ?? 0) > free {
                throw DeviceStorageFull()
            }
            let sameSource = prior?.source.node == item.node && prior?.source.source == item.source
            if url.pathExtension.lowercased() == "m3u8" {
                if sameSource, followUp != .remoteStream, let prior, DownloadOrigin(prior.source) == DownloadOrigin(item),
                   let path = prior.packagePath,
                   FileManager.default.fileExists(atPath: OfflineStream.url(path).path),
                   let cached = try? await streamTask(url: OfflineStream.url(path), title: item.name) {
                    package = path
                    task = cached
                } else {
                    try drive.api.check()
                    task = try await streamTask(url: url, title: item.name)
                }
            } else {
                if sameSource, !whole, let previous = prior?.checkpoint, previous.usable(in: directory),
                   (prior?.address == prior?.source.stream) == (url == item.stream),
                   url == item.stream || (item.size ?? 0) <= 0 || item.size == previous.total {
                    checkpoint = previous
                }
                task = filesSession.downloadTask(with: DownloadCheckpoint.request(url, checkpoint: checkpoint, whole: whole))
            }
        }
        do {
            try drive.api.check()
            guard currentLogin else { throw Issue.changed }
            var next = book
            var position = 0
            if let prior {
                guard !appending.contains(prior.attempt), !sink.awaitingCompletion(prior.attempt),
                      deliveries[prior.attempt] == nil,
                      let i = next.transfers.firstIndex(where: { $0.attempt == prior.attempt && $0.state == prior.state })
                else { task.cancel(); return }
                position = i
                next.transfers.remove(at: i)
            }
            guard !next.transfers.contains(where: {
                ($0.source.node == item.node || $0.source.id == item.id) && ($0.state == .active || $0.state == .paused)
            }) else { task.cancel(); return }
            let attempt = UUID()
            let isStream = task is AVAssetDownloadTask
            let row = Transfer(id: prior?.id ?? UUID(), source: item, attempt: attempt, state: .active,
                               received: checkpoint?.offset ?? 0, expected: checkpoint?.total ?? item.size,
                               fraction: isStream ? 0 : nil, localID: prior?.localID, packagePath: package,
                               login: login, checkpoint: checkpoint, whole: whole, resumedPackage: package != nil,
                               restarted: followUp == .resume, requestedAt: Date(), plusUntil: drive.membershipExpiration,
                               rejected: rejected.isEmpty ? nil : rejected)
            // A resume or signed URL refresh must keep the controls under the same finger.
            next.transfers.insert(row, at: position)
            task.taskDescription = attempt.uuidString
            try commit(next)
            if let stream = task as? AVAssetDownloadTask { sink.bindPackage(stream, to: attempt) }
            if let prior {
                paused.removeValue(forKey: prior.attempt)?.cancel()
                if let old = prior.checkpoint { discard(old) }
            }
            run(task, attempt: attempt)
            onCreated()
        } catch {
            task.cancel()
            throw error
        }
    }

    // Once access has been checked, use the signed URL for subsequent slices even on a
    // background-only wake. Replace the identifier on disk before releasing the task.
    private func nextPart(_ index: Int, checkpoint: DownloadCheckpoint?, whole: Bool, restarted: Bool = false) throws {
        var next = book
        var row = next.transfers[index]
        guard currentLogin, row.login == login, let url = row.address, url.scheme?.lowercased() == "https" else {
            throw Issue.changed
        }
        let previous = row.checkpoint
        let now = Date()
        if drive.member != nil { row.plusUntil = drive.membershipExpiration }
        var earliest = now
        if UIApplication.shared.applicationState != .active, row.state == .active,
           (row.plusUntil ?? .distantPast) <= now, let checkpoint, !restarted {
            // In the background there is no reliable timer. Give the daemon a
            // shared earliest start for the next slice, never leave it suspended.
            let bytes = checkpoint.offset - (previous?.offset ?? 0)
            let prior = max(row.requestedAt ?? now, next.nextBackgroundPart ?? .distantPast)
            let due = prior.addingTimeInterval(Double(bytes) / Double(TransferLimits.freeDownloadRate))
            earliest = max(now, due)
            next.nextBackgroundPart = earliest
        } else if UIApplication.shared.applicationState == .active {
            next.nextBackgroundPart = nil
        }
        row.requestedAt = earliest
        row.checkpoint = checkpoint
        row.received = checkpoint?.offset ?? 0
        row.expected = checkpoint?.total ?? row.source.size
        row.whole = whole
        row.restarted = restarted
        row.followUp = nil
        row.attempt = UUID()
        next.transfers[index] = row
        try commit(next)
        if let previous { discard(previous) }
        if row.state == .active {
            let request = DownloadCheckpoint.request(url, checkpoint: checkpoint, whole: whole)
            let task = filesSession.downloadTask(with: request)
            task.taskDescription = row.attempt.uuidString
            if earliest > Date() { task.earliestBeginDate = earliest }
            run(task, attempt: row.attempt)
        }
    }
    private func streamTask(url: URL, title: String) async throws -> AVAssetDownloadTask {
        let asset = AVURLAsset(url: url)
        let (playable, duration, protected) = try await asset.load(.isPlayable, .duration, .hasProtectedContent)
        guard playable, !protected, duration.seconds.isFinite, duration.seconds > 0 else {
            throw Issue("This stream is unavailable for offline viewing.")
        }
        try drive.api.check()
        if #available(iOS 18, *) {
            return hlsSession.makeAssetDownloadTask(
                downloadConfiguration: AVAssetDownloadConfiguration(asset: asset, title: title))
        }
        // On iOS 17 use the single-asset API paired with didFinishDownloadingTo.
        guard let task = hlsSession.makeAssetDownloadTask(asset: asset, assetTitle: title, assetArtworkData: nil, options: nil)
        else { throw Issue("This stream is unavailable for offline viewing.") }
        return task
    }
    private func resumeFollowUp(_ row: Transfer, playlist: URL? = nil) {
        // A background-only store has no account renewal callback. Leave its pending
        // handoff on disk until the signed-in workspace reconnects. Only the immediate
        // handoff may use the redirect URL. A restored task must resolve it afresh.
        guard currentLogin, row.state == .active, drive.api.renew != nil, let action = row.followUp,
              preparing.insert(row.attempt).inserted else { return }
        handoffs.insert(row.attempt)
        beginLease()
        Task {
            defer {
                preparing.remove(row.attempt)
                handoffs.remove(row.attempt)
                finishEvents()
            }
            do { try await start(row.source, replacing: row, followUp: action, playlist: playlist) }
            catch {
                guard currentLogin, let i = book.transfers.firstIndex(where: {
                    $0.attempt == row.attempt && $0.state == .active
                }), !appending.contains(row.attempt), !sink.awaitingCompletion(row.attempt),
                   deliveries[row.attempt] == nil else { return }
                fail(i, error.userMessage, retryWhenConnected: error is URLError || error is CancellationError)
                persist()
            }
        }
    }

    private func append(_ slice: DownloadSlice, attempt: UUID) {
        guard appending.insert(attempt).inserted else { return }
        beginLease()
        Task {
            defer {
                appending.remove(attempt)
                finishEvents()
            }
            let point = slice.checkpoint
            do {
                try await Self.writer.append(slice, in: directory)
                guard currentLogin else { return }
                guard let i = book.transfers.firstIndex(where: { $0.attempt == attempt }) else {
                    discard(point)
                    return
                }
                if point.offset == point.total {
                    // Move before updating the index. Relaunch can recover the complete staging
                    // file under the old attempt if the process exits between these operations.
                    let file = point.location(in: directory)
                    guard let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                          Int64(size) == point.total else { throw Issue.invalid }
                    try FileManager.default.moveItem(at: file, to: directory.appendingPathComponent(attempt.uuidString))
                    handle(.ordinary(attempt))
                } else {
                    try nextPart(i, checkpoint: point, whole: false)
                }
            } catch {
                guard currentLogin else { return }
                discard(point)
                if let i = book.transfers.firstIndex(where: { $0.attempt == attempt }) {
                    fail(i, error.userMessage)
                    persist()
                }
            }
        }
    }

    private func handle(_ event: TransferEvent, paced: Bool = false) {
        let id: UUID
        switch event {
        case .bytes(let value, _, _), .fraction(let value, _), .missingFile(let value), .playlist(let value, _),
            .ordinary(let value), .package(let value, _), .finish(let value), .failure(let value, _),
            .slice(let value, _), .whole(let value), .interrupted(let value, _, _):
            id = value
        }
        guard currentLogin, loadBookIfNeeded() else { return }
        if !paced {
            switch event {
            case .bytes, .fraction, .package: break
            default:
                stopMeter(id)
                paused[id] = nil
            }
        }
        guard let i = book.transfers.firstIndex(where: { $0.attempt == id && $0.state != .complete }) else {
            if case .ordinary = event, !book.files.contains(where: { $0.path == id.uuidString }) {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(id.uuidString))
            }
            if case .slice(_, let slice) = event { try? FileManager.default.removeItem(at: slice.staged) }
            return
        }
        let row = book.transfers[i]
        guard row.login == nil || row.login == login else { return }
        switch event {
        case .bytes(_, let n, let total):
            guard row.state == .active, n >= 0 else { return }
            let offset = max(0, row.checkpoint?.offset ?? 0)
            let expected = row.checkpoint?.total ?? (row.address == row.source.stream ? nil : row.source.size)
            let reported = offset + min(n, Int64.max - offset)
            book.transfers[i].received = expected.map { $0 > 0 ? min($0, reported) : reported } ?? reported
            book.transfers[i].expected = expected ?? (row.whole != false && total > 0 ? total : nil)
            return
        case .fraction(_, let f):
            if row.state == .active { book.transfers[i].fraction = f }
            return
        case .slice(_, let slice):
            append(slice, attempt: id)
            return
        case .whole:
            do { try nextPart(i, checkpoint: nil, whole: true) }
            catch { fail(i, error.userMessage); persist() }
            return
        case .missingFile, .playlist:
            guard row.state == .active else { return }
            let playlist: URL?
            if case .playlist(_, let url) = event { playlist = url }
            else { playlist = nil }
            book.transfers[i].followUp = playlist == nil ? .refresh : .playlist
            persist()
            resumeFollowUp(book.transfers[i], playlist: playlist)
            return
        case .package(_, let path):
            book.transfers[i].packagePath = path
            if book.transfers[i].streamFinished == true, recover(i) { return }
        case .interrupted(_, let message, let cancelled):
            guard row.state == .active else { return }
            if recover(i) { return }
            guard !preparing.contains(id) else { return }
            if !cancelled, row.restarted != true, row.fraction == nil, row.login == login,
               row.checkpoint?.usable(in: directory) != false {
                // A background session can wait for connectivity without the UI polling.
                // Retry the same range once, never using an uncommitted byte counter.
                do {
                    try nextPart(i, checkpoint: row.checkpoint, whole: row.whole != false, restarted: true)
                } catch { fail(i, error.userMessage); persist() }
                return
            }
            if cancelled, row.restarted != true {
                book.transfers[i].followUp = .resume
                book.transfers[i].restarted = true
                persist()
                resumeFollowUp(book.transfers[i])
                return
            }
            fail(i, message, retryWhenConnected: true)
        case .failure(_, let text):
            guard row.state == .active else { return }
            guard !preparing.contains(id) else { return }
            if row.resumedPackage == true {
                book.transfers[i].followUp = .remoteStream
                persist()
                resumeFollowUp(book.transfers[i])
                return
            }
            fail(i, text)
        case .ordinary, .finish:
            if !paced, deadline > .now, ticker != nil {
                deliveries[id] = event
                return
            }
            if case .finish = event { book.transfers[i].streamFinished = true }
            if row.state == .paused { persist(); return }
            if recover(i) { return }
            if row.resumedPackage == true {
                book.transfers[i].followUp = .remoteStream
                persist()
                resumeFollowUp(book.transfers[i])
                return
            }
            fail(i, L("Offline file is unavailable. Download it again."))
        }
        persist()
    }

    private func fail(_ index: Int, _ message: String, retryWhenConnected: Bool = false) {
        book.transfers[index].followUp = nil
        book.transfers[index].state = .failed
        book.transfers[index].problem = message
        book.transfers[index].retryWhenConnected = retryWhenConnected
    }

    // Both normal completion and recovery after a relaunch use this path. Only publish
    // a completed row and its offline file together, after the atomic index write.
    private func recover(_ index: Int) -> Bool {
        let row = book.transfers[index]
        let origin = row.source
        let package = row.packagePath != nil
        let path: String
        var size = origin.size
        do {
            if let reference = row.packagePath {
                guard OfflineStream.isAvailable(reference) else { return false }
                path = reference
            } else {
                let temp = row.attempt.uuidString
                path = row.filename
                let final = directory.appendingPathComponent(path)
                let staged = directory.appendingPathComponent(temp)
                let fm = FileManager.default
                let url = fm.fileExists(atPath: final.path) ? final : staged
                guard fm.fileExists(atPath: url.path) else { return false }
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values.isRegularFile == true, let count = values.fileSize, row.acceptsFileSize(Int64(count))
                else { return false }
                if let previous = book.files.first(where: { $0.id == row.localID && $0.path == path }),
                   let expected = previous.entry.size, expected != Int64(count) { return false }
                size = Int64(count)
                if url != final { try fm.moveItem(at: url, to: final) }
            }
            let entry = Entry(id: row.localID ?? UUID().uuidString, name: origin.name,
                              kind: package ? .video : origin.kind, size: size, created: Date(), cover: origin.cover,
                              duration: origin.duration, audioHint: origin.audioHint)
            var next = book
            let existing = next.files.firstIndex(where: { $0.id == entry.id })
            let file = DeviceFile(entry: entry, path: path, package: package,
                                  favorite: existing.map { next.files[$0].favorite } ?? false,
                                  origin: DownloadOrigin(origin), folder: existing.flatMap { next.files[$0].folder })
            if let existing { next.files[existing] = file }
            else { next.files.insert(file, at: 0) }
            next.transfers[index].localID = entry.id
            next.transfers[index].problem = nil
            next.transfers[index].followUp = nil
            next.transfers[index].state = .complete
            next.transfers[index].checkpoint = nil
            next.transfers[index].retryWhenConnected = nil
            next.transfers[index].rejected = nil
            next.transfers[index].received = size ?? row.received
            next.transfers[index].expected = size
            if package { next.transfers[index].fraction = 1 }
            try commit(next)
            if let checkpoint = row.checkpoint { discard(checkpoint) }
        } catch {
            fail(index, error.userMessage)
            self.error = error.userMessage
        }
        return true
    }
    func saveVideoToPhotos(_ file: DeviceFile) async throws {
        guard try await drive.rights(), file.entry.kind == .video, !file.package else {
            throw Issue("Plus is required to save eligible videos to Photos.")
        }
        try requireAvailable(file)
        let access = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard access == .authorized || access == .limited else {
            throw Issue("Allow access to add a video to Photos, or export it to Files.")
        }
        try requireAvailable(file)
        guard drive.member == true else { throw Issue("Plus is required to save eligible videos to Photos.") }
        let location = url(file)
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: location, options: nil)
        }
    }
}
