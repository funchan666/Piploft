import Foundation
import UniformTypeIdentifiers

enum FileKind: String, Codable {
    case folder, video, image, document
    static func resolve(_ name: String, mime: String? = nil, stream: URL? = nil,
                        file: URL? = nil, preview: URL? = nil, videoHint: Bool = false) -> Self {
        let mediaType = mime?.lowercased().components(separatedBy: ";").first ?? ""
        if mediaType.hasPrefix("image/") { return .image }
        if mediaType.hasPrefix("audio/") { return .document } // Keep the persisted file kind compatible with mixed queues. Audio has its own player.
        if mediaType.hasPrefix("video/") || mediaType.contains("mpegurl") { return .video }
        let extensions: [String?] = [(name as NSString).pathExtension, file?.pathExtension]
        for ext in extensions.compactMap({ $0?.lowercased() }) where !ext.isEmpty {
            if ext == "m3u8" { return .video }
            guard let type = UTType(filenameExtension: ext), !type.isDynamic else { continue }
            if type.conforms(to: .image) { return .image }
            if type.conforms(to: .audio) { return .document }
            if type.conforms(to: .movie) { return .video }
            if type.conforms(to: .pdf) || type.conforms(to: .text) { return .document }
        }
        if stream != nil || videoHint { return .video }
        if let preview, mediaType.isEmpty || mediaType == "application/octet-stream" {
            return resolve(preview.lastPathComponent)
        }
        return .document
    }
}

struct Entry: Hashable, Codable, Identifiable {
    var id: String
    var name: String
    var kind: FileKind
    var size: Int64?
    var node: Int64?
    var parent: Int64?
    var source: String?
    var virtual: String?
    var personal = false
    var childrenSyncStatus: Int64?
    var created: Date?
    var stream: URL?
    var original: URL?
    // Optional so older transfer and history records remain decodable.
    var alternateOriginals: [URL]?
    var preview: URL?
    var cover: URL?
    var duration: Double?
    var audioHint: Bool?
    var isAudio: Bool {
        guard kind == .document else { return false }
        if audioHint == true { return true }
        return [(name as NSString).pathExtension, original?.pathExtension ?? ""].contains {
            !$0.isEmpty && UTType(filenameExtension: $0)?.conforms(to: .audio) == true
        }
    }
    var canExportMedia: Bool { kind == .video || isAudio }
    var sort: String?
    var ancestors: [String] = []
    // Link IDs are required for save resolution. Only folder names belong in breadcrumbs.
    var ancestorNames: [String]?

    private static func mediaDuration(_ raw: Any?) -> Double? {
        guard let value = Wire.string(raw).flatMap(Double.init), value.isFinite, value > 0 else { return nil }
        return value
    }

    private static func mediaURL(_ value: Any?) -> URL? {
        guard var raw = Wire.string(value) else { return nil }
        if raw.hasPrefix("//") { raw = "https:" + raw }
        else if raw.hasPrefix("/"), let host = Settings.value("host") { raw = "https://" + host + raw }
        else if raw.lowercased().hasPrefix("http://") { raw = "https://" + String(raw.dropFirst(7)) }
        return Wire.url(raw)
    }

    static func coverURL(_ row: Object) -> URL? {
        let fields = ["thumbnailURL", "thumbnailUrl", "coverURL", "coverUrl", "coverImage", "shortCover", "videoCover", "cover", "previewUrl"]
        let sources = [row] + ["netDiskInfo", "videoInfo", "extraInfo", "advertisementInfo"].compactMap { row[$0] as? Object }
        for key in fields {
            for source in sources {
                if let url = mediaURL(source[key]), !["m3u8", "mp4", "mov", "pdf"].contains(url.pathExtension.lowercased()) {
                    return url
                }
            }
        }
        return nil
    }

    private static func mediaURLs(_ row: Object) -> (stream: URL?, original: URL?, alternatives: [URL]?) {
        let urls = [mediaURL(row["originUrl"]), mediaURL(row["fileUrl"])].compactMap { $0 }
        let stream = mediaURL(row["m3u8Url"]) ?? urls.first { $0.pathExtension.lowercased() == "m3u8" }
        let original = urls.first { $0 != stream && $0.pathExtension.lowercased() != "m3u8" } ?? urls.first
        let others = urls.filter { $0 != original && $0 != stream }
        return (stream, original, others.isEmpty ? nil : others)
    }

    // Download candidates come only from this refreshed node and its matching details.
    mutating func selectDownload(details: [Entry], excluding: Set<URL>) {
        let sources = [self] + details
        let streams = sources.compactMap(\.stream)
        var seen = excluding
        var files: [URL] = []
        var playlists = streams
        for entry in sources {
            for url in [entry.original].compactMap({ $0 }) + (entry.alternateOriginals ?? []) {
                if streams.contains(url) || url.pathExtension.lowercased() == "m3u8" {
                    playlists.append(url)
                } else if seen.insert(url).inserted {
                    files.append(url)
                }
            }
        }
        original = files.first
        alternateOriginals = files.count > 1 ? Array(files.dropFirst()) : nil
        stream = playlists.first { !excluding.contains($0) }
    }

    // Discard rejected signed URLs before deciding whether the tree needs enrichment.
    mutating func reject(_ urls: Set<URL>) {
        if let stream, urls.contains(stream) { self.stream = nil }
        if let preview, urls.contains(preview) { self.preview = nil }
        if let original, urls.contains(original) {
            self.original = alternateOriginals?.first { !urls.contains($0) }
        }
    }

    mutating func fillMissingMedia(from detail: Entry) {
        guard kind != .folder, detail.kind != .folder else { return }
        if size == nil || (size == 0 && (detail.size ?? 0) > 0) { size = detail.size ?? size }
        cover = cover ?? detail.cover
        if detail.audioHint == true { audioHint = true }
        duration = duration ?? detail.duration
        if kind == .document, !isAudio, detail.kind != .document { kind = detail.kind }
        if previewMedia == nil {
            stream = stream ?? detail.stream
            original = original ?? detail.original
            preview = preview ?? detail.preview
        }
    }

    static func cloud(_ row: Object) throws -> Self {
        guard let id = Wire.count(row["id"]), id > 0, let parent = Wire.count(row["parentId"]),
            let folder = Wire.bool(row["isFolder"]),
            let name = Wire.string(row["customName"]) ?? Wire.string(row["name"])
        else { throw Issue.invalid }
        // Keep identity, parent and permissions on the tree row. Some responses nest only the media metadata.
        var info = row
        if !folder, let nested = row["netDiskInfo"] as? Object {
            for field in ["originUrl", "fileUrl", "m3u8Url", "previewUrl", "mimeType", "duration", "fileSize",
                          "externalLinks", "flow_virtual_net_disk"] where Wire.string(row[field]) == nil {
                info[field] = nested[field]
            }
        }
        let rawSource = Wire.string(info["externalLinks"]) ?? Wire.string(info["flow_virtual_net_disk"])
        let code = rawSource.map(Links.externalCode)
        let (stream, original, alternatives) = mediaURLs(info)
        let preview = mediaURL(info["previewUrl"])
        let mime = Wire.string(info["mimeType"])
        let kind: FileKind = folder ? .folder : .resolve(name, mime: mime, stream: stream, file: original, preview: preview)
        return Self(
            id: "c\(id)", name: name,
            kind: kind, size: Wire.fileBytes(info["fileSize"]), node: id, parent: parent, source: code,
            personal: folder && code == nil && Wire.string(row["flowNetDiskId"]) == nil
                && Wire.count(row["childrenSyncStatus"]) != 1,
            childrenSyncStatus: Wire.count(row["childrenSyncStatus"]),
            created: Wire.date(row["createTime"]), stream: stream,
            original: original, alternateOriginals: alternatives,
            preview: preview, cover: coverURL(row),
            duration: mediaDuration(info["duration"]),
            audioHint: mime?.lowercased().hasPrefix("audio/"))
    }
    static func sourceCodes(_ row: Object) -> [String] {
        let disk = row["netDiskInfo"] as? Object ?? row
        let ad = row["advertisementInfo"] as? Object ?? [:]
        var own: [String] = []
        for key in ["landingPage", "shortLink", "shortlink", "externalLinks", "flow_virtual_net_disk"] {
            for data in [disk, row, ad] {
                if let raw = Wire.string(data[key]) {
                    let alias = Links.externalCode(raw)
                    if !own.contains(alias) { own.append(alias) }
                }
            }
        }
        if !own.isEmpty { return own }
        guard Wire.bool(disk["isFolder"]) == true, let extra = row["extraInfo"] as? Object,
            let code = Wire.string(extra["externalLinks"]).map(Links.externalCode) else { return [] }
        return [code]
    }
    static func shared(_ row: Object, requested: String? = nil, allowCanonicalAlias: Bool = false,
                       searchResult: Bool = false) throws -> Self {
        let disk = row["netDiskInfo"] as? Object ?? row
        let ad = row["advertisementInfo"] as? Object
        let extra = row["extraInfo"] as? Object
        if let end = Wire.date(ad?["expireTime"]), end < Date() { throw Issue("This share has expired.") }
        guard let folder = Wire.bool(disk["isFolder"]) ?? Wire.bool(row["isFolder"]) ?? (searchResult ? false : nil) else {
            throw Issue.invalid
        }
        let landing = (Wire.string(disk["landingPage"]) ?? Wire.string(row["landingPage"])).map(Links.externalCode)
        let virtual = (Wire.string(disk["flow_virtual_net_disk"]) ?? Wire.string(row["flow_virtual_net_disk"]))
            .map(Links.externalCode) ?? landing
        let aliases = sourceCodes(row)
        if let requested, !allowCanonicalAlias, !aliases.isEmpty, !aliases.contains(requested) { throw Issue.invalid }
        let recordID = Wire.string(disk["id"]) ?? Wire.string(disk["videoId"]) ?? Wire.string(row["videoId"])
        guard let key = landing ?? requested ?? aliases.first ?? recordID else { throw Issue.invalid }
        let name = Wire.string(disk["name"]) ?? Wire.string(disk["videoName"]) ?? Wire.string(row["videoName"])
        let title =
            name == nil || (folder && name == "ROOT")
            ? Wire.string(row["folderName"]) ?? Wire.string(extra?["channelName"]) ?? L("Shared files") : name!
        let info = row.merging(disk) { outer, nested in
            if nested is NSNull || (nested is String && Wire.string(nested) == nil) { return outer }
            return nested
        }
        let (stream, original, alternatives) = mediaURLs(info)
        let preview = mediaURL(info["previewUrl"])
        let nestedSize = Wire.fileBytes(disk["fileSize"])
        let size = nestedSize == 0 ? Wire.fileBytes(row["fileSize"]) ?? nestedSize : Wire.fileBytes(info["fileSize"])
        let videoHint = Wire.string(info["videoId"]) != nil || ["1", "2", "4"].contains(Wire.string(info["videoType"]) ?? "")
        let kind = FileKind.resolve(title, mime: Wire.string(info["mimeType"]), stream: stream,
                                    file: original, preview: preview, videoHint: videoHint)
        return Self(
            id: "s:" + key, name: title,
            kind: folder ? .folder : kind,
            size: size, source: landing ?? aliases.first ?? requested,
            virtual: virtual ?? (requested != nil ? aliases.first ?? requested : nil),
            created: Wire.date(disk["createTime"]), stream: stream,
            original: original, alternateOriginals: alternatives,
            preview: preview, cover: coverURL(row),
            duration: mediaDuration(info["duration"]),
            audioHint: Wire.string(info["mimeType"])?.lowercased().hasPrefix("audio/"),
            sort: Wire.string(extra?["sortOrder"]))
    }
    static func local(name: String, file: URL) -> Self {
        Self(
            id: UUID().uuidString, name: name, kind: .resolve(name),
            size: (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init), created: Date())
    }
    // Folder listings can identify a child by record ID and provide its media
    // directly, without a separate short link. Never invent a link for saving.
    var canUnlockPreview: Bool {
        node == nil && kind != .folder &&
            (source != nil || virtual != nil || (id.hasPrefix("s:") && previewMedia != nil))
    }
    var previewMedia: URL? {
        if kind == .video {
            if let playback = stream ?? original { return playback }
            if let preview, FileKind.resolve(preview.lastPathComponent) == .video { return preview }
            return nil
        }
        if kind == .folder { return nil }
        if isAudio { return original ?? stream }
        return original ?? preview
    }
    var displaySize: String { size.map(formatBytes) ?? L("Size unavailable") }
}
func playbackTime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0, seconds < Double(Int32.max) else { return "–:––" }
    let t = Int(seconds)
    return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
        : String(format: "%d:%02d", t / 60, t % 60)
}

func formatBytes(_ bytes: Int64) -> String {
    if bytes == 0 { return "0 B" }
    return ByteCountFormatStyle(style: .decimal, spellsOutZero: false, locale: appLocale).format(bytes)
}
struct Paged {
    var rows: [Entry]
    var total: Int
}
struct HitPage {
    var hits: [Entry]
    var cursor: String?
    var feed: String?
}

@MainActor
struct DriveReader {
    let api: API
    let pageSize = 80
    var package: String { Settings.value("package") ?? "" }

    func detail(_ code: String, allowCanonicalAlias: Bool = false) async throws -> Entry? {
        let raw = try await api.call(
            Settings.cloud("land-page/info_by_links"), query: ["externalLinks": code, "packageName": package])
        if raw is NSNull { return nil }
        guard let row = raw as? Object else { throw Issue.invalid }
        return try Entry.shared(row, requested: code, allowCanonicalAlias: allowCanonicalAlias)
    }
    func fallback(_ code: String) async throws -> Entry? {
        let matches = try await details(for: [code])
        return matches[code]
    }
    func details(for codes: [String]) async throws -> [String: Entry] {
        var seen = Set<String>()
        let ordered = codes.filter { seen.insert($0).inserted }
        var matches: [String: Entry] = [:]
        for start in stride(from: 0, to: ordered.count, by: 40) {
            let chunk = ordered[start..<min(start + 40, ordered.count)]
            let requested = Set(chunk)
            let raw = try await api.call(Settings.cloud("land-page/info_by_links_list"), "POST",
                body: chunk.map { ["externalLinks": $0, "packageName": package] })
            guard let rows = raw as? [Object] else { throw Issue.invalid }
            for row in rows {
                for code in Entry.sourceCodes(row) where requested.contains(code) {
                    guard let entry = try? Entry.shared(row, requested: code) else { continue }
                    if let previous = matches[code], previous.id != entry.id || previous.kind != entry.kind {
                        throw Issue.invalid
                    }
                    matches[code] = entry
                }
            }
        }
        return matches
    }
    func resolvingSaveLinks(_ selection: [Entry]) async throws -> [Entry] {
        let missing = selection.filter { $0.virtual == nil }
        guard !missing.isEmpty else { return selection }
        let error = Issue("This file is missing its save link. Refresh the share.")
        let codes = try missing.map { row -> String in
            guard row.node == nil, let code = row.source else { throw error }
            return code
        }
        var matches = try await details(for: codes)
        for code in Set(codes) where matches[code]?.virtual == nil {
            guard let detail = try await detail(code), detail.virtual != nil else { throw error }
            matches[code] = detail
        }
        return try selection.map { row in
            guard row.virtual == nil else { return row }
            guard let source = row.source, let detail = matches[source], let link = detail.virtual,
                (detail.kind == .folder) == (row.kind == .folder) else { throw error }
            var resolved = row
            resolved.virtual = link
            return resolved
        }
    }
    func page(_ route: String, query: [String: String], number: Int, share: Bool) async throws -> Paged {
        var args = query
        args["pageNo"] = String(number)
        args["pageSize"] = String(pageSize)
        args["packageName"] = package
        let result = try await api.call(Settings.cloud(route), query: args)
        guard let data = result as? Object, let raw = data["list"] as? [Object], let count = Wire.count(data["total"]),
            let total = Int(exactly: count), raw.count <= pageSize, raw.count <= total
        else { throw Issue.invalid }
        let rows = try raw.map { share ? try Entry.shared($0) : try Entry.cloud($0) }
        return Paged(rows: rows, total: total)
    }
    // Pages are requested in small windows. Subsequent pages can finish in any order.
    func all(_ route: String, query: [String: String], share: Bool, received: (([Entry]) -> Void)? = nil) async throws
        -> [Entry]
    {
        let first = try await page(route, query: query, number: 1, share: share)
        let pageCount = first.total == 0 ? 1 : 1 + (first.total - 1) / pageSize
        var rows = first.rows
        received?(first.rows)
        if pageCount > 1 {
            guard first.rows.count == pageSize else { throw Issue.invalid }
            for start in stride(from: 2, through: pageCount, by: 4) {
                let pages = try await withThrowingTaskGroup(of: (Int, Paged).self) { group in
                    for i in start...min(pageCount, start + 3) {
                        group.addTask { (i, try await self.page(route, query: query, number: i, share: share)) }
                    }
                    var replies: [(Int, Paged)] = []
                    for try await value in group { replies.append(value) }
                    return replies.sorted { $0.0 < $1.0 }
                }
                for (_, chunk) in pages {
                    guard chunk.total == first.total else { throw Issue("The folder changed. Refresh and try again.") }
                    rows.append(contentsOf: chunk.rows)
                    received?(chunk.rows)
                }
            }
        }
        guard rows.count == first.total else { throw Issue.invalid }
        var seen = Set<String>()
        let unique = rows.filter { seen.insert($0.id).inserted }
        if !share && unique.count != rows.count { throw Issue.invalid }
        return unique
    }
    func tree(parent: Int64? = nil) async throws -> [Entry] {
        var q: [String: String] = [:]
        if let parent { q["parentId"] = String(parent) }
        return try await all("resource/tree/page", query: q, share: false)
    }
    func children(_ folder: Entry, received: (([Entry]) -> Void)? = nil) async throws -> [Entry] {
        guard folder.kind == .folder, let code = folder.source else { throw Issue.invalid }
        var query = ["externalLinks": code]
        query["sortOrder"] = folder.sort
        let ancestry = folder.ancestors + [folder.virtual ?? code]
        let names = (folder.ancestorNames ?? []) + [folder.name]
        func withParents(_ rows: [Entry]) -> [Entry] {
            rows.map { row in
                var child = row
                child.ancestors = ancestry
                child.ancestorNames = names
                child.sort = row.sort ?? folder.sort
                return child
            }
        }
        let page = try await all("land-page/list_by_links_page", query: query, share: true) { chunk in
            received?(withParents(chunk))
        }
        return withParents(page)
    }
    func verifiedSizes(_ codes: [String]) async throws -> [String: Int64] {
        let matches = try await details(for: codes)
        return matches.compactMapValues { $0.kind == .folder ? nil : $0.size }
    }
    func search(_ text: String, cursor: String? = nil, feed: String? = nil) async throws -> HitPage {
        var args = ["userId": api.owner, "query": text, "pageSize": "10", "packageName": package]
        args["cursor"] = cursor
        args["feedId"] = feed
        let raw = try await api.call(Settings.cloud("search-check"), query: args)
        if raw is NSNull { return HitPage(hits: []) }
        guard let data = raw as? Object, let list = data["list"] as? [Object], let more = Wire.bool(data["hasMore"])
        else { throw Issue.invalid }
        var hits = list.compactMap { try? Entry.shared($0, searchResult: true) }
        if !list.isEmpty, hits.isEmpty { throw Issue.invalid }
        let unresolved = hits.filter { $0.cover == nil || $0.virtual == nil || $0.size == nil }.compactMap(\.source)
        if !unresolved.isEmpty, let details = try? await self.details(for: unresolved) {
            for i in hits.indices {
                guard let source = hits[i].source, let detail = details[source] else { continue }
                // Enrich the hit without changing its identity or losing its original media URL.
                var hit = hits[i]
                hit.fillMissingMedia(from: detail)
                hit.virtual = hit.virtual ?? detail.virtual
                if hit.name == L("Shared files") { hit.name = detail.name }
                hits[i] = hit
            }
        }
        try api.check()
        var seen = Set<String>()
        hits = hits.filter { seen.insert($0.id).inserted }
        let next = more ? Wire.string(data["nextCursor"]) : nil
        guard !more || (!hits.isEmpty && next != nil && next != cursor) else { throw Issue.invalid }
        return HitPage(hits: hits, cursor: next, feed: Wire.string(data["feedId"]) ?? feed)
    }
}
