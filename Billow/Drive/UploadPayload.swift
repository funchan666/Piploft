import CryptoKit
import Foundation
import os

struct UploadSelection: Sendable {
    let url: URL
    let bytes: Int64
}

struct UploadPayload: Codable, Sendable {
    let md5: String
    let digest: String
    private let bytes: Int64
    private let directoryID: UUID
    private let manifestDigest: Data

    // One SHA256 per part. Keep this table out of the job's progress writes.
    private static let hashBytes = SHA256.Digest.byteCount
    private let cachedManifest = OSAllocatedUnfairLock(initialState: Optional<Data>.none)
    private enum CodingKeys: String, CodingKey { case md5, digest, bytes, directoryID, manifestDigest }

    // A restored job can take the instant-upload path without opening any parts.
    // Check the identity and digest fields before trusting a persisted checkpoint.
    func matches(_ job: UUID, bytes: Int64) -> Bool {
        directoryID == job && self.bytes == bytes && manifestDigest.count == Self.hashBytes
            && md5.utf8.count == 32 && md5.allSatisfy(\.isHexDigit)
            && digest.utf8.count == Self.hashBytes * 2 && digest.allSatisfy(\.isHexDigit)
    }

    func discardManifestCache() {
        cachedManifest.withLock { $0 = nil }
    }

    static func stage(_ file: UploadSelection, in directory: URL) async throws -> UploadPayload {
        try await onWorker {
            let fm = FileManager.default
            guard file.url.isFileURL, directory.isFileURL, let id = UUID(uuidString: directory.lastPathComponent),
                  !fm.fileExists(atPath: directory.path) else { throw UploadFailure.invalidFile }
            let count = try partCount(file.bytes)
            let before = try fm.attributesOfItem(atPath: file.url.path)
            guard before[.type] as? FileAttributeType == .typeRegular else { throw UploadFailure.invalidFile }
            guard (before[.size] as? NSNumber)?.int64Value == file.bytes else { throw UploadFailure.changedFile }
            let input = try FileHandle(forReadingFrom: file.url)
            defer { try? input.close() }

            // Only remove a directory we created ourselves. The caller owns the selected file.
            try fm.createDirectory(at: directory, withIntermediateDirectories: false,
                                   attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            do {
                var root = directory
                var flags = URLResourceValues()
                flags.isExcludedFromBackup = true
                try root.setResourceValues(flags)
                var md5 = Insecure.MD5()
                var sha = SHA256()
                var manifest = Data(capacity: count * hashBytes)
                for index in 0..<count {
                    try autoreleasepool {
                        let part = try read(input, count: partLength(index, bytes: file.bytes))
                        md5.update(data: part)
                        sha.update(data: part)
                        manifest.append(contentsOf: SHA256.hash(data: part))
                        try persist(part, at: directory.appendingPathComponent("part-\(index)"))
                    }
                }
                let after = try fm.attributesOfItem(atPath: file.url.path)
                guard try input.read(upToCount: 1)?.isEmpty ?? true,
                      (after[.systemFileNumber] as? NSNumber) == (before[.systemFileNumber] as? NSNumber),
                      (after[.modificationDate] as? Date) == (before[.modificationDate] as? Date),
                      (after[.size] as? NSNumber)?.int64Value == file.bytes else { throw UploadFailure.changedFile }
                try persist(manifest, at: directory.appendingPathComponent("parts.sha256"))
                let payload = UploadPayload(md5: hex(md5.finalize()), digest: hex(sha.finalize()),
                                            bytes: file.bytes, directoryID: id,
                                            manifestDigest: Data(SHA256.hash(data: manifest)))
                payload.cachedManifest.withLock { [manifest] in $0 = manifest }
                try Task.checkCancellation()
                return payload
            } catch {
                try? fm.removeItem(at: directory)
                throw error
            }
        }
    }

    func part(_ index: Int, bytes: Int64, in directory: URL) async throws -> URL {
        try await Self.onWorker {
            let count = try Self.partCount(bytes)
            guard (0..<count).contains(index) else { throw UploadFailure.invalidFile }
            guard bytes == self.bytes, directory.isFileURL, UUID(uuidString: directory.lastPathComponent) == directoryID,
                  Self.isDirectory(directory) else { throw UploadFailure.changedFile }
            let table: Data
            if let cached = cachedManifest.withLock({ $0 }) {
                table = cached
            } else {
                table = try Self.contents(directory.appendingPathComponent("parts.sha256"), count: count * Self.hashBytes)
                guard Data(SHA256.hash(data: table)) == manifestDigest else { throw UploadFailure.changedFile }
                cachedManifest.withLock { $0 = table }
            }
            let url = directory.appendingPathComponent("part-\(index)")
            let data = try Self.contents(url, count: Self.partLength(index, bytes: bytes))
            let start = index * Self.hashBytes
            guard table[start..<(start + Self.hashBytes)].elementsEqual(SHA256.hash(data: data)) else {
                throw UploadFailure.changedFile
            }
            try Task.checkCancellation()
            return url
        }
    }

    private static func partCount(_ bytes: Int64) throws -> Int {
        guard bytes > 0, bytes <= Int64(TransferLimits.partSize) * Int64(TransferLimits.maxParts) else {
            throw UploadFailure.invalidFile
        }
        return Int((bytes - 1) / Int64(TransferLimits.partSize)) + 1
    }

    private static func partLength(_ index: Int, bytes: Int64) -> Int {
        min(TransferLimits.partSize, Int(bytes) - index * TransferLimits.partSize)
    }

    private static func isDirectory(_ directory: URL) -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: directory.path)
        return attributes?[.type] as? FileAttributeType == .typeDirectory
    }

    private static func contents(_ url: URL, count: Int) throws -> Data {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.size] as? NSNumber)?.intValue == count else { throw UploadFailure.changedFile }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try read(handle, count: count)
        guard try handle.read(upToCount: 1)?.isEmpty ?? true else { throw UploadFailure.changedFile }
        return data
    }

    private static func read(_ input: FileHandle, count: Int) throws -> Data {
        var data = Data(capacity: count)
        while data.count < count {
            try Task.checkCancellation()
            guard let chunk = try input.read(upToCount: min(1_048_576, count - data.count)), !chunk.isEmpty else {
                throw UploadFailure.changedFile
            }
            data.append(chunk)
        }
        return data
    }

    private static func persist(_ data: Data, at url: URL) throws {
        try Task.checkCancellation()
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private static func hex(_ digest: some CryptoKit.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func onWorker<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .utility) { try operation() }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }
}
