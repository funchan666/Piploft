import AuthenticationServices
import GoogleSignIn
import Security
import SwiftUI

enum ProviderAuthorization {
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
    var googleSubjectHash: String?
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

struct ReauthorizationRequired: LocalizedError {
    var errorDescription: String? { L("Please sign in again.") }
}

enum SignInMethod {
    case apple, google
}

@MainActor
final class Identity: NSObject, ObservableObject {
    enum Recovery { case retryable, accessDenied, authorizationRequired }
    @Published private(set) var recovery: Recovery?
    private var offlineSession: Credentials?
    private var pendingRestore: Credentials?
    private var pendingClearKey: String { Settings.namespace + ".clearSession" }
    private func clearCredentials() throws {
        let previous = api?.session ?? (try? Vault.read(Credentials.self, name: "session"))
        try Vault.remove("session")
        BackgroundSessions.endLogin(previous)
        pendingRestore = nil
        UserDefaults.standard.removeObject(forKey: pendingClearKey)
    }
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
    enum AccountRemovalPhase { case deleting, cleanupPending, complete }
    // Only a confirmed deletion creates this marker. It never authorizes another POST.
    static var deletionKey: String { Settings.namespace + ".deletedScope" }
    static var cleanupPending: Bool { UserDefaults.standard.string(forKey: deletionKey) != nil }
    @Published private(set) var accountRemovalPhase: AccountRemovalPhase?
    var working: Bool { activity != nil }
    @Published var message: String?
    @Published var incoming: ShareIntent?
    weak var window: UIWindow?
    private var queuedShares: [ShareIntent] = []
    private var launchedExternally = false
    private var receivedDefault = false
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
        if Self.cleanupPending {
            finishDeletedAccountCleanup()
        } else {
            retrySavedLogin()
        }
    }
    func retrySavedLogin() {
        guard !working, api == nil, accountRemovalPhase == nil, !Self.cleanupPending else { return }
        message = nil
        offlineSession = nil
        activity = .restoring
        Task {
            defer { activity = nil }
            var saved: Credentials?
            do {
                try await waitUntilActive()
                if UserDefaults.standard.bool(forKey: pendingClearKey) {
                    try clearCredentials()
                    recovery = .authorizationRequired
                    message = L("Please sign in again.")
                    return
                }
                do { saved = try Vault.read(Credentials.self, name: "session") }
                catch is Issue {
                    // A background relaunch can race the device's protected data becoming available.
                    try await Task.sleep(for: .milliseconds(750))
                    try await waitUntilActive()
                    saved = try Vault.read(Credentials.self, name: "session")
                }
                guard let saved else { recovery = nil; return }
                // A successful rotation is not repeatable with the old token if Keychain was locked.
                let restored: Credentials
                if let fresh = pendingRestore, fresh.id == saved.id, fresh.user == saved.user {
                    restored = fresh
                } else {
                    restored = try await self.renew(saved)
                    pendingRestore = restored
                }
                try Vault.put(restored, name: "session")
                pendingRestore = nil
                if let expiry = restored.expires, expiry <= Date() {
                    throw Issue("We couldn’t reconnect to your account. Try again in a moment.")
                }
                UploadQueue.loginRestored(restored)
                install(restored)
            } catch is ReauthorizationRequired {
                BackgroundSessions.endLogin(saved)
                recovery = .authorizationRequired
                message = L("Please sign in again.")
            } catch let error as Rejection where error.deniedAccess {
                BackgroundSessions.endLogin(saved)
                recovery = .accessDenied
                message = L("Please sign in again.")
            } catch {
                if let error = error as? URLError,
                   [.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost, .cannotConnectToHost]
                    .contains(error.code) {
                    if let saved, !UploadQueue.revoked(saved) { offlineSession = saved }
                }
                recovery = .retryable
                message = saved == nil ? error.userMessage : L("We couldn’t reconnect to your account. Try again in a moment.")
            }
        }
    }
    func beginReauthorization() {
        guard !working, api == nil, accountRemovalPhase == nil, !Self.cleanupPending else { return }
        // Once a new sign-in is requested, a relaunch must not replay the previous provider.
        do { try clearCredentials() } catch {
            message = error.userMessage
            return
        }
        recovery = nil
        offlineSession = nil
        message = nil
    }
    func useSavedSession() {
        guard !working, accountRemovalPhase == nil, !Self.cleanupPending, let saved = offlineSession else { return }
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
        for code in Links.incoming(url) { receive(code, explicit: true) }
    }
    func receive(_ code: String, explicit: Bool) {
        let event = ShareIntent(code: code, explicit: explicit)
        if explicit {
            launchedExternally = true
            if incoming?.explicit == true { queuedShares.append(event); return }
        } else {
            guard !launchedExternally, !receivedDefault, incoming == nil else { return }
            receivedDefault = true
        }
        incoming = event
    }
    func takeShares(startingWith value: ShareIntent) -> [ShareIntent] {
        guard incoming?.id == value.id else { return [] }
        let batch = [value] + queuedShares
        queuedShares.removeAll()
        incoming = nil
        return batch
    }
    private func install(_ session: Credentials) {
        recovery = nil
        offlineSession = nil
        message = nil
        api?.end()
        let client = API(session)
        client.renew = { [weak self, weak client] saved in
            guard let self, let client, self.api === client, self.accountRemovalPhase == nil else { throw Issue.changed }
            let refreshed = try await self.renew(saved)
            guard self.api === client, self.accountRemovalPhase == nil else { throw Issue.changed }
            return refreshed
        }
        client.unauthorized = { [weak self, weak client] in
            guard let self, let client, self.api === client else { return }
            self.signOut(expired: true)
        }
        api = client
    }
    func signOut(expired: Bool = false) {
        guard accountRemovalPhase == nil else { return }
        do { try clearCredentials() } catch {
            if !expired {
                message = error.userMessage
                return
            }
            UserDefaults.standard.set(true, forKey: pendingClearKey)
            BackgroundSessions.endLogin(api?.session)
        }
        endSession(expired: expired)
    }
    func deleteAccount(client: API, sessionID: UUID) async throws {
        guard api === client, let session = client.session, session.id == sessionID,
              accountRemovalPhase == nil, !Self.cleanupPending else { throw Issue.changed }
        // The purchase preflight already refreshed the session before its final order check.
        accountRemovalPhase = .deleting
        do {
            try await client.logOff(sessionID: sessionID)
        } catch {
            accountRemovalPhase = nil
            throw error
        }

        // Keep this path synchronous after success. Ending the workspace cancels UI tasks.
        let defaults = UserDefaults.standard
        defaults.set(session.scope, forKey: Self.deletionKey)
        defaults.set(true, forKey: pendingClearKey)
        BackgroundSessions.endLogin(session)
        pendingRestore = nil
        endSession(expired: false)
        finishDeletedAccountCleanup()
    }

    func finishDeletedAccountCleanup() {
        guard api == nil, let scope = UserDefaults.standard.string(forKey: Self.deletionKey) else { return }
        accountRemovalPhase = .cleanupPending
        do {
            guard UIApplication.shared.isProtectedDataAvailable,
                  scope.utf8.count == 64, scope.allSatisfy(\.isHexDigit) else { throw Issue.invalid }
            if let stored = try Vault.read(Credentials.self, name: "session"), stored.scope == scope {
                if !UploadQueue.revoked(stored) { BackgroundSessions.endLogin(stored) }
                if stored.provider == "google" { GIDSignIn.sharedInstance.signOut() }
                try Vault.remove("session")
            }
            // Legacy installs may still have a device identifier from the discontinued guest login.
            try Vault.remove("guest-installation")
            try AccountDisk(scope: scope).clearDeletedAccount()
            try Subscriptions.clearDeletedAccount(scope: scope)
            Advertising.clearGuideHistory(scope: scope)
            let defaults = UserDefaults.standard
            for suffix in [".guide", ".offerDay", ".firstAuth"] {
                defaults.removeObject(forKey: scope + suffix)
            }
            defaults.removeObject(forKey: pendingClearKey)
            defaults.removeObject(forKey: Self.deletionKey)
            accountRemovalPhase = .complete
        } catch {
            // Login remains blocked until the previous workspace has been cleaned.
            accountRemovalPhase = .cleanupPending
        }
    }

    func returnToLogin() {
        guard accountRemovalPhase == .complete, !Self.cleanupPending, api == nil else { return }
        accountRemovalPhase = nil
    }

    private func endSession(expired: Bool) {
        recovery = expired ? .authorizationRequired : nil
        offlineSession = nil
        let googleSession = api?.session?.provider == "google"
        providerCheck?.task.cancel()
        providerCheck = nil
        api?.end()
        api = nil
        if !expired || incoming?.explicit != true {
            incoming = nil
            queuedShares.removeAll()
            launchedExternally = false
        }
        receivedDefault = false
        // A confirmed deletion clears the provider alongside the stored session, including on cold launch.
        if googleSession, accountRemovalPhase != .deleting { GIDSignIn.sharedInstance.signOut() }
        message = expired ? L("Please sign in again.") : nil
    }
    private func waitUntilActive() async throws {
        if UIApplication.shared.applicationState != .active {
            for await _ in NotificationCenter.default.notifications(named: UIApplication.didBecomeActiveNotification) {
                if UIApplication.shared.applicationState == .active { break }
            }
        }
        try Task.checkCancellation()
    }
    private func verifyApple(_ user: String) async throws {
        for attempt in 0...1 {
            try await waitUntilActive()
            guard UIApplication.shared.isProtectedDataAvailable else { throw Issue("Unlock your device and try again.") }
            let state = try await ASAuthorizationAppleIDProvider().credentialState(forUserID: user)
            try Task.checkCancellation()
            if state == .authorized { return }
            if state == .notFound && attempt == 0 {
                try await Task.sleep(for: .milliseconds(750))
                continue
            }
            if state == .revoked || state == .notFound || state == .transferred { throw ReauthorizationRequired() }
            throw Issue("We couldn’t reconnect to your account. Try again in a moment.")
        }
    }
    private func restoredGoogle(_ old: Credentials) async throws -> (token: String, subject: String) {
        guard let google = Self.googleClient else { throw Issue.setup }
        let sdk = GIDSignIn.sharedInstance
        sdk.configuration = google.configuration
        var missing = false
        for attempt in 0...1 {
            try await waitUntilActive()
            guard UIApplication.shared.isProtectedDataAvailable else { throw Issue("Unlock your device and try again.") }
            do {
                let previous: GIDGoogleUser
                if let current = sdk.currentUser { previous = current }
                else { previous = try await sdk.restorePreviousSignIn() }
                try Task.checkCancellation()
                let user = try await previous.refreshTokensIfNeeded()
                try Task.checkCancellation()
                guard let id = Wire.string(user.userID), let token = Wire.string(user.idToken?.tokenString) else {
                    if attempt == 0 { try await Task.sleep(for: .milliseconds(750)); continue }
                    throw Issue("We couldn’t reconnect to your account. Try again in a moment.")
                }
                let hash = Settings.digest(id)
                guard old.googleSubjectHash == nil || old.googleSubjectHash == hash else { throw ReauthorizationRequired() }
                return (token, hash)
            } catch let error as GIDSignInError {
                switch error.code {
                case .hasNoAuthInKeychain, .keychain:
                    if error.code == .hasNoAuthInKeychain {
                        if missing { throw ReauthorizationRequired() }
                        missing = true
                    }
                    if attempt == 0 { try await Task.sleep(for: .milliseconds(750)); continue }
                    throw error
                case .refreshTokenExpired, .mismatchWithCurrentUser: throw ReauthorizationRequired()
                default: throw error
                }
            } catch let error as NSError where error.domain == "org.openid.appauth.oauth_token" && error.code == -10 {
                throw ReauthorizationRequired()
            }
        }
        throw Issue.invalid
    }
    private typealias GoogleProof = (token: String, subject: String)
    private var providerCheck: (session: UUID, task: Task<GoogleProof?, Error>)?

    // Foreground validation and a concurrent 401 must not each restore the SDK user.
    private func verifyProvider(_ saved: Credentials) async throws -> GoogleProof? {
        if let check = providerCheck, check.session == saved.id { return try await check.task.value }
        let task = Task { @MainActor () throws -> GoogleProof? in
            if saved.provider == "google" { return try await restoredGoogle(saved) }
            guard saved.provider == "apple", let user = Wire.string(saved.appleUser) else { throw ReauthorizationRequired() }
            try await verifyApple(user)
            try Task.checkCancellation()
            return nil
        }
        providerCheck = (saved.id, task)
        defer { if providerCheck?.session == saved.id { providerCheck = nil } }
        return try await task.value
    }
    private weak var checking: API?
    func checkValidity() async {
        guard accountRemovalPhase == nil, let client = api, let old = client.session, checking !== client else { return }
        checking = client
        defer { if checking === client { checking = nil } }
        do {
            let renewed = try await client.prepare()
            guard !renewed, api === client, accountRemovalPhase == nil else { return }
            _ = try await verifyProvider(old)
        } catch is ReauthorizationRequired {
            if api === client && accountRemovalPhase == nil { signOut(expired: true) }
        } catch { /* A transient outage does not revoke a session. */ }
    }
    private func renew(_ old: Credentials) async throws -> Credentials {
        let proof = try await verifyProvider(old)
        try Task.checkCancellation()
        if let google = proof {
            let row = try await exchange(.google(idToken: google.token))
            return try credential(row, provider: "google", previous: old, subject: google.subject)
        }
        guard old.provider == "apple", let user = Wire.string(old.appleUser),
              let token = Wire.string(old.refreshToken) else { throw ReauthorizationRequired() }
        let raw = try await API().call(API.refreshPath, "POST", query: ["refreshToken": token])
        guard let row = raw as? Object else { throw Issue.invalid }
        return try credential(row, provider: "apple", previous: old, apple: user)
    }
    private func credential(_ row: Object, provider: String, previous: Credentials? = nil,
                            apple: String? = nil, subject: String? = nil) throws -> Credentials {
        guard let token = Wire.string(row["accessToken"] as? String),
              let user = Wire.string(row["userId"]) ?? (provider == "apple" ? previous?.user : nil) else { throw Issue.invalid }
        guard previous == nil || previous?.user == user else { throw ReauthorizationRequired() }
        let refresh = Wire.string(row["refreshToken"]) ?? previous?.refreshToken
        guard provider != "apple" || refresh != nil else { throw Issue.invalid }
        let expires = Wire.date(row["expiresTime"])
        if Wire.string(row["expiresTime"]) != nil {
            guard let expires, expires > Date() else { throw Issue.invalid }
        }
        return Credentials(id: previous?.id ?? UUID(), user: user, token: token, refreshToken: refresh,
                           expires: expires, provider: provider, appleUser: apple, googleSubjectHash: subject)
    }
    private func exchange(_ authorization: ProviderAuthorization) async throws -> Object {
        try Task.checkCancellation()
        guard let package = Settings.value("package") else { throw Issue.setup }
        var body = authorization.values
        body["source"] = "ios"
        body["packageName"] = package
        let raw = try await API().call(Settings.cloud("auth/\(authorization.provider)-login"), "POST", body: body)
        guard let row = raw as? Object else { throw Issue.invalid }
        return row
    }
    private func login(_ authorization: ProviderAuthorization, subject: String? = nil) async throws {
        let loginStarted = Date()
        let row = try await exchange(authorization)
        let session = try credential(row, provider: authorization.provider, apple: authorization.appleUser, subject: subject)
        try Vault.put(session, name: "session")
        let guideKey = session.scope + ".guide"
        if UserDefaults.standard.string(forKey: guideKey) == nil {
            let flag = Wire.newUserFlag(row)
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
        guard case .appleID(let credential) = result, !credential.user.isEmpty, let data = credential.identityToken,
            let token = String(data: data, encoding: .utf8), !token.isEmpty else { throw Issue.invalid }
        try await login(.apple(identityToken: token, nonce: nonce, user: credential.user))
    }
    func google() async throws {
        guard let google = Self.googleClient else { throw Issue.setup }
        guard let controller = presenter else { throw Issue("The authorization window could not open.") }
        GIDSignIn.sharedInstance.configuration = google.configuration
        let loginResult = try await GIDSignIn.sharedInstance.signIn(withPresenting: controller)
        guard let token = loginResult.user.idToken?.tokenString, !token.isEmpty else { throw Issue.invalid }
        guard let subject = Wire.string(loginResult.user.userID) else { throw Issue.invalid }
        try await login(.google(idToken: token), subject: Settings.digest(subject))
    }
    func perform(_ activity: Activity, _ operation: @escaping () async throws -> Void) {
        guard !working, accountRemovalPhase == nil, !Self.cleanupPending else { return }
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
            || (error as? GIDSignInError)?.code == .canceled
        {
            return
        }
        if e.domain == ASAuthorizationError.errorDomain, activity == .signIn(.apple) {
            message = L("Apple couldn’t complete sign-in. Check your Apple Account in Settings, then try again.")
        } else {
            message = error.userMessage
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
