import StoreKit
import SwiftUI
import WebKit

struct ProfileScreen: View {
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    @EnvironmentObject var ads: Advertising
    @EnvironmentObject var shop: Subscriptions
    @AppStorage(AppLanguage.preferenceKey) private var language = AppLanguage.defaultCode
    @State private var refreshing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        Column(spacing: 22, header: ShelfHeader {
            Text(verbatim: L("Profile")).font(.title2.weight(.semibold)).tracking(-0.5)
                .accessibilityAddTraits(.isHeader)
        }) {
            account
            storage
            VStack(alignment: .leading, spacing: 0) {
                RuleButton(title: L("My shares"), glyph: "FileStack") { desk.push(.myShares) }
                RuleButton(title: L("Link inbox"), glyph: "ShareLink", showsDivider: false) { desk.showLinkInbox() }
            }
            .padding(.horizontal, 16).billowFrost(radius: 18)
            ProfileSection(title: L("Preferences")) {
                RuleButton(title: L("Language"), value: language.isEmpty ? L("System language") :
                            (appLocale.localizedString(forIdentifier: language) ?? language)) { desk.panel = .language }
                RuleButton(title: ProfileGroup.playback.title) { desk.push(.profileSettings(.playback)) }
                RuleButton(title: ProfileGroup.settings.title, showsDivider: false) { desk.push(.profileSettings(.settings)) }
            }
        }
    }

    private var account: some View {
        let layout = type.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(spacing: 14))
        return layout {
            Image(decorative: "Mark").resizable().scaledToFit()
                .frame(width: 56, height: 56).clipShape(RoundedRectangle(cornerRadius: 15))
            VStack(alignment: .leading, spacing: 4) {
                if !drive.api.owner.isEmpty {
                    Text(verbatim: drive.api.owner).font(.headline)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .privacySensitive()
                } else {
                    Text(verbatim: L("Account")).font(.headline)
                }
                if let providerName {
                    Text(verbatim: String(format: L("Signed in with %@"), locale: appLocale, providerName))
                        .font(.subheadline).foregroundStyle(Color.secondaryInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if drive.member == true {
                    Text(verbatim: L("Plus is active.")).font(.subheadline.weight(.semibold)).foregroundStyle(Color.brand)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var storage: some View {
        VStack(alignment: .leading, spacing: 12) {
            let name = Text(verbatim: L("Cloud storage")).font(.headline).accessibilityAddTraits(.isHeader)
            let reload = Button(L("Refresh"), action: refreshStorage)
                .buttonStyle(BillowButton(isLoading: refreshing, compact: true))
                .disabled(refreshing)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { name.fixedSize(); Spacer(minLength: 0); reload.fixedSize() }
                VStack(alignment: .leading, spacing: 8) { name; reload }
            }
            if let remaining = drive.remaining {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .lastTextBaseline, spacing: 8) { balance(remaining) }.fixedSize()
                    VStack(alignment: .leading, spacing: 2) { balance(remaining) }
                }
            } else {
                Text(verbatim: drive.availableSpaceLabel).font(.headline)
            }
            if let used = drive.inventory?.used, let capacity = drive.capacity, capacity > 0 {
                StorageMeter(used: used, capacity: capacity)
            } else if let base = drive.quota.base, drive.member == false {
                Text(verbatim: L("Base storage") + " · " + formatBytes(base))
                    .font(.footnote).foregroundStyle(Color.secondaryInk)
            }
            if let error = drive.error { Problem(message: error, retry: refreshStorage).disabled(refreshing) }
            if !shop.busy && !shop.suppressesAds && ads.mayReward {
                TextAction(L("Get more space")) { showSpaceOptions() }
            }
        }
        .padding(.horizontal, 18).padding(.top, 14).padding(.bottom, 18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .billowFrost(radius: 24)
    }

    private func refreshStorage() {
        guard !refreshing else { return }
        refreshing = true
        Task {
            defer { refreshing = false }
            await drive.refresh()
        }
    }

    private var providerName: String? {
        switch drive.api.session?.provider {
        case "apple": "Apple"
        case "google": "Google"
        default: nil
        }
    }

    @ViewBuilder private func balance(_ bytes: Int64) -> some View {
        Text(verbatim: formatBytes(bytes)).font(.largeTitle.weight(.semibold)).monospacedDigit().tracking(-0.9)
            .contentTransition(reduceMotion ? .identity : .numericText(value: Double(bytes)))
            .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: bytes)
        Text(verbatim: L("Available")).font(.subheadline).foregroundStyle(Color.secondaryInk)
    }

    private func showSpaceOptions() {
        let bytes = drive.quota.reward
        desk.note(L("Get more space"), L("Upgrade to Plus for 10 TB of cloud storage."), [
            Choice(L("See Plus plans"), primary: true) { desk.openPlans() },
            Choice(L("Watch an ad for space") + " · " + formatBytes(bytes), rewardBytes: bytes) {
                desk.panel = nil
                desk.activity {
                    guard try await ads.reward(bytes: bytes) else { throw Issue("Finish the ad to get extra storage.") }
                    desk.notice = Quota.rewardText(bytes: bytes)
                }
            }, desk.cancel,
        ])
    }
}

private struct ProfileSection<Rows: View>: View {
    let title: String
    let rows: Rows
    init(title: String, @ViewBuilder rows: () -> Rows) {
        self.title = title
        self.rows = rows()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionLine(title: title)
            VStack(spacing: 0) { rows }
                .padding(.horizontal, 16)
                .billowFrost(radius: 18)
        }
    }
}

struct ProfileSettingsScreen: View {
    let group: ProfileGroup
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    @AppStorage("billow.rate") private var rate = 1.0
    @AppStorage("billow.loop") private var loop = false

    @EnvironmentObject var identity: Identity

    var body: some View {
        Column(spacing: 16, header: PageHead(title: group.title)) {
            switch group {
            case .playback:
                VStack(spacing: 0) { playbackRows }
                    .padding(.horizontal, 16).billowFrost(radius: 18)
            case .settings:
                ProfileSection(title: L("Help and privacy")) { supportRows }
                ProfileSection(title: L("Account")) {
                    RuleButton(title: L("Sign out"), showsDisclosure: false) {
                        desk.note(L("Sign out of Billow?"), "",
                                  [Choice(L("Sign out"), primary: true) {
                                      identity.signOut()
                                      if identity.api != nil, let message = identity.message {
                                          desk.panel = nil
                                          desk.notice = message
                                      }
                                  }, desk.cancel])
                    }
                    RuleButton(title: L("Remove account from this device"), destructive: true, showsDisclosure: false, showsDivider: false) {
                        confirmDeletion()
                    }
                }
            }
        }
    }

    @ViewBuilder private var playbackRows: some View {
        RuleButton(title: L("Playback speed"), value: String(format: "%g×", rate)) {
            desk.note(L("Playback speed"), "", [0.5, 1.0, 1.25, 1.5, 2].map { n in
                Choice(String(format: "%g×", n), primary: n == rate) {
                    rate = n
                    desk.panel = nil
                }
            } + [desk.cancel])
        }
        RuleButton(title: L("Loop video"), value: L(loop ? "On" : "Off"),
                   showsDisclosure: false) { loop.toggle() }
        RuleButton(title: L("Clear preview cache"), showsDisclosure: false, showsDivider: false) {
            desk.note(L("Clear preview cache?"), formatBytes(PreviewCache.size(scope: drive.disk.scope)), [
                Choice(L("Clear"), primary: true) {
                    desk.panel = nil
                    desk.activity { try PreviewCache.clear(scope: drive.disk.scope) }
                }, desk.cancel,
            ])
        }
    }

    @ViewBuilder private var supportRows: some View {
        RuleButton(title: L("Report an ad")) {
            guard let email = Settings.value("adReportEmail") else {
                desk.notice = Issue.setup.localizedDescription
                return
            }
            desk.interacted()
            desk.panel = .reportAd(recipient: email, impression: desk.ads.lastImpression)
        }
        .accessibilityIdentifier("account.reportAd")
        RuleButton(title: L("Terms of use")) {
            desk.policy("terms", title: L("Terms of use")) { desk.panel = nil }
        }
        RuleButton(title: L("Privacy policy")) {
            desk.policy("privacy", title: L("Privacy policy")) { desk.panel = nil }
        }
        RuleButton(title: L("Website"), showsDivider: false) {
            desk.policy("website", title: L("Website")) { desk.panel = nil }
        }
    }

    private func confirmDeletion() {
        desk.notice = nil
        desk.note(L("Remove account from this device?"), L("You’ll need to sign in again to use Billow on this device."), [
            Choice(L("Confirm"), primary: true, destructive: true) {
                desk.panel = nil
                desk.activity {
                    try await identity.removeAccountFromDevice()
                }
            }, desk.cancel,
        ])
    }
}

struct PlansScreen: View {
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var shop: Subscriptions
    @EnvironmentObject var drive: Drive
    @Environment(\.dynamicTypeSize) private var type
    @State private var selected: Term = .year
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var choiceTick = false
    @ScaledMetric(relativeTo: .largeTitle) private var titleSize: CGFloat = 38

    @State private var products: [Term: Product] = [:]
    @State private var catalogStore: String?
    @State private var catalogRequest = 0
    @State private var loadingProducts = true
    @State private var planVerified = false
    @State private var catalogError: String?
    @State private var managingSubscriptions = false

    private var feedback: String? {
        guard !shop.busy else { return nil }
        if let status = shop.status { return status }
        if planVerified, shop.plan?.owned == false { return L(shop.unlinked) }
        return shop.pendingMessage
    }

    private var restoreAction: some View {
        Button(L("Restore purchases")) { Task { await shop.restore() } }
            .buttonStyle(BillowButton(isLoading: shop.restoring, compact: true))
            .disabled(shop.busy)
            .accessibilityValue(Text(verbatim: shop.restoring ? L("Restoring purchases…") : ""))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                BackAction { desk.closePlans() }.disabled(shop.blocksNavigation)
                    .opacity(shop.blocksNavigation ? 0.55 : 1)
                Spacer(minLength: 0)
                if !type.isAccessibilitySize { restoreAction }
            }
            .frame(maxWidth: 560).padding(.horizontal, 20).padding(.vertical, 6).protectedBar(atTop: true)
            Hairline().accessibilityHidden(true)

            ScrollViewReader { scroll in
                Column(width: 560, spacing: 22) {
                    if let feedback {
                        Text(verbatim: feedback).font(.subheadline.weight(.medium))
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.vertical, 14).padding(.horizontal, 16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.tintPaper, in: RoundedRectangle(cornerRadius: 16))
                            .id("purchase-feedback")
                    }
                    if type.isAccessibilitySize { restoreAction }
                    benefits
                    VStack(alignment: .leading, spacing: 14) {
                        planChoices
                        billingActions
                    }
                }
                .onChange(of: feedback) { _, message in
                    guard let message, shop.completion == nil else { return }
                    scroll.scrollTo("purchase-feedback", anchor: .top)
                    UIAccessibility.post(notification: .announcement, argument: message)
                }
            }
        }
        .background { BillowBackdrop() }
        .sensoryFeedback(.selection, trigger: choiceTick)
        .task(id: catalogRequest) {
            loadingProducts = true
            planVerified = false
            products.removeAll()
            catalogError = nil
            do {
                let store = await Storefront.current?.id
                let loaded = try await Term.loadProducts()
                try Task.checkCancellation()
                guard !loaded.isEmpty else { throw Issue("This subscription is unavailable in your store. Try again.") }
                catalogStore = store
                products = loaded
                if loaded[selected] == nil, let first = Term.allCases.first(where: { loaded[$0] != nil }) { selected = first }
                try await shop.refreshPlan(in: loaded)
                try Task.checkCancellation()
                planVerified = true
                selectCurrentPlan()
                if loaded.count < Term.allCases.count { catalogError = L("This subscription is unavailable in your store. Try again.") }
            } catch {
                guard !Task.isCancelled else { return }
                catalogError = error.localizedDescription
            }
            loadingProducts = false
        }
        .task {
            for await _ in Storefront.updates {
                guard !Task.isCancelled else { return }
                catalogRequest += 1
            }
        }
        .task {
            for await change in Product.SubscriptionInfo.Status.updates {
                guard !Task.isCancelled else { return }
                guard case .verified(let tx) = change.transaction,
                      products.values.contains(where: { $0.subscription?.subscriptionGroupID == tx.subscriptionGroupID }) else { continue }
                catalogRequest += 1
            }
        }
        .disabled(shop.completion != nil)
        .task(id: shop.completion?.id) {
            guard let result = shop.completion, desk.currentPage == .plans else { return }
            desk.showPurchaseNotice(result.message)
            do {
                try await Task.sleep(for: .seconds(1.2))
                while shop.busy { try await Task.sleep(for: .milliseconds(100)) }
                try Task.checkCancellation()
            } catch { return }
            guard shop.completion?.id == result.id, desk.currentPage == .plans else { return }
            desk.closePlans()
        }
        .manageSubscriptionsSheet(isPresented: $managingSubscriptions)
        .onChange(of: managingSubscriptions) { _, visible in
            if !visible {
                catalogRequest += 1
                Task { _ = try? await drive.rights(afterChange: true) }
            }
        }
        .onChange(of: shop.restoring) { _, restoring in
            if !restoring { catalogRequest += 1 }
        }
        .onChange(of: shop.catalogRevision) { _, _ in catalogRequest += 1 }
        .onChange(of: shop.plan?.original) { _, _ in selectCurrentPlan() }
        .onChange(of: shop.plan?.product) { _, _ in selectCurrentPlan() }
        .onChange(of: shop.plan?.next) { _, _ in selectCurrentPlan() }
        .accessibilityAction(.escape) { desk.closePlans() }
    }

    private var title: some View {
        Text(verbatim: L("Billow Plus"))
            .font(.system(size: titleSize, weight: .semibold, design: .serif)).tracking(-1)
            .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
    }

    private var benefits: some View {
        VStack(alignment: .leading, spacing: 12) {
            let art = Image(decorative: "PlusCrown").resizable().scaledToFit()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    title.fixedSize()
                    Spacer(minLength: 0)
                    art.frame(width: 108, height: 78)
                }
                VStack(alignment: .leading, spacing: 8) {
                    art.frame(width: 106, height: 72)
                    title
                }
            }
            benefit("BillowDrive", String(format: L("%@ of cloud storage"), locale: appLocale,
                                          formatBytes(10_000_000_000_000)))
            VStack(alignment: .leading, spacing: 3) {
                benefit("Transfer", L("Faster transfers with Plus"))
                if drive.member == false {
                    Text(verbatim: L("Free downloads: 300 KB/s")).font(.footnote)
                        .foregroundStyle(Color.secondaryInk).padding(.leading, 34)
                }
            }
            benefit("ShareLink", L("Preview shared files before saving"))
            Text(verbatim: L("Browse without ads and save eligible videos to Photos."))
                .font(.subheadline).foregroundStyle(Color.secondaryInk)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 18).padding(.top, 12).padding(.bottom, 18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .billowFrost(radius: 24)
    }

    private func benefit(_ icon: String, _ label: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Glyph(name: icon, size: 22).foregroundStyle(Color.brand).accessibilityHidden(true)
            Text(verbatim: label).font(.headline).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var planChoices: some View {
        VStack(alignment: .leading, spacing: 10) {
            if loadingProducts {
                ProgressMessage(line: L("Loading…"))
            } else {
                if planVerified, let plan = shop.plan, plan.owned,
                   let current = Term.allCases.first(where: { $0.productID == plan.product }), products[current] == nil {
                    Text(verbatim: L("Current plan") + " · " + L(current == .month ? "Monthly" : "Yearly"))
                        .font(.headline)
                }
                if !products.isEmpty {
                    VStack(spacing: 10) {
                        ForEach(Term.allCases) { term in
                            if let product = products[term] {
                                planRow(term, product: product)
                            }
                        }
                    }
                }
                if let catalogError {
                    Text(verbatim: catalogError).font(.subheadline).foregroundStyle(Color.secondaryInk)
                    TextAction(L("Reload local prices")) { catalogRequest += 1 }.disabled(shop.busy)
                }
            }
        }
    }

    private var billingActions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: L("Subscriptions renew automatically unless cancelled in your Apple account before renewal."))
                .font(.footnote).foregroundStyle(Color.secondaryInk).fixedSize(horizontal: false, vertical: true)
            purchaseButton
            if shop.busy {
                Text(verbatim: L(shop.restoring ? "Restoring purchases…" : "Checking your purchase…"))
                    .font(.subheadline.weight(.medium)).foregroundStyle(Color.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
            } else if drive.member == true, feedback == nil {
                Text(verbatim: L("Plus is active.")).font(.subheadline.weight(.semibold)).foregroundStyle(Color.brand)
            }
            TextAction(L("Manage subscriptions")) { managingSubscriptions = true }.disabled(shop.busy)
            Hairline()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 20) { legalLinks }.fixedSize(horizontal: true, vertical: true)
                VStack(alignment: .leading, spacing: 0) { legalLinks }
            }.disabled(shop.busy)
        }
    }

    @ViewBuilder private var legalLinks: some View {
        TextAction(L("Terms of use"), color: .secondaryInk) {
            desk.policy("terms", title: L("Terms of use")) { desk.panel = nil }
        }
        TextAction(L("Privacy policy"), color: .secondaryInk) {
            desk.policy("privacy", title: L("Privacy policy")) { desk.panel = nil }
        }
    }

    private func submit(_ term: Term, _ product: Product) {
        let store = catalogStore
        let original = shop.plan?.original
        Task { await shop.purchase(term, product: product, storefront: store, switchingFrom: original) }
    }

    private func canSwitch(to product: Product) -> Bool {
        guard planVerified, let plan = shop.plan, plan.owned, drive.member == true else { return false }
        return plan.group == product.subscription?.subscriptionGroupID && plan.product != product.id && plan.next != product.id
    }

    private func selectCurrentPlan() {
        guard planVerified, let plan = shop.plan, plan.owned,
              let term = Term.allCases.first(where: { products[$0]?.id == plan.product }) else { return }
        selected = term
    }

    private var canChoose: Bool {
        guard planVerified, !loadingProducts, shop.pendingMessage == nil else { return false }
        if let plan = shop.plan { return plan.owned && drive.member == true }
        return drive.member != true
    }

    @ViewBuilder private var purchaseButton: some View {
        if let product = products[selected], canChoose, shop.plan == nil || canSwitch(to: product) {
            let action = shop.plan == nil ? L("Subscribe") : String(format: L("Switch to %@"), product.displayName)
            let price = product.displayPrice + " " + L(selected == .month ? "per month" : "per year")
            Button {
                guard !shop.busy, canChoose else { return }
                submit(selected, product)
            } label: {
                ViewThatFits(in: .horizontal) {
                    Text(verbatim: action + " · " + price).fixedSize()
                    VStack(spacing: 4) {
                        Text(verbatim: action)
                        Text(verbatim: price).monospacedDigit()
                    }.fixedSize(horizontal: false, vertical: true)
                }
            }
            .buttonStyle(BillowButton(primary: true, isLoading: shop.busy && !shop.restoring))
            .disabled(shop.busy)
            .accessibilityValue(Text(verbatim: shop.busy && !shop.restoring ? L("Checking your purchase…") : ""))
        }
    }

    private func planRow(_ term: Term, product: Product) -> some View {
        let current = planVerified && shop.plan?.owned == true && shop.plan?.product == product.id
        let scheduled = planVerified && shop.plan?.owned == true && !current && shop.plan?.next == product.id
        let selectable = canChoose && (shop.plan == nil || current || canSwitch(to: product))
        let checked = selectable ? selected == term : current
        let outline = RoundedRectangle(cornerRadius: 18, style: .continuous)
        let name = VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: product.displayName).font(.headline)
            if current || scheduled || (canChoose && canSwitch(to: product)) {
                Text(verbatim: L(current ? "Current plan" : scheduled ? "At next renewal" : "Switch to this plan"))
                    .font(.footnote).foregroundStyle(Color.secondaryInk)
            }
        }
        let price = Text(verbatim: product.displayPrice).font(.title3.weight(.semibold)).monospacedDigit()
        let period = Text(verbatim: L(term == .month ? "per month" : "per year"))
            .font(.subheadline).foregroundStyle(Color.secondaryInk)
        return Button {
            guard selected != term, !shop.busy, selectable else { return }
            selected = term
            choiceTick.toggle()
            shop.status = nil
        } label: {
            HStack(spacing: 12) {
                if selectable { CheckField(selected: checked) }
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        name.fixedSize()
                        Spacer(minLength: 0)
                        VStack(alignment: .trailing, spacing: 2) { price; period }.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 4) { name; price; period }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
            .padding(.horizontal, 16).padding(.vertical, 14).frame(maxWidth: .infinity, minHeight: 62)
            .background(checked ? Color.tintPaper : .surface, in: outline)
            .overlay {
                outline.strokeBorder(checked ? Color.brand : .hairline, lineWidth: checked ? 1.75 : 1)
                    .allowsHitTesting(false)
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: checked)
            .contentShape(outline)
        }
        .buttonStyle(BillowPress()).accessibilityElement(children: .combine)
        .accessibilityAddTraits(checked ? .isSelected : [])
        .disabled(shop.busy || !selectable)
    }
}

struct PolicyReader: UIViewRepresentable {
    let url: URL
    @Binding var problem: String?
    @Binding var loading: Bool
    @Binding var displayedURL: URL?
    let attempt: Int
    class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var parent: PolicyReader
        var attempt = -1
        var documentURL: URL?
        init(_ parent: PolicyReader) { self.parent = parent }
        func webView(
            _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard let target = action.request.url, Wire.url(target.absoluteString) != nil else {
                decisionHandler(.cancel)
                return
            }
            if action.targetFrame == nil {
                decisionHandler(.cancel)
                webView.load(action.request)
                return
            }
            decisionHandler(.allow)
        }
        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.problem = nil
            parent.loading = true
        }
        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            parent.displayedURL = webView.url
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.loading = false
        }
        private func failed(_ error: Error) {
            if (error as? URLError)?.code == .cancelled { return }
            parent.loading = false
            parent.problem = error.localizedDescription
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            failed(error)
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            failed(error)
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        if let script = Self.readingStyle {
            configuration.userContentController.addUserScript(script)
        }
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.documentURL != url || context.coordinator.attempt != attempt {
            context.coordinator.documentURL = url
            context.coordinator.attempt = attempt
            view.load(URLRequest(url: url))
        }
    }
}

private extension PolicyReader {
    // Apply the reader only to configured policy URLs and the recognized Billow document layout.
    static var readingStyle: WKUserScript? {
        let urls = AccountPolicy.allCases.compactMap { $0.url?.absoluteString }
        guard !urls.isEmpty, let data = try? JSONEncoder().encode(urls),
              let allowed = String(data: data, encoding: .utf8) else { return nil }
        let source = #"""
        (() => {
            const page = new URL(location.href);
            const path = url => url.pathname.replace(/\/+$/, '');
            if (!\#(allowed).some(value => {
                const url = new URL(value);
                return page.origin === url.origin && path(page) === path(url);
            })) return;
            const article = document.querySelector('main > .layout > article.content');
            if (!article || !document.querySelector('main > .hero h1')) return;

            const sheet = document.createElement('style');
            sheet.textContent = `
                :root { color-scheme: light dark; font: -apple-system-body;
                    --paper: #fff; --ink: #161922; --muted: #515969; --rule: #dce1ea;
                    --wash: #f3f5fb; --link: #314dc7; }
                @media (prefers-color-scheme: dark) {
                    :root { --paper: #1b1e27; --ink: #f3f4f7; --muted: #c2c7d2;
                        --rule: #414653; --wash: #252a36; --link: #a7b7ff; }
                }
                body { background: var(--paper); color: var(--ink); font-family: -apple-system, sans-serif; }
                body > header.top, .hero a.back { display: none; }
                .hero .wrap, .wrap.layout, .footer .wrap { width: min(calc(100% - 40px), 42rem); margin-inline: auto; }
                .hero { padding: 1.4rem 0 1rem; border-radius: 0; background: transparent; color: var(--ink); }
                .hero h1 { margin: 0 0 .55rem; font: 650 1.85rem/1.14 -apple-system, sans-serif;
                    letter-spacing: -.035em; overflow-wrap: break-word; }
                .hero p, .content .intro { max-width: none; font-size: 1rem; line-height: 1.55; color: var(--muted); }
                .hero .badge { display: block; margin: .65rem 0 0; padding: 0; border: 0;
                    color: var(--muted); font-size: .76rem; line-height: 1.5; letter-spacing: .04em; }
                .wrap.layout { display: block; padding: 0 0 2rem; }
                .layout > details { border-block: 1px solid var(--rule); margin-bottom: 1.35rem; }
                summary { padding: .85rem 0; color: var(--link); font-weight: 600; cursor: pointer; }
                .toc { display: block; position: static; padding-bottom: .5rem; }
                .toc a { display: block; padding: .65rem 0; background: transparent; border: 0;
                    border-radius: 0; font-size: .94rem; color: var(--link); }
                .content h2 { margin: 1.7rem 0 .55rem; font-size: 1.23rem; line-height: 1.35; }
                .content p, .content li { font-size: 1rem; line-height: 1.65; color: var(--ink); overflow-wrap: anywhere; }
                .content p { margin-bottom: .85rem; }
                .content a, .footer a { color: var(--link); text-decoration: underline; }
                .content .note { padding: 1rem; border: 1px solid var(--rule); background: var(--wash);
                    color: var(--ink); font-size: .9rem; line-height: 1.55; }
                .content .note strong { color: inherit; }
                .footer { color: var(--muted); border-color: var(--rule); }
            `;
            document.head.append(sheet);
            const nav = article.parentElement.querySelector('nav.toc');
            const label = nav?.querySelector('strong');
            if (!label || !nav.querySelector('a[href^="#"]')) return;
            const contents = document.createElement('details');
            const summary = document.createElement('summary');
            summary.textContent = label.textContent;
            nav.before(contents);
            contents.append(summary, nav);
            label.hidden = true;
            nav.addEventListener('click', event => {
                if (event.target.closest('a[href^="#"]')) contents.open = false;
            });
        })();
        """#
        return WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient)
    }
}
