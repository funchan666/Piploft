import Foundation

/// Only bytes already written and synchronized to our own file are resumable.
/// The display counter and URLSession's temporary path are never used as an offset.
struct DownloadCheckpoint: Codable, Sendable {
    let file: UUID
    let offset: Int64
    let total: Int64
    let validator: String

    static func root(in directory: URL) -> URL {
        directory.appendingPathComponent("Fragments", isDirectory: true)
    }

    func location(in directory: URL) -> URL {
        Self.root(in: directory).appendingPathComponent(file.uuidString)
    }

    func usable(in directory: URL) -> Bool {
        guard offset > 0, offset < total, !validator.isEmpty,
              let values = try? location(in: directory).resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              values.isRegularFile == true, let length = values.fileSize else { return false }
        // An interrupted append can have an uncommitted tail. The writer truncates it.
        return Int64(length) >= offset
    }

    static func request(_ url: URL, checkpoint: Self?, whole: Bool) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        guard !whole else { return request }
        let start = checkpoint?.offset ?? 0
        let end = upperBound(start: start, total: checkpoint?.total ?? Int64.max)
        request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        if let checkpoint { request.setValue(checkpoint.validator, forHTTPHeaderField: "If-Range") }
        return request
    }

    private static func upperBound(start: Int64, total: Int64) -> Int64 {
        // Start with a small probe. Larger subsequent requests reduce background wakeups.
        let length: Int64 = start == 0 ? 512 * 1024 : 8 * 1024 * 1024
        return start + min(total - start, length) - 1
    }

    private static func version(_ response: HTTPURLResponse) -> String? {
        if let tag = response.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespaces) {
            // If-Range accepts a single strong entity tag. Repeated ETag headers
            // can arrive joined by commas, which must not identify a version.
            guard tag.count > 2, tag.first == "\"", tag.last == "\"",
                  tag.utf8.dropFirst().dropLast().allSatisfy({
                      $0 == 0x21 || (0x23...0x7e).contains($0) || $0 >= 0x80
                  }) else { return nil }
            return tag
        }
        // If-Range requires a strong validator. Be conservative for one-second HTTP dates.
        guard let modified = response.value(forHTTPHeaderField: "Last-Modified"),
              let date = response.value(forHTTPHeaderField: "Date") else { return nil }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        guard let first = format.date(from: modified), let last = format.date(from: date),
              last.timeIntervalSince(first) >= 60 else { return nil }
        return modified
    }

    enum Response {
        case complete
        case segment(DownloadCheckpoint)
        case requestWhole
    }

    static func validate(_ http: HTTPURLResponse, length: Int64, previous: Self?, whole: Bool) throws -> Response {
        let invalid = Issue("The download did not return a complete file.")
        guard length > 0 else { throw invalid }
        let range = http.value(forHTTPHeaderField: "Content-Range")?.lowercased()
        let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        let identity = encoding == nil || encoding == "identity"
        if identity, let header = http.value(forHTTPHeaderField: "Content-Length"),
           Int64(header.trimmingCharacters(in: .whitespaces)) != length { throw invalid }
        if http.statusCode == 200 {
            // A server may ignore Range or return a new representation after If-Range.
            // Never append a 200 response, even when it has the same length as the old file.
            guard range == nil else { throw invalid }
            return .complete
        }
        guard http.statusCode == 206, let range, identity else { throw invalid }
        let fields = range.split(separator: "/", omittingEmptySubsequences: false)
        guard fields.count == 2, let total = Int64(fields[1]), total > 0 else { throw invalid }
        if let previous, previous.total != total { return .requestWhole }
        let start = previous?.offset ?? 0
        guard start >= 0, start < total, length <= total - start,
              fields[0] == "bytes \(start)-\(start + length - 1)" else { throw invalid }
        if start == 0, length == total { return .complete }
        // Some CDNs cap ranges below the requested end. Only accept the exact
        // contiguous span declared by Content-Range and actually present on disk.
        guard !whole, start + length - 1 <= upperBound(start: start, total: total) else { throw invalid }
        guard let validator = version(http) else { return .requestWhole }
        if let previous, previous.validator != validator { return .requestWhole }
        return .segment(Self(file: previous?.file ?? UUID(), offset: start + length, total: total, validator: validator))
    }
}

/// The delegate moves a validated slice synchronously. File I/O runs off the main queue.
struct DownloadSlice: Sendable {
    let staged: URL
    let previous: Int64
    let checkpoint: DownloadCheckpoint

    static func stage(_ url: URL, attempt: UUID, directory: URL, previous: Int64,
                      checkpoint: DownloadCheckpoint) throws -> Self {
        let fm = FileManager.default
        var root = DownloadCheckpoint.root(in: directory)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try root.setResourceValues(flags)
        let target = root.appendingPathComponent(attempt.uuidString + ".incoming")
        try fm.moveItem(at: url, to: target)
        return Self(staged: target, previous: previous, checkpoint: checkpoint)
    }
}

actor DownloadWriter {
    func append(_ slice: DownloadSlice, in directory: URL) throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: slice.staged) }
        let target = slice.checkpoint.location(in: directory)
        let data = try Data(contentsOf: slice.staged)
        guard Int64(data.count) == slice.checkpoint.offset - slice.previous else { throw Issue.invalid }
        try Task.checkCancellation()
        if slice.previous == 0 {
            try data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } else {
            let handle = try FileHandle(forWritingTo: target)
            defer { try? handle.close() }
            guard try handle.seekToEnd() >= UInt64(slice.previous) else { throw Issue.invalid }
            try handle.truncate(atOffset: UInt64(slice.previous))
            try handle.seek(toOffset: UInt64(slice.previous))
            try handle.write(contentsOf: data)
            try handle.synchronize()
        }
    }
}
