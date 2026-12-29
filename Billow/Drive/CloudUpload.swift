import Foundation

enum TransferRestriction: Error {
    case upload, sharing, space
}

struct TransferLimits {
    static let freeDownloadRate = 300_000
    static let partSize = 8 * 1_024 * 1_024
    static let maxParts = 10_000
    let rate: Int?
    let maximum: Int64?
    let activeLinks: Int?

    init(plus: Bool, quota: Quota) {
        rate = plus ? nil : Int(clamping: quota.uploadRate)
        maximum = plus ? nil : quota.uploadMaximum
        activeLinks = plus ? nil : Int(clamping: quota.activeLinks)
    }

    var requiresPlusForUploads: Bool {
        guard let maximum else { return false }
        return maximum == 0 || (rate ?? 0) == 0
    }

    func allowsUpload(size: Int64) -> Bool {
        guard let maximum else { return true }
        return !requiresPlusForUploads && size <= maximum
    }

    func checkUpload(size: Int64) throws {
        guard allowsUpload(size: size) else { throw TransferRestriction.upload }
    }
}

enum UploadFailure: LocalizedError, Equatable {
    case invalidFile
    case changedFile
    case invalidStorageResponse
    case storageRejected
    case multipartExpired
    case mergeUncertain
    case confirmationUncertain

    var errorDescription: String? {
        switch self {
        case .invalidFile: return L("Choose a nonempty file that fits the upload limit.")
        case .changedFile: return L("This file changed during upload. Please try again.")
        case .invalidStorageResponse: return Issue.invalid.localizedDescription
        case .storageRejected, .multipartExpired: return L("Upload failed. Try again.")
        case .mergeUncertain: return L("We couldn’t confirm cloud storage. To avoid duplicates, this upload won’t restart automatically.")
        case .confirmationUncertain: return L("Upload status unknown. Check the folder before uploading again.")
        }
    }
}

struct CloudUploadCheckpoint: Codable {
    let sessionID: String
    let fileKey: String
    var multipartID: String?
    var tags: [String] = []
    var confirmed: Bool
}

// IDs and byte counts on the wire may be JSON numbers or decimal strings.
private struct UploadID: Decodable {
    let value: String
    init(from decoder: Decoder) throws {
        let box = try decoder.singleValueContainer()
        if let raw = try? box.decode(String.self) { value = raw }
        else { value = String(try box.decode(Int64.self)) }
    }
}

extension API {
    private func cloudUploadRequest<T: Decodable>(_ path: String, owner: String, method: String = "GET",
                                                  query: [String: String] = [:], body: Object? = nil) async throws -> T {
        guard active, self.owner == owner else { throw Issue.changed }
        guard Settings.value("uploadHost") != nil else { throw Issue.setup }
        let raw = try await call(Settings.cloud(path), method, query: query, body: body, retryRead: false)
        let data = try JSONSerialization.data(withJSONObject: raw, options: [.fragmentsAllowed])
        return try JSONDecoder().decode(T.self, from: data)
    }

    func startCloudUpload(_ job: UploadJob) async throws -> CloudUploadCheckpoint {
        let initial: CloudUploadInitialization = try await cloudUploadRequest(
            "s3/multipart/init/presign/get", owner: owner,
            query: ["md5": job.payload.md5, "fileName": job.name, "fileSize": String(job.bytes)]
        )
        guard let key = Wire.string(initial.fileKey), let sessionID = Wire.string(initial.sessionId.value) else {
            throw UploadFailure.invalidStorageResponse
        }
        var checkpoint = CloudUploadCheckpoint(sessionID: sessionID, fileKey: key, confirmed: initial.instantUpload)
        if !initial.instantUpload {
            guard initial.initMethod == "POST", let url = Wire.string(initial.initUrl) else {
                throw UploadFailure.invalidStorageResponse
            }
            try check()
            checkpoint.multipartID = try await CloudUploadStorage().begin(at: url)
        }
        return checkpoint
    }

    func cloudPartURLs(_ checkpoint: CloudUploadCheckpoint, count: Int) async throws -> [CloudUploadPart] {
        guard let uploadID = checkpoint.multipartID else { throw UploadFailure.invalidStorageResponse }
        let signed: [CloudUploadPart] = try await cloudUploadRequest(
            "s3/multipart/part/presign/get", owner: owner,
            query: ["uploadId": uploadID, "fileKey": checkpoint.fileKey, "partCount": String(count)]
        )
        return try CloudUploadPart.ordered(signed, count: count, uploadID: uploadID)
    }

    func mergeParts(_ checkpoint: CloudUploadCheckpoint, beforeSending: () throws -> Void) async throws {
        guard let uploadID = checkpoint.multipartID else { throw UploadFailure.invalidStorageResponse }
        let completion: CloudUploadCompletion = try await cloudUploadRequest(
            "s3/multipart/complete", owner: owner, query: ["uploadId": uploadID, "fileKey": checkpoint.fileKey]
        )
        try check()
        guard completion.completeMethod == "POST",
              CloudUploadStorage.matches(completion.completeUrl, uploadID: uploadID, partNumber: nil) else {
            throw UploadFailure.invalidStorageResponse
        }
        try beforeSending()
        try await CloudUploadStorage().complete(at: completion.completeUrl, tags: checkpoint.tags)
    }

    func confirmStorage(_ checkpoint: CloudUploadCheckpoint) async throws {
        let body = ["sessionId": checkpoint.sessionID, "fileKey": checkpoint.fileKey]
        let key: String = try await cloudUploadRequest("s3/tvm/complete", owner: owner, method: "POST", body: body)
        guard key == checkpoint.fileKey else { throw UploadFailure.invalidStorageResponse }
    }

    func registerUpload(_ job: UploadJob, checkpoint: CloudUploadCheckpoint) async throws -> Int64 {
        let payload: Object = ["parentId": job.parent, "sessionId": checkpoint.sessionID, "url": checkpoint.fileKey,
                               "fileName": job.name, "coverFile": false]
        let record: CloudUploadRecord = try await cloudUploadRequest(
            "net-disk/createFile", owner: owner, method: "POST", body: payload
        )
        guard let id = Int64(record.billowId.value), id > 0, record.exist != false,
              Int64(record.parentId.value) == job.parent, Wire.fileBytes(record.fileSize.value) == job.bytes else {
            throw UploadFailure.confirmationUncertain
        }
        return id
    }
}

private struct CloudUploadRecord: Decodable {
    let billowId: UploadID
    let parentId: UploadID
    let fileSize: UploadID
    let exist: Bool?
}

private struct CloudUploadInitialization: Decodable {
    let fileKey: String
    let sessionId: UploadID
    let initUrl: String?
    let initMethod: String?
    let instantUpload: Bool

    private enum CodingKeys: String, CodingKey {
        case fileKey, sessionId, initUrl, initMethod
        case instantUpload = "InstantUpload"
    }
}

struct CloudUploadPart: Decodable {
    let partNumber: Int
    let url: String

    private enum CodingKeys: String, CodingKey { case partNumber, url }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try fields.decode(UploadID.self, forKey: .partNumber).value
        guard let number = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)), (1...TransferLimits.maxParts).contains(number) else {
            throw DecodingError.dataCorruptedError(forKey: .partNumber, in: fields, debugDescription: "Invalid upload part number")
        }
        partNumber = number
        url = try fields.decode(String.self, forKey: .url)
    }

    static func ordered(_ parts: [Self], count: Int, uploadID: String) throws -> [Self] {
        guard count > 0, parts.count == count else { throw UploadFailure.invalidStorageResponse }
        let sorted = parts.sorted { $0.partNumber < $1.partNumber }
        var addresses: Set<String> = []
        for (index, part) in sorted.enumerated() {
            // Uploading two different parts to the same PUT target overwrites the first.
            guard part.partNumber == index + 1, addresses.insert(part.url).inserted,
                  CloudUploadStorage.matches(part.url, uploadID: uploadID, partNumber: part.partNumber) else {
                throw UploadFailure.invalidStorageResponse
            }
        }
        return sorted
    }
}

private struct CloudUploadCompletion: Decodable {
    let completeUrl: String
    let completeMethod: String
}

final class CloudUploadStorage: Sendable {
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 15 * 60
        session = URLSession(configuration: configuration, delegate: RejectCloudUploadRedirects(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    static func secureURL(_ value: String) -> URL? {
        guard let components = URLComponents(string: value),
              components.scheme?.lowercased() == "https", components.host?.isEmpty == false,
              components.user == nil, components.password == nil, components.fragment == nil else { return nil }
        return URL(string: value)
    }

    static func partTag(_ response: HTTPURLResponse?) -> String? {
        guard let raw = response?.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespaces) else {
            return nil
        }
        // A malformed or combined header must never become a durable receipt.
        // Some compatible stores omit both enclosing quotes.
        let tag: Substring
        if raw.hasPrefix("\""), raw.hasSuffix("\"") {
            tag = raw.dropFirst().dropLast()
        } else {
            guard !raw.contains(",") else { return nil }
            tag = raw[...]
        }
        guard !tag.isEmpty, tag.utf8.allSatisfy({
            $0 == 0x21 || (0x23...0x7e).contains($0) || $0 >= 0x80
        }) else { return nil }
        return String(tag)
    }

    // Some signing services use opaque URLs. Explicit S3 identifiers must
    // agree with the same multipart session for both PUT and completion.
    static func matches(_ value: String, uploadID: String, partNumber: Int?) -> Bool {
        guard secureURL(value) != nil, let components = URLComponents(string: value) else { return false }
        for item in components.queryItems ?? [] {
            if item.name == "uploadId", item.value != uploadID { return false }
            if item.name == "partNumber" {
                guard let partNumber, item.value.flatMap(Int.init) == partNumber else { return false }
            }
        }
        return true
    }

    func begin(at url: String) async throws -> String {
        let (body, _) = try await request(url, method: "POST", contentType: "application/octet-stream")
        guard let result = CloudUploadXML(body), !result.hasError, result.root == "InitiateMultipartUploadResult",
              let uploadID = Wire.string(result.uploadID) else {
            throw UploadFailure.invalidStorageResponse
        }
        return uploadID
    }

    func complete(at url: String, tags: [String]) async throws {
        guard Self.secureURL(url) != nil else { throw UploadFailure.invalidStorageResponse }
        let parts = tags.enumerated().map { index, tag in
            let attribute = tag.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            return "<Part><PartNumber>\(index + 1)</PartNumber><ETag>\"\(attribute)\"</ETag></Part>"
        }.joined()
        let payload = Data("<CompleteMultipartUpload>\(parts)</CompleteMultipartUpload>".utf8)
        try Task.checkCancellation()
        let body: Data
        do {
            (body, _) = try await request(url, method: "POST", contentType: "application/xml", body: payload)
        } catch let error as UploadFailure where error == .storageRejected || error == .multipartExpired {
            throw error
        } catch {
            // The storage service may have merged the parts before the response was lost.
            throw UploadFailure.mergeUncertain
        }
        guard let result = CloudUploadXML(body) else { throw UploadFailure.mergeUncertain }
        if result.hasError { throw result.rejection }
        guard result.root == "CompleteMultipartUploadResult" else {
            throw UploadFailure.mergeUncertain
        }
    }

    private func request(_ address: String, method: String, contentType: String,
                         body: Data? = nil) async throws -> (Data, HTTPURLResponse) {
        guard let url = Self.secureURL(address) else { throw UploadFailure.invalidStorageResponse }
        try Task.checkCancellation()
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.httpMethod = method
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse else { throw UploadFailure.invalidStorageResponse }
        if body != nil, response.statusCode == 408 { throw UploadFailure.mergeUncertain }
        if body != nil, [404, 410].contains(response.statusCode) {
            throw UploadFailure.multipartExpired
        }
        let rejectedMerge = body != nil && response.statusCode == 400
        if !rejectedMerge, (300..<500).contains(response.statusCode) { throw UploadFailure.storageRejected }
        guard rejectedMerge || (200..<300).contains(response.statusCode) else { throw UploadFailure.invalidStorageResponse }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 128 * 1_024 else { throw UploadFailure.invalidStorageResponse }
            data.append(byte)
        }
        if rejectedMerge { throw CloudUploadXML(data)?.rejection ?? UploadFailure.storageRejected }
        return (data, response)
    }
}

private final class RejectCloudUploadRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private final class CloudUploadXML: NSObject, XMLParserDelegate {
    private(set) var root = ""
    private(set) var uploadID = ""
    private(set) var hasError = false
    private var errorCode = ""
    var rejection: UploadFailure {
        // Re-signing cannot repair a missing upload or a discarded part. Rebuild
        // only after an explicit rejection, never after a missing merge response.
        switch Wire.string(errorCode) {
        case "NoSuchUpload", "InvalidPart": return .multipartExpired
        default: return .storageRejected
        }
    }
    private var elements: [String] = []

    init?(_ data: Data) {
        super.init()
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        guard parser.parse() else { return nil }
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        if elements.isEmpty { root = elementName }
        if elementName == "Error" { hasError = true }
        elements.append(elementName)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if elements.count == 2, elements.last == "UploadId" { uploadID += string }
        if elements.suffix(2).elementsEqual(["Error", "Code"]) { errorCode += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if !elements.isEmpty { elements.removeLast() }
    }
}
