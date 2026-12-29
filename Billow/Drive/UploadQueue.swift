import Foundation
import SwiftUI
import UIKit

struct UploadJob: Codable, Identifiable {
    enum State: String, Codable { case queued, uploading, paused, failed, finalizing, uncertain, syncing, complete }
    enum Pending: String, Codable { case merge, confirm, register }

    let id: UUID
    let name: String
    var parent: Int64
    let bytes: Int64
    let payload: UploadPayload
    var state: State = .queued
    var sent: Int64 = 0
    var problem: String?
    var restricted = false
    var checkpoint: CloudUploadCheckpoint?
    var attempt: UploadAttempt?
    var pending: Pending?
    var receipt: SaveStamp?
    var rate: Int?
    var plusUntil: Date?
    var renewedPart = false
    var retryOnLaunch = false
    var retriedCancellation: Bool?

    var count: Int { Int((bytes - 1) / Int64(TransferLimits.partSize)) + 1 }
    var nextPartBytes: Int64 { min(Int64(TransferLimits.partSize), bytes - acknowledged) }
    var acknowledged: Int64 {
        guard let checkpoint else { return 0 }
        if checkpoint.multipartID == nil { return bytes }
        return min(bytes, Int64(checkpoint.tags.count) * Int64(TransferLimits.partSize))
    }
    // Before registration there is no drive entry. A user-initiated retry may ask
    // for a fresh session, without replaying a previous merge/confirmation POST.
    var canRestart: Bool {
        state == .uncertain && receipt == nil && (pending == .merge || pending == .confirm)
    }
    var needsReview: Bool {
        state == .failed || state == .uncertain || (state == .syncing && problem != nil)
    }

    // Older journals also marked insufficient cloud space as a file-size restriction.
    // Recheck the current policy so that freeing space or changing plans lets the user retry.
    func needsUpgrade(plus: Bool, quota: Quota) -> Bool {
        restricted && !TransferLimits(plus: plus, quota: quota).allowsUpload(size: bytes)
    }
    // Batch retry never restarts a paused transfer or replays an unconfirmed write.
    func canRetryInBatch(plus: Bool, quota: Quota) -> Bool {
        guard pending == nil, attempt == nil, !needsUpgrade(plus: plus, quota: quota) else { return false }
        return state == .failed || (state == .syncing && receipt != nil && problem != nil)
    }
    var progress: Double {
        if state == .complete { return 1 }
        return min(1, Double(sent) / Double(max(1, bytes)))
    }
    mutating func uncertain() {
        state = .uncertain
        problem = (pending == .register ? UploadFailure.confirmationUncertain : .mergeUncertain).localizedDescription
    }
}

/// The data files and journal live together under the account root, outside the UI's temporary directory.
@MainActor
final class UploadQueue: ObservableObject {
    private struct Receipt: Codable {
        let digest: String
        let node: Int64
    }
    private struct Journal: Codable {
        var login: UUID
        var jobs: [UploadJob] = []
        var receipts: [Receipt] = []
        var nextPart: Date?
    }
    private static var attached: [String: UploadQueue] = [:]
    private static var blockedLogin: String { Settings.namespace + ".blockedUploadLogin" }
    private static func identifier(_ credentials: Credentials) -> String {
        "Billow." + credentials.scope + ".uploads." + credentials.id.uuidString
    }

    private var drive: Drive
    private let disk: AccountDisk
    private let login: UUID
    private let transport: UploadSession
    private var journal: Journal
    private var root: URL { disk.root.appendingPathComponent("Uploads", isDirectory: true) }
    private var index: URL { root.appendingPathComponent("queue.json") }
    private func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    private var loaded = false
    private var stopped = false
    private var ready = false
    private var connecting = false
    struct Batch {
        let added: Int
        // A matching, previously queued job may also be in jobs. Count its bytes only once.
        let addedBytes: Int64
        let duplicates: Int
        let jobs: Set<UUID>
    }

    private var intake: Task<Batch, Error>?
    private var intakeLease: UIBackgroundTaskIdentifier = .invalid
    private var waitingForForeground = false
    private var awaitingEvents = false
    private var eventsFinished = false
    private var worker: Task<Void, Never>?
    private var current: UUID?
    private var lease: UIBackgroundTaskIdentifier = .invalid
    private var signed: (id: UUID, urls: [CloudUploadPart])?
    private var cleanupAfterSave: Set<UUID> = []
    private var authorized: Bool { drive.api.renew != nil && drive.api.active }
    @Published private(set) var jobs: [UploadJob] = []
    @Published private(set) var error: String?

    static func revoked(_ credentials: Credentials) -> Bool {
        UserDefaults.standard.string(forKey: blockedLogin) == credentials.id.uuidString
    }

    static func loginRestored(_ credentials: Credentials) {
        if revoked(credentials) { UserDefaults.standard.removeObject(forKey: blockedLogin) }
    }

    static func attach(to drive: Drive) -> UploadQueue {
        let credentials = drive.api.session!
        if let old = attached[credentials.scope] {
            if old.login == credentials.id {
                old.drive = drive
                old.waitingForForeground = false
                return old
            }
            old.stop()
        }
        let queue = UploadQueue(drive: drive, credentials: credentials)
        attached[credentials.scope] = queue
        return queue
    }

    static func reconnectSession(_ id: String) -> Bool {
        guard !Identity.cleanupPending, !UserDefaults.standard.bool(forKey: Settings.namespace + ".clearSession"),
              let saved = try? Vault.read(Credentials.self, name: "session"), identifier(saved) == id,
              !revoked(saved) else { return false }
        let queue: UploadQueue
        if let existing = attached[saved.scope] {
            // A late daemon event must never replace a newer foreground login.
            guard existing.login == saved.id, !existing.stopped else { return false }
            queue = existing
        } else {
            // A background wakeup can acknowledge and continue signed parts. Only Identity's
            // restored client may refresh credentials, register a file or edit the drive index.
            queue = attach(to: Drive(api: API(saved)))
        }
        queue.awaitingEvents = !queue.eventsFinished
        queue.start()
        queue.finishEventsIfDrained()
        return true
    }

    static func endLogin(_ credentials: Credentials?) {
        guard let credentials else { return }
        UserDefaults.standard.set(credentials.id.uuidString, forKey: blockedLogin)
        if let queue = attached[credentials.scope], queue.login == credentials.id {
            queue.stop()
        } else {
            // A revoked login may have an outstanding daemon task before Desk exists.
            UploadSession(identifier: identifier(credentials)).close()
        }
    }

    private init(drive: Drive, credentials: Credentials) {
        self.drive = drive
        disk = drive.disk
        login = credentials.id
        journal = Journal(login: credentials.id)
        transport = UploadSession(identifier: Self.identifier(credentials))
        transport.queue = self
        load()
    }

    private func load() {
        guard !loaded, !stopped else { return }
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            var location = root
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try location.setResourceValues(values)
            // fileExists also returns false when protected storage is inaccessible.
            // Never replace a temporarily unreadable journal with an empty one.
            var saved: Journal
            do { saved = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: index)) }
            catch let failure as CocoaError where failure.code == .fileReadNoSuchFile {
                saved = Journal(login: login)
            }
            guard Set(saved.jobs.map(\.id)).count == saved.jobs.count else { throw Issue.invalid }
            for i in saved.jobs.indices {
                var job = saved.jobs[i]
                guard job.bytes > 0, job.bytes <= Int64(TransferLimits.partSize * TransferLimits.maxParts),
                      job.parent >= 0, (job.checkpoint?.tags.count ?? 0) <= job.count,
                      job.payload.matches(job.id, bytes: job.bytes), (job.rate ?? 1) > 0 else { throw Issue.invalid }
                if job.pending != nil {
                    job.attempt = nil
                    job.uncertain()
                }
                else if job.state != .complete {
                    if job.receipt != nil {
                        job.state = .syncing
                        job.attempt = nil
                        job.problem = nil
                    } else if saved.login != login {
                        job.state = .paused
                        job.attempt = nil
                    } else if job.state == .uploading || job.state == .finalizing || job.retryOnLaunch {
                        job.state = .queued
                        job.problem = nil
                    }
                    job.retryOnLaunch = false
                    job.sent = job.acknowledged
                }
                saved.jobs[i] = job
            }
            saved.login = login
            // Decoding and committing are separate. Even on a full volume the
            // delegate needs the restored nonces to accept this batch's ETags.
            loaded = true
            guard record(saved) else { return }
            // A crash may leave a staged selection before journal commit or a registered
            // payload after commit. Only remove UUID directories owned by this store.
            let retained = Set(jobs.filter { $0.receipt == nil }.map(\.id))
            for url in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
                if let id = UUID(uuidString: url.lastPathComponent), !retained.contains(id) {
                    try? fm.removeItem(at: url)
                }
            }
        } catch { self.error = error.userMessage }
    }

    private func save(_ next: Journal) throws {
        guard !stopped else { throw Issue.changed }
        do {
            try JSONEncoder().encode(next).write(to: index, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            journal = next
            jobs = next.jobs
            error = nil
            for id in cleanupAfterSave { try? FileManager.default.removeItem(at: folder(id)) }
            cleanupAfterSave.removeAll()
        } catch {
            self.error = error.userMessage
            throw error
        }
    }

    private func update(_ id: UUID, _ edit: (inout UploadJob) -> Void) throws {
        guard let i = journal.jobs.firstIndex(where: { $0.id == id }) else { throw CancellationError() }
        var next = journal
        edit(&next.jobs[i])
        try save(next)
    }

    // A remote success cannot be rolled back by a local disk error. Preserve the
    // acknowledgement in memory and block further work until it can be journaled.
    // On a crash, the durable pending marker still prevents replaying a POST.
    private func record(_ next: Journal) -> Bool {
        guard !stopped else { return false }
        do { try save(next); return true }
        catch {
            journal = next
            jobs = next.jobs
            ready = false
            return false
        }
    }

    private func recordCheckpoint(_ checkpoint: CloudUploadCheckpoint, for id: UUID, rate: Int?) -> Bool {
        guard let i = journal.jobs.firstIndex(where: { $0.id == id }) else { return false }
        var next = journal
        next.jobs[i].pending = nil
        next.jobs[i].checkpoint = checkpoint
        next.jobs[i].rate = rate
        if record(next) { return true }
        if !stopped {
            journal.jobs[i].state = .queued
            jobs = journal.jobs
        }
        return false
    }

    private func check() throws {
        guard !stopped, let session = drive.api.session, session.id == login, session.scope == disk.scope,
              !Self.revoked(session) else { throw Issue.changed }
        try drive.api.check()
    }

    func start() {
        guard !stopped else { return }
        load()
        if ready {
            if error != nil {
                do { try save(journal) } catch { return }
            }
            pump()
            return
        }
        guard !connecting else { return }
        connecting = true
        Task {
            var tasks = await transport.reconnect()
            // On a normal launch the last task can leave allTasks while its
            // completion is already queued on the main delegate queue.
            if !stopped, !awaitingEvents, journal.jobs.contains(where: { job in
                guard let key = job.attempt?.key else { return false }
                return !tasks.contains(where: { $0.taskDescription == key && $0.state != .completed })
            }) {
                await Task.yield()
                if !stopped { tasks = await transport.reconnect() }
            }
            guard !stopped else { return }
            connecting = false
            guard loaded else { finishEventsIfDrained(); return }
            // allTasks can be empty while completion events (and ETags) are still
            // being delivered. Drain the wakeup batch before replacing an attempt.
            guard !awaitingEvents else { return }
            var next = journal
            var adopted: URLSessionUploadTask?
            var pausedPartSize: Int64?
            for task in tasks {
                guard let upload = task as? URLSessionUploadTask, let key = upload.taskDescription,
                      let i = next.jobs.firstIndex(where: { $0.attempt?.key == key }),
                      let attempt = next.jobs[i].attempt, next.jobs[i].id == attempt.job, attempt.index < next.jobs[i].count,
                      next.jobs[i].state == .queued || next.jobs[i].state == .paused,
                      next.jobs[i].checkpoint?.multipartID != nil,
                      next.jobs[i].checkpoint?.tags.count == attempt.index,
                      adopted == nil, task.state == .running || task.state == .suspended || task.state == .canceling else {
                    task.cancel()
                    continue
                }
                // Do not resume an interrupted PUT after relaunch. Its ETag may
                // still be in flight even though the requested state is paused.
                if next.jobs[i].state == .paused || attempt.pauseRequested == true {
                    pausedPartSize = next.jobs[i].nextPartBytes
                } else { next.jobs[i].state = .uploading }
                adopted = upload
            }
            // After a force quit the daemon may have discarded the task. Only its
            // unacknowledged part is eligible to be sent again, with the same uploadId.
            for i in next.jobs.indices where next.jobs[i].attempt?.key != adopted?.taskDescription {
                next.jobs[i].attempt = nil
            }
            do { try save(next) } catch {
                if let adopted, let pausedPartSize { transport.adopt(adopted, pausedPartSize: pausedPartSize) }
                finishEventsIfDrained()
                return
            }
            ready = true
            if let adopted { transport.adopt(adopted, pausedPartSize: pausedPartSize) }
            pump()
        }
    }

    func foreground() {
        guard !stopped else { return }
        waitingForForeground = false
        // The daemon may have failed while the same process was suspended.
        // Retry only a transient, unacknowledged transfer, never a pending write.
        var next = journal
        var changed = false
        for i in next.jobs.indices {
            let job = next.jobs[i]
            guard job.retryOnLaunch, job.state == .failed, job.pending == nil,
                  job.receipt == nil, job.attempt == nil else { continue }
            next.jobs[i].state = .queued
            next.jobs[i].retryOnLaunch = false
            next.jobs[i].problem = nil
            changed = true
        }
        if changed, !record(next) { return }
        start()
    }

    func background() {
        transport.releaseHold()
        if intakeLease == .invalid { intake?.cancel() }
        if worker != nil, lease == .invalid { deferHandoff() }
    }

    func membershipChanged() {
        if drive.member == true { transport.releaseHold() }
    }

    func stop() {
        guard !stopped else { return }
        worker?.cancel()
        intake?.cancel()
        endIntakeLease()
        if loaded {
            var next = journal
            for i in next.jobs.indices where next.jobs[i].state != .complete {
                if next.jobs[i].pending != nil { next.jobs[i].uncertain() }
                else if next.jobs[i].receipt == nil {
                    next.jobs[i].state = .paused
                    next.jobs[i].attempt = nil
                    next.jobs[i].retryOnLaunch = false
                }
            }
            try? save(next)
        }
        stopped = true
        signed = nil
        if Self.attached[disk.scope] === self { Self.attached[disk.scope] = nil }
        transport.close()
        endLease()
        BackgroundSessions.finish(transport.identifier)
    }

    // Nothing is published until every selected copy is durable. A second tap, a
    // repeated picker result or a previous successful upload must not start another job.
    func enqueue(_ files: [UploadSelection], parent: Int64) async throws -> Batch {
        try check()
        guard parent >= 0 else { throw UploadFailure.invalidFile }
        load()
        guard loaded else { throw Issue("Unlock your device and try again.") }
        if error != nil { try save(journal) }
        guard authorized, intake == nil, !files.isEmpty else { throw Issue("Another change is in progress.") }
        guard Settings.value("uploadHost") != nil else { throw Issue("Cloud upload is currently unavailable.") }
        let task = Task { try await stageSelection(files, parent: parent) }
        intake = task
        intakeLease = UIApplication.shared.beginBackgroundTask(withName: "Billow prepare upload") { [weak self] in
            self?.intake?.cancel()
            self?.endIntakeLease()
        }
        if intakeLease == .invalid, UIApplication.shared.applicationState == .background { task.cancel() }
        defer { endIntakeLease(); intake = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func endIntakeLease() {
        let token = intakeLease
        intakeLease = .invalid
        if token != .invalid { UIApplication.shared.endBackgroundTask(token) }
    }

    // A name and a size alone cannot identify a previously registered file.
    private func registeredNode(for job: UploadJob, in inventory: Inventory) -> Entry? {
        guard let name = Wire.string(job.name) else { return nil }
        for receipt in journal.receipts where receipt.digest == job.payload.digest {
            if let node = inventory.nodes[receipt.node], node.parent == job.parent,
               node.name == name, node.kind != .folder, node.size == nil || node.size == job.bytes {
                return node
            }
        }
        return nil
    }

    private func stageSelection(_ files: [UploadSelection], parent: Int64) async throws -> Batch {
        var staged: [UploadJob] = []
        defer {
            for job in staged where !journal.jobs.contains(where: { $0.id == job.id }) {
                try? FileManager.default.removeItem(at: folder(job.id))
            }
        }
        for file in files {
            try check()
            let id = UUID()
            let payload = try await UploadPayload.stage(file, in: folder(id))
            staged.append(UploadJob(id: id, name: file.url.lastPathComponent, parent: parent, bytes: file.bytes, payload: payload))
        }
        try check()
        let snapshot = try await drive.accountSnapshot()
        try check()
        guard let inventory = drive.inventory, let capacity = drive.capacity, let available = drive.remaining else {
            throw Issue("Your storage usage could not be confirmed.")
        }
        try inventory.destination(parent, limit: capacity)
        let limits = TransferLimits(plus: snapshot.member, quota: drive.quota)
        var next = journal
        var added = 0
        var ids = Set<UUID>()
        var required: Int64 = 0
        for job in staged {
            guard let name = Wire.string(job.name) else { throw UploadFailure.invalidFile }
            // Return the exact matches. The screen cannot identify a batch from names and sizes.
            if let duplicate = next.jobs.first(where: {
                $0.parent == parent && Wire.string($0.name) == name && $0.payload.digest == job.payload.digest && $0.state != .complete
            }) {
                ids.insert(duplicate.id)
                continue
            }
            if let node = registeredNode(for: job, in: inventory)?.node {
                if let visible = next.jobs.first(where: { $0.state == .complete && $0.receipt?.node == node }) {
                    ids.insert(visible.id)
                }
                continue
            }
            try limits.checkUpload(size: job.bytes)
            required = try Wire.add(required, job.bytes)
            next.jobs.append(job)
            ids.insert(job.id)
            added += 1
        }
        guard required <= available else { throw TransferRestriction.space }
        try save(next)
        start()
        return Batch(added: added, addedBytes: required, duplicates: files.count - added, jobs: ids)
    }

    func pause(_ id: UUID) {
        guard !stopped, let i = journal.jobs.firstIndex(where: { $0.id == id }) else { return }
        let job = journal.jobs[i]
        guard job.state == .queued || job.state == .uploading,
              job.pending == nil, job.receipt == nil else { return }
        var next = journal
        next.jobs[i].state = .paused
        // Pause is the requested state. The attempt still owns any ETag that
        // arrived just before the cancellation reached URLSession.
        next.jobs[i].attempt?.pauseRequested = true
        // Preserve the displayed bytes while an already sent part waits for its receipt.
        // Only checkpoint.tags can advance the durable cursor.
        if job.attempt == nil || job.sent < job.acknowledged + job.nextPartBytes {
            next.jobs[i].sent = job.acknowledged
        }
        next.jobs[i].retryOnLaunch = false
        do { try save(next) }
        catch {
            // A failed write must not leave a transfer running against the user's
            // explicit pause. Keep the error visible until the pause is durable.
            journal = next
            jobs = next.jobs
        }
        if current == id { worker?.cancel() }
        if let key = job.attempt?.key { transport.pause(key: key, size: job.nextPartBytes) }
        if error == nil { start() }
    }

    func retryFailed(_ ids: Set<UUID>) {
        guard !ids.isEmpty, !stopped, drive.api.active else { return }
        var next = journal
        var changed = false
        for i in next.jobs.indices where ids.contains(next.jobs[i].id) && next.jobs[i].id != current {
            guard next.jobs[i].canRetryInBatch(plus: drive.member == true, quota: drive.quota) else { continue }
            Self.requeue(&next.jobs[i])
            changed = true
        }
        guard changed else { return }
        do { try save(next) } catch { return }
        if let id = signed?.id, ids.contains(id), current != id { signed = nil }
        start()
    }

    private static func requeue(_ job: inout UploadJob) {
        job.state = job.receipt == nil ? .queued : .syncing
        job.problem = nil
        job.restricted = false
        job.renewedPart = false
        job.retriedCancellation = false
        job.retryOnLaunch = false
    }

    func retry(_ id: UUID) {
        guard !stopped, drive.api.active, let job = jobs.first(where: { $0.id == id }), current != id || job.state == .paused,
              job.canRestart || (job.pending == nil && [.paused, .failed, .syncing].contains(job.state)) else { return }
        do {
            try update(id) {
                if $0.canRestart {
                    $0.checkpoint = nil
                    $0.pending = nil
                    $0.sent = 0
                }
                Self.requeue(&$0)
            }
            if signed?.id == id { signed = nil }
            start()
        } catch { return }
    }

    func remove(_ id: UUID) {
        guard let job = jobs.first(where: { $0.id == id }),
              [.paused, .failed, .uncertain].contains(job.state) || (job.state == .syncing && job.problem != nil)
        else { return }
        var next = journal
        next.jobs.removeAll { $0.id == id }
        do { try save(next) } catch { return }
        try? FileManager.default.removeItem(at: folder(id))
        if signed?.id == id { signed = nil }
        start()
    }

    func clearCompleted(_ ids: Set<UUID>) {
        guard loaded else { return }
        var next = journal
        next.jobs.removeAll { $0.state == .complete && ids.contains($0.id) }
        // Keep minimal digest-to-node receipts so clearing visible history cannot cause a duplicate.
        do { try save(next); start() } catch { return }
    }

    private func pump() {
        // A new worker has its own assertion. Return this batch's completion
        // on the same main-actor turn, before the worker can await network I/O.
        defer { finishEventsIfDrained() }
        guard loaded, ready, error == nil, !stopped, !awaitingEvents, !waitingForForeground, transport.active == nil, worker == nil,
              drive.api.active, let job = journal.jobs.first(where: { row in
                  guard row.pending == nil, row.attempt == nil else { return false }
                  if !authorized {
                      guard (drive.api.session?.expires ?? .distantFuture) > Date() else { return false }
                      return row.state == .queued && row.checkpoint?.multipartID != nil
                          && (row.checkpoint?.tags.count ?? 0) < row.count
                  }
                  return row.state == .queued || (row.state == .syncing && row.problem == nil)
              }) else { return }
        beginLease()
        guard lease != .invalid || UIApplication.shared.applicationState == .active else {
            waitingForForeground = true
            return
        }
        current = job.id
        worker = Task {
            defer {
                current = nil
                worker = nil
                endLease()
                pump()
            }
            do {
                if let receipt = job.receipt { try await synchronize(job, receipt: receipt) }
                else { try await advance(job) }
            } catch {
                guard !stopped, let latest = journal.jobs.first(where: { $0.id == job.id }), latest.state != .paused else { return }
                if Task.isCancelled, latest.state == .queued, latest.pending == nil, latest.receipt == nil { return }
                if latest.pending == .register { drive.invalidate() }
                let denied = (error as? Rejection).map { (200..<300).contains($0.httpStatus) || $0.deniedAccess } ?? false
                let rejected = denied || error is TransferRestriction || (error as? UploadFailure) == .storageRejected
                do {
                    try update(job.id) { row in
                        if row.pending == .merge, (error as? UploadFailure) == .multipartExpired {
                            // No file was registered. An explicit Retry can safely start over.
                            row.pending = nil
                            row.checkpoint = nil
                            row.state = .failed
                            row.sent = 0
                            row.retryOnLaunch = false
                            row.problem = Self.message(error)
                            return
                        }
                        if row.pending != nil && !rejected { row.uncertain(); return }
                        row.pending = nil
                        if row.receipt != nil {
                            row.state = .syncing
                            row.problem = L("Uploaded. Your drive hasn’t synced yet.")
                        } else if waitingForForeground || Task.isCancelled
                                    || (!authorized && (drive.api.session?.expires ?? .distantFuture) <= Date()) {
                            row.state = .queued
                        } else {
                            row.state = .failed
                            row.retryOnLaunch = error is URLError
                            row.problem = Self.message(error)
                            row.restricted = (error as? TransferRestriction) == .upload
                        }
                    }
                } catch {
                    // The last durable state still wins if the process dies. Restore a usable
                    // in-memory state and require a successful journal write before restarting.
                    if let i = journal.jobs.firstIndex(where: { $0.id == job.id }) {
                        if journal.jobs[i].pending != nil { journal.jobs[i].uncertain() }
                        else {
                            journal.jobs[i].state = journal.jobs[i].receipt == nil ? .failed : .syncing
                            journal.jobs[i].problem = error.userMessage
                        }
                        jobs = journal.jobs
                    }
                    ready = false
                }
            }
        }
    }

    private static func message(_ error: Error) -> String {
        if let limit = error as? TransferRestriction {
            return L(limit == .space ? "There is not enough cloud space." : "Upload limit reached.")
        }
        return error.userMessage
    }

    private func preflight(_ job: UploadJob) async throws -> TransferLimits? {
        let snapshot = try await drive.accountSnapshot()
        try check()
        guard let inventory = drive.inventory, let capacity = drive.capacity, let available = drive.remaining else {
            throw Issue("Your storage usage could not be confirmed.")
        }
        try inventory.destination(job.parent, limit: capacity)
        // A prior upload may have moved here while this job was paused or queued.
        // Recheck the receipt before starting and again under the registration lock.
        if let node = registeredNode(for: job, in: inventory), let id = node.node {
            let stamp = SaveStamp(node: id, name: node.name, date: node.created ?? Date(), bytes: job.bytes)
            try update(job.id) {
                $0.receipt = stamp
                $0.checkpoint = nil
                $0.state = .complete
                $0.sent = job.bytes
            }
            job.payload.discardManifestCache()
            try? FileManager.default.removeItem(at: folder(job.id))
            return nil
        }
        let limits = TransferLimits(plus: snapshot.member, quota: drive.quota)
        try limits.checkUpload(size: job.bytes)
        guard job.bytes <= available else { throw TransferRestriction.space }
        return limits
    }

    private func waitForBudget(rate: Int?) async throws {
        guard rate != nil, let due = journal.nextPart else { return }
        // Delay the next foreground handoff *before* asking for expiring URLs.
        // In the background the daemon enforces earliestBeginDate instead.
        while drive.member != true, UIApplication.shared.applicationState == .active, due.timeIntervalSinceNow > 0 {
            try await Task.sleep(for: .seconds(min(0.5, max(0, due.timeIntervalSinceNow))))
        }
        try check()
    }

    private func advance(_ job: UploadJob) async throws {
        try check()
        let id = job.id
        try update(id) { $0.state = .uploading; $0.problem = nil }
        var rate = job.rate
        var checkpoint: CloudUploadCheckpoint
        if let saved = job.checkpoint {
            checkpoint = saved
            if authorized, signed?.id != id, saved.multipartID != nil, saved.tags.count < job.count {
                // The first part after restoration or a manual resume rechecks the
                // destination and current account policy before requesting new URLs.
                guard let limits = try await preflight(job) else { return }
                rate = limits.rate
            } else if authorized, let member = drive.member {
                let limits = TransferLimits(plus: member, quota: drive.quota)
                try limits.checkUpload(size: job.bytes)
                rate = limits.rate
            }
        } else {
            guard let limits = try await preflight(job) else { return }
            rate = limits.rate
            checkpoint = try await drive.api.startCloudUpload(job)
            try check()
            guard recordCheckpoint(checkpoint, for: id, rate: rate) else { return }
        }
        if checkpoint.multipartID != nil { try await waitForBudget(rate: rate) }
        if checkpoint.multipartID != nil, checkpoint.tags.count < job.count {
            let part = checkpoint.tags.count
            if signed?.id != id {
                let urls = try await drive.api.cloudPartURLs(checkpoint, count: job.count)
                try check()
                signed = (id, urls)
            }
            let url = try await job.payload.part(part, bytes: job.bytes, in: folder(id))
            try check()
            guard let signed, signed.id == id, signed.urls.indices.contains(part) else { throw UploadFailure.invalidStorageResponse }
            if authorized, drive.member == nil, rate == nil {
                _ = try await drive.rights(afterChange: true)
                try check()
            }
            if authorized, let member = drive.member {
                let limits = TransferLimits(plus: member, quota: drive.quota)
                try limits.checkUpload(size: job.bytes)
                rate = limits.rate
            } else if rate == nil, (job.plusUntil ?? .distantPast) <= Date() {
                // Keep the multipart session until an authenticated refresh can
                // confirm a renewal or supply the current free-tier limits.
                waitingForForeground = true
                try update(id) { $0.state = .queued }
                return
            }
            let earliest = rate == nil ? Date() : max(Date(), journal.nextPart ?? .distantPast)
            let attempt = UploadAttempt(job: id, index: part, nonce: UUID(), start: earliest)
            let task = try transport.makeTask(signed.urls[part].url, file: url, attempt: attempt, rate: rate)
            do {
                try update(id) {
                    $0.attempt = attempt
                    $0.rate = rate
                    $0.plusUntil = rate == nil ? (drive.membershipExpiration ?? job.plusUntil) : nil
                    $0.sent = $0.acknowledged
                }
            } catch {
                task.cancel()
                throw error
            }
            transport.adopt(task)
            return
        }

        guard authorized else { throw Issue.changed }
        signed = nil
        try update(id) { $0.state = .finalizing; $0.sent = job.bytes }
        if checkpoint.multipartID != nil {
            try await drive.api.mergeParts(checkpoint) {
                try self.check()
                try self.update(id) { $0.pending = .merge }
            }
            checkpoint.multipartID = nil
            checkpoint.tags = []
            guard recordCheckpoint(checkpoint, for: id, rate: rate) else { return }
        }
        if !checkpoint.confirmed {
            try await drive.api.prepare()
            try check()
            try update(id) { $0.pending = .confirm }
            try await drive.api.confirmStorage(checkpoint)
            checkpoint.confirmed = true
            guard recordCheckpoint(checkpoint, for: id, rate: rate) else { return }
        }

        // The drive write lock covers only the final quota check and registration, never
        // the potentially long transfer. Persist intent before the non-idempotent POST.
        while drive.writing { try await Task.sleep(for: .milliseconds(200)); try check() }
        try await drive.exclusiveWrite {
            guard try await preflight(job) != nil else { return }
            try await drive.api.prepare()
            try check()
            try update(id) { $0.pending = .register }
            let node = try await drive.api.registerUpload(job, checkpoint: checkpoint)
            drive.invalidate()
            let receipt = SaveStamp(node: node, name: job.name, date: Date(), bytes: job.bytes)
            guard let i = journal.jobs.firstIndex(where: { $0.id == id }) else { throw Issue.changed }
            var next = journal
            next.jobs[i].state = .syncing
            next.jobs[i].pending = nil
            next.jobs[i].checkpoint = nil
            next.jobs[i].receipt = receipt
            next.receipts.removeAll { $0.node == node }
            next.receipts.append(Receipt(digest: job.payload.digest, node: node))
            job.payload.discardManifestCache()
            cleanupAfterSave.insert(id)
            _ = record(next)
        }
    }

    private func synchronize(_ job: UploadJob, receipt: SaveStamp) async throws {
        try check()
        try drive.editIndex { log in
            if let known = log.saved.first(where: { $0.node == receipt.node }), known.date >= receipt.date { return }
            log.saved.removeAll { $0.node == receipt.node }
            log.saved.insert(receipt, at: 0)
        }
        let snapshot = try await drive.refreshInventory()
        try check()
        guard let node = snapshot.nodes[receipt.node], let parent = node.parent, node.kind != .folder,
              node.size == nil || node.size == job.bytes else { throw Issue.invalid }
        // The user may have moved the file between registration and index synchronization.
        try update(job.id) { $0.parent = parent; $0.state = .complete; $0.problem = nil }
    }

    func progress(key: String, sent: Int64) -> TimeInterval {
        guard !stopped, let i = jobs.firstIndex(where: { $0.attempt?.key == key }),
              let attempt = jobs[i].attempt, attempt.pauseRequested != true, jobs[i].state == .uploading,
              sent > 0 else { return 0 }
        let amount = min(Int64(TransferLimits.partSize), sent, jobs[i].bytes - jobs[i].acknowledged)
        let rate = drive.member == true ? nil : jobs[i].rate
        let elapsed = max(0, -attempt.start.timeIntervalSinceNow)
        let allowed = rate.map { Int64(min(Double(amount), elapsed * Double($0))) } ?? amount
        let total = min(jobs[i].bytes, jobs[i].acknowledged + allowed)
        if total > jobs[i].sent {
            journal.jobs[i].sent = total
            jobs[i].sent = total
        }
        guard let rate, rate > 0 else { return 0 }
        return Double(amount) / Double(rate) - elapsed
    }

    func received(key: String, response: HTTPURLResponse?, failure: Error?) {
        // The exact nonce is consumed once. A late callback cannot acknowledge
        // another attempt for the same part or override a subsequent user action.
        defer { pump() }
        guard !stopped, loaded, let i = journal.jobs.firstIndex(where: { $0.attempt?.key == key }),
              let attempt = journal.jobs[i].attempt, let checkpoint = journal.jobs[i].checkpoint,
              journal.jobs[i].pending == nil, journal.jobs[i].receipt == nil,
              [.queued, .uploading, .paused].contains(journal.jobs[i].state),
              attempt.job == journal.jobs[i].id, attempt.index == checkpoint.tags.count,
              attempt.index < journal.jobs[i].count, checkpoint.multipartID != nil else { return }
        var next = journal
        var row = next.jobs[i]
        let interrupted = attempt.pauseRequested == true || row.state == .paused
        row.attempt = nil
        if row.state != .paused { row.state = .queued }
        row.sent = row.acknowledged
        let status = response?.statusCode ?? 0
        let cancelled = (failure as? URLError)?.code == .cancelled
        // Cancellation can race a successful storage reply, including on a system shutdown.
        if failure == nil || cancelled,
           (200..<300).contains(status), response?.url?.scheme?.lowercased() == "https",
           let tag = CloudUploadStorage.partTag(response) {
            row.checkpoint?.tags.append(tag)
            let partBytes = row.acknowledged - row.sent
            row.sent = row.acknowledged
            row.renewedPart = false
            row.retriedCancellation = false
            next.nextPart = row.rate.map { attempt.start.addingTimeInterval(Double(partBytes) / Double($0)) }
        } else if interrupted {
            // Remain paused unless Resume was explicitly requested while cancelling.
            if signed?.id == row.id { signed = nil }
            if status == 404 || status == 410 {
                row.checkpoint = nil
                row.sent = 0
            }
        } else if [401, 403].contains(status), !row.renewedPart {
            // Re-sign the same part once. Never advance the cursor without a storage ETag.
            signed = nil
            row.renewedPart = true
        } else if status == 0, cancelled, row.retriedCancellation != true {
            // A system cancellation during force-quit leaves this part unacknowledged.
            row.retriedCancellation = true
            signed = nil
        } else {
            signed = nil
            row.state = .failed
            if status == 404 || status == 410 {
                // This remote multipart session no longer exists. Only an explicit retry
                // can initialize a new one. No merge or registration has been submitted.
                row.checkpoint = nil
                row.sent = 0
            }
            row.retryOnLaunch = status == 0 && failure is URLError && !cancelled
            row.problem = failure?.userMessage ?? UploadFailure.storageRejected.localizedDescription
        }
        next.jobs[i] = row
        _ = record(next)
    }

    // This short assertion covers control requests and the handoff to the background
    // daemon. It is released as soon as a file task has been scheduled.
    private func beginLease() {
        guard lease == .invalid else { return }
        lease = UIApplication.shared.beginBackgroundTask(withName: "Billow upload handoff") { [weak self] in
            self?.deferHandoff()
        }
    }

    private func deferHandoff() {
        waitingForForeground = true
        worker?.cancel()
        endLease()
        finishEventsIfDrained()
    }

    private func endLease() {
        let token = lease
        lease = .invalid
        if token != .invalid { UIApplication.shared.endBackgroundTask(token) }
    }

    func finishedEvents() {
        awaitingEvents = false
        eventsFinished = true
        if loaded { start() }
        finishEventsIfDrained()
    }

    private func finishEventsIfDrained() {
        guard eventsFinished, !connecting, BackgroundSessions.callbacks[transport.identifier] != nil else { return }
        eventsFinished = false
        BackgroundSessions.finish(transport.identifier)
    }
}
