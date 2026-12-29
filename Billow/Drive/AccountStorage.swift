import Foundation

struct SaveStamp: Codable, Identifiable {
    let node: Int64
    let name: String
    let date: Date
    let bytes: Int64?
    var id: Int64 { node }
}

struct WatchStamp: Codable, Identifiable {
    let id: String
    let name: String
    var seconds: Double
    var duration: Double
    var date: Date
    var directURL: URL?
    var completed: Bool? = nil
    var cover: URL?
    var shareSource: String?
    var audio: Bool?
    var shareVirtual: String?
    var shareAncestors: [String]?
    var thumbnail: Entry {
        Entry(id: id, name: name, kind: audio == true ? .document : .video, node: id.hasPrefix("c") ? Int64(id.dropFirst()) : nil,
              source: shareSource, virtual: shareVirtual, cover: cover, duration: duration, audioHint: audio,
              ancestors: shareAncestors ?? [])
    }
    var isFinished: Bool {
        completed == true || (duration > 0 && seconds > 0 && seconds >= duration - min(2, duration * 0.05))
    }
}

struct PendingBind: Codable {
    let source: String
    let parent: Int64
    let folder: Bool
    let prior: Set<Int64>
    let bytes: Int64?
}

struct Reward: Codable {
    let id: UUID
    let day: Int
    let bytes: Int64
}

struct InboxLink: Codable, Identifiable {
    let code: String
    var title: String?
    let added: Date
    var sourceTitle: String? = nil
    var pinnedAt: Date? = nil
    var id: String { code }
    var displayName: String { title ?? sourceTitle ?? code }
}

struct ShelfIndex: Codable {
    var saved: [SaveStamp] = []
    var watched: [WatchStamp] = []
    var searches: [String] = []
    var blockedShares: Set<String>?
    var invalidShares: Set<String>?
    // Keep one unblock action per link, even when the landing page resolves to another code.
    private var blockedAliases: [String: Set<String>]?
    var blocked: Set<String> { blockedShares ?? [] }
    func isBlocked(_ code: String) -> Bool {
        blocked.contains(code) || blockedAliases?.values.contains(where: { $0.contains(code) }) == true
    }
    mutating func block(_ code: String, resolved: Entry?) {
        if blockedShares == nil { blockedShares = [] }
        blockedShares?.insert(code)
        let aliases = Set([resolved?.source, resolved?.virtual].compactMap { $0 }).subtracting([code])
        if !aliases.isEmpty {
            if blockedAliases == nil { blockedAliases = [:] }
            blockedAliases?[code] = aliases
        }
    }
    mutating func unblock(_ code: String) {
        blockedShares?.remove(code)
        blockedAliases?.removeValue(forKey: code)
    }
    var pending: [PendingBind] = []
    var rewards: [Reward] = []
    // Shelves written before the link inbox have no storedLinks key.
    private var storedLinks: [InboxLink]?
    var inbox: [InboxLink] {
        get { storedLinks ?? [] }
        set { storedLinks = newValue }
    }
    var pinnedLinks: [InboxLink] {
        inbox.filter { $0.pinnedAt != nil }
            .sorted { ($0.pinnedAt ?? .distantPast) > ($1.pinnedAt ?? .distantPast) }
    }
    init() {}
}

struct AccountDisk {
    let scope: String
    var root: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        // Existing accounts may have active downloads writing into their original directory.
        let previous = support.appendingPathComponent("Piploft", isDirectory: true).appendingPathComponent(scope, isDirectory: true)
        if FileManager.default.fileExists(atPath: previous.path) { return previous }
        return support.appendingPathComponent("Billow", isDirectory: true).appendingPathComponent(scope, isDirectory: true)
    }
    // Clear account history and unfinished transfer data only. Never remove the
    // Files directory: it also contains imports and completed offline copies.
    func clearDeletedAccount() throws {
        let home = root
        let files = home.appendingPathComponent("Files", isDirectory: true)
        func removeIfPresent(_ url: URL) throws {
            do { try FileManager.default.removeItem(at: url) }
            catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile { }
        }
        try removeIfPresent(home.appendingPathComponent("shelf.json"))
        try removeIfPresent(home.appendingPathComponent("Uploads", isDirectory: true))
        try removeIfPresent(DownloadCheckpoint.root(in: files))
        let deviceIndex: DeviceIndex?
        do {
            deviceIndex = try load(DeviceIndex.self, "device.json")
        } catch is DecodingError {
            // A legacy or damaged offline file entry must not lock everyone out after
            // deletion. Preserve local file metadata and never guess which files to delete.
            deviceIndex = nil
            let url = home.appendingPathComponent("device.json")
            let data = try Data(contentsOf: url)
            if var raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                raw["transfers"] = []
                raw.removeValue(forKey: "nextBackgroundPart")
                try JSONSerialization.data(withJSONObject: raw).write(
                    to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
        }
        if var device = deviceIndex, !device.transfers.isEmpty || device.nextBackgroundPart != nil {
            let kept = Set(device.files.map(\.path))
            for row in device.transfers where row.state != .complete {
                for name in Set([row.attempt.uuidString, row.filename]) where !kept.contains(name) {
                    guard !name.contains("/"), !name.utf8.contains(0) else { continue }
                    try removeIfPresent(files.appendingPathComponent(name))
                }
            }
            device.transfers = []
            device.nextBackgroundPart = nil
            try write(device, "device.json")
        }
        try removeIfPresent(PreviewCache.root(scope))
    }

    func load<T: Decodable>(_ type: T.Type, _ name: String) throws -> T? {
        let file = root.appendingPathComponent(name)
        // A protected file can be temporarily inaccessible during a background wake.
        // Only a genuinely missing index permits starting from an empty queue.
        let data: Data
        do { data = try Data(contentsOf: file) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        return try JSONDecoder().decode(type, from: data)
    }
    func write<T: Encodable>(_ data: T, _ name: String) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(data).write(
            to: root.appendingPathComponent(name),
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

// Built alongside the tree index. A visible folder never needs its own directory request.
struct FolderPreview {
    private(set) var count = 0
    private(set) var media: Entry?
    private var hasCover = false

    mutating func include(_ child: Entry, local: Bool = false) {
        count += 1
        guard !hasCover, child.kind == .video || child.kind == .image || child.isAudio else { return }
        if child.cover != nil || (child.kind == .image && child.original != nil) || (local && !child.isAudio) {
            media = child
            hasCover = true
        } else if media == nil && child.source != nil {
            media = child
        }
    }
}

struct Inventory {
    let folderPreviews: [Int64: FolderPreview]
    let nodes: [Int64: Entry]
    private let sources: Set<CopySource>
    func containsSource(_ link: String, folder: Bool) -> Bool {
        sources.contains(CopySource(code: link, folder: folder))
    }
    let units: [Entry]
    let group: [Int64: Int64]
    let sizes: [Int64: Int64]
    let used: Int64?
    private let requiredBytes: [Int64: Int64]
    init(rows: [Entry], saved: [SaveStamp]) throws {
        var byID: [Int64: Entry] = [:]
        var previews: [Int64: FolderPreview] = [:]
        for row in rows {
            guard let id = row.node, byID.updateValue(row, forKey: id) == nil else { throw Issue.invalid }
            if let parent = row.parent, parent != 0 { previews[parent, default: FolderPreview()].include(row) }
        }
        folderPreviews = previews
        var groups: [Int64: Int64] = [:]
        var unitsByID: [Int64: Entry] = [:]
        let savedIDs = Set(saved.map(\.node))
        for row in rows {
            guard let id = row.node else { throw Issue.invalid }
            var cur = row
            var owner: Entry? = row.personal ? nil : row
            var seen: Set<Int64> = [id]
            while let p = cur.parent, p != 0 {
                guard let parent = byID[p], parent.kind == .folder, seen.insert(p).inserted else { throw Issue.invalid }
                if !parent.personal { owner = parent }
                cur = parent
            }
            if let owner, let top = owner.node {
                groups[id] = top
                unitsByID[top] = owner
            }
        }
        let known = Dictionary(grouping: saved, by: \.node)
        let peers = Dictionary(
            grouping: rows.filter { $0.source != nil && $0.size != nil && $0.kind != .folder }, by: { $0.source! })
        var measured: [Int64: Int64] = [:]
        var sum: Int64? = 0
        for (id, node) in unitsByID {
            var size = node.size
            if size == nil, savedIDs.contains(id) { size = known[id]?.first?.bytes }
            if size == nil, node.kind != .folder, let source = node.source {
                let candidates = Set((peers[source] ?? []).filter { $0.kind == node.kind }.compactMap(\.size))
                if candidates.count == 1 { size = candidates.first }
            }
            if let size {
                measured[id] = size
                sum = try sum.map { try Wire.add($0, size) }
            } else {
                sum = nil
            }
        }
        sources = Set(rows.compactMap(\.copySource))
        nodes = byID
        group = groups
        sizes = measured
        used = sum
        units = unitsByID.values.sorted {
            let a = $0.created ?? known[$0.node ?? -1]?.first?.date ?? .distantPast
            let b = $1.created ?? known[$1.node ?? -1]?.first?.date ?? .distantPast
            return a != b ? a < b : ($0.node ?? 0) < ($1.node ?? 0)
        }
        // Each quota check uses the same oldest-first ordering, including zero-byte files.
        var minimum: [Int64: Int64] = [:]
        var total: Int64 = 0
        for unit in units {
            guard let id = unit.node, let size = measured[id] else { break }
            total = try Wire.add(total, size)
            minimum[id] = total
        }
        requiredBytes = minimum
    }
    func bindings(in parent: Int64) -> [String: [Entry]] {
        var result: [String: [Entry]] = [:]
        for item in nodes.values where item.parent == parent {
            if let link = item.source { result[link, default: []].append(item) }
        }
        return result
    }
    func locked(_ node: Int64, limit: Int64) throws -> Bool {
        guard let unit = group[node] else { return false }
        guard let required = requiredBytes[unit] else {
            throw Issue("Your storage usage could not be confirmed.")
        }
        return required > limit
    }
    func destination(_ parent: Int64, limit: Int64) throws {
        if parent == 0 { return }
        guard let item = nodes[parent], item.kind == .folder, try !locked(parent, limit: limit) else {
            throw Issue("Choose an available destination folder.")
        }
    }
}

struct Quota {
    static let gb: Int64 = 1_000_000_000
    let base: Int64?
    let reward: Int64
    let times: Int64
    let uploadRate: Int64
    let uploadMaximum: Int64
    let activeLinks: Int64
    init(_ config: Object = [:]) {
        func count(_ value: Any?, fallback: Int64, bytes: Bool) -> Int64? {
            if value == nil || value is NSNull { return bytes ? fallback * Self.gb : fallback }
            guard let n = Wire.quotaCount(value), !bytes || n <= Int64.max / Self.gb else { return nil }
            return bytes ? n * Self.gb : n
        }
        uploadRate = Wire.quotaCount(config["uploadBytesPerSecond"]) ?? 37_500
        uploadMaximum = Wire.quotaCount(config["uploadMaxBytes"]) ?? 100_000_000
        activeLinks = Wire.quotaCount(config["activeLinkLimit"]) ?? 3
        let main = config["favoriteBaseLimit"]
        base = count(main == nil || main is NSNull ? config["unlimitedAfterAdCount"] : main, fallback: 5, bytes: true)
        reward = count(config["firstAdRewardWatchCount"], fallback: 2, bytes: true) ?? 0
        times = count(config["dailyWatchLimit"], fallback: 3, bytes: false) ?? 0
    }
    static var day: Int { Int(floor((Date().timeIntervalSince1970 - 4 * 3600) / 86400)) }
    static var nextReset: Date { Date(timeIntervalSince1970: Double(day + 1) * 86400 + 4 * 3600) }
    static func rewardText(bytes: Int64) -> String {
        let until = nextReset.formatted(.dateTime.month().day().hour().minute().locale(appLocale))
        return String(format: L("%@ extra storage until %@"), locale: appLocale, formatBytes(bytes), until)
    }
}
