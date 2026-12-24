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
    @ScaledMetric(relativeTo: .largeTitle) private var introductionTitleSize: CGFloat = 62
    @ScaledMetric(relativeTo: .body) private var providerFontSize: CGFloat = 20.5
    @State private var agreed = false
    @State private var agreementRequest: UUID?
    @AccessibilityFocusState private var agreementFocused: Bool
    @State private var policy: AccountPolicy?
    var body: some View {
        ScrollViewReader { scroll in
            ZStack {
                backdrop
                landingPage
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

    private var signInActions: some View {
        VStack(alignment: .leading, spacing: 12) {
            errorNotice
            if identity.activity == .restoring {
                HStack(spacing: 10) {
                    LoadingGlyph(color: .white)
                    Text(verbatim: L("Signing in…")).font(.headline)
                }.frame(minHeight: 52)
            } else if let recovery = identity.recovery {
                if recovery == .retryable {
                    Button(L("Retry")) { identity.retrySavedLogin() }.buttonStyle(BillowButton(primary: true))
                    TextAction(L("Authorize again"), color: .white) { identity.beginReauthorization() }
                    if identity.canUseSavedSession {
                        TextAction(L("Use saved session"), color: .white) { identity.useSavedSession() }
                    }
                } else {
                    Button(L("Authorize again")) { identity.beginReauthorization() }.buttonStyle(BillowButton(primary: true))
                    if recovery == .accessDenied {
                        TextAction(L("Retry"), color: .white) { identity.retrySavedLogin() }
                    }
                }
            } else {
                providers.disabled(identity.working)
                agreementRow
            }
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
        }
    }

    private func providerButton(_ method: SignInMethod, action: @escaping () -> Void) -> some View {
        let rowHeight = max(48, (providerFontSize * 2.33).rounded())
        let columnWidth = min(rowHeight, 72)
        let markSize = min(providerFontSize, 29)
        let signingIn = identity.activity == .signIn(method)
        return Button(action: action) {
            HStack(spacing: 2) {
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
                Text(verbatim: method.title)
                    .font(.system(size: providerFontSize, weight: .medium))
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, 12).padding(.trailing, 42)
            .frame(maxWidth: .infinity, minHeight: rowHeight, maxHeight: .infinity)
            .foregroundStyle(Color.black)
            .background(Color.white, in: Capsule())
            .clipShape(Capsule()).contentShape(Capsule())
            .overlay(alignment: .trailing) {
                if signingIn {
                    LoadingGlyph(size: 18, color: .black)
                        .padding(.trailing, 16).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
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
            ? L("To continue, agree to the [Terms of Use](billow-policy://terms) and [Privacy Policy](billow-policy://privacy).")
            : L("I agree to the [Terms of Use](billow-policy://terms) and [Privacy Policy](billow-policy://privacy).")
        var copy = (try? AttributedString(markdown: label, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(label)
        let links = copy.runs.filter { $0.link != nil }.map(\.range)
        for range in links { copy[range].underlineStyle = .single }
        return copy
    }

    private var agreementRow: some View {
        HStack(alignment: .center, spacing: 4) {
            Button {
                agreed.toggle()
                agreementRequest = nil
            } label: {
                CheckField(selected: agreed).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(BillowPress())
            .accessibilityLabel(Text(verbatim: L("Agree to the Terms of Use and Privacy Policy")))
            .accessibilityValue(Text(verbatim: L(agreed ? "Selected" : "Not selected")))
            .accessibilityAddTraits(agreed ? .isSelected : [])
            .accessibilityFocused($agreementFocused)

            Text(agreementCopy).font(.subheadline.weight(.medium))
                .foregroundStyle(Color.white)
                .tint(.white)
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
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.overlay {
            Capsule().fill(.gray.opacity(configuration.isPressed ? 0.18 : 0))
                .allowsHitTesting(false).accessibilityHidden(true)
        }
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
    private var rewardUnit: String? {
        guard phase == .active, case .note(let note) = desk.panel, note.rewardBytes == drive.quota.reward else { return nil }
        return ads.preloadUnit(5)
    }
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
            }.disabled(desk.panel != nil || desk.busy)
                .accessibilityHidden(desk.panel != nil || desk.busy || identity.accountRemovalPhase != nil)
            if let panel = desk.panel { PanelHost(panel: panel).accessibilityAddTraits(.isModal) }
            if let phase = identity.accountRemovalPhase {
                Color.black.opacity(0.38).ignoresSafeArea().accessibilityHidden(true)
                VStack(spacing: 12) {
                    if phase == .removing { LoadingGlyph(size: 28) }
                    Text(verbatim: L(phase == .removing ? "Removing account…" : "Account removed from this device."))
                        .font(.headline).multilineTextAlignment(.center)
                }
                .padding(24).frame(maxWidth: 340)
                .background(Color.surface, in: RoundedRectangle(cornerRadius: 24))
                .padding(.horizontal, 20).accessibilityElement(children: .combine).accessibilityAddTraits(.isModal)
            } else if desk.busy && desk.panel == nil {
                ActivityOverlay(message: drive.saveProgress ?? desk.activityMessage ?? L("Working…"))
            }
        }.foregroundStyle(Color.ink).background { Color.paper.ignoresSafeArea(.container) }
            .overlay(alignment: .top) {
                ZStack(alignment: .top) {
                    if identity.accountRemovalPhase == nil, let note = desk.notice {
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
            .simultaneousGesture(DragGesture(minimumDistance: 8).onChanged { _ in desk.interacted() })
            .onChange(of: identity.working) { _, working in
                if !working {
                    desk.checkGuide()
                    Task { await desk.prepareConsent() }
                }
            }
            .onChange(of: desk.tab) { _, _ in desk.interacted() }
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
            .onChange(of: desk.busy) { _, busy in if !busy { desk.checkGuide() } }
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
            .background {
                if let route = desk.media, route.item.kind == .video {
                    MoviePresentation(route: route, desk: desk)
                }
            }
            .fullScreenCover(isPresented: Binding(
                get: { desk.media.map { $0.item.kind != .video } ?? false },
                set: { if !$0 && desk.media?.item.kind != .video { desk.media = nil } }
            ), onDismiss: { desk.mediaClosed(); desk.checkGuide() }) {
                if let route = desk.media, route.item.kind != .video {
                    MediaScreen(route: route).id(route.id).environmentObject(desk).environmentObject(desk.drive)
                }
            }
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
            .background(Color.surface, in: RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Color.hairline).allowsHitTesting(false) }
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
                .background(Color.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .shadow(color: .black.opacity(0.09), radius: 16, y: 7)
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
                if type.isAccessibilitySize {
                    DockTabs(selection: $selection, showAllNames: true)
                        .fixedSize(horizontal: true, vertical: true)
                }
                DockTabs(selection: $selection, showAllNames: false)
                    .fixedSize(horizontal: true, vertical: true)
                // Keep every destination reachable without a sideways swipe on narrow displays.
                // Each icon retains its VoiceOver label and large content viewer.
                DockTabs(selection: $selection, showAllNames: false, showSelectedName: false)
                    .fixedSize(horizontal: true, vertical: true)
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        DockTabs(selection: $selection, showAllNames: false, showSelectedName: false)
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
            .buttonStyle(BillowPress()).accessibilityLabel(Text(verbatim: L("Search")))
            .accessibilityShowsLargeContentViewer { Text(verbatim: L("Search")) }
        }
    }
}

private struct DockTabs: View {
    @Binding var selection: ShelfTab
    let showAllNames: Bool
    let showSelectedName: Bool
    @Namespace private var indicator
    @State private var selectionTick = false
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
                    guard !active else { return }
                    selection = tab
                    selectionTick.toggle()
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
                .buttonStyle(BillowPress()).id(tab)
                .accessibilityLabel(Text(verbatim: tab.label)).accessibilityAddTraits(active ? .isSelected : [])
                .accessibilityShowsLargeContentViewer { Text(verbatim: tab.label) }
            }
        }
        .padding(5)
        .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.86), value: selection)
        .sensoryFeedback(.selection, trigger: selectionTick)
    }
}
