import CoreFoundation
import CryptoKit
import Foundation

typealias Object = [String: Any]

struct Issue: LocalizedError {
    let message: String
    init(_ key: String) { message = L(key) }
    var errorDescription: String? { message }
    static var invalid: Self { .init("The service returned incomplete information. Try again.") }
    static var setup: Self { .init("This service has not been configured for Billow yet.") }
    static var changed: Self { .init("Your account changed. Open this item again.") }
}

struct DeviceStorageFull: Error {}

enum UserFacingErrorMapper {
    static func needsStorage(_ error: Error) -> Bool {
        if error is DeviceStorageFull { return true }
        let ns = error as NSError
        return ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError
    }

    static func message(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch URLError.Code(rawValue: ns.code) {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                return L("You’re offline. Check your connection and try again.")
            case .timedOut: return L("The connection took too long. Try again.")
            default: return L("Couldn’t connect. Check your network and try again.")
            }
        }
        if needsStorage(error) {
            return L("Not enough space on this device. Free up storage and try again.")
        }
        if let rejection = error as? Rejection, rejection.httpStatus >= 500 || rejection.message.localizedCaseInsensitiveContains("exception") {
            return L("Billow is temporarily unavailable. Please try again later.")
        }
        if let error = error as? LocalizedError, let message = error.errorDescription { return message }
        return L("The request failed. Try again.")
    }
}

extension Error {
    var userMessage: String { UserFacingErrorMapper.message(self) }
}

enum Settings {
    static let displayName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Billow"
    static let values = Bundle.main.object(forInfoDictionaryKey: "Billow") as? [String: String] ?? [:]
    static func value(_ key: String) -> String? {
        guard let s = values[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty, !s.contains("$(") else {
            return nil
        }
        return s
    }
    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.2.1"
    }
    static var namespace: String {
        // Keep existing Keychain, order and transfer keys when the request package changes.
        // The installed bundle and API host still isolate each app and environment.
        let storagePackage = value("storagePackage") ?? value("package")
        return digest(
            [Bundle.main.bundleIdentifier, value("host"), storagePackage].compactMap { $0 }.joined(separator: "|"))
    }
    static func digest(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    static func route(_ key: String) throws -> String {
        guard let path = value(key), path.hasPrefix("/"), !path.hasPrefix("//"), !path.contains("?") else {
            throw Issue.setup
        }
        return path
    }
    static func cloud(_ suffix: String) -> String { (value("prefix") ?? "/app-api/billow") + "/" + suffix }
}

enum AppLanguage {
    static let preferenceKey = "billow.language"
    static let defaultCode = "en"
    static let supported = ["en", "ja", "ko", "id", "pt", "es", "ar"]
    static var selection: String { UserDefaults.standard.string(forKey: preferenceKey) ?? defaultCode }
    private static let originalArguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
    private static let systemLanguages = UserDefaults.standard.stringArray(forKey: "AppleLanguages") ?? Locale.preferredLanguages

    static func resolvedCode(_ choice: String) -> String {
        if supported.contains(choice) { return choice }
        let preferences = choice.isEmpty ? systemLanguages : [choice]
        return Bundle.preferredLocalizations(from: supported, forPreferences: preferences).first ?? defaultCode
    }

    // Native authentication controls resolve their bundle language at process startup.
    // Keep the original language list so Follow System can restore it during the same session.
    static func applyToNativeControls(_ choice: String = selection) {
        let defaults = UserDefaults.standard
        let original = originalArguments["AppleLanguages"]
        _ = systemLanguages
        var arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments["AppleLanguages"] = choice.isEmpty ? original : [choice]
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }

    static func locale(for code: String) -> Locale {
        code.isEmpty ? .autoupdatingCurrent : Locale(identifier: code)
    }
}

func L(_ key: String) -> String {
    let choice = AppLanguage.resolvedCode(AppLanguage.selection)
    guard let path = Bundle.main.path(forResource: choice, ofType: "lproj"), let bundle = Bundle(path: path) else { return key }
    return bundle.localizedString(forKey: key, value: key, table: nil)
}
var appLocale: Locale { AppLanguage.locale(for: AppLanguage.selection) }

enum Wire {
    static func string(_ v: Any?) -> String? {
        if let n = v as? NSNumber {
            return CFGetTypeID(n) == CFBooleanGetTypeID() ? nil : n.stringValue
        }
        guard let s = (v as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }
    static func count(_ v: Any?) -> Int64? { string(v).flatMap(Int64.init).flatMap { $0 >= 0 ? $0 : nil } }
    // File sizes may arrive as decimal strings. Accept only whole bytes without rounding.
    static func fileBytes(_ value: Any?) -> Int64? {
        guard let text = string(value) else { return nil }
        let parts = text.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard let whole = parts.first, let bytes = Int64(whole), bytes >= 0,
              parts.count == 1 || (!parts[1].isEmpty && parts[1].allSatisfy({ $0 == "0" })) else { return nil }
        return bytes
    }
    static func bool(_ v: Any?) -> Bool? {
        if let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
        switch string(v)?.lowercased() {
        case "1", "true": return true
        case "0", "false": return false
        default: return nil
        }
    }
    static func newUserFlag(_ object: Object) -> Bool? {
        bool(object["isNewUser"]) ?? bool(object["newUser"]) ?? bool(object["isNew"])
    }
    static func releaseField(_ value: Any?) -> Any? {
        guard let text = value as? String else { return value }
        return try? JSONSerialization.jsonObject(with: Data(text.utf8))
    }
    static func quotaCount(_ value: Any?) -> Int64? {
        if let count = count(value) { return count }
        guard let raw = string(value), let n = Double(raw), n.isFinite, n >= 0 else { return nil }
        return Int64(exactly: n)
    }
    static func strictBool(_ v: Any?) -> Bool? {
        guard let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }
    static func date(_ v: Any?) -> Date? {
        guard let raw = string(v) else { return nil }
        if let n = Double(raw), n.isFinite { return Date(timeIntervalSince1970: n > 10_000_000_000 ? n / 1000 : n) }
        let fmt = ISO8601DateFormatter()
        if let d = fmt.date(from: raw) { return d }
        fmt.formatOptions.insert(.withFractionalSeconds)
        if let d = fmt.date(from: raw) { return d }
        let sql = DateFormatter()
        sql.locale = Locale(identifier: "en_US_POSIX")
        sql.dateFormat = raw.contains(".") ? "yyyy-MM-dd HH:mm:ss.SSS" : "yyyy-MM-dd HH:mm:ss"
        return sql.date(from: raw.replacingOccurrences(of: "T", with: " "))
    }
    static func url(_ v: Any?) -> URL? {
        guard let text = string(v), let u = URL(string: text), u.scheme?.lowercased() == "https",
            u.host?.isEmpty == false, u.user == nil, u.password == nil
        else { return nil }
        return u
    }
    static func add(_ a: Int64, _ b: Int64) throws -> Int64 {
        let result = a.addingReportingOverflow(b)
        guard !result.overflow else { throw Issue.invalid }
        return result.partialValue
    }
}

struct Rejection: LocalizedError {
    let code: Int
    let message: String
    let httpStatus: Int
    var deniedAccess: Bool {
        [401, 403].contains(httpStatus) || ((200..<300).contains(httpStatus) && [401, 403].contains(code))
    }
    var errorDescription: String? {
        if AppLanguage.resolvedCode(AppLanguage.selection) == "en",
            message.range(of: "\\p{Han}", options: .regularExpression) != nil {
            if code == 1002000001 { return "The distribution package does not exist. (\(code))" }
            return L("The request failed. Try again.") + " (\(code))"
        }
        return message
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) { completionHandler(nil) }
}

@MainActor
final class API {
    private static let transport: URLSession = {
        // Business requests authenticate with the current Bearer token, including after an account switch.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
    }()
    private(set) var session: Credentials?
    var renew: ((Credentials) async throws -> Credentials)?
    private var renewing: Task<Void, Error>?
    private var credentialGeneration = UUID()
    private var needsRenewal = false
    private var needsPersistence = false
    static let refreshPath = "/app-api/member/auth/refresh-token"
    var active = true
    var unauthorized: (() -> Void)?
    var ended: (() -> Void)?
    init(_ session: Credentials? = nil) { self.session = session }
    var owner: String { session?.user ?? "" }
    func end() {
        guard active else { return }
        active = false
        renewing?.cancel()
        renew = nil
        ended?()
        ended = nil
    }
    func check() throws {
        guard active else { throw Issue.changed }
        try Task.checkCancellation()
    }

    // All requests in this workspace share one renewal, including a rotating refresh token.
    @discardableResult func prepare() async throws -> Bool {
        try check()
        if let renewing { try await renewing.value; try check(); return true }
        if needsPersistence, let session {
            try Vault.put(session, name: "session")
            needsPersistence = false
        }
        guard let old = session, needsRenewal || (old.expires.map { $0 <= Date() } ?? false) else { return false }
        guard let renew else { throw Issue.changed }
        let job = Task { @MainActor in
            let updated = try await renew(old)
            try self.check()
            guard updated.id == old.id, updated.user == old.user else { throw Issue.changed }
            // Keep a rotated refresh token for retry even if protected storage is temporarily unavailable.
            self.session = updated
            self.credentialGeneration = UUID()
            self.needsRenewal = false
            self.needsPersistence = true
            try Vault.put(updated, name: "session")
            self.needsPersistence = false
        }
        renewing = job
        defer { renewing = nil }
        do { try await job.value }
        catch {
            if active && (error is ReauthorizationRequired || (error as? Rejection)?.deniedAccess == true) {
                unauthorized?()
            }
            throw error
        }
        try check()
        return true
    }

    // The account is identified solely by the current bearer token. A write with
    // an unknown outcome must never be replayed after a refresh or on relaunch.
    func logOff(sessionID: UUID) async throws {
        guard let current = session, current.id == sessionID, !current.token.isEmpty else { throw Issue.changed }
        let result = try await call(Settings.cloud("auth/log-off"), "POST", retryRead: false)
        guard session?.id == sessionID, owner == current.user, Wire.strictBool(result) == true else {
            throw Issue.invalid
        }
    }

    func call(_ path: String, _ method: String = "GET", query: [String: String] = [:], body: Any? = nil,
              retryRead: Bool = true) async throws -> Any {
        try await prepare()
        let signing = path.hasPrefix(Settings.cloud("s3/multipart/"))
        let upload = signing || path == Settings.cloud("s3/tvm/complete") || path == Settings.cloud("net-disk/createFile")
        guard let host = Settings.value(upload ? "uploadHost" : "host"),
            host.range(of: "^[A-Za-z0-9.-]+$", options: .regularExpression) != nil,
            path.hasPrefix("/"), !path.hasPrefix("//")
        else { throw Issue.setup }
        let generation = credentialGeneration
        let token = signing ? nil : session?.token
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = host
        parts.path = path
        if !query.isEmpty {
            parts.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = parts.url else { throw Issue.setup }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(AppLanguage.resolvedCode(AppLanguage.selection),
            forHTTPHeaderField: "Accept-Language")
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await Self.transport.data(for: request)
        try check()
        guard let http = response as? HTTPURLResponse else { throw Issue.invalid }
        let envelope = (try? JSONSerialization.jsonObject(with: data)) as? Object
        let code = Wire.string(envelope?["code"]).flatMap(Int.init)
        if token != nil, http.statusCode == 401 || code == 401 {
            if generation == credentialGeneration { needsRenewal = true }
            if retryRead {
                try await prepare()
                // An uncertain write (especially an order or a share) must never be replayed.
                if method == "GET", !upload {
                    return try await call(path, method, query: query, body: body, retryRead: false)
                }
            }
            throw Rejection(code: 401, message: L("The request failed. Try again."), httpStatus: http.statusCode)
        }
        if upload, (200..<500).contains(http.statusCode), Wire.string(envelope?["reason"]) == "UPLOAD_LIMIT" {
            throw TransferRestriction.upload
        }
        let apple = path == Self.refreshPath || path == Settings.cloud("auth/apple-login")
        let success = code == 0 || (apple && code == 200)
        if let code, !success {
            throw Rejection(
                code: code,
                message: Wire.string(envelope?["msg"]) ?? L("The request failed. Try again."), httpStatus: http.statusCode)
        }
        if session == nil, [401, 403].contains(http.statusCode) {
            throw Rejection(code: http.statusCode, message: L("Please sign in again."), httpStatus: http.statusCode)
        }
        // A gateway outage can return HTML or an empty response instead of a service code.
        if path == Settings.cloud("user/get"), (500..<600).contains(http.statusCode) {
            throw Rejection(code: http.statusCode, message: L("The request failed. Try again."), httpStatus: http.statusCode)
        }
        guard (200..<300).contains(http.statusCode) else { throw Issue("The request failed. Try again.") }
        guard success else { throw Issue.invalid }
        guard let value = envelope?["data"] else { throw Issue.invalid }
        return value
    }
}

enum Links {
    static let shareScheme = Settings.value("shareScheme")?.lowercased() ?? "billow"

    static func code(_ text: String?) -> String? { code(text, forInbox: false) }

    static func code(_ text: String?, forInbox: Bool) -> String? {
        guard let s = text?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty, s.utf8.count <= 4096 else {
            return nil
        }
        func token(_ v: String?) -> String? {
            guard let v, v != ".", v != "..", !v.isEmpty, v.utf8.count <= 256,
                v.range(of: "^[A-Za-z0-9._~-]+$", options: .regularExpression) != nil
            else { return nil }
            return v
        }
        if let t = token(s) { return t }
        guard let u = URLComponents(string: s), u.user == nil, u.password == nil, let scheme = u.scheme?.lowercased()
        else { return nil }
        if ["https", "http"].contains(scheme), u.host?.isEmpty == false {
            for k in ["link", "externalLinks", "shortLink", "code"] {
                if let v = u.queryItems?.first(where: { $0.name == k }) { return token(v.value) }
            }
            let component = u.path.split(separator: "/").last.map(String.init)
            if forInbox, let component, FileKind.resolve(component) == .video { return nil }
            return token(component)
        }
        guard scheme == shareScheme || ["ecloud", "folmi"].contains(scheme) else { return nil }
        if u.host?.lowercased() == "open", u.path.isEmpty, u.port == nil, u.fragment == nil {
            let links = (u.queryItems ?? []).filter { $0.name == "link" }
            if links.count == 1 { return token(links[0].value) }
        }
        if scheme == "ecloud", let nested = u.queryItems?.first(where: { $0.name == "url" })?.value,
            let web = Wire.url(nested), let part = web.path.split(separator: "/").last
        {
            return token(part.count > 6 ? String(part.dropFirst()) : String(part))
        }
        return nil
    }
    // External launches are events. Never use the inbox validator or de-duplicate them.
    static func incoming(_ url: URL) -> [String] {
        guard url.scheme?.lowercased() == shareScheme,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return [] }
        let keys = ["link", "shortlink", "externallinks", "code", "url"]
        let links = (parts.queryItems ?? []).compactMap { item -> String? in
            guard keys.contains(item.name.lowercased()), let value = item.value, !value.isEmpty else { return nil }
            return externalCode(value)
        }
        if !links.isEmpty { return links }
        if let segment = parts.path.split(separator: "/").last { return [String(segment)] }
        return parts.host.map { [$0] } ?? []
    }
    static func externalCode(_ raw: String) -> String {
        var value = raw
        if let range = raw.range(of: #"\]\(https?://[^)]+\)"#, options: [.regularExpression, .caseInsensitive]) {
            value = String(raw[range].dropFirst(2).dropLast())
        }
        guard let parts = URLComponents(string: value), let scheme = parts.scheme?.lowercased(),
              ["http", "https", shareScheme].contains(scheme) else { return raw }
        if let item = parts.queryItems?.first(where: { ["link", "shortlink", "externallinks", "code"].contains($0.name.lowercased()) }),
           let value = item.value, !value.isEmpty { return value }
        return parts.path.split(separator: "/").last.map(String.init) ?? raw
    }
}
