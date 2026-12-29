import AuthenticationServices
import SwiftUI

@main
enum BillowLaunch {
    @MainActor static func main() {
        // Carry existing preferences forward before SwiftUI reads @AppStorage.
        let defaults = UserDefaults.standard
        for suffix in ["language", "grid", "rate", "loop"] {
            let key = "billow." + suffix
            if defaults.object(forKey: key) == nil, let previous = defaults.object(forKey: "piploft." + suffix) {
                defaults.set(previous, forKey: key)
            }
        }
        let language = AppLanguage.selection
        if !language.isEmpty && !AppLanguage.supported.contains(language) {
            defaults.set(AppLanguage.defaultCode, forKey: AppLanguage.preferenceKey)
        }
        AppLanguage.applyToNativeControls()
        BillowApp.main()
    }
}

struct BillowApp: App {
    @UIApplicationDelegateAdaptor(BackgroundSessions.self) private var background
    @StateObject private var identity = Identity()
    @AppStorage(AppLanguage.preferenceKey) private var language = AppLanguage.defaultCode
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            Group {
                if let api = identity.api, let session = api.session {
                    WorkspaceRoot(api: api).id(session.id)
                } else if let phase = identity.accountRemovalPhase {
                    AccountDeletedScreen(cleanupPending: phase == .cleanupPending)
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
            .onReceive(NotificationCenter.default.publisher(for: ASAuthorizationAppleIDProvider.credentialRevokedNotification)) { _ in
                guard identity.api?.session?.provider == "apple" else { return }
                Task { await identity.checkValidity() }
            }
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
    @ScaledMetric(relativeTo: .largeTitle) private var introductionTitleSize: CGFloat = 50
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var introduced = false
    @ScaledMetric(relativeTo: .body) private var providerFontSize: CGFloat = 20.5
    @State private var agreed = false
    @State private var agreementRequest: UUID?
    @AccessibilityFocusState private var agreementFocused: Bool
    @State private var policy: AccountPolicy?
    var body: some View {
        ScrollViewReader { scroll in
            ZStack {
                BillowBackdrop(intensity: 0.1)
                if identity.activity == .restoring && identity.message == nil {
                    VStack(spacing: 16) {
                        Image(decorative: "Mark").resizable().scaledToFit().frame(width: 78, height: 78)
                        Text(verbatim: "Billow").font(.system(.largeTitle, design: .serif, weight: .semibold))
                        LoadingGlyph().accessibilityLabel(Text(verbatim: L("Signing in…")))
                    }
                } else { landingPage }
            }
            .onChange(of: agreementRequest) { _, request in
                guard request != nil else { return }
                scroll.scrollTo("login-agreement", anchor: .top)
                agreementFocused = true
            }
            .onChange(of: identity.message, initial: true) { _, message in
                guard let message else { return }
                scroll.scrollTo("login-error", anchor: .top)
                UIAccessibility.post(notification: .announcement, argument: message)
            }
        }
        .foregroundStyle(Color.ink)
        .onAppear { introduced = true }
        .sensoryFeedback(.warning, trigger: agreementRequest) { _, next in next != nil }
        .fullScreenCover(item: $policy) { document in
            WebPage(title: document.title, url: document.url) { policy = nil }
        }
    }
    private var landingPage: some View {
        GeometryReader { geometry in
            let margins = geometry.billowContentMargins
            let compact = geometry.size.width - margins.leading - margins.trailing < 360
            let gutter: CGFloat = compact ? 16 : 20
            let leading = max(gutter, margins.leading)
            let trailing = max(gutter, margins.trailing)
            let usesColumns = geometry.size.width - leading - trailing >= 650 && !dynamicTypeSize.isAccessibilitySize
            let spacing = min(44, max(20, geometry.size.height * 0.05))
            let layout = usesColumns
                ? AnyLayout(HStackLayout(alignment: .center, spacing: 40))
                : AnyLayout(VStackLayout(alignment: .leading, spacing: spacing))
            ScrollView {
                layout {
                    introduction(height: geometry.size.height, wide: usesColumns)
                    signInActions
                        .padding(.horizontal, compact ? 12 : 16)
                        .padding(.top, 16).padding(.bottom, 12)
                        .frame(maxWidth: usesColumns ? 420 : .infinity)
                        .billowFrost(radius: 24)
                }
                .frame(maxWidth: usesColumns ? 940 : (dynamicTypeSize.isAccessibilitySize ? 520 : 410),
                       minHeight: max(0, geometry.size.height - 32))
                .padding(.vertical, 16)
                .padding(.leading, leading).padding(.trailing, trailing)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private func introduction(height: CGFloat, wide: Bool) -> some View {
        let small = dynamicTypeSize.isAccessibilitySize || height < 560
        let artHeight = small ? min(110, height * 0.25) : min(230, height * 0.29)
        return VStack(alignment: wide ? .leading : .center, spacing: 8) {
            BillowIllustration("SkyVoyage")
                .frame(maxWidth: 230, maxHeight: artHeight)
                .padding(.bottom, small ? 0 : 8)
                .offset(x: reduceMotion || introduced ? 0 : -10, y: reduceMotion || introduced ? 0 : 8)
                .opacity(reduceMotion || introduced ? 1 : 0.65)
                .animation(reduceMotion ? nil : .smooth(duration: 0.42), value: introduced)
            Text(verbatim: "Billow")
                .font(.system(size: min(introductionTitleSize, small ? 48 : 68), weight: .semibold, design: .serif))
                .tracking(-1.2).accessibilityAddTraits(.isHeader)
            Text(verbatim: L("Save shared files and pick up where you left off."))
                .font(.body).foregroundStyle(Color.secondaryInk)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 320, alignment: wide ? .leading : .center)
        }
        .multilineTextAlignment(wide ? .leading : .center)
        .frame(maxWidth: .infinity, alignment: wide ? .leading : .center)
    }

    private var signInActions: some View {
        VStack(alignment: .leading, spacing: 12) {
            errorNotice
            if identity.activity == .restoring {
                HStack(spacing: 10) {
                    LoadingGlyph()
                    Text(verbatim: L("Signing in…")).font(.headline).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, minHeight: 52)
                .accessibilityElement(children: .combine)
            } else if let recovery = identity.recovery {
                if recovery == .retryable {
                    Button(L("Retry")) { identity.retrySavedLogin() }.buttonStyle(BillowButton(primary: true))
                    Button(L("Authorize again")) { identity.beginReauthorization() }.buttonStyle(BillowButton())
                    if identity.canUseSavedSession {
                        Text(verbatim: L("Offline files are available. Cloud actions need a connection.")).font(.footnote)
                        TextAction(L("Use saved session")) { identity.useSavedSession() }
                            .frame(maxWidth: .infinity)
                    }
                } else {
                    Button(L("Authorize again")) { identity.beginReauthorization() }.buttonStyle(BillowButton(primary: true))
                    if recovery == .accessDenied {
                        Button(L("Retry")) { identity.retrySavedLogin() }.buttonStyle(BillowButton())
                    }
                }
            } else {
                providers.disabled(identity.working).opacity(agreed || identity.working ? 1 : 0.65)
                agreementRow
            }
        }
    }
    @ViewBuilder private var errorNotice: some View {
        if let message = identity.message {
            CloudWarning(message: message).id("login-error")
        }
    }
    private var providers: some View {
        LoginButtonColumn(spacing: 12) {
            providerButton(.apple) {
                performAfterAgreement(.signIn(.apple)) { try await identity.apple(using: authorizationController) }
            }
            providerButton(.google) {
                performAfterAgreement(.signIn(.google)) { try await identity.google() }
            }
        }
    }

    private func providerButton(_ method: SignInMethod, action: @escaping () -> Void) -> some View {
        let columnWidth = min(56, max(48, (providerFontSize * 2.33).rounded()))
        let markSize = min(providerFontSize, 24)
        let signingIn = identity.activity == .signIn(method)
        return Button(action: action) {
            HStack(spacing: 0) {
                Group {
                    switch method {
                    case .apple:
                        Image("AppleProvider").renderingMode(.original).resizable().scaledToFit().blendMode(.multiply)
                    case .google:
                        Image("GoogleProvider").renderingMode(.original).resizable().scaledToFit()
                            .frame(width: markSize, height: markSize)
                    }
                }
                .frame(width: columnWidth, height: columnWidth).accessibilityHidden(true)
                // Measure both states together so starting authorization never moves either button.
                ZStack(alignment: .leading) {
                    Text(verbatim: method.title).opacity(signingIn ? 0 : 1)
                    Text(verbatim: L("Signing in…"))
                        .padding(.trailing, 26)
                        .overlay(alignment: .trailing) {
                            if signingIn { LoadingGlyph(size: 18, color: .black) }
                        }
                        .opacity(signingIn ? 1 : 0)
                }
                .font(.system(size: providerFontSize, weight: .medium))
                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, 4).padding(.trailing, 12)
            .frame(maxWidth: .infinity, minHeight: 52, maxHeight: .infinity)
        }
        .buttonStyle(SignInPressStyle())
        .accessibilityLabel(Text(verbatim: method.title))
        .accessibilityValue(Text(verbatim: signingIn ? L("Signing in…") : ""))
    }
    private func performAfterAgreement(_ activity: Identity.Activity, _ operation: @escaping () async throws -> Void) {
        guard !identity.working else { return }
        guard agreed else {
            identity.message = nil
            agreementRequest = UUID()
            UIAccessibility.post(notification: .announcement, argument: String(agreementCopy.characters))
            return
        }
        identity.perform(activity, operation)
    }

    private var agreementCopy: AttributedString {
        let label = agreementRequest != nil
            ? L("To continue, agree to the [Terms of use](billow-policy://terms) and [Privacy policy](billow-policy://privacy).")
            : L("I agree to the [Terms of use](billow-policy://terms) and [Privacy policy](billow-policy://privacy).")
        var copy = (try? AttributedString(markdown: label, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(label)
        let links = copy.runs.filter { $0.link != nil }.map(\.range)
        for range in links { copy[range].underlineStyle = .single }
        return copy
    }

    private var agreementRow: some View {
        HStack(alignment: dynamicTypeSize.isAccessibilitySize ? .top : .center, spacing: 4) {
            Button {
                agreed.toggle()
                agreementRequest = nil
            } label: {
                CheckField(selected: agreed).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(BillowPress())
            .accessibilityLabel(Text(verbatim: L("Agree to the Terms of use and Privacy policy")))
            .accessibilityValue(Text(verbatim: L(agreed ? "Selected" : "Not selected")))
            .accessibilityAddTraits(agreed ? .isSelected : [])
            .accessibilityFocused($agreementFocused)

            Text(agreementCopy).font(.subheadline.weight(.medium))
                .foregroundStyle(agreementRequest == nil ? Color.ink : .ember)
                .tint(Color.brand)
                .fixedSize(horizontal: false, vertical: true)
                .environment(\.openURL, OpenURLAction { url in
                    guard url.scheme == "billow-policy", let host = url.host,
                          let document = AccountPolicy(rawValue: host) else { return .discarded }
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
        }
    }
}

private struct SignInPressStyle: ButtonStyle {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let face = RoundedRectangle(cornerRadius: 15, style: .continuous)
        return configuration.label
            .foregroundStyle(Color.black)
            .background(Color.white, in: face)
            .overlay {
                face.strokeBorder(Color.black.opacity(contrast == .increased ? 0.8 : 0.46), lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .overlay {
                face.fill(Color.black.opacity(configuration.isPressed ? 0.08 : 0)).allowsHitTesting(false)
            }
            .contentShape(face)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

// All provider buttons take the height required by the longest localized label.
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
            .environmentObject(desk.shop).environmentObject(desk.ads).environmentObject(desk.uploads)
            .task { await desk.start(identity) }
            .task(id: phase) {
                guard phase == .active else { return }
                while !Task.isCancelled && desk.drive.api.active {
                    desk.drive.refreshQuotaDay()
                    let delay = max(1, Quota.nextReset.timeIntervalSinceNow)
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                }
            }
            .onChange(of: phase) { _, p in
                if p == .background { desk.background() }
                if p == .active { Task { await desk.foreground() } }
            }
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
    @State private var dockHeight: CGFloat = 0
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var viewingShare: Bool {
        switch desk.currentPage {
        case .launch, .share: return true
        default: return false
        }
    }
    private var rewardUnit: String? {
        guard phase == .active, desk.media == nil else { return nil }
        switch desk.panel {
        case .note(let note) where note.rewardBytes == drive.quota.reward:
            return ads.mayReward ? ads.preloadUnit(5) : nil
        case nil where viewingShare:
            // Start before the first tap, independently of the storage reward quota.
            return ads.preloadUnit(5)
        default:
            return nil
        }
    }
    private var workspace: some View {
        ZStack {
            ZStack {
                stack(.home, path: $desk.home) { HomeScreen() }
                stack(.files, path: $desk.files) { FilesScreen() }
                stack(.organize, path: $desk.organizePath) { OrganizeScreen() }
                stack(.transfers, path: $desk.transfers) { TransfersScreen() }
                stack(.profile, path: $desk.profile) { ProfileScreen() }
            }
            .environment(\.dockClearance, desk.currentPage == nil ? max(108, dockHeight + 20) : 0)
            .overlay(alignment: .bottom) {
                if desk.currentPage == nil {
                    DriveDock(selection: $desk.tab)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { dockHeight = $0 }
                }
            }.disabled(desk.panel != nil || desk.busy)
                .accessibilityHidden(desk.panel != nil || desk.busy || identity.accountRemovalPhase != nil)
            if let panel = desk.panel { PanelHost(panel: panel).accessibilityAddTraits(.isModal) }
            if desk.busy && desk.panel == nil {
                ActivityOverlay(message: drive.saveProgress ?? desk.activityMessage ?? L("Working…"))
            }
        }.foregroundStyle(Color.ink).background { Color.paper.ignoresSafeArea(.container) }
            .overlay(alignment: .bottom) {
                if let toast = desk.toast, desk.panel == nil {
                    Text(verbatim: toast).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                        .multilineTextAlignment(.center).padding(.horizontal, 20).padding(.vertical, 12)
                        .background(Color.black.opacity(0.86), in: Capsule())
                        .padding(.horizontal, 22).padding(.bottom, (desk.currentPage == nil ? dockHeight : 0) + 18)
                        .protectedBar().allowsHitTesting(false)
                }
            }
            .overlay(alignment: .top) {
                ZStack(alignment: .top) {
                    if identity.accountRemovalPhase == nil, !desk.showingAdGuide, let note = desk.notice {
                        ViewThatFits(in: .vertical) {
                            noticeBar(note).fixedSize(horizontal: false, vertical: true)
                                .modifier(SwipeNotice { dismissNotice(note) })
                            noticeBar(note, scrolling: true)
                        }
                        .frame(maxWidth: 660, maxHeight: 164, alignment: .top)
                        .padding(.horizontal, 14).protectedBar(atTop: true)
                        .id(note)
                        .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                    }
                }
                .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: desk.notice)
            }
    }

    private var activeWorkspace: some View {
        workspace
            .task(id: phase == .active ? drive.membershipExpiration : nil) {
                if phase == .active, let expiration = drive.membershipExpiration {
                    await drive.refreshAtExpiry(expiration)
                }
            }
            .task(id: phase == .active ? ads.preloadUnit(1) : nil) {
                if phase == .active { await ads.maintainOpen() }
            }
            .task(id: phase == .active ? ads.preloadUnit(3) : nil) {
                if phase == .active { await ads.maintainInterstitial() }
            }
            .task(id: rewardUnit) {
                if rewardUnit != nil { await ads.maintainReward() }
            }
            .task(id: viewingShare && ads.verifiedFreeUser) {
                // An incoming link can interrupt cold-launch consent setup.
                if viewingShare && ads.verifiedFreeUser { await desk.prepareConsent(retry: true) }
            }
            .simultaneousGesture(DragGesture(minimumDistance: 8).onChanged { _ in desk.interacted() })
            .onChange(of: identity.working) { _, working in
                if !working {
                    desk.checkGuide()
                    Task { await desk.prepareConsent() }
                }
            }
            .onChange(of: desk.currentPage) { _, page in
                if page == nil { desk.checkGuide() } else { desk.interacted() }
            }
            .onChange(of: desk.reportingAd) { _, reporting in
                if !reporting, let incoming = identity.incoming { desk.receive(incoming, identity: identity) }
            }
            .onChange(of: desk.panel == nil) { _, closed in
                if closed {
                    desk.checkGuide()
                    Task { await desk.prepareConsent() }
                } else { desk.interacted() }
            }
            .onChange(of: desk.busy) { _, busy in
                if !busy {
                    desk.checkGuide()
                    if viewingShare && desk.panel == nil && ads.verifiedFreeUser { Task { await desk.prepareConsent() } }
                }
            }
            .onChange(of: drive.member) { _, _ in desk.membershipChanged() }
            .onChange(of: shop.suppressesAds) { _, _ in desk.membershipChanged() }
            .onChange(of: shop.checkingAdEligibility) { _, _ in desk.membershipChanged() }
            .onChange(of: ads.busy || drive.writing || desk.transferBusy) { _, busy in
                if !busy, let value = identity.incoming { desk.receive(value, identity: identity) }
                if !busy { desk.checkGuide() }
            }
            .onChange(of: shop.busy) { _, busy in
                if !busy, let value = identity.incoming { desk.receive(value, identity: identity) }
                if !busy {
                    desk.checkGuide()
                    Task { await desk.prepareConsent() }
                }
            }
    }

    private var previewPresented: Binding<Bool> {
        Binding(get: {
            guard let route = desk.media else { return false }
            return route.item.kind != .video
        }, set: { presented in
            guard !presented, let route = desk.media, route.item.kind != .video else { return }
            desk.closePreview(route)
        })
    }

    var body: some View {
        activeWorkspace
            .background {
                if let route = desk.media, route.item.kind == .video {
                    MoviePresentation(route: route, desk: desk)
                }
            }
            .sheet(item: $desk.exportRequest, onDismiss: resumeIncoming) { request in
                MediaExportScreen(request: request).environmentObject(desk)
            }
            .sheet(item: $desk.shareCopy, onDismiss: resumeIncoming) { file in FileShareSheet(file: file) }
            .fullScreenCover(isPresented: previewPresented, onDismiss: { desk.mediaClosed(); desk.checkGuide() }) {
                if let route = desk.media, route.item.kind != .video {
                    MediaScreen(route: route).id(route.id).environmentObject(desk).environmentObject(desk.drive)
                }
            }
    }
    private func resumeIncoming() {
        if let incoming = identity.incoming { desk.receive(incoming, identity: identity) }
    }
    private func dismissNotice(_ text: String) {
        if desk.notice == text { desk.notice = nil }
    }
    private func noticeBar(_ text: String, scrolling: Bool = false) -> some View {
        let message = Text(verbatim: text).font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
        return HStack(alignment: .top, spacing: 12) {
            if scrolling {
                ScrollView { message.padding(.vertical, 10) }
            } else {
                message.padding(.vertical, 10)
            }
            TextAction(L("Done")) { dismissNotice(text) }.layoutPriority(1)
        }.padding(.horizontal, 14).padding(.vertical, 4).foregroundStyle(Color.ink)
            .controlGlass(in: RoundedRectangle(cornerRadius: 19, style: .continuous))
            .accessibilityAction(.escape) { dismissNotice(text) }
    }
    private func stack<Content: View>(_ tab: ShelfTab, path: Binding<[Page]>, @ViewBuilder root: () -> Content)
        -> some View
    {
        let navigation = Binding<[Page]>(
            get: { path.wrappedValue },
            set: { next in
                let leavingPlans = tab == desk.tab && path.wrappedValue.last == .plans && !next.contains(.plans)
                if leavingPlans && shop.blocksNavigation { return }
                path.wrappedValue = next
                if leavingPlans { desk.didLeavePlans() }
            })
        return NavigationStack(path: navigation) {
            root().toolbar(.hidden, for: .navigationBar).navigationDestination(for: Page.self) { page in
                Group {
                    switch page {
                    case .search: SearchScreen()
                    case .help: HelpScreen()
                    case .plans: PlansScreen()
                    case .launch(let id, let code): ShareScreen(code: code, folder: nil).id(id)
                    case .share(let code, let folder): ShareScreen(code: code, folder: folder)
                    case .cloud(let parent, let name): CloudScreen(parent: parent, title: name)
                    case .local: LocalScreen()
                    case .upload(let parent): UploadScreen(parent: parent)
                    case .myShares: MySharesScreen()
                    case .shareFile(let entry): CreateShareScreen(entry: entry)
                    case .history(let watch): HistoryScreen(watch: watch)
                    case .storage(let list): StorageListScreen(list: list)
                    case .addInboxLink: AddInboxLinkScreen()
                    case .profileSettings(let group): ProfileSettingsScreen(group: group)
                    }
                }.navigationBarBackButtonHidden(true).toolbar(.hidden, for: .navigationBar)
            }
        }.opacity(desk.tab == tab ? 1 : 0).allowsHitTesting(desk.tab == tab).accessibilityHidden(desk.tab != tab)
            .environment(\.billowTabActive, desk.tab == tab)
            .zIndex(desk.tab == tab ? 1 : 0)
    }
}

// Only short messages take the swipe. Longer notices keep their own scroll gesture.
private struct SwipeNotice: ViewModifier {
    let dismiss: () -> Void
    @GestureState(resetTransaction: Transaction(animation: .smooth(duration: 0.18))) private var lift: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .offset(y: reduceMotion ? 0 : lift)
            .opacity(1 - min(0.5, Double(-lift) / 150))
            .simultaneousGesture(
                DragGesture(minimumDistance: 8, coordinateSpace: .global)
                    .updating($lift) { value, distance, transaction in
                        transaction.animation = nil
                        let drag = value.translation
                        distance = -drag.height > abs(drag.width) ? drag.height : 0
                    }
                    .onEnded { value in
                        let drag = value.translation
                        guard drag.height < -10, -drag.height > abs(drag.width),
                              drag.height < -36 || value.predictedEndTranslation.height < -86 else { return }
                        dismiss()
                    }
            )
    }
}

private struct ActivityOverlay: View {
    let message: String
    @State private var visible = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if visible {
                Color.black.opacity(0.18).ignoresSafeArea().accessibilityHidden(true)
                HStack(spacing: 14) {
                    LoadingGlyph(size: 24)
                    Text(verbatim: message).font(.body.weight(.medium))
                        .monospacedDigit().fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 20).padding(.vertical, 18).frame(maxWidth: 340)
                .billowFrost(radius: 22)
                .padding(.horizontal, 20)
                .accessibilityElement(children: .combine).accessibilityAddTraits(.isModal)
            }
        }
        .task {
            // The content underneath is disabled immediately. Quick actions need only press feedback.
            do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) { visible = true }
        }
    }
}

private struct DriveDock: View {
    @Binding var selection: ShelfTab
    @EnvironmentObject private var uploads: UploadQueue
    @EnvironmentObject private var device: DeviceLibrary
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var direction
    @State private var selectionTick = false
    @Namespace private var indicator

    private var dark: Bool { scheme == .dark }
    private var pending: Int {
        uploads.jobs.lazy.filter { $0.state != .complete }.count +
            device.book.transfers.lazy.filter { $0.state != .complete }.count
    }

    var body: some View {
        let count = pending
        GeometryReader { proxy in
            // Keep all five hit targets at least 44 pt, even in a narrow split window.
            let width = proxy.size.width
            if width >= 236 {
                tabs(width: width, count: count)
            } else {
                ScrollViewReader { reader in
                    ScrollView(.horizontal, showsIndicators: false) {
                        tabs(width: 308, count: count)
                    }
                    .onAppear { reader.scrollTo(selection, anchor: .center) }
                    .onChange(of: selection) { _, tab in reader.scrollTo(tab, anchor: .center) }
                }
            }
        }
        .frame(height: 60)
        .background(alignment: .bottom) { tray }
        .frame(maxWidth: 500).padding(.horizontal, 16).padding(.bottom, 6)
        .protectedBar()
        .background(alignment: .bottom) {
            let paper = Color(billowRGB: dark ? 0x10131A : 0xF7F8FC)
            LinearGradient(stops: [
                .init(color: paper.opacity(0), location: 0),
                .init(color: paper.opacity(dark ? 0.88 : 0.86), location: 0.52),
                .init(color: paper.opacity(0.99), location: 1)
            ], startPoint: .top, endPoint: .bottom)
            .frame(height: 124).ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false).accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain).accessibilityAddTraits(.isTabBar)
        .sensoryFeedback(.selection, trigger: selectionTick)
    }

    private var tray: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .circular)
        let ink = Color(billowRGB: 0x16234D)
        let fill = dark ? Color(billowRGB: 0x1C202B) : .white
        return shape.fill(.ultraThinMaterial)
            .overlay(shape.fill(fill.opacity(opaque ? 1 : (dark ? 0.91 : 0.93))))
            .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(dark ? 0.08 : 0.65), .clear],
                                                       startPoint: .top, endPoint: .center), lineWidth: 1))
            .overlay(shape.strokeBorder(dark ? .white.opacity(0.12) : ink.opacity(0.10), lineWidth: 0.85))
            .frame(height: 48)
            .shadow(color: dark ? .black.opacity(0.52) : ink.opacity(0.12), radius: 16, y: 8)
            .allowsHitTesting(false)
    }

    private func tabs(width: CGFloat, count: Int) -> some View {
        let hasBadge = selection == .transfers && count > 0
        let preferred: CGFloat = hasBadge || selection.label.count > 8 ? 134 : 116
        let selectedWidth = min(preferred, width - 16 - 4 * 44)
        let otherWidth = (width - 16 - selectedWidth) / 4
        return HStack(alignment: .bottom, spacing: 2) {
            ForEach(ShelfTab.allCases, id: \.self) { tab in
                let active = tab == selection
                let number = tab == .transfers ? count : 0
                let showTitle = active && selectedWidth >= 88
                Button {
                    guard !active else { return }
                    selection = tab
                    selectionTick.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Glyph(name: tab.art + (active ? "Selected" : ""), size: 20)
                            .overlay(alignment: .topTrailing) {
                                if number > 0 && !showTitle {
                                    badge(number, active: active).offset(x: direction == .rightToLeft ? -7 : 7, y: -7)
                                }
                            }
                        if showTitle {
                            Text(verbatim: tab.label).font(.system(size: 12.5, weight: .semibold))
                                .lineLimit(1).minimumScaleFactor(0.72)
                            if number > 0 { badge(number, active: true) }
                        }
                    }
                    .foregroundStyle(active ? .white : Color(billowRGB: dark ? 0x9AA3B5 : 0x5B6473))
                    .padding(.horizontal, showTitle ? 7 : 0)
                    .frame(width: active ? selectedWidth : otherWidth, height: 44)
                    .padding(.top, active ? 12 : 0)
                    .background {
                        if active {
                            Image(decorative: "DockBackground")
                                .resizable(capInsets: EdgeInsets(top: 18, leading: 15, bottom: 14, trailing: 15))
                                .shadow(color: dark ? Color(billowRGB: 0x0A102D).opacity(0.68)
                                                    : Color(billowRGB: 0x2942B8).opacity(0.34), radius: 10, y: 8)
                                .matchedGeometryEffect(id: "folder", in: indicator)
                        }
                    }.contentShape(Rectangle())
                }
                .buttonStyle(BillowPress()).id(tab)
                .accessibilityLabel(Text(verbatim: tab.label))
                .accessibilityValue(Text(verbatim: number == 0 ? "" : number.formatted(.number.locale(appLocale))))
                .accessibilityAddTraits(active ? .isSelected : [])
                .accessibilityShowsLargeContentViewer { Text(verbatim: tab.label) }
            }
        }
        .padding(.horizontal, 4).padding(.bottom, 4)
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.78), value: selection)
    }

    private func badge(_ count: Int, active: Bool) -> some View {
        let side: CGFloat = active ? 16 : 15
        return Text(verbatim: count > 99 ? "99+" : count.formatted(.number.locale(appLocale)))
            .font(.system(size: 9.5, weight: .bold)).monospacedDigit()
            .padding(.horizontal, 3).frame(minWidth: side, minHeight: side)
            .foregroundStyle(active ? Color(billowRGB: 0x2942B8) : .white)
            .background(active ? .white : Color(billowRGB: 0xDC2626), in: Capsule()).fixedSize()
    }
}
