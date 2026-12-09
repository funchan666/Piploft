import AuthenticationServices
import SwiftUI

@main
enum BillowLaunch {
    @MainActor static func main() {
        AppLanguage.applyToNativeControls()
        PiploftApp.main()
    }
}

struct PiploftApp: App {
    @UIApplicationDelegateAdaptor(BackgroundSessions.self) private var background
    @StateObject private var identity = Identity()
    @AppStorage(AppLanguage.preferenceKey) private var language = AppLanguage.defaultCode
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            Group {
                if let api = identity.api, let session = api.session {
                    WorkspaceRoot(api: api).id(session.id)
                } else {
                    LoginScreen()
                }
            }
            .environmentObject(identity)
            .environment(\.locale, AppLanguage.locale(for: language))
            .environment(
                \.layoutDirection,
                AppLanguage.resolvedCode(language).hasPrefix("ar")
                    ? .rightToLeft : .leftToRight
            )
            .background(WindowProbe { identity.window = $0 }.allowsHitTesting(false))
            .tint(.brand)
            .onChange(of: language) { _, next in AppLanguage.applyToNativeControls(next) }
            .onOpenURL { identity.accept($0) }
            .onChange(of: phase, initial: true) { _, phase in
                if phase == .active { Task { await identity.checkValidity() } }
            }
        }
    }
}

struct LoginScreen: View {
    @EnvironmentObject private var identity: Identity
    @Environment(\.authorizationController) private var authorizationController
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .largeTitle) private var introductionTitleSize: CGFloat = 62
    @ScaledMetric(relativeTo: .body) private var providerFontSize: CGFloat = 20.5
    @State private var emailForm = false
    @State private var registering = false
    @State private var email = ""
    @State private var code = ""
    private enum EmailStep { case address, code }
    @State private var emailStep = EmailStep.address
    @State private var fieldError: String?
    @State private var resentCode = false
    @State private var agreed = false
    @State private var agreementRequest: UUID?
    @AccessibilityFocusState private var agreementFocused: Bool
    @State private var policy: AccountPolicy?
    private enum Field { case email, code }
    @FocusState private var focus: Field?
    private var address: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var proof: String { code.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool { address.range(of: "^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", options: .regularExpression) != nil }
    private var sendingCode: Bool { identity.activity == .sendCode }
    private var verifyingEmail: Bool { identity.activity == .signIn(.email) }

    var body: some View {
        ScrollViewReader { scroll in
            ZStack {
                backdrop
                if emailForm {
                    emailPage
                } else {
                    landingPage
                }
            }
            .onChange(of: agreementRequest) { _, request in
                guard request != nil else { return }
                scroll.scrollTo("login-agreement", anchor: .center)
                agreementFocused = true
            }
        }
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .fullScreenCover(item: $policy) { document in
            WebPage(title: document.title, url: document.url) { policy = nil }
        }
        .onChange(of: identity.message) { _, message in
            if let message { UIAccessibility.post(notification: .announcement, argument: message) }
        }
        .onChange(of: address) { _, _ in
            code = ""
            fieldError = nil
            resentCode = false
            identity.message = nil
        }
        .onChange(of: code) { _, _ in
            fieldError = nil
            if !code.isEmpty { resentCode = false }
            identity.message = nil
        }
    }
    private var backdrop: some View {
        GeometryReader { screen in
            Image("GlassCover")
                .resizable().scaledToFill()
                .frame(width: screen.size.width, height: screen.size.height).clipped()
                .overlay {
                    LinearGradient(stops: [
                        .init(color: .clear, location: 0.38),
                        .init(color: .black.opacity(0.18), location: 0.60),
                        .init(color: .black.opacity(0.52), location: 1)
                    ], startPoint: .top, endPoint: .bottom)
                }
                .overlay { if emailForm { Color.black.opacity(0.28) } }
        }
        .ignoresSafeArea().allowsHitTesting(false).accessibilityHidden(true)
    }

    private var landingPage: some View {
        GeometryReader { geometry in
            let margins = geometry.billowContentMargins
            let leading = max(28, margins.leading)
            let trailing = max(28, margins.trailing)
            let usesColumns = geometry.size.width - leading - trailing >= 650 && !dynamicTypeSize.isAccessibilitySize
            let verticalInset = usesColumns || dynamicTypeSize.isAccessibilitySize
                ? 24 : min(88, max(24, (geometry.size.height - 480) * 0.25))
            let layout = usesColumns
                ? AnyLayout(HStackLayout(alignment: .center, spacing: 40))
                : AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            ScrollView {
                layout {
                    introduction.frame(maxWidth: .infinity, alignment: .leading)
                    if !usesColumns { Spacer(minLength: 36) }
                    signInActions.frame(maxWidth: usesColumns ? 390 : .infinity)
                }
                .frame(maxWidth: usesColumns ? 940 : 410,
                       minHeight: max(0, geometry.size.height - 2 * verticalInset))
                .padding(.vertical, verticalInset)
                .padding(.leading, leading).padding(.trailing, trailing)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var introduction: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: L("A place for your files."))
                .font(dynamicTypeSize.isAccessibilitySize
                      ? .system(.largeTitle, design: .serif, weight: .medium)
                      : .system(size: introductionTitleSize, weight: .medium, design: .serif))
                .tracking(-1.5).fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: L("Save shared files and resume videos where you left off."))
                .font(.body).foregroundStyle(.white.opacity(0.90))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : 252, alignment: .leading)
        }
    }

    private var emailPage: some View {
        Column(width: 440, spacing: 20, canvas: .clear, dismissKeyboard: { focus = nil }) {
            Button(action: goBackFromEmail) {
                HStack(spacing: 7) {
                    Glyph(name: "Back", size: 13)
                    Text(verbatim: L("Back")).font(.subheadline.weight(.semibold))
                }.padding(.horizontal, 14).frame(minHeight: 44).foregroundStyle(.white)
                    .controlGlass(in: Capsule(), interactive: true)
            }.buttonStyle(SignInPressStyle())

            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: emailHeading)
                    .font(.system(.largeTitle, design: .serif, weight: .semibold))
                    .foregroundStyle(.white).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: emailInstructions)
                    .font(.body).foregroundStyle(.white).fixedSize(horizontal: false, vertical: true)
            }.padding(.top, 6)
            emailCard
            if emailStep == .address {
                Button {
                    registering.toggle()
                    resetCodeEntry()
                } label: {
                    Text(verbatim: L(registering ? "Already have an account? Sign in" : "New here? Create an account"))
                        .font(.subheadline.weight(.semibold)).underline().foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(identity.working)
            }
        }
        .accessibilityAction(.escape) { goBackFromEmail() }
    }

    private var emailHeading: String {
        if emailStep == .code { return L("Enter your code") }
        return L(registering ? "Create an account" : "Continue with email")
    }

    private var emailInstructions: String {
        if emailStep == .code {
            return String(format: L("Enter the one-time code for %@."), locale: appLocale, "\u{2068}\(address)\u{2069}")
        }
        return L(registering
            ? "We’ll email you a code to verify your address."
            : "We’ll email you a one-time code to sign in.")
    }

    private var signInActions: some View {
        VStack(alignment: .leading, spacing: 12) {
            errorNotice
            providers.disabled(identity.working)
            agreementRow(onCover: true)
        }
    }
    @ViewBuilder private var errorNotice: some View {
        if let message = identity.message {
            Text(verbatim: message).font(.callout.weight(.medium)).foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16).padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .controlGlass(in: RoundedRectangle(cornerRadius: 16), tint: .black.opacity(0.45))
        }
    }
    private var providers: some View {
        LoginButtonColumn(spacing: 10) {
            providerButton(.apple) {
                performAfterAgreement(.signIn(.apple)) { try await identity.apple(using: authorizationController) }
            }
            providerButton(.google) {
                performAfterAgreement(.signIn(.google)) { try await identity.google() }
            }
            providerButton(.x) {
                performAfterAgreement(.signIn(.x)) { try await identity.x() }
            }
            providerButton(.email) {
                identity.message = nil
                emailForm = true
            }
        }
    }

    private func providerButton(_ method: SignInMethod, action: @escaping () -> Void) -> some View {
        let rowHeight = max(48, (providerFontSize * 2.33).rounded())
        let columnWidth = min(rowHeight, 72)
        let markSize = min(providerFontSize, 29)
        let light = method == .apple || method == .google
        let signingIn = identity.activity == .signIn(method)
        let sending = method == .email && sendingCode
        let ink: Color = light ? .black : .white
        return Button(action: action) {
            HStack(spacing: 2) {
                Group {
                    switch method {
                    case .apple:
                        Image("AppleProvider").renderingMode(.original).resizable().scaledToFit().blendMode(.multiply)
                    case .google:
                        Image("GoogleProvider").renderingMode(.original).resizable().scaledToFit()
                            .frame(width: markSize, height: markSize)
                    case .x:
                        Image("XProvider").resizable().scaledToFit().frame(width: markSize, height: markSize)
                    case .email:
                        Glyph(name: "Back", size: markSize * 0.78, forward: true)
                    }
                }
                .frame(width: columnWidth, height: columnWidth).accessibilityHidden(true)
                Text(verbatim: method.title)
                    .font(.system(size: providerFontSize, weight: .medium))
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, 12).padding(.trailing, 42)
            .frame(maxWidth: .infinity, minHeight: rowHeight, maxHeight: .infinity)
            .foregroundStyle(ink)
            .background {
                if method == .email {
                    Capsule().fill(.clear).controlGlass(in: Capsule(), interactive: true)
                } else {
                    Capsule().fill(light ? Color.white : .black)
                        .overlay { if method == .x { Capsule().strokeBorder(.white.opacity(0.52)) } }
                }
            }
            .clipShape(Capsule()).contentShape(Capsule())
            .overlay(alignment: .trailing) {
                if signingIn || sending {
                    ProgressView().controlSize(.small).tint(ink)
                        .padding(.trailing, 16).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
        }
        .buttonStyle(SignInPressStyle())
        .accessibilityLabel(Text(verbatim: method.title))
        .accessibilityValue(Text(verbatim: signingIn ? L("Signing in…") : (sending ? L("Sending code…") : "")))
    }
    private var emailCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: L(emailStep == .address ? "Email address" : "Verification code"))
                    .font(.headline).foregroundStyle(Color.ink)
                emailInput
                if let message = fieldError ?? identity.message {
                    Text(verbatim: message).font(.subheadline.weight(.medium)).foregroundStyle(Color.ember)
                        .fixedSize(horizontal: false, vertical: true)
                } else if resentCode {
                    Text(verbatim: L("A new code was sent.")).font(.subheadline).foregroundStyle(Color.secondaryInk)
                }
            }
            agreementRow(onCover: false)
            Button(action: submitEmailStep) {
                Text(verbatim: emailActionTitle)
            }.buttonStyle(LoftButton(primary: true, isLoading: verifyingEmail || (emailStep == .address && sendingCode)))
                .disabled(identity.working)
            Button {
                if emailStep == .address {
                    guard validateAddress() else { return }
                    enterCode()
                } else {
                    sendVerificationCode()
                }
            } label: {
                Text(verbatim: emailAlternateActionTitle)
                    .font(.subheadline.weight(.semibold)).underline().foregroundStyle(Color.actionFill)
                    .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(identity.working)
        }
        .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        .background { RoundedRectangle(cornerRadius: 22).fill(Color.surface).allowsHitTesting(false) }
        .environment(\.colorScheme, .light)
    }

    private var emailInput: some View {
        Group {
            if emailStep == .address {
                TextField("", text: $email, prompt: Text(verbatim: "you@example.com").foregroundColor(.secondaryInk))
                    .keyboardType(.emailAddress).textContentType(.emailAddress)
                    .focused($focus, equals: .email).submitLabel(.go)
                    .accessibilityLabel(Text(verbatim: L("Email address")))
            } else {
                TextField("", text: $code, prompt: Text(verbatim: L("Enter code")).foregroundColor(.secondaryInk))
                    .keyboardType(.asciiCapable).textContentType(.oneTimeCode)
                    .focused($focus, equals: .code).submitLabel(.done)
                    .accessibilityLabel(Text(verbatim: L("Verification code")))
            }
        }
        .textFieldStyle(.plain).textInputAutocapitalization(.never).autocorrectionDisabled()
        .font(.body.weight(.medium)).foregroundStyle(Color.ink).tint(.actionFill)
        .onSubmit(submitEmailStep).disabled(identity.working)
        .padding(.horizontal, 14).padding(.vertical, 12).frame(minHeight: 54)
        .background(Color.insetSurface, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12).strokeBorder(
                fieldError != nil ? Color.ember : (focus == nil ? Color.secondaryInk : .actionFill),
                lineWidth: focus == nil ? 1 : 2
            ).allowsHitTesting(false)
        }
    }

    private var emailActionTitle: String {
        if emailStep == .address { return L(sendingCode ? "Sending code…" : "Send code") }
        if verifyingEmail { return L("Signing in…") }
        return L(registering ? "Create an account" : "Sign in")
    }

    private var emailAlternateActionTitle: String {
        if emailStep == .address { return L("I already have a code") }
        return L(sendingCode ? "Sending code…" : "Send a new code")
    }

    private func submitEmailStep() {
        guard !identity.working else { return }
        if emailStep == .address { sendVerificationCode() } else { verify() }
    }

    private func validateAddress() -> Bool {
        guard valid else {
            fieldError = L("Enter a valid email address.")
            focus = .email
            UIAccessibility.post(notification: .announcement, argument: fieldError)
            return false
        }
        fieldError = nil
        return true
    }

    private func sendVerificationCode() {
        guard validateAddress() else { return }
        let requested = address
        let mode = registering
        let step = emailStep
        performAfterAgreement(.sendCode) {
            try await identity.sendCode(email: requested, register: mode)
            guard emailForm, requested == address, mode == registering, step == emailStep else { return }
            enterCode()
            if step == .code {
                resentCode = true
                UIAccessibility.post(notification: .announcement, argument: L("A new code was sent."))
            }
        }
    }

    private func enterCode() {
        identity.message = nil
        fieldError = nil
        code = ""
        emailStep = .code
        focus = .code
    }

    private func resetCodeEntry() {
        emailStep = .address
        code = ""
        resentCode = false
        fieldError = nil
        identity.message = nil
    }

    private func goBackFromEmail() {
        if emailStep == .code {
            resetCodeEntry()
            focus = .email
        } else {
            focus = nil
            resetCodeEntry()
            emailForm = false
        }
    }

    private func verify() {
        guard valid, !proof.isEmpty else {
            fieldError = L("Enter the code from your email.")
            focus = .code
            UIAccessibility.post(notification: .announcement, argument: fieldError)
            return
        }
        let requested = address
        let entered = proof
        let mode = registering
        fieldError = nil
        focus = nil
        performAfterAgreement(.signIn(.email)) { try await identity.email(requested, code: entered, register: mode) }
    }

    private func performAfterAgreement(_ activity: Identity.Activity, _ operation: @escaping () async throws -> Void) {
        guard !identity.working else { return }
        guard agreed else {
            focus = nil
            identity.message = nil
            agreementRequest = UUID()
            UIAccessibility.post(notification: .announcement, argument: String(agreementCopy.characters))
            return
        }
        identity.perform(activity, operation)
    }

    private var agreementCopy: AttributedString {
        let label = agreementRequest != nil
            ? L("To continue, agree to the [Terms of Use](billow-policy://terms) and [Privacy Policy](billow-policy://privacy).")
            : L("I agree to the [Terms of Use](billow-policy://terms) and [Privacy Policy](billow-policy://privacy).")
        var copy = (try? AttributedString(markdown: label, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(label)
        let links = copy.runs.filter { $0.link != nil }.map(\.range)
        for range in links { copy[range].underlineStyle = .single }
        return copy
    }

    private func agreementRow(onCover: Bool) -> some View {
        HStack(alignment: .center, spacing: 4) {
            Button {
                agreed.toggle()
                agreementRequest = nil
            } label: {
                CheckField(selected: agreed).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: L("Agree to the Terms of Use and Privacy Policy")))
            .accessibilityValue(Text(verbatim: L(agreed ? "Selected" : "Not selected")))
            .accessibilityAddTraits(agreed ? .isSelected : [])
            .accessibilityFocused($agreementFocused)

            Text(agreementCopy).font(.subheadline.weight(.medium))
                .foregroundStyle(onCover ? Color.white : (agreementRequest != nil ? .ember : .ink))
                .tint(onCover ? .white : .actionFill)
                .fixedSize(horizontal: false, vertical: true)
                .environment(\.openURL, OpenURLAction { url in
                    guard url.scheme == "billow-policy", let host = url.host,
                          let document = AccountPolicy(rawValue: host) else { return .discarded }
                    focus = nil
                    policy = document
                    return .handled
                })
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .id("login-agreement")
        .disabled(identity.working)
    }
}

private extension SignInMethod {
    var title: String {
        switch self {
        case .apple: L("Sign in with Apple")
        case .google: L("Sign in with Google")
        case .x: L("Sign in with X")
        case .email: L("Sign in with email")
        }
    }
}

private struct SignInPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.overlay {
            Capsule().fill(.gray.opacity(configuration.isPressed ? 0.18 : 0))
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

// All four targets take the height required by the longest localized label.
private struct LoginButtonColumn: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        let row = ProposedViewSize(width: width, height: nil)
        let height = subviews.map { $0.sizeThatFits(row).height }.max() ?? 0
        return CGSize(width: width, height: height * CGFloat(subviews.count) + spacing * CGFloat(max(0, subviews.count - 1)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let height = (bounds.height - spacing * CGFloat(subviews.count - 1)) / CGFloat(subviews.count)
        let row = ProposedViewSize(width: bounds.width, height: height)
        for (index, subview) in subviews.enumerated() {
            subview.place(at: CGPoint(x: bounds.midX, y: bounds.minY + CGFloat(index) * (height + spacing)),
                anchor: .top, proposal: row)
        }
    }
}

struct WorkspaceRoot: View {
    @StateObject private var desk: Desk
    @AppStorage(AppLanguage.preferenceKey) private var language = AppLanguage.defaultCode
    @EnvironmentObject private var identity: Identity
    @Environment(\.scenePhase) private var phase
    init(api: API) { _desk = StateObject(wrappedValue: Desk(api)) }
    var body: some View {
        DeskSurface().id(language).environmentObject(desk).environmentObject(desk.drive).environmentObject(desk.device)
            .environmentObject(desk.shop).environmentObject(desk.ads)
            .task { await desk.start(identity) }
            .onChange(of: phase) { _, p in if p == .active { Task { await desk.foreground() } } }
            .onChange(of: identity.incoming) { _, v in if let v { desk.receive(v, identity: identity) } }
            .onChange(of: desk.busy) { _, b in if !b, let v = identity.incoming { desk.receive(v, identity: identity) }
            }
            .onChange(of: desk.shop.busy) { _, b in
                if !b, let v = identity.incoming { desk.receive(v, identity: identity) }
            }
    }
}
struct DeskSurface: View {
    @EnvironmentObject var identity: Identity
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    @EnvironmentObject var shop: Subscriptions
    @EnvironmentObject var ads: Advertising
    @State private var didShowNotice = false
    @State private var dockHeight: CGFloat = 0
    var body: some View {
        ZStack {
            ZStack {
                stack(.home, path: $desk.home) { HomeScreen() }
                stack(.files, path: $desk.files) { FilesScreen() }
                stack(.organize, path: $desk.organizePath) { OrganizeScreen() }
                stack(.transfers, path: $desk.transfers) { TransfersScreen() }
                stack(.profile, path: $desk.profile) { ProfileScreen() }
            }
            .environment(\.dockClearance, desk.currentPage == nil ? dockHeight : 0)
            .overlay(alignment: .bottom) {
                if desk.currentPage == nil {
                    DriveDock(selection: $desk.tab) {
                        if desk.currentPage == nil { desk.push(.search) }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { dockHeight = $0 }
                }
            }.disabled(desk.panel != nil || desk.busy).accessibilityHidden(desk.panel != nil)
            if let panel = desk.panel { PanelHost(panel: panel).accessibilityAddTraits(.isModal) }
            if desk.busy && desk.panel == nil {
                Color.black.opacity(0.12).ignoresSafeArea()
                ProgressMessage(line: drive.saveProgress ?? L("Working…"))
                    .padding(.horizontal, 20).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 340).background(Color.surface, in: RoundedRectangle(cornerRadius: 16))
                    .padding(.horizontal, 16)
            }
        }.foregroundStyle(Color.ink).background { Color.paper.ignoresSafeArea(.container) }
            .overlay(alignment: .top) {
                if let note = desk.notice {
                    ViewThatFits(in: .vertical) {
                        noticeBar(note).fixedSize(horizontal: false, vertical: true)
                        ScrollView { noticeBar(note) }.frame(maxHeight: 150)
                    }.frame(maxWidth: 660).padding(.horizontal, 14).protectedBar(atTop: true)
                }
            }
            .onChange(of: desk.notice) { _, v in didShowNotice = v == L("Saved to your drive.") }
            .onChange(of: desk.currentPage) { _, page in if page == nil { desk.checkGuide() } }
            .onChange(of: desk.panel == nil) { _, closed in if closed { desk.checkGuide() } }
            .onChange(of: desk.busy) { _, busy in if !busy { desk.checkGuide() } }
            .onChange(of: drive.member) { _, member in
                if member == true { ads.clearPending() }
                desk.checkGuide()
            }
            .onChange(of: ads.busy) { _, busy in if !busy { desk.checkGuide() } }
            .onChange(of: shop.busy) { _, busy in
                if !busy, let value = identity.incoming { desk.receive(value, identity: identity) }
                if !busy { desk.checkGuide() }
            }
            .fullScreenCover(item: $desk.media, onDismiss: { desk.mediaClosed(); desk.checkGuide() }) { route in
                MediaScreen(route: route).environmentObject(desk).environmentObject(desk.drive)
            }
    }
    private func noticeBar(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(verbatim: text).font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
            TextAction(L("Done")) {
                desk.notice = nil
                if didShowNotice {
                    didShowNotice = false
                    desk.afterMilestone()
                }
            }
        }.padding(.horizontal, 14).padding(.vertical, 4).foregroundStyle(Color.ink)
            .background(Color.surface, in: RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Color.hairline) }
    }
    private func stack<Content: View>(_ tab: ShelfTab, path: Binding<[Page]>, @ViewBuilder root: () -> Content)
        -> some View
    {
        let navigation = Binding<[Page]>(
            get: { path.wrappedValue },
            set: { next in
                let leavingPlans = tab == desk.tab && path.wrappedValue.last == .plans && !next.contains(.plans)
                if leavingPlans && shop.busy { return }
                path.wrappedValue = next
                if leavingPlans { desk.didLeavePlans() }
            })
        return NavigationStack(path: navigation) {
            root().toolbar(.hidden, for: .navigationBar).navigationDestination(for: Page.self) { page in
                Group {
                    switch page {
                    case .search: SearchScreen()
                    case .plans: PlansScreen()
                    case .share(let code, let folder): ShareScreen(code: code, folder: folder)
                    case .cloud(let parent, let name): CloudScreen(parent: parent, title: name)
                    case .local: LocalScreen()
                    case .history(let watch): HistoryScreen(watch: watch)
                    case .storage(let list): StorageListScreen(list: list)
                    case .addInboxLink: AddInboxLinkScreen()
                    case .profileSettings(let group): ProfileSettingsScreen(group: group)
                    }
                }.navigationBarBackButtonHidden(true).toolbar(.hidden, for: .navigationBar)
            }
        }.opacity(desk.tab == tab ? 1 : 0).allowsHitTesting(desk.tab == tab).accessibilityHidden(desk.tab != tab)
            .zIndex(desk.tab == tab ? 1 : 0)
    }
}

private struct DriveDock: View {
    @Binding var selection: ShelfTab
    let search: () -> Void
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.dynamicTypeSize) private var type

    init(selection: Binding<ShelfTab>, search: @escaping () -> Void) {
        self._selection = selection
        self.search = search
    }

    var body: some View {
        Group {
            if #available(iOS 26.0, *), !reduceTransparency {
                GlassEffectContainer(spacing: 7) { controls }
            } else {
                controls
            }
        }
        .frame(maxWidth: 500).padding(.horizontal, 12).padding(.vertical, 6).protectedBar()
    }

    private var controls: some View {
        HStack(spacing: 10) {
            ViewThatFits(in: .horizontal) {
                DockTabs(selection: $selection, showAllNames: type.isAccessibilitySize)
                    .fixedSize(horizontal: true, vertical: true)
                if !type.isAccessibilitySize {
                    DockTabs(selection: $selection, showAllNames: false, showSelectedName: false)
                        .fixedSize(horizontal: true, vertical: true)
                }
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        DockTabs(selection: $selection, showAllNames: type.isAccessibilitySize)
                    }
                    .onAppear { proxy.scrollTo(selection, anchor: .center) }
                    .onChange(of: selection) { _, tab in proxy.scrollTo(tab, anchor: .center) }
                }.fixedSize(horizontal: false, vertical: true)
            }
            .controlGlass(in: Capsule())
            .accessibilityElement(children: .contain).accessibilityAddTraits(.isTabBar)
            Button(action: search) {
                Glyph(name: "Search", size: 23)
                    .frame(width: 53, height: 53).foregroundStyle(Color.brand).contentShape(Circle())
                    .controlGlass(in: Circle(), interactive: true, tint: Color.brand.opacity(0.12))
            }
            .buttonStyle(.plain).accessibilityLabel(Text(verbatim: L("Search")))
            .accessibilityShowsLargeContentViewer { Text(verbatim: L("Search")) }
        }
    }
}

private struct DockTabs: View {
    @Binding var selection: ShelfTab
    let showAllNames: Bool
    let showSelectedName: Bool
    @Namespace private var indicator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(selection: Binding<ShelfTab>, showAllNames: Bool, showSelectedName: Bool = true) {
        self._selection = selection
        self.showAllNames = showAllNames
        self.showSelectedName = showSelectedName
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(ShelfTab.allCases, id: \.self) { tab in
                let active = tab == selection
                let named = showAllNames || (active && showSelectedName)
                Button {
                    selection = tab
                } label: {
                    HStack(spacing: 7) {
                        Glyph(name: tab.art, size: 23)
                        if named {
                            Text(verbatim: tab.label).font(.subheadline.weight(.semibold))
                                .fixedSize(horizontal: true, vertical: true)
                        }
                    }
                    .padding(.horizontal, named ? 12 : 6).padding(.vertical, 6)
                    .padding(.top, active ? 4 : 0)
                    .frame(minWidth: active && !named ? 56 : 44, minHeight: 44)
                    .foregroundStyle(active ? Color.actionLabel : .ink)
                    .background {
                        if active {
                            IndexTabFace(color: .actionFill).padding(.vertical, 2).padding(.horizontal, 2)
                                .matchedGeometryEffect(id: "tab", in: indicator)
                        }
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain).id(tab)
                .accessibilityLabel(Text(verbatim: tab.label)).accessibilityAddTraits(active ? .isSelected : [])
                .accessibilityShowsLargeContentViewer { Text(verbatim: tab.label) }
            }
        }
        .padding(5)
        .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.86), value: selection)
    }
}
