import AuthenticationServices
import GoogleSignIn
import OSLog
import Security
import SwiftUI

enum ProviderAuthorization: Codable {
    case apple(identityToken: String, nonce: String, user: String)
    case google(idToken: String)

    var provider: String {
        switch self {
        case .apple: "apple"
        case .google: "google"
        }
    }
    var values: Object {
        switch self {
        case let .apple(token, nonce, _): ["identityToken": token, "nonce": nonce]
        case .google(let token): ["idToken": token]
        }
    }
    var appleUser: String? {
        if case .apple(_, _, let user) = self { return user }
        return nil
    }
}

struct Credentials: Codable, Identifiable {
    let id: UUID
    let user: String
    let token: String
    let refreshToken: String?
    let expires: Date?
    let provider: String
    let appleUser: String?
    let authorization: ProviderAuthorization?
    var scope: String { Settings.digest(Settings.namespace + "|" + user) }
}

enum Vault {
    static func selector(_ name: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            // Stable service for existing sessions and synchronized purchase recovery records.
            kSecAttrService as String: "Piploft." + Settings.namespace,
            kSecAttrAccount as String: name,
        ]
    }
    static func read<T: Decodable>(_ type: T.Type, name: String, synchronizable: Bool = false) throws -> T? {
        var query = selector(name)
        query[kSecAttrSynchronizable as String] = synchronizable
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw Issue("Unlock your device to access your account.")
        }
        return try JSONDecoder().decode(type, from: data)
    }
    static func put<T: Encodable>(_ value: T, name: String) throws {
        let key = selector(name)
        let attrs =
            [
                kSecValueData as String: try JSONEncoder().encode(value),
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ] as [String: Any]
        let update = SecItemUpdate(key as CFDictionary, attrs as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound,
            SecItemAdd(key.merging(attrs) { _, new in new } as CFDictionary, nil) == errSecSuccess
        else {
            throw Issue("Your account could not be stored on this device.")
        }
    }
    // Each recovery record is immutable and has its own key, so devices never overwrite a shared order list.
    static func addRecoveryRecord<T: Encodable>(_ value: T, name: String) throws {
        var attrs = selector(name)
        attrs[kSecAttrSynchronizable as String] = true
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        attrs[kSecValueData as String] = try JSONEncoder().encode(value)
        let result = SecItemAdd(attrs as CFDictionary, nil)
        guard result == errSecSuccess || result == errSecDuplicateItem else {
            throw Issue("Unlock your device and try again.")
        }
    }
    static func remove(_ name: String) throws {
        let status = SecItemDelete(selector(name) as CFDictionary)
        guard [errSecSuccess, errSecItemNotFound].contains(status) else {
            if status == errSecInteractionNotAllowed { throw Issue("Unlock your device and try again.") }
            throw Issue("Couldn’t remove the saved sign-in. Please try again.")
        }
    }
}

private func randomString() throws -> String {
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
        throw Issue("Please try signing in again.")
    }
    return Data(bytes).base64URLEncoded
}

extension Data {
    var base64URLEncoded: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

enum SignInMethod {
    case apple, google
}

@MainActor
final class Identity: NSObject, ObservableObject {
    enum Recovery { case retryable, accessDenied, authorizationRequired }
    private struct FreshAuthorizationRequired: LocalizedError {
        var errorDescription: String? { L("Please sign in again.") }
    }
    @Published private(set) var recovery: Recovery?
    private var offlineSession: Credentials?
    var canUseSavedSession: Bool {
        guard let saved = offlineSession else { return false }
        return saved.expires.map { $0 > Date() } ?? true
    }
    enum Activity: Equatable {
        case restoring
        case signIn(SignInMethod)
    }
    @Published private(set) var api: API?
    @Published private(set) var activity: Activity?
    enum AccountRemovalPhase { case removing, complete }
    @Published private(set) var accountRemovalPhase: AccountRemovalPhase?
    var working: Bool { activity != nil }
    @Published var message: String?
    @Published var incoming: ShareIntent?
    weak var window: UIWindow?
    private var guestLaunch: Task<Void, Never>?
    private var handledShares = Set<String>()
    private static let googleClient: (configuration: GIDConfiguration, callback: String)? = {
        let bundle = Bundle.main
        guard let id = Wire.string(bundle.object(forInfoDictionaryKey: "GIDClientID")),
            let types = bundle.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [Object]
        else { return nil }
        let callback = id.split(separator: ".").reversed().joined(separator: ".").lowercased()
        let schemes = types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        guard schemes.contains(where: { $0.lowercased() == callback }) else { return nil }
        let serverID = Wire.string(bundle.object(forInfoDictionaryKey: "GIDServerClientID"))
        return (GIDConfiguration(clientID: id, serverClientID: serverID), callback)
    }()
    struct ShareIntent: Identifiable, Equatable {
        let id = UUID()
        let code: String
        let explicit: Bool
    }
    override init() {
        super.init()
        retrySavedLogin()
        guestLaunch = Task { [weak self] in
            do {
                guard let package = Settings.value("package") else { throw Issue.setup }
                let deviceCode: String
                if let existing = try Vault.read(String.self, name: "guest-installation") {
                    deviceCode = existing
                } else {
                    deviceCode = UUID().uuidString
                    try Vault.put(deviceCode, name: "guest-installation")
                }
                // Guest and provider accounts are independent. Only consume the optional launch link.
                let raw = try await API().call(Settings.cloud("auth/app_tourist_login"), "POST",
                    body: ["source": package, "deviceCode": deviceCode, "uniqueId": ""])
                try Task.checkCancellation()
                if let row = raw as? Object,
                   let code = Links.code(Wire.string(row["shortLink"]) ?? Wire.string(row["shortlink"])),
                   self?.incoming == nil {
                    self?.receive(code, explicit: false)
                }
            } catch is CancellationError {
                return
            } catch {
                Logger(subsystem: Bundle.main.bundleIdentifier ?? "Billow", category: "Startup")
                    .notice("Guest login did not complete.")
            }
        }
    }
    func retrySavedLogin() {
        guard !working, api == nil else { return }
        message = nil
        offlineSession = nil
        let saved: Credentials
        do {
            guard let session = try Vault.read(Credentials.self, name: "session") else {
                recovery = nil
                return
            }
            saved = session
        } catch {
            recovery = .retryable
            message = error.localizedDescription
            return
        }
        guard let authorization = saved.authorization, authorization.provider == saved.provider else {
            recovery = .authorizationRequired
            message = L("Please sign in again.")
            return
        }
        activity = .restoring
        Task {
            defer { activity = nil }
            do {
                try await login(authorization, expectedUser: saved.user)
                await checkValidity()
            } catch is FreshAuthorizationRequired {
                recovery = .authorizationRequired
                message = L("Please sign in again.")
            } catch let error as Rejection where error.deniedAccess {
                recovery = .accessDenied
                message = L("Please sign in again.")
            } catch {
                if let error = error as? URLError,
                   [.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost, .cannotConnectToHost]
                    .contains(error.code) {
                    offlineSession = saved
                }
                recovery = .retryable
                message = L("We couldn’t reconnect to your account. Try again in a moment.")
            }
        }
    }
    func beginReauthorization() {
        guard !working, api == nil else { return }
        // Once a new sign-in is requested, a relaunch must not replay the previous provider.
        do { try Vault.remove("session") } catch {
            message = error.localizedDescription
            return
        }
        recovery = nil
        offlineSession = nil
        message = nil
    }
    func useSavedSession() {
        guard !working, let saved = offlineSession else { return }
        guard canUseSavedSession else { retrySavedLogin(); return }
        install(saved)
        Task { await checkValidity() }
    }
    var presenter: UIViewController? {
        guard var controller = window?.rootViewController else { return nil }
        while let next = controller.presentedViewController, !next.isBeingDismissed { controller = next }
        return controller
    }
    func accept(_ url: URL) {
        if let google = Self.googleClient, url.scheme?.lowercased() == google.callback,
            GIDSignIn.sharedInstance.handle(url)
        {
            return
        }
        if let code = Links.incoming(url) { receive(code, explicit: true) }
    }
    func receive(_ code: String, explicit: Bool) {
        if !explicit, incoming?.explicit == true || !handledShares.isEmpty { return }
        guard !handledShares.contains(code), incoming?.code != code || (explicit && incoming?.explicit != true) else {
            return
        }
        incoming = ShareIntent(code: code, explicit: explicit)
    }
    func consume(_ value: ShareIntent) {
        guard incoming?.id == value.id else { return }
        incoming = nil
        handledShares.insert(value.code)
    }
    private func install(_ session: Credentials) {
        recovery = nil
        offlineSession = nil
        message = nil
        api?.end()
        let client = API(session)
        client.unauthorized = { [weak self, weak client] in
            guard let self, let client, self.api === client else { return }
            self.signOut(expired: true)
        }
        api = client
    }
    func signOut(expired: Bool = false) {
        do { try Vault.remove("session") } catch {
            if !expired {
                message = error.localizedDescription
                return
            }
        }
        endSession(expired: expired)
    }
    func removeAccountFromDevice() async throws {
        guard accountRemovalPhase == nil, let client = api else { return }
        accountRemovalPhase = .removing
        defer { accountRemovalPhase = nil }
        try await Task.sleep(for: .milliseconds(500))
        guard api === client else { return }
        try Vault.remove("session")
        accountRemovalPhase = .complete
        UIAccessibility.post(notification: .announcement, argument: L("Account removed from this device."))
        // Once local credentials have been removed, always finish exiting this session.
        try? await Task.sleep(for: .milliseconds(1200))
        if api === client { endSession(expired: false) }
    }
    private func endSession(expired: Bool) {
        recovery = expired ? .authorizationRequired : nil
        offlineSession = nil
        let googleSession = api?.session?.provider == "google"
        guestLaunch?.cancel()
        api?.end()
        api = nil
        incoming = nil
        handledShares.removeAll()
        if googleSession { GIDSignIn.sharedInstance.signOut() }
        message = expired ? L("Please sign in again.") : nil
    }
    func checkValidity() async {
        guard let client = api, let session = client.session else { return }
        do {
            try client.check()
            if let id = session.appleUser {
                let state = try await ASAuthorizationAppleIDProvider().credentialState(forUserID: id)
                if api === client, state == .revoked || state == .notFound { signOut(expired: true) }
            }
        } catch { /* A temporary provider outage does not replace a valid business session. */  }
    }
    private func login(_ authorization: ProviderAuthorization, expectedUser: String? = nil) async throws {
        guard let package = Settings.value("package") else { throw Issue.setup }
        let loginStarted = Date()
        var body = authorization.values
        body["source"] = "ios"
        body["packageName"] = package
        let raw = try await API().call(Settings.cloud("auth/\(authorization.provider)-login"), "POST", body: body)
        guard let row = raw as? Object, let rawToken = row["accessToken"] as? String, let token = Wire.string(rawToken),
            let user = Wire.string(row["userId"])
        else { throw Issue.invalid }
        guard expectedUser == nil || expectedUser == user else { throw FreshAuthorizationRequired() }
        let session = Credentials(
            id: UUID(), user: user, token: token, refreshToken: Wire.string(row["refreshToken"]),
            expires: Wire.date(row["expiresTime"]), provider: authorization.provider,
            appleUser: authorization.appleUser, authorization: authorization)
        if row["expiresTime"] != nil, !(row["expiresTime"] is NSNull), session.expires == nil { throw Issue.invalid }
        guard session.expires.map({ $0 > Date() }) ?? true else { throw FreshAuthorizationRequired() }
        try Vault.put(session, name: "session")
        let guideKey = session.scope + ".guide"
        if UserDefaults.standard.string(forKey: guideKey) == nil {
            let flag = Wire.bool(row["isNewUser"] ?? row["newUser"] ?? row["isNew"])
            let classification = flag == true ? "welcome" : (flag == false ? "seen" : "classify")
            UserDefaults.standard.set(classification, forKey: guideKey)
            UserDefaults.standard.set(loginStarted, forKey: session.scope + ".firstAuth")
        }
        if let code = Links.code(Wire.string(row["shortLink"]) ?? Wire.string(row["shortlink"])) {
            receive(code, explicit: false)
        }
        install(session)
    }
    func apple(using controller: AuthorizationController) async throws {
        let nonce = Settings.digest(try randomString())
        let request = ASAuthorizationAppleIDProvider().createRequest()
        request.nonce = nonce
        request.requestedScopes = [.email]
        let result = try await controller.performRequest(request)
        guard case .appleID(let credential) = result, let data = credential.identityToken,
            let token = String(data: data, encoding: .utf8), !token.isEmpty else { throw Issue.invalid }
        try await login(.apple(identityToken: token, nonce: nonce, user: credential.user))
    }
    func google() async throws {
        guard let google = Self.googleClient else { throw Issue.setup }
        guard let controller = presenter else { throw Issue("The authorization window could not open.") }
        GIDSignIn.sharedInstance.configuration = google.configuration
        let loginResult = try await GIDSignIn.sharedInstance.signIn(withPresenting: controller)
        guard let token = loginResult.user.idToken?.tokenString, !token.isEmpty else { throw Issue.invalid }
        try await login(.google(idToken: token))
    }
    func perform(_ activity: Activity, _ operation: @escaping () async throws -> Void) {
        guard !working else { return }
        self.activity = activity
        message = nil
        Task {
            defer { self.activity = nil }
            do { try await operation() } catch { report(error) }
        }
    }
    private func report(_ error: Error) {
        let e = error as NSError
        if error is CancellationError
            || (e.domain == ASAuthorizationError.errorDomain && e.code == ASAuthorizationError.canceled.rawValue)
            || (e.domain == kGIDSignInErrorDomain && e.code == -5)
        {
            return
        }
        if e.domain == ASAuthorizationError.errorDomain, activity == .signIn(.apple) {
            message = L("Apple couldn’t complete sign-in. Check your Apple Account in Settings, then try again.")
        } else {
            message = error.localizedDescription
        }
    }
}

struct WindowProbe: UIViewRepresentable {
    let found: (UIWindow) -> Void
    final class Probe: UIView {
        var found: ((UIWindow) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let window { found?(window) }
        }
    }
    func makeUIView(context: Context) -> Probe {
        let v = Probe()
        v.found = found
        v.isUserInteractionEnabled = false
        return v
    }
    func updateUIView(_ uiView: Probe, context: Context) { uiView.found = found }
}
