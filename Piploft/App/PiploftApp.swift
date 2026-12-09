import AuthenticationServices
import GoogleSignInSwift
import SwiftUI

@main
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
                (language.isEmpty ? Bundle.main.preferredLocalizations.first : language)?.hasPrefix("ar") == true
                    ? .rightToLeft : .leftToRight
            )
            .background(WindowProbe { identity.window = $0 }.allowsHitTesting(false))
            .tint(.brand)
            .onOpenURL { identity.accept($0) }
            .onChange(of: phase, initial: true) { _, phase in
                if phase == .active { Task { await identity.checkValidity() } }
            }
        }
    }
}

struct LoginScreen: View {
    @EnvironmentObject private var identity: Identity
    @Environment(\.colorScheme) private var scheme
    @State private var emailForm = false
    @State private var registering = false
    @State private var email = ""
    @State private var code = ""
    @State private var sent: String?
    @State private var sendingCode = false
    @FocusState private var focus: Int?
    private var address: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var proof: String { code.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool { address.range(of: "^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", options: .regularExpression) != nil }

    var body: some View {
        Column(width: 428, spacing: 0) {
            Wordmark().padding(.top, 8)
            VStack(alignment: .leading, spacing: 10) {
                Text(
                    verbatim: L(
                        emailForm ? (registering ? "Create an account" : "Sign in with email") : "Sign in to your drive"
                    )
                )
                .font(.largeTitle.weight(.bold)).tracking(-1.2).accessibilityAddTraits(.isHeader)
                Text(
                    verbatim: L(
                        emailForm
                            ? "Verify your email to access your drive." : "Access your saved files and watch history.")
                )
                .font(.body).foregroundStyle(Color.secondaryInk)
            }.padding(.top, emailForm ? 26 : 48).padding(.bottom, 30)
            Group {
                if emailForm { emailFields } else { providers }
            }.disabled(identity.working)
            if identity.working { ProgressMessage(line: L(sendingCode ? "Sending code…" : "Signing in…")) }
            if let message = identity.message {
                Text(verbatim: message).font(.callout).foregroundStyle(Color.ember).padding(.top, 14)
            }
        }.onChange(of: address) { _, _ in
            code = ""
            sent = nil
            identity.message = nil
        }
    }
    private var providers: some View {
        VStack(spacing: 12) {
            SignInWithAppleButton(
                .continue, onRequest: { identity.prepareApple($0) },
                onCompletion: { result in Task { await identity.finishApple(result) } }
            ).signInWithAppleButtonStyle(scheme == .dark ? .white : .black)
                .frame(height: 52).clipShape(RoundedRectangle(cornerRadius: 10))
            GoogleSignInButton(scheme: scheme == .dark ? .dark : .light, style: .wide) {
                identity.perform { try await identity.google() }
            }.frame(maxWidth: .infinity, minHeight: 48)
            VStack(spacing: 0) {
                RuleButton(title: L("Continue with X")) { identity.perform { try await identity.x() } }
                RuleButton(title: L("Continue with email")) {
                    emailForm = true
                    identity.message = nil
                    focus = 1
                }
            }.padding(.top, 12)
        }
    }
    private var emailFields: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: L("Email address")).font(.subheadline.weight(.semibold))
                TextField("", text: $email, prompt: Text(verbatim: "name@example.com"))
                    .keyboardType(.emailAddress).textContentType(.emailAddress)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().focused($focus, equals: 1)
                    .submitLabel(.next).onSubmit { focus = 2 }.fieldSurface(focused: focus == 1)
                    .accessibilityLabel(Text(verbatim: L("Email address")))
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: L("Verification code")).font(.subheadline.weight(.semibold))
                HStack(spacing: 12) {
                    TextField("", text: $code).keyboardType(.asciiCapable).textContentType(.oneTimeCode)
                        .focused($focus, equals: 2).submitLabel(.done).onSubmit { verify() }
                        .accessibilityLabel(Text(verbatim: L("Verification code")))
                    TextAction(L(sent == address ? "Send again" : "Send code")) {
                        let requested = address
                        let mode = registering
                        identity.perform {
                            sendingCode = true
                            defer { sendingCode = false }
                            try await identity.sendCode(email: requested, register: mode)
                            if requested == address && mode == registering {
                                sent = requested
                                focus = 2
                            }
                        }
                    }.disabled(!valid)
                }.fieldSurface(focused: focus == 2)
                if let sent, sent == address {
                    Text(verbatim: L("Code sent to") + " " + sent).font(.caption).foregroundStyle(Color.secondaryInk)
                }
            }
            Button(L(registering ? "Verify and register" : "Verify and sign in")) { verify() }
                .buttonStyle(LoftButton(primary: true)).disabled(!valid || proof.isEmpty)
            RuleButton(title: L(registering ? "I already have an account" : "Create an account")) {
                registering.toggle()
                code = ""
                sent = nil
                identity.message = nil
            }
            TextAction(L("Other sign-in methods")) {
                emailForm = false
                code = ""
                sent = nil
                identity.message = nil
                focus = nil
            }
        }
    }
    private func verify() {
        guard valid, !proof.isEmpty else { return }
        let requested = address
        let entered = proof
        let mode = registering
        focus = nil
        identity.perform { try await identity.email(requested, code: entered, register: mode) }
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
    var body: some View {
        ZStack {
            ZStack {
                stack(.home, path: $desk.home) { HomeScreen() }
                stack(.files, path: $desk.files) { FilesScreen() }
                stack(.organize, path: $desk.organizePath) { OrganizeScreen() }
                stack(.transfers, path: $desk.transfers) { TransfersScreen() }
                stack(.profile, path: $desk.profile) { ProfileScreen() }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if desk.currentPage == nil {
                    DriveDock(selection: $desk.tab) {
                        if desk.currentPage == nil { desk.push(.search) }
                    }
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
        }.foregroundStyle(Color.ink).background(Color.paper)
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
        NavigationStack(path: path) {
            root().toolbar(.hidden, for: .navigationBar).navigationDestination(for: Page.self) { page in
                Group {
                    switch page {
                    case .search: SearchScreen()
                    case .share(let code, let folder): ShareScreen(code: code, folder: folder)
                    case .cloud(let parent, let name): CloudScreen(parent: parent, title: name)
                    case .local: LocalScreen()
                    case .history(let watch): HistoryScreen(watch: watch)
                    case .storage(let list): StorageListScreen(list: list)
                    case .addInboxLink: AddInboxLinkScreen()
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
