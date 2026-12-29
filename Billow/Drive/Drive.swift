import SwiftUI
import UIKit

struct Measured {
    let entry: Entry
    let link: String
    let bytes: Int64
    // If an existing copy disappears, its tree size cannot replace a fresh bind preview.
    let checkedAt: Date?
}
struct SavePlan: Identifiable {
    let id = UUID()
    let revision: Int
    let owner: String
    let items: [Measured]
    let linksByEntryID: [String: String]
    let completeFolder: Entry?
    let verifiedFolderAt: Date?
    let parent: Int64
    let total: Int64
    let free: Int64
    let fits: Bool
    let canCheckPrevious: Bool
}
struct BatchOutcome {
    var folderName: String?
    var saved: [String: Entry] = [:]
    // Links confirmed by this batch whose nodes were absent before the write.
    var newlySaved: Set<String> = []
    var problems: [(String, String)] = []
}
enum Access {
    case saveFirst
    case media(Entry, URL)
}

@MainActor
final class Drive: ObservableObject {
    private static let batchLimit = 100
    private static let previewLifetime: TimeInterval = 60
    private var recentPreviews: [String: Measured] = [:]
    private var coverLookups: [String: (date: Date, url: URL?)] = [:]
    @Published private(set) var saveProgress: String?
    let api: API
    let reader: DriveReader
    let disk: AccountDisk
    @Published private(set) var index = ShelfIndex()
    @Published private(set) var inventory: Inventory? {
        didSet { cachedStorageReport = nil }
    }
    private var cachedStorageReport: StorageReport?
    @Published private(set) var scannedFolders: Int?
    @Published private(set) var scanError: String?
    private var scanJob: Task<Void, Never>?
    @Published private var confirmedMember: Bool?
    @Published private(set) var membershipExpiration: Date?
    // The foreground expiry timer does not run during a background session wake.
    var member: Bool? {
        guard api.active else { return nil }
        if confirmedMember == true, (membershipExpiration ?? .distantPast) <= Date() { return nil }
        return confirmedMember
    }
    @Published private(set) var quota = Quota()
    @Published private var observedQuotaDay = Quota.day
    @Published private(set) var adList: [Object] = []
    @Published private(set) var revision = 0
    @Published private(set) var writing = false
    @Published var error: String?
    @Published private var latestRead: (UUID, Task<Inventory, Error>)?
    var readingInventory: Bool { latestRead != nil }
    private var rightsJob: Task<Bool, Error>?
    private var releaseJob: (id: UUID, language: String, task: Task<Object, Error>)?
    @Published private(set) var journalReadable = true
    init(api: API) {
        self.api = api
        reader = DriveReader(api: api)
        disk = AccountDisk(scope: api.session!.scope)
        do { index = try disk.load(ShelfIndex.self, "shelf.json") ?? ShelfIndex() } catch {
            self.error = error.userMessage
            journalReadable = false
        }
    }
    var storageReport: StorageReport? {
        guard let inventory else { return nil }
        if let cachedStorageReport { return cachedStorageReport }
        let report = StorageReport(inventory)
        cachedStorageReport = report
        return report
    }
    func scanSharedFolders() {
        guard scanJob == nil, !writing, let snapshot = inventory else { return }
        let version = revision
        scannedFolders = 0
        scanError = nil
        scanJob = Task {
            var requested = false
            defer { scanJob = nil; scannedFolders = nil }
            do {
                var known = snapshot.nodes
                var queue = known.values.filter(\.needsStorageScan).sorted { ($0.node ?? 0) < ($1.node ?? 0) }
                var visited = Set<Int64>()
                var next = 0
                var scanned = 0
                scan: while next < queue.count {
                    try api.check()
                    guard version == revision else { throw CancellationError() }
                    let folder = queue[next]
                    next += 1
                    guard let id = folder.node, visited.insert(id).inserted else { continue }
                    var ancestor = folder.parent
                    while let parent = ancestor, parent != 0 {
                        guard let row = known[parent] else { throw Issue.invalid }
                        if let source = folder.source, row.source == source {
                            scanError = L("A shared folder links back to a parent folder.")
                            continue scan
                        }
                        ancestor = row.parent
                    }
                    requested = true
                    let children = try await reader.tree(parent: id)
                    try api.check()
                    guard version == revision else { throw CancellationError() }
                    for child in children {
                        guard let childID = child.node, child.parent == id, childID != id,
                            known[childID].map({ $0.parent == id }) ?? true else { throw Issue.invalid }
                        known[childID] = child
                        if child.needsStorageScan { queue.append(child) }
                    }
                    scanned += 1
                    scannedFolders = scanned
                }
            } catch {
                if api.active && !Task.isCancelled && !(error is CancellationError) { scanError = error.userMessage }
            }
            // Opening even one folder can materialize nodes on the server, including when the response was interrupted.
            if requested && api.active && version == revision {
                invalidate()
                do { _ = try await refreshInventory() } catch {
                    if api.active && !(error is CancellationError) { self.error = error.userMessage }
                }
            }
        }
    }
    func cancelStorageScan() { scanJob?.cancel() }
    private func finishStorageScan() async throws {
        if let scanJob {
            scanJob.cancel()
            await scanJob.value
        }
        try api.check()
    }
    func loadIndexIfNeeded() throws {
        try api.check()
        if !journalReadable {
            index = try disk.load(ShelfIndex.self, "shelf.json") ?? ShelfIndex()
            journalReadable = true
        }
    }
    func editIndex(_ edit: (inout ShelfIndex) -> Void) throws {
        try loadIndexIfNeeded()
        var next = index
        edit(&next)
        try disk.write(next, "shelf.json")
        index = next
    }
    @discardableResult func keepLink(_ input: String, label: String? = nil, sourceTitle: String? = nil) throws -> Bool {
        guard let code = Links.code(input, forInbox: true) else { throw Issue("Enter a share link or short code.") }
        try loadIndexIfNeeded()
        if let i = index.inbox.firstIndex(where: { $0.code == code }) {
            if let label = Wire.string(label), index.inbox[i].title == nil {
                try editInboxLabel(code, label: label)
            }
            try nameInboxLink(code, title: sourceTitle)
            return false
        }
        let link = InboxLink(code: code, title: Wire.string(label), added: Date(), sourceTitle: Wire.string(sourceTitle))
        try editIndex { $0.inbox.insert(link, at: 0) }
        return true
    }
    func nameInboxLink(_ code: String, title: String?) throws {
        guard let title = Wire.string(title), let i = index.inbox.firstIndex(where: { $0.code == code }),
            index.inbox[i].sourceTitle != title else { return }
        try editIndex { $0.inbox[i].sourceTitle = title }
    }
    func editInboxLabel(_ code: String, label: String) throws {
        try loadIndexIfNeeded()
        guard let i = index.inbox.firstIndex(where: { $0.code == code }) else { return }
        try editIndex { $0.inbox[i].title = Wire.string(label) }
    }
    func removeInboxLink(_ code: String) throws {
        try editIndex { $0.inbox.removeAll { $0.code == code } }
    }
    func setInboxPin(_ code: String, pinned: Bool) throws {
        try loadIndexIfNeeded()
        guard let i = index.inbox.firstIndex(where: { $0.code == code }) else { return }
        let currentlyPinned = index.inbox[i].pinnedAt != nil
        guard currentlyPinned != pinned else { return }
        try editIndex { $0.inbox[i].pinnedAt = pinned ? Date() : nil }
    }
    func refreshQuotaDay() {
        let day = Quota.day
        if observedQuotaDay != day { observedQuotaDay = day }
    }
    var capacity: Int64? {
        guard let member else { return nil }
        if member { return 10_000_000_000_000 }
        return freeCapacity(on: Quota.day)
    }
    private func freeCapacity(on day: Int) -> Int64? {
        guard var total = quota.base else { return nil }
        for reward in index.rewards where reward.day == day {
            guard reward.bytes >= 0, let n = try? Wire.add(total, reward.bytes) else { return nil }
            total = n
        }
        return total
    }
    var remaining: Int64? {
        guard let total = capacity, let used = inventory?.used else { return nil }
        return max(0, total - used)
    }
    func isLocked(_ entry: Entry) -> Bool {
        guard let limit = capacity, let id = entry.node, let inventory else { return false }
        // A complete inventory within the limit cannot have an over-quota suffix.
        if let used = inventory.used, used <= limit { return false }
        return (try? inventory.locked(id, limit: limit)) == true
    }
    var canReward: Bool {
        canGrantReward(on: Quota.day, bytes: quota.reward)
    }
    private func canGrantReward(on day: Int, bytes: Int64) -> Bool {
        guard journalReadable, api.active, api.session?.scope == disk.scope, member == false,
            bytes > 0, bytes == quota.reward, let total = freeCapacity(on: day),
            bytes <= Int64.max - total else { return false }
        return Int64(index.rewards.lazy.filter { $0.day == day }.count) < quota.times
    }
    func grantReward(id: UUID, day: Int, bytes: Int64) throws -> Bool {
        guard api.active, api.session?.scope == disk.scope else { return false }
        // A failed read leaves a provisional empty index. Restore it before checking today's claims.
        try loadIndexIfNeeded()
        guard day == Quota.day, canGrantReward(on: day, bytes: bytes),
            !index.rewards.contains(where: { $0.id == id }) else { return false }
        try editIndex { log in
            log.rewards.removeAll { $0.day != day }
            log.rewards.append(Reward(id: id, day: day, bytes: bytes))
        }
        return true
    }
    func refreshAtExpiry(_ expiration: Date) async {
        while expiration > Date() {
            do { try await Task.sleep(for: .seconds(min(3600, expiration.timeIntervalSinceNow))) }
            catch { return }
        }
        guard !Task.isCancelled, api.active, membershipExpiration == expiration else { return }
        // Expiry can also mean an automatic renewal. Pause ads until the server responds.
        confirmedMember = nil
        _ = try? await rights(afterChange: true)
    }
    @discardableResult func rights(afterChange: Bool = false) async throws -> Bool {
        // A read started before buySuccess may still contain the previous entitlement.
        if afterChange, let pending = rightsJob {
            _ = try? await pending.value
            try api.check()
        }
        if let job = rightsJob { return try await job.value }
        let job = Task { @MainActor () throws -> Bool in
            defer { rightsJob = nil }
            var keepEntitlement = false
            defer { if !keepEntitlement { confirmedMember = nil; membershipExpiration = nil } }
            let raw: Any
            do {
                raw = try await api.call(Settings.cloud("user/get"), query: ["userId": api.owner])
            } catch {
                // A temporary outage is not a revocation. Keep only an unexpired,
                // server-confirmed entitlement for this login and still fail the read.
                let transient = error is URLError || ((error as? Rejection)?.httpStatus ?? 0) >= 500
                keepEntitlement = transient && api.session?.scope == disk.scope && member == true
                throw error
            }
            guard let obj = raw as? Object else { throw Issue.invalid }
            let id = Wire.string(obj["userId"]) ?? Wire.string(obj["id"])
            if let id, id != api.owner { throw Issue.changed }
            let guideKey = disk.scope + ".guide"
            if UserDefaults.standard.string(forKey: guideKey) == "classify" {
                let flag = Wire.newUserFlag(obj)
                let firstAuth = UserDefaults.standard.object(forKey: disk.scope + ".firstAuth") as? Date
                let created = Wire.date(obj["createTime"])
                let createdAtLogin = firstAuth.flatMap { first in created.map { abs($0.timeIntervalSince(first)) < 60 }
                }
                UserDefaults.standard.set((flag ?? createdAtLogin ?? true) ? "welcome" : "seen", forKey: guideKey)
            }
            let value = obj["rightExpireTime"]
            guard value != nil || id == api.owner else { throw Issue.invalid }
            let expiry: Date?
            if value == nil || value is NSNull
                || (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) == ""
            {
                expiry = nil
            } else {
                guard let date = Wire.date(value) else { throw Issue.invalid }
                expiry = date
            }
            let entitled = expiry.map { $0 > Date() } ?? false
            membershipExpiration = entitled ? expiry : nil
            confirmedMember = entitled
            keepEntitlement = true
            return entitled
        }
        rightsJob = job
        return try await job.value
    }
    private static func keyboardLanguage() -> String {
        func focusedEditor(in view: UIView) -> UIView? {
            if view.isFirstResponder && view is UIKeyInput { return view }
            for child in view.subviews {
                if let editor = focusedEditor(in: child) { return editor }
            }
            return nil
        }
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }.compactMap(\.keyWindow)
        let mode = windows.lazy.compactMap { focusedEditor(in: $0) }.first?.textInputMode
            ?? UIApplication.shared.textInputMode
        guard let language = mode?.primaryLanguage, language != "emoji" else { return "" }
        return language
    }
    @discardableResult func release() async throws -> Object {
        guard let name = Settings.value("name") else { throw Issue.setup }
        let lang = Self.keyboardLanguage()
        if let job = releaseJob, job.language == lang { return try await job.task.value }
        let id = UUID()
        let job = Task { @MainActor () throws -> Object in
            let q = [
                "name": name, "platform": "IOS", "userId": api.owner,
                "version": Settings.appVersion,
                "time": TimeZone.current.identifier, "lang": lang,
            ]
            let raw = try await api.call(Settings.cloud("release-package/getV2"), query: q)
            guard let obj = raw as? Object else { throw Issue.invalid }
            try api.check()
            guard releaseJob?.id == id else { return obj }
            quota = Quota(Wire.releaseField(obj["quotaConfig"]) as? Object ?? [:])
            adList = Advertising.rows(from: obj["adList"])
            return obj
        }
        releaseJob = (id, lang, job)
        defer { if releaseJob?.id == id { releaseJob = nil } }
        return try await job.value
    }
    func invalidate() {
        latestRead?.1.cancel()
        latestRead = nil
        recentPreviews.removeAll()
        coverLookups.removeAll()
        inventory = nil
        revision += 1
    }
    @discardableResult func refreshInventory() async throws -> Inventory {
        if let current = latestRead { return try await current.1.value }
        if !journalReadable {
            do { try loadIndexIfNeeded() }
            catch { if api.active && !(error is CancellationError) { self.error = error.userMessage } }
        }
        let ticket = UUID()
        let version = revision
        let job = Task { @MainActor in
            var rows = try await reader.tree()
            try api.check()
            guard version == revision else { throw CancellationError() }
            // The journal has a measured size for a write whose acknowledgement may have been lost.
            if !index.pending.isEmpty {
                let bySource = Dictionary(grouping: rows.indices, by: { rows[$0].source })
                for pending in index.pending {
                    let matches = (bySource[pending.source] ?? []).filter { i in
                        let row = rows[i]
                        return row.parent == pending.parent && (row.kind == .folder) == pending.folder
                            && !pending.prior.contains(row.node ?? -1)
                    }
                    if matches.count == 1, let i = matches.first, rows[i].size == nil { rows[i].size = pending.bytes }
                }
            }
            var result = try Inventory(rows: rows, saved: index.saved)
            if result.used == nil {
                let missing = Set(
                    result.units.filter { $0.kind != .folder && result.sizes[$0.node ?? -1] == nil }.compactMap(
                        \.source))
                if !missing.isEmpty, let sizes = try? await reader.verifiedSizes(Array(missing)) {
                    for i in rows.indices where rows[i].size == nil && rows[i].kind != .folder {
                        rows[i].size = rows[i].source.flatMap { sizes[$0] }
                    }
                    result = try Inventory(rows: rows, saved: index.saved)
                }
            }
            try api.check()
            guard version == revision else { throw CancellationError() }
            inventory = result
            return result
        }
        latestRead = (ticket, job)
        defer { if latestRead?.0 == ticket { latestRead = nil } }
        return try await job.value
    }
    func accountSnapshot() async throws -> (member: Bool, inventory: Inventory) {
        async let membership = rights()
        async let contents = refreshInventory()
        _ = try? await release()
        let (_, inventory) = try await (membership, contents)
        try api.check()
        // A purchase, refund or expiry may have changed rights while the tree was loading.
        guard let member else { throw Issue("Your storage usage could not be confirmed.") }
        return (member, inventory)
    }
    func refresh() async {
        do {
            _ = try await accountSnapshot()
            if journalReadable { error = nil }
        } catch is CancellationError {} catch { if api.active { self.error = error.userMessage } }
    }
    func recordSearch(_ text: String) throws {
        try editIndex { log in
            log.searches.removeAll { $0.caseInsensitiveCompare(text) == .orderedSame }
            log.searches.insert(text, at: 0)
            log.searches = Array(log.searches.prefix(50))
        }
    }
    func checkpoint(item: Entry, seconds: Double, duration: Double, completed: Bool = false) {
        guard api.active, seconds.isFinite, seconds >= 0 else { return }
        do {
            try editIndex { log in
                let previous = log.watched.first { $0.id == item.id }
                let total = duration.isFinite && duration > 0 ? duration : (previous?.duration ?? 0)
                let stamp = WatchStamp(
                    id: item.id, name: item.name, seconds: completed && total > 0 ? total : seconds,
                    duration: total, date: Date(), directURL: item.id.hasPrefix("url:") ? item.original : nil,
                    completed: completed ? true : nil, cover: item.cover ?? previous?.cover,
                    shareSource: item.node == nil ? item.source : nil, audio: item.isAudio,
                    shareVirtual: item.node == nil ? item.virtual : nil,
                    shareAncestors: item.node == nil && !item.ancestors.isEmpty ? item.ancestors : nil)
                log.watched.removeAll { $0.id == item.id }
                log.watched.insert(stamp, at: 0)
                log.watched = Array(log.watched.prefix(200))
            }
        } catch { self.error = error.userMessage }
    }
    var visibleHistory: [WatchStamp] {
        guard !index.blocked.isEmpty else { return index.watched }
        return index.watched.filter { !blockedShare($0.thumbnail) }
    }
    var recentSaved: [SaveStamp] {
        guard let inventory else { return index.saved }
        let known = Dictionary(index.saved.map { ($0.node, $0) }, uniquingKeysWith: { a, _ in a })
        var ids = Set<Int64>()
        let savedItems = inventory.units + index.saved.compactMap { inventory.nodes[$0.node] }
        return savedItems.compactMap { item -> SaveStamp? in
            guard let id = item.node else { return nil }
            guard ids.insert(id).inserted else { return nil }
            return SaveStamp(
                node: id, name: item.name, date: known[id]?.date ?? item.created ?? .distantPast,
                bytes: item.size ?? known[id]?.bytes)
        }.sorted { ($0.date, $0.node) > ($1.date, $1.node) }
    }
    func fallbackCover(_ code: String) async -> URL? {
        if let cached = coverLookups[code], Date().timeIntervalSince(cached.date) < 60 { return cached.url }
        let version = revision
        do {
            let detail = try await reader.fallback(code)
            try api.check()
            guard revision == version else { return nil }
            let url = detail?.cover ?? (detail?.kind == .image ? detail?.original : nil)
            if coverLookups.count >= 250 { coverLookups.removeAll(keepingCapacity: true) }
            coverLookups[code] = (Date(), url)
            return url
        } catch { return nil }
    }
    func blockedShare(_ item: Entry) -> Bool {
        guard item.node == nil, !index.blocked.isEmpty else { return false }
        return item.source.map(index.isBlocked) == true || item.virtual.map(index.isBlocked) == true
            || item.ancestors.contains(where: index.isBlocked)
    }

    func access(_ request: Entry, download: Bool = false, excluding: Set<URL> = [], rewardedID: String? = nil) async throws -> Access {
        if request.node == nil {
            try loadIndexIfNeeded()
            guard !blockedShare(request) else { throw Issue("Share blocked") }
        }
        var snapshot = try await refreshInventory()
        if request.node == nil, let source = request.virtual,
            !snapshot.nodes.values.contains(where: { $0.source == source }), !request.ancestors.isEmpty
        {
            // Opening a previously saved folder can materialize its children for the first time.
            var parents: [Entry] = []
            for code in request.ancestors {
                let matches = snapshot.nodes.values.filter { $0.kind == .folder && $0.source == code }
                if !matches.isEmpty { parents = Array(matches) }
                var children: [Entry] = []
                for folder in parents where folder.source == code {
                    if let id = folder.node { children += try await reader.tree(parent: id) }
                }
                parents = children.filter { $0.kind == .folder }
            }
            snapshot = try await refreshInventory()
        }
        let snapshotRevision = revision
        _ = try await rights()
        _ = try? await release()
        try api.check()
        guard member != nil else { throw Issue("Your storage usage could not be confirmed.") }
        guard !blockedShare(request) else { throw Issue("Share blocked") }
        let matches: [Entry]
        if let id = request.node {
            matches = snapshot.nodes[id].map { [$0] } ?? []
        } else {
            let links = Set([request.virtual, request.source].compactMap { $0 })
            matches = snapshot.nodes.values.filter { $0.kind != .folder && $0.source.map(links.contains) == true }.sorted {
                ($0.node ?? 0) < ($1.node ?? 0)
            }
        }
        if matches.isEmpty {
            if request.node != nil { throw Issue("This saved file is no longer available.") }
            // This permission applies to preview only. Downloads and mutations require an owned node.
            let granted = rewardedID == request.id && (request.source != nil || request.virtual != nil)
            guard !download, member == true || granted, request.kind != .folder else { return .saveFirst }
            var shared = request
            shared.reject(excluding)
            if shared.previewMedia == nil, let link = request.source ?? request.virtual,
               let detail = try await reader.fallback(link) {
                // An explicit retry can reuse the same URL if the server confirms it again.
                shared.fillMissingMedia(from: detail)
            }
            try api.check()
            guard !blockedShare(shared) else { throw Issue("Share blocked") }
            guard member == true || granted, let url = shared.previewMedia else {
                throw Issue("A preview is unavailable for this file.")
            }
            shared.id = request.id
            shared.cover = shared.cover ?? request.cover
            return .media(shared, url)
        }
        // Only owned nodes need a quota/lock check. An unsaved share does not
        // consume storage, including a single preview earned with a rewarded ad.
        guard let total = capacity else { throw Issue("Your storage usage could not be confirmed.") }
        var permitted = false
        var detailError: Error?
        for var node in matches {
            guard let id = node.node, try !snapshot.locked(id, limit: total) else { continue }
            // A just-registered upload may not have a media URL in the first tree response.
            if node.source == nil, node.original == nil, node.stream == nil, download || node.previewMedia == nil,
               let parent = node.parent,
               let latest = try await reader.tree(parent: parent).first(where: { $0.node == id }) {
                node = latest
            }
            guard node.kind != .folder else { continue }
            // The authenticated tree is authoritative. Do not replace a valid URL with
            // an older search result, transfer record or public share detail.
            if download { node.selectDownload(details: [], excluding: excluding) }
            else { node.reject(excluding) }
            let missing = download ? node.original == nil && node.stream == nil : node.previewMedia == nil
            if missing, let source = node.source {
                do {
                    if var detail = try await reader.fallback(source), detail.kind != .folder {
                        if download {
                            detail.reject(excluding)
                            node.selectDownload(details: [detail], excluding: excluding)
                        }
                        node.fillMissingMedia(from: detail)
                    }
                } catch {
                    try api.check()
                    detailError = error
                }
            }
            // Both previews and downloads may span an expiry, refund or inventory change.
            try api.check()
            guard api.session?.scope == disk.scope, revision == snapshotRevision,
                  let current = inventory, let latest = current.nodes[id], latest.kind != .folder,
                  latest.source == snapshot.nodes[id]?.source else {
                throw Issue("This saved file is no longer available.")
            }
            guard let limit = capacity else { throw Issue("Your storage usage could not be confirmed.") }
            if try current.locked(id, limit: limit) { continue }
            permitted = true
            node.cover = node.cover ?? request.cover
            let media =
                download
                ? node.original ?? node.stream
                : node.previewMedia
            if let media { return .media(node, media) }
            if !download, !excluding.isEmpty, let refreshed = latest.previewMedia {
                return .media(latest, refreshed)
            }
        }
        if !permitted { throw Issue("This file is locked. Free up space or choose Plus.") }
        if let detailError { throw detailError }
        if download { throw Issue("The download did not return a complete file.") }
        throw Issue("A preview is unavailable for this file.")
    }
    func plan(_ entries: [Entry], parent: Int64, completeFolder: Entry? = nil) async throws -> SavePlan {
        guard !writing, !entries.isEmpty else { throw Issue("Select files to save.") }
        defer { saveProgress = nil }
        try await finishStorageScan()
        let (_, snapshot) = try await accountSnapshot()
        guard let limit = capacity, let used = snapshot.used else {
            throw Issue("Your storage usage could not be confirmed.")
        }
        try snapshot.destination(parent, limit: limit)
        let existing = snapshot.bindings(in: parent)
        let version = revision
        try loadIndexIfNeeded()
        guard !entries.contains(where: blockedShare) else { throw Issue("Share blocked") }
        let resolved = try await reader.resolvingSaveLinks(entries)
        guard !resolved.contains(where: blockedShare) else { throw Issue("Share blocked") }
        var linksByID: [String: String] = [:]
        for entry in resolved {
            guard entry.node == nil, let link = entry.virtual, linksByID[entry.id].map({ $0 == link }) ?? true
            else { throw Issue.invalid }
            linksByID[entry.id] = link
        }
        let group = try await verifiedFolderSelection(resolved, folder: completeFolder, existing: existing)
        let items: [Measured]
        if let group { items = group } else { items = try await measurements(for: resolved, existing: existing) }
        guard version == revision else { throw Issue("The folder changed. Refresh and try again.") }
        let total = try items.reduce(Int64(0)) { try Wire.add($0, $1.bytes) }
        let enoughSpace = fits(items, existing: existing, used: used, limit: limit)
        let canCheckPrevious = !enoughSpace && !recoveredBindings(items, parent: parent, existing: existing).isEmpty
        return SavePlan(
            revision: version, owner: api.owner, items: items, linksByEntryID: linksByID, completeFolder: completeFolder,
            verifiedFolderAt: group == nil ? nil : Date(), parent: parent,
            total: total, free: max(0, limit - used),
            fits: enoughSpace, canCheckPrevious: canCheckPrevious)
    }

    // A fully loaded folder containing only new files can be checked with one subtree preview.
    private func verifiedFolderSelection(_ entries: [Entry], folder: Entry?, existing: [String: [Entry]]) async throws -> [Measured]? {
        guard entries.count > 1, let folder, folder.kind == .folder, let parent = folder.virtual else { return nil }
        var links = Set<String>()
        var items: [Measured] = []
        var total: Int64 = 0
        for entry in entries {
            guard entry.ancestors.last == parent, entry.kind != .folder, let link = entry.virtual, link != parent,
                existing[link] == nil, links.insert(link).inserted, let bytes = entry.size,
                let next = try? Wire.add(total, bytes) else { return nil }
            total = next
            items.append(Measured(entry: entry, link: link, bytes: bytes, checkedAt: nil))
        }
        updateSaveProgress("Checking files", done: 0, total: entries.count)
        do {
            let stats = try await preview(parent)
            guard stats.count == Int64(items.count), stats.bytes == total else { return nil }
        } catch {
            try api.check()
            return nil
        }
        return items
    }

    private func measurements(
        for entries: [Entry], existing: [String: [Entry]], cached: [String: Measured] = [:]
    ) async throws -> [Measured] {
        let freshSince = Date().addingTimeInterval(-Self.previewLifetime)
        recentPreviews = recentPreviews.filter { ($0.value.checkedAt ?? .distantPast) >= freshSince }
        var folderByLink: [String: Bool] = [:]
        var order: [String] = []
        var values: [String: Measured] = [:]
        var previews: [(Entry, String)] = []
        for row in entries {
            guard let link = row.virtual, !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw Issue("This file is missing its save link. Refresh the share.")
            }
            let folder = row.kind == .folder
            if let previous = folderByLink.updateValue(folder, forKey: link) {
                guard previous == folder else { throw Issue.invalid }
                continue
            }
            order.append(link)
            if let copies = existing[link] {
                guard copies.allSatisfy({ ($0.kind == .folder) == (row.kind == .folder) }) else { throw Issue.invalid }
                let sizes = Set(copies.compactMap(\.size))
                if sizes.count == 1, let bytes = sizes.first {
                    values[link] = Measured(entry: row, link: link, bytes: bytes, checkedAt: nil)
                    continue
                }
            }
            if let previous = cached[link] ?? recentPreviews[link], let time = previous.checkedAt,
                time >= freshSince, (previous.entry.kind == .folder) == (row.kind == .folder) {
                values[link] = Measured(entry: row, link: link, bytes: previous.bytes, checkedAt: time)
            } else {
                previews.append((row, link))
            }
        }

        let total = order.count
        func receive(_ item: Measured) {
            values[item.link] = item
            if values.count == total || values.count.isMultiple(of: max(1, total / 100)) {
                updateSaveProgress("Checking files", done: values.count, total: total)
            }
        }
        updateSaveProgress("Checking files", done: values.count, total: total)
        try await withThrowingTaskGroup(of: Measured.self) { group in
            for (offset, pair) in previews.enumerated() {
                if offset >= 4, let item = try await group.next() { receive(item) }
                group.addTask { try await self.measure(pair.0, link: pair.1) }
            }
            for try await item in group { receive(item) }
        }
        return try order.map { link in
            guard let item = values[link] else { throw Issue.invalid }
            return item
        }
    }
    private func preview(_ link: String) async throws -> (count: Int64, bytes: Int64) {
        let raw = try await api.call(Settings.cloud("resource/bind/preview"), "POST", body: ["externalLinks": link])
        guard let obj = raw as? Object, let count = Wire.count(obj["fileCount"]),
            let bytes = Wire.count(obj["selectedBytes"]), count > 0 || bytes == 0
        else { throw Issue.invalid }
        return (count, bytes)
    }
    private func measure(_ row: Entry, link: String) async throws -> Measured {
        let version = revision
        let stats = try await preview(link)
        guard row.kind == .folder || stats.count == 1 else { throw Issue.invalid }
        let item = Measured(entry: row, link: link, bytes: stats.bytes, checkedAt: Date())
        if version == revision, recentPreviews.count < 1024 || recentPreviews[link] != nil {
            recentPreviews[link] = item
        }
        return item
    }
    private func updateSaveProgress(_ key: String, done: Int, total: Int) {
        guard total > 1 else { return }
        saveProgress = L(key) + " · " + done.formatted(.number.locale(appLocale)) + " / "
            + total.formatted(.number.locale(appLocale))
    }
    private func fits(_ items: [Measured], existing: [String: [Entry]], used: Int64, limit: Int64) -> Bool {
        var free = max(0, limit - used)
        for item in items where existing[item.link] == nil {
            guard used <= limit, item.bytes <= free else { return false }
            free -= item.bytes
        }
        return true
    }

    func commit(_ plan: SavePlan, allowFree: Bool) async throws -> BatchOutcome {
        guard !writing else { throw Issue("Another save is in progress.") }
        guard plan.owner == api.owner else { throw Issue.changed }
        guard !plan.items.contains(where: { blockedShare($0.entry) }) else { throw Issue("Share blocked") }
        writing = true
        defer { writing = false; saveProgress = nil }
        try await finishStorageScan()
        let (paid, snapshot) = try await accountSnapshot()
        guard paid || allowFree else { throw Issue("Review the free storage option before saving.") }
        guard var used = snapshot.used, let limit = capacity else {
            throw Issue("Your storage usage could not be confirmed.")
        }
        try snapshot.destination(plan.parent, limit: limit)
        let existing = snapshot.bindings(in: plan.parent)
        var output = BatchOutcome(folderName: snapshot.nodes[plan.parent]?.name)
        var attempted = false
        defer {
            if attempted || !output.saved.isEmpty {
                invalidate()
                Task {
                    do { _ = try await refreshInventory() } catch {
                        if api.active && !(error is CancellationError) { self.error = error.userMessage }
                    }
                }
            }
        }
        do {
            let recovered = recoveredBindings(plan.items, parent: plan.parent, existing: existing)
            try confirm(recovered, parent: plan.parent, into: &output)
            let outstanding = plan.items.filter { output.saved[$0.link] == nil }
            if plan.canCheckPrevious {
                guard !recovered.isEmpty else { throw Issue("Previous save not found. Select Save again to retry.") }
                if !outstanding.isEmpty {
                    let message = fits(outstanding, existing: existing, used: used, limit: limit)
                        ? L("Select Save again for the remaining files.") : L("There is not enough cloud space.")
                    output.problems.append((L("Remaining files"), message))
                }
                return output
            }
            let cached = plan.revision == revision
                ? Dictionary(uniqueKeysWithValues: outstanding.map { ($0.link, $0) }) : [:]
            let items: [Measured]
            if let checked = plan.verifiedFolderAt, plan.revision == revision,
                checked >= Date().addingTimeInterval(-Self.previewLifetime),
                outstanding.count == plan.items.count, outstanding.allSatisfy({ existing[$0.link] == nil }) {
                items = outstanding
            } else {
                items = try await measurements(for: outstanding.map(\.entry), existing: existing, cached: cached)
            }
            guard let availableLimit = capacity else { throw Issue("Your storage usage could not be confirmed.") }
            guard fits(items, existing: existing, used: used, limit: availableLimit) else {
                throw Issue("There is not enough cloud space.")
            }
            updateSaveProgress("Saving files", done: output.saved.count, total: plan.items.count)

            for start in stride(from: 0, to: items.count, by: Self.batchLimit) {
                try api.check()
                let chunk = Array(items[start..<min(start + Self.batchLimit, items.count)])
                guard let currentLimit = capacity else { throw Issue("Your storage usage could not be confirmed.") }
                try snapshot.destination(plan.parent, limit: currentLimit)
                guard fits(chunk, existing: existing, used: used, limit: currentLimit) else {
                    throw Issue("There is not enough cloud space.")
                }
                let additions = chunk.filter { existing[$0.link] == nil }.map {
                    PendingBind(
                        source: $0.link, parent: plan.parent, folder: $0.entry.kind == .folder, prior: [],
                        bytes: $0.checkedAt == nil ? nil : $0.bytes)
                }
                if !additions.isEmpty {
                    let links = Set(additions.map(\.source))
                    try editIndex { state in
                        state.pending.removeAll { $0.parent == plan.parent && links.contains($0.source) }
                        state.pending.append(contentsOf: additions)
                    }
                }

                attempted = true
                let nodes: [Entry]
                do {
                    nodes = try await bindBatch(chunk, parent: plan.parent)
                } catch let rejection as Rejection {
                    let links = Set(chunk.map(\.link))
                    try editIndex { state in
                        state.pending.removeAll { $0.parent == plan.parent && links.contains($0.source) }
                    }
                    throw rejection
                } catch {
                    try api.check()
                    throw Issue("Save awaiting confirmation. Retry to check your drive.")
                }

                try confirm(nodes, parent: plan.parent, into: &output)
                updateSaveProgress("Saving files", done: output.saved.count, total: plan.items.count)
                for node in nodes {
                    guard let id = node.node, let link = node.source, let bytes = node.size else { throw Issue.invalid }
                    if snapshot.nodes[id] == nil { output.newlySaved.insert(link) }
                    if snapshot.nodes[id]?.parent != plan.parent { used = try Wire.add(used, bytes) }
                }
            }
        } catch {
            if !attempted && output.saved.isEmpty { throw error }
            output.problems.append((L("Remaining files"), error.userMessage))
        }
        return output
    }

    private func bindBatch(_ items: [Measured], parent: Int64) async throws -> [Entry] {
        guard (1...Self.batchLimit).contains(items.count) else { throw Issue.invalid }
        let body: Object = ["externalLinks": items.map(\.link), "parentId": parent]
        let data = try await api.call(Settings.cloud("resource/bind/batch"), "POST", body: body)
        guard let rows = data as? [Object], rows.count == items.count else { throw Issue.invalid }
        var idsByLink: [String: Int64] = [:]
        var linksByID: [Int64: String] = [:]
        return try zip(items, rows).map { item, row in
            let node = try Entry.cloud(row)
            guard let id = node.node, node.parent == parent, node.source == item.link,
                (node.kind == .folder) == (item.entry.kind == .folder), node.size != nil,
                idsByLink[item.link, default: id] == id, linksByID[id, default: item.link] == item.link
            else { throw Issue.invalid }
            idsByLink[item.link] = id
            linksByID[id] = item.link
            return node
        }
    }

    private func recoveredBindings(_ items: [Measured], parent: Int64, existing: [String: [Entry]]) -> [Entry] {
        guard !index.pending.isEmpty else { return [] }
        let pending = Dictionary(
            index.pending.filter { $0.parent == parent }.map { ($0.source, $0) },
            uniquingKeysWith: { _, last in last })
        return items.compactMap { item in
            guard let attempt = pending[item.link], attempt.folder == (item.entry.kind == .folder) else { return nil }
            let matches = existing[item.link, default: []].filter {
                ($0.kind == .folder) == attempt.folder && !attempt.prior.contains($0.node ?? -1)
            }
            guard matches.count == 1, var node = matches.first else { return nil }
            node.size = node.size ?? attempt.bytes
            return node
        }
    }

    private func confirm(_ nodes: [Entry], parent: Int64, into output: inout BatchOutcome) throws {
        guard !nodes.isEmpty else { return }
        let now = Date()
        var stamps: [SaveStamp] = []
        var confirmed: [String: Entry] = [:]
        for node in nodes {
            guard let id = node.node, let link = node.source, node.parent == parent else { throw Issue.invalid }
            guard confirmed.updateValue(node, forKey: link) == nil else { continue }
            let date = node.created ?? index.saved.first(where: { $0.node == id })?.date ?? now
            stamps.append(SaveStamp(node: id, name: node.name, date: date, bytes: node.size))
        }
        output.saved.merge(confirmed) { _, new in new }
        let ids = Set(stamps.map(\.node))
        try editIndex { state in
            state.saved.removeAll { ids.contains($0.node) }
            state.saved.insert(contentsOf: stamps, at: 0)
            state.pending.removeAll { $0.parent == parent && confirmed[$0.source] != nil }
        }
    }
    enum Change {
        case create(String, Int64)
        case rename(Entry, String)
        case move(Entry, Int64)
        case delete(Entry, expectedCopyDirectory: String? = nil)
    }
    func exclusiveWrite<T>(_ operation: () async throws -> T) async throws -> T {
        guard !writing else { throw Issue("Another change is in progress.") }
        writing = true
        defer { writing = false }
        try await finishStorageScan()
        return try await operation()
    }

    func change(_ change: Change) async throws {
        guard !writing else { throw Issue("Another change is in progress.") }
        writing = true
        defer { writing = false }
        try await finishStorageScan()
        let snapshot = try await refreshInventory()
        var result: Any
        switch change {
        case .delete(let item, let expectedCopyDirectory):
            guard let id = item.node, let current = snapshot.nodes[id], current.kind == item.kind,
                  current.name == item.name, current.parent == item.parent, current.source == item.source else {
                throw Issue("This saved file is no longer available.")
            }
            if let expectedCopyDirectory {
                guard current.copySource == item.copySource, current.parent == item.parent, current.name == item.name,
                    snapshot.directoryPath(for: current) == expectedCopyDirectory, snapshot.hasSeparateCopy(of: current)
                else { throw Issue("These copies changed. Review the list again.") }
            }
            result = try await api.call(Settings.cloud("resource"), "DELETE", query: ["id": String(id)])
            guard Wire.strictBool(result) == true else { throw Issue.invalid }
        default:
            _ = try await rights()
            guard let limit = capacity else { throw Issue("Your storage usage could not be confirmed.") }
            switch change {
            case .create(let name, let p):
                try snapshot.destination(p, limit: limit)
                result = try await api.call(
                    Settings.cloud("resource/folder"), "POST", body: ["name": name, "parentId": p])
                guard let row = result as? Object, try Entry.cloud(row).parent == p else { throw Issue.invalid }
            case .rename(let item, let name):
                guard let id = item.node, snapshot.nodes[id] != nil, try !snapshot.locked(id, limit: limit) else {
                    throw Issue("This file is locked.")
                }
                result = try await api.call(Settings.cloud("resource/rename"), "POST", body: ["name": name, "id": id])
                guard let row = result as? Object, try Entry.cloud(row).node == id else { throw Issue.invalid }
            case .move(let item, let p):
                guard let id = item.node, snapshot.nodes[id] != nil, try !snapshot.locked(id, limit: limit) else {
                    throw Issue("This file is locked.")
                }
                try snapshot.destination(p, limit: limit)
                var ancestor = p
                while ancestor != 0 {
                    guard ancestor != id, let next = snapshot.nodes[ancestor]?.parent else {
                        throw Issue("Choose a folder outside this item.")
                    }
                    ancestor = next
                }
                result = try await api.call(Settings.cloud("resource/move"), "POST", body: ["id": id, "parentId": p])
                guard Wire.strictBool(result) == true else { throw Issue.invalid }
            case .delete: break
            }
        }
        invalidate()
        do {
            _ = try await refreshInventory()
        } catch {
            if api.active, !(error is CancellationError) { self.error = error.userMessage }
            throw error
        }
    }
}
