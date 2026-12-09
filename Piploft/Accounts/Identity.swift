import AuthenticationServices
import CryptoKit
import GoogleSignIn
import Security
import SwiftUI

struct Credentials: Codable, Identifiable {
    let id: UUID
    let user: String
    let token: String
    let refreshToken: String?
    let expires: Date?
    let provider: String
    let appleUser: String?
    var scope: String { Settings.digest(Settings.namespace + "|" + user) }
}

enum Vault {
    static func selector(_ name: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Piploft." + Settings.namespace,
            kSecAttrAccount as String: name,
        ]
    }
    static func read<T: Decodable>(_ type: T.Type, name: String) throws -> T? {
        var query = selector(name)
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
    static func remove(_ name: String) throws {
        let status = SecItemDelete(selector(name) as CFDictionary)
        guard [errSecSuccess, errSecItemNotFound].contains(status) else {
            throw Issue("Unlock your device and try again.")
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
    case apple, google, x, email
}

@MainActor
final class Identity: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    enum Activity: Equatable {
        case signIn(SignInMethod)
        case sendCode
    }
    @Published private(set) var api: API?
    @Published private(set) var activity: Activity?
    var working: Bool { activity != nil }
    @Published var message: String?
    @Published var incoming: ShareIntent?
    weak var window: UIWindow?
    private var webSession: ASWebAuthenticationSession?
    private var xCallback: (state: String, continuation: CheckedContinuation<URL, Error>)?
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
        do {
            if let saved = try Vault.read(Credentials.self, name: "session") {
                if saved.expires.map({ $0 <= Date() }) == true { try Vault.remove("session") } else { install(saved) }
            }
        } catch { message = error.localizedDescription }
    }
    var presenter: UIViewController? {
        guard var controller = window?.rootViewController else { return nil }
        while let next = controller.presentedViewController, !next.isBeingDismissed { controller = next }
        return controller
    }
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        // The scene-owned window is checked before the session starts.
        window ?? ASPresentationAnchor()
    }
    func accept(_ url: URL) {
        if let google = Self.googleClient, url.scheme?.lowercased() == google.callback,
            GIDSignIn.sharedInstance.handle(url)
        {
            return
        }
        if let callback = xCallback, let state = xState(in: url), callback.state == state {
            finishX(.success(url), state: state)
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
        let googleSession = api?.session?.provider == "google"
        api?.end()
        api = nil
        incoming = nil
        handledShares.removeAll()
        webSession?.cancel()
        webSession = nil
        if googleSession { GIDSignIn.sharedInstance.signOut() }
        if expired { message = L("Please sign in again.") }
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
    private func login(
        _ path: String, values: Object, provider: String, appleID: String? = nil,
        registered: Bool = false
    ) async throws {
        guard let package = Wire.string(Bundle.main.bundleIdentifier) else { throw Issue.setup }
        let loginStarted = Date()
        var body = values
        body["source"] = "ios"
        body["packageName"] = package
        let raw = try await API().call(path, "POST", body: body)
        guard let row = raw as? Object, let rawToken = row["accessToken"] as? String, let token = Wire.string(rawToken),
            let user = Wire.string(row["userId"])
        else { throw Issue.invalid }
        let session = Credentials(
            id: UUID(), user: user, token: token, refreshToken: Wire.string(row["refreshToken"]),
            expires: Wire.date(row["expiresTime"]), provider: provider, appleUser: appleID)
        if row["expiresTime"] != nil, !(row["expiresTime"] is NSNull), session.expires == nil { throw Issue.invalid }
        guard session.expires.map({ $0 > Date() }) ?? true else { throw Issue("Please sign in again.") }
        try Vault.put(session, name: "session")
        let guideKey = session.scope + ".guide"
        if UserDefaults.standard.string(forKey: guideKey) == nil {
            let flag = Wire.bool(row["isNewUser"] ?? row["newUser"] ?? row["isNew"])
            let classification = registered || flag == true ? "welcome" : (flag == false ? "seen" : "classify")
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
        request.requestedScopes = [.email, .fullName]
        let result = try await controller.performRequest(request)
        guard case .appleID(let credential) = result, let data = credential.identityToken,
            let token = String(data: data, encoding: .utf8), !token.isEmpty else { throw Issue.invalid }
        try await login(
            Settings.cloud("auth/apple-login"), values: ["identityToken": token, "nonce": nonce],
            provider: "apple", appleID: credential.user)
    }
    func google() async throws {
        guard let google = Self.googleClient else { throw Issue.setup }
        guard let controller = presenter else { throw Issue("The authorization window could not open.") }
        GIDSignIn.sharedInstance.configuration = google.configuration
        let loginResult = try await GIDSignIn.sharedInstance.signIn(withPresenting: controller)
        guard let token = loginResult.user.idToken?.tokenString, !token.isEmpty else { throw Issue.invalid }
        try await login(Settings.cloud("auth/google-login"), values: ["idToken": token], provider: "google")
    }
    func x() async throws {
        guard let path = try? Settings.route("xExchange"), let client = Settings.value("xClient"),
            let scheme = Settings.value("scheme") else {
            throw Issue("X sign-in is unavailable in this build. Choose another method.")
        }
        guard window != nil else { throw Issue("The authorization window could not open.") }
        let verifier = try randomString()
        let state = try randomString()
        let redirect = scheme + "://oauth/x"
        var parts = URLComponents(string: "https://x.com/i/oauth2/authorize")!
        let params = [
            "response_type": "code", "client_id": client, "redirect_uri": redirect, "state": state,
            "code_challenge_method": "S256", "scope": "tweet.read users.read",
            "code_challenge": Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncoded,
        ]
        parts.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = parts.url else { throw Issue.invalid }
        let callback: URL = try await withCheckedThrowingContinuation { continuation in
            xCallback = (state, continuation)
            let auth = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { [weak self] result, error in
                Task { @MainActor in
                    if let result {
                        self?.finishX(.success(result), state: state)
                    } else {
                        self?.finishX(.failure(error ?? CancellationError()), state: state)
                    }
                }
            }
            auth.presentationContextProvider = self
            webSession = auth
            if !auth.start() { finishX(.failure(Issue("The authorization window could not open.")), state: state) }
        }
        guard xState(in: callback) == state,
            let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems,
            items.allSatisfy({ $0.name != "error" }), items.filter({ $0.name == "code" }).count == 1,
            let code = Wire.string(items.first(where: { $0.name == "code" })?.value)
        else {
            throw Issue("Authorization was not completed. Try again.")
        }
        try await login(path, values: ["code": code, "codeVerifier": verifier, "redirectUri": redirect], provider: "x")
    }
    private func xState(in url: URL) -> String? {
        guard let scheme = Settings.value("scheme"), let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
            parts.scheme?.lowercased() == scheme.lowercased(), parts.host == "oauth", parts.path == "/x",
            parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil else { return nil }
        let states = (parts.queryItems ?? []).filter { $0.name == "state" }
        return states.count == 1 ? Wire.string(states[0].value) : nil
    }
    private func finishX(_ result: Result<URL, Error>, state: String) {
        guard let callback = xCallback, callback.state == state else { return }
        xCallback = nil
        webSession = nil
        callback.continuation.resume(with: result)
    }
    func sendCode(email: String, register: Bool) async throws {
        guard let package = Wire.string(Bundle.main.bundleIdentifier) else { throw Issue.setup }
        guard let path = try? Settings.route("emailSend") else { throw emailUnavailable }
        let result = try await API().call(
            path, "POST",
            body: [
                "email": email, "purpose": register ? "register" : "login",
                "source": "ios", "packageName": package,
            ])
        if Wire.strictBool(result) == false { throw Issue("The request failed. Try again.") }
    }
    func email(_ email: String, code: String, register: Bool) async throws {
        guard let path = try? Settings.route(register ? "emailRegister" : "emailLogin") else { throw emailUnavailable }
        try await login(
            path,
            values: ["email": email, "code": code], provider: "email", registered: register)
    }
    private var emailUnavailable: Issue {
        Issue("Email sign-in is unavailable. Choose another sign-in method.")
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
            || (e.domain == ASWebAuthenticationSessionError.errorDomain
                && e.code == ASWebAuthenticationSessionError.canceledLogin.rawValue)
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
