import Foundation
import UIKit

/// A task can outlive its caller. Only the matching job, part and attempt may consume its ETag.
struct UploadAttempt: Codable {
    let job: UUID
    let index: Int
    let nonce: UUID
    let start: Date
    // Keep the nonce until the daemon delivers the terminal callback, even if
    // the user has already requested Resume. Older journals omit this flag.
    var pauseRequested: Bool?
    var key: String { "\(job.uuidString).\(index).\(nonce.uuidString)" }
}

/// Both ordinary iOS launches and background event delivery attach to this same file-backed session.
/// Only signed storage PUTs go here. Authenticated requests stay on API's non-redirecting transport.
final class UploadSession: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let identifier: String
    @MainActor weak var queue: UploadQueue?
    @MainActor private(set) var active: URLSessionUploadTask?
    @MainActor private var activeKey: String?
    @MainActor private var hold: Task<Void, Never>?
    @MainActor private var reported: Int64 = 0
    @MainActor private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: identifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()

    init(identifier: String) { self.identifier = identifier }

    @MainActor func reconnect() async -> [URLSessionTask] { await session.allTasks }

    @MainActor func adopt(_ task: URLSessionUploadTask, pausedPartSize: Int64? = nil) {
        reported = 0
        activeKey = task.taskDescription
        active = task
        if let pausedPartSize, let activeKey { pause(key: activeKey, size: pausedPartSize) }
        else if task.state == .suspended { task.resume() }
    }

    @MainActor func makeTask(_ address: String, file: URL, attempt: UploadAttempt, rate: Int?) throws -> URLSessionUploadTask {
        guard let url = CloudUploadStorage.secureURL(address) else { throw UploadFailure.invalidStorageResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "PUT"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = max(90, rate.map { Double(TransferLimits.partSize) / Double($0) + 90 } ?? 0)
        let task = session.uploadTask(with: request, fromFile: file)
        task.taskDescription = attempt.key
        if attempt.start > Date() { task.earliestBeginDate = attempt.start }
        return task
    }

    @MainActor func pause(key: String, size: Int64) {
        guard let task = active, key == activeKey else { return }
        // The storage service may already have the whole body while its ETag
        // is still on the way. Cancelling now would discard the only receipt.
        if size > 0, max(reported, task.countOfBytesSent) >= size || task.response != nil {
            if hold != nil { releaseHold() }
            else if task.state == .suspended { task.resume() }
            return
        }
        cancel()
    }

    @MainActor private func cancel() {
        hold?.cancel()
        hold = nil
        // The daemon may still be sending this part. Keep the slot occupied until
        // didComplete so a rapid pause/resume cannot run two PUTs for it at once.
        active?.cancel()
    }

    @MainActor func close() {
        cancel()
        activeKey = nil
        active = nil
        session.invalidateAndCancel()
        queue = nil
    }

    @MainActor func releaseHold() {
        guard hold != nil else { return }
        hold?.cancel()
        hold = nil
        active?.resume()
    }

    // Balance each suspension exactly once. Never leave a daemon task suspended when the app sleeps.
    @MainActor private func report(_ callback: URLSessionTask, sent: Int64) {
        guard let task = active, task.taskIdentifier == callback.taskIdentifier, let key = activeKey,
              task === callback || callback.taskDescription == key, let queue else { return }
        reported = max(reported, sent)
        let delay = queue.progress(key: key, sent: reported)
        // Once the body is sent, let the ETag arrive. The queue also meters the
        // next handoff, including a last part that completed in one callback.
        if task.countOfBytesExpectedToSend > 0, reported >= task.countOfBytesExpectedToSend {
            releaseHold()
            return
        }
        guard hold == nil, delay > 0.05, task.state == .running,
              UIApplication.shared.applicationState == .active else { return }
        task.suspend()
        hold = Task { @MainActor [weak self, weak task] in
            var remaining = delay
            while remaining > 0.05 {
                do { try await Task.sleep(for: .seconds(min(remaining, 0.5))) } catch { return }
                guard let self, let task, self.active === task else { return }
                guard UIApplication.shared.applicationState == .active else { break }
                remaining = self.queue?.progress(key: key, sent: self.reported) ?? 0
            }
            guard !Task.isCancelled, let self, let task, self.active === task else { return }
            self.hold = nil
            task.resume()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        MainActor.assumeIsolated { report(task, sent: totalBytesSent) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        MainActor.assumeIsolated {
            let key = task.taskDescription ?? (active === task ? activeKey : nil)
            let current = active?.taskIdentifier == task.taskIdentifier && key == activeKey
            if current {
                hold?.cancel()
                hold = nil
                activeKey = nil
                active = nil
            }
            if let key { queue?.received(key: key, response: task.response as? HTTPURLResponse, failure: error) }
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        MainActor.assumeIsolated {
            if let queue { queue.finishedEvents() }
            else { BackgroundSessions.finish(identifier) }
        }
    }
}
