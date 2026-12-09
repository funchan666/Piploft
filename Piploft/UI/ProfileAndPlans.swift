import StoreKit
import SwiftUI
import WebKit

struct ProfileScreen: View {
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    @EnvironmentObject var ads: Advertising
    @EnvironmentObject var identity: Identity
    @AppStorage(AppLanguage.preferenceKey) private var language = AppLanguage.defaultCode

    var body: some View {
        Column(spacing: 24, header: ShelfHeader {
            if !drive.api.owner.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    Text(verbatim: L("Account")).font(.subheadline.weight(.semibold))
                    Text(verbatim: drive.api.owner).font(.subheadline).foregroundStyle(Color.secondaryInk)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
        }) {
            VStack(alignment: .leading, spacing: 6) {
                SectionLine(title: L("Cloud storage"), action: L("Refresh")) { Task { await drive.refresh() } }
                VStack(alignment: .leading, spacing: 12) {
                    if let remaining = drive.remaining {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .lastTextBaseline, spacing: 8) { balance(remaining) }
                                .fixedSize(horizontal: true, vertical: true)
                            VStack(alignment: .leading, spacing: 2) { balance(remaining) }
                        }
                    } else {
                        Text(verbatim: L("Checking space")).font(.headline)
                    }
                    if let used = drive.inventory?.used, let capacity = drive.capacity, capacity > 0 {
                        Meter(fraction: Double(used) / Double(capacity))
                        let share = (Double(used) / Double(capacity)).formatted(.percent.precision(.fractionLength(0)).locale(appLocale))
                        Text(verbatim: String(format: L("%@ of %@ used"), locale: appLocale,
                                              formatBytes(used), formatBytes(capacity)) + " · " + share)
                            .font(.footnote).monospacedDigit().foregroundStyle(Color.secondaryInk)
                    } else if let base = drive.quota.base, drive.member == false {
                        Text(verbatim: L("Base storage") + " · " + formatBytes(base))
                            .font(.footnote).foregroundStyle(Color.secondaryInk)
                    }
                    if let error = drive.error { Problem(message: error) { Task { await drive.refresh() } } }
                    if drive.member == true {
                        Text(verbatim: L("Plus is active.")).font(.subheadline.weight(.semibold)).foregroundStyle(Color.brand)
                    }
                    if ads.mayReward {
                        TextAction(L("Get more space")) { showSpaceOptions() }
                    }
                }
                .padding(18).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.surface, in: RoundedRectangle(cornerRadius: 20))
            }
            ProfileSection(title: L("Preferences")) {
                RuleButton(title: L("Language"), value: language.isEmpty ? L("System language") :
                            (appLocale.localizedString(forIdentifier: language) ?? language)) { desk.panel = .language }
                RuleButton(title: ProfileGroup.playback.title) { desk.push(.profileSettings(.playback)) }
                RuleButton(title: ProfileGroup.support.title, showsDivider: false) { desk.push(.profileSettings(.support)) }
            }
            ProfileSection(title: L("Account")) {
                RuleButton(title: L("Sign out"), showsDisclosure: false) {
                    desk.note(L("Sign out of Billow?"), "",
                              [Choice(L("Sign out"), primary: true) { identity.signOut() }, desk.cancel])
                }
                RuleButton(title: L("Delete account"), destructive: true, showsDisclosure: false, showsDivider: false) {
                    confirmDeletion()
                }
            }
        }
    }

    @ViewBuilder private func balance(_ bytes: Int64) -> some View {
        Text(verbatim: formatBytes(bytes)).font(.largeTitle.weight(.bold)).monospacedDigit().tracking(-1.3)
        Text(verbatim: L("Available")).font(.subheadline).foregroundStyle(Color.secondaryInk)
    }

    private func showSpaceOptions() {
        desk.note(L("Get more space"), L("Upgrade to Plus for 10 TB of cloud storage."), [
            Choice(L("See Plus plans"), primary: true) { desk.openPlans() },
            Choice(L("Watch an ad for space") + " · " + formatBytes(drive.quota.reward)) {
                desk.panel = nil
                desk.activity {
                    _ = try await ads.reward()
                    await drive.refresh()
                }
            }, desk.cancel,
        ])
    }

    private func confirmDeletion() {
        desk.notice = nil
        desk.note(L("Remove account from this device?"), L("You’ll need to sign in again to use Billow on this device."), [
            Choice(L("Confirm"), primary: true, destructive: true) {
                desk.panel = nil
                desk.activity {
                    try await identity.previewAccountDeletion()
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
                .background(Color.surface, in: RoundedRectangle(cornerRadius: 18))
        }
    }
}

struct ProfileSettingsScreen: View {
    let group: ProfileGroup
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    @EnvironmentObject var ads: Advertising
    @AppStorage("piploft.rate") private var rate = 1.0
    @AppStorage("piploft.loop") private var loop = false

    var body: some View {
        Column(spacing: 16, header: PageHead(title: group.title)) {
            VStack(spacing: 0) {
                switch group {
                case .playback:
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
                case .support:
                    RuleButton(title: L("Terms of use")) {
                        desk.policy("terms", title: L("Terms of use")) { desk.panel = nil }
                    }
                    RuleButton(title: L("Privacy policy")) {
                        desk.policy("privacy", title: L("Privacy policy")) { desk.panel = nil }
                    }
                    RuleButton(title: L("Website"), showsDivider: ads.optionsRequired) {
                        desk.policy("website", title: L("Website")) { desk.panel = nil }
                    }
                    if ads.optionsRequired {
                        RuleButton(title: L("Ad privacy choices"), showsDivider: false) { desk.activity { try await ads.privacy() } }
                    }
                }
            }
            .padding(.horizontal, 16).background(Color.surface, in: RoundedRectangle(cornerRadius: 18))
        }
    }
}

struct PlansScreen: View {
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var shop: Subscriptions
    @EnvironmentObject var drive: Drive
    @Environment(\.dynamicTypeSize) private var type
    @State private var selected: Term = .year
    @ScaledMetric(relativeTo: .largeTitle) private var capacitySize: CGFloat = 58

    @State private var prices: [Term: String]?
    @State private var priceRequest = 0
    @State private var managingSubscriptions = false

    private func refreshPrices() {
        prices = nil
        priceRequest += 1
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                BackAction { desk.closePlans() }
                Spacer(minLength: 0)
                TextAction(L("Restore purchases")) { Task { await shop.restore() } }
            }.disabled(shop.busy)
                .frame(maxWidth: 560).padding(.horizontal, 20).protectedBar(atTop: true)

            Column(width: 560, spacing: 26) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: L("Billow Plus")).font(.headline).foregroundStyle(Color.brand)
                        .accessibilityAddTraits(.isHeader)
                    Text(verbatim: formatBytes(10_000_000_000_000))
                        .font(.system(size: capacitySize, weight: .medium, design: .serif)).tracking(-2)
                    Text(verbatim: L("Cloud storage")).font(.title3.weight(.semibold))
                    Text(verbatim: L("Browse without ads and save eligible videos to Photos."))
                        .font(.body).foregroundStyle(Color.secondaryInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .leading, spacing: 8) {
                    VStack(spacing: 0) {
                        ForEach(Term.allCases) { term in
                            planRow(term)
                            if term == .month { Hairline() }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 18))
                    .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(Color.hairline).allowsHitTesting(false) }
                    if let prices, prices.count < Term.allCases.count {
                        TextAction(L("Reload local prices")) { refreshPrices() }
                    }
                }

                VStack(alignment: .leading, spacing: 10) {
                    if let status = shop.status, drive.member != true || status != L("Plus is active.") {
                        Text(verbatim: status).font(.subheadline.weight(.medium))
                    }
                    if shop.busy { ProgressMessage(line: L("Checking your purchase…")) }
                    if drive.member == true {
                        Button(L("Manage subscriptions")) { managingSubscriptions = true }
                            .buttonStyle(LoftButton(primary: true)).disabled(shop.busy)
                    } else {
                        Button(L("Subscribe")) { Task { await shop.purchase(selected) } }
                            .buttonStyle(LoftButton(primary: true)).disabled(shop.busy || prices?[selected] == nil)
                        TextAction(L("Manage subscriptions")) { managingSubscriptions = true }.disabled(shop.busy)
                    }
                    Text(verbatim: L("Subscriptions renew automatically unless cancelled in your Apple account before renewal."))
                        .font(.footnote).foregroundStyle(Color.secondaryInk)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 20) { legalLinks }.fixedSize(horizontal: true, vertical: true)
                        VStack(alignment: .leading, spacing: 0) { legalLinks }
                    }.disabled(shop.busy)
                }
            }
        }
        .background { Color.paper.ignoresSafeArea(.container) }
        .task(id: priceRequest) {
            prices = nil
            let result = (try? await Term.localPrices()) ?? [:]
            guard !Task.isCancelled else { return }
            prices = result
        }
        .task {
            for await _ in Storefront.updates {
                guard !Task.isCancelled else { return }
                refreshPrices()
            }
        }
        .manageSubscriptionsSheet(isPresented: $managingSubscriptions)
        .accessibilityAction(.escape) { desk.closePlans() }
    }

    @ViewBuilder private var legalLinks: some View {
        TextAction(L("Terms of use"), color: .secondaryInk) {
            desk.policy("terms", title: L("Terms of use")) { desk.panel = nil }
        }
        TextAction(L("Privacy policy"), color: .secondaryInk) {
            desk.policy("privacy", title: L("Privacy policy")) { desk.panel = nil }
        }
    }

    private func planRow(_ term: Term) -> some View {
        let quote = prices?[term]
        let amount = prices == nil ? L("Loading…") : (quote ?? term.reference ?? L("Price pending"))
        let layout = type.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        return Button {
            selected = term
            shop.status = nil
        } label: {
            HStack(spacing: 12) {
                CheckField(selected: selected == term)
                layout {
                    Text(verbatim: term.title).font(.headline).frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: type.isAccessibilitySize ? .leading : .trailing, spacing: 2) {
                        Text(verbatim: amount).font(.title3.weight(.semibold)).monospacedDigit()
                        if prices != nil, quote == nil, term.reference != nil {
                            Text(verbatim: L("Reference price")).font(.caption).foregroundStyle(Color.secondaryInk)
                        }
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
            .padding(.horizontal, 16).padding(.vertical, 12).frame(maxWidth: .infinity, minHeight: 62)
            .background(selected == term ? Color.tintPaper : .surface).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected == term ? .isSelected : []).disabled(shop.busy)
    }
}
struct PolicyReader: UIViewRepresentable {
    let url: URL
    @Binding var problem: String?
    let attempt: Int
    class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var parent: PolicyReader
        var attempt = -1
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
        func webView(
            _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error
        ) { if (error as NSError).code != NSURLErrorCancelled { parent.problem = error.localizedDescription } }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            parent.problem = error.localizedDescription
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> WKWebView {
        let view = WKWebView()
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.attempt != attempt {
            context.coordinator.attempt = attempt
            view.load(URLRequest(url: url))
        }
    }
}
