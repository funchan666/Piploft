import SwiftUI
import WebKit

struct ProfileScreen: View {
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    @EnvironmentObject var ads: Advertising
    @EnvironmentObject var identity: Identity
    @AppStorage("piploft.rate") private var rate = 1.0
    @AppStorage("piploft.loop") private var loop = false
    @AppStorage(AppLanguage.preferenceKey) private var language = AppLanguage.defaultCode
    var body: some View {
        Column(spacing: 22) {
            VStack(alignment: .leading, spacing: 7) {
                PageHead(title: L("Profile"))
                Text(verbatim: L("Account") + " · " + drive.api.owner)
                    .font(.subheadline).foregroundStyle(Color.secondaryInk).textSelection(.enabled)
            }
            VStack(alignment: .leading, spacing: 10) {
                SectionLine(title: L("Cloud storage"), action: L("Refresh")) { Task { await drive.refresh() } }
                if let remaining = drive.remaining {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .lastTextBaseline, spacing: 8) { available(remaining) }
                        VStack(alignment: .leading, spacing: 2) { available(remaining) }
                    }
                } else {
                    Text(verbatim: L("Checking space")).font(.body).foregroundStyle(Color.secondaryInk)
                }
                if let used = drive.inventory?.used, let cap = drive.capacity, cap > 0 {
                    Meter(fraction: Double(used) / Double(cap))
                }
                Text(verbatim: usageDetail).font(.caption).monospacedDigit().foregroundStyle(Color.secondaryInk)
                if let base = drive.quota.base, drive.member == false {
                    Text(verbatim: L("Base storage") + " · " + formatBytes(base)).font(.caption).foregroundStyle(
                        Color.secondaryInk)
                }
                if ads.mayReward {
                    TextAction(L("Get more space")) {
                        desk.note(
                            L("Get more space"), L("Upgrade to Plus for 10 TB of cloud storage."),
                            [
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
                }
                if let error = drive.error { Problem(message: error) { Task { await drive.refresh() } } }
                Hairline()
                Button {
                    desk.openPlans()
                } label: {
                    HStack(spacing: 10) {
                        Text(verbatim: L("Billow Plus")).font(.headline)
                        Spacer(minLength: 0)
                        Text(verbatim: L(drive.member == true ? "Plus is active." : "View membership plans")).font(
                            .subheadline
                        ).foregroundStyle(Color.brand)
                        Glyph(name: "Back", size: 11, forward: true).foregroundStyle(Color.brand)
                    }.multilineTextAlignment(.leading).frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }.padding(.horizontal, 18).padding(.vertical, 10)
                .background(Color.surface, in: RoundedRectangle(cornerRadius: 14))
                .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(Color.hairline) }
            VStack(alignment: .leading, spacing: 0) {
                SectionLine(title: L("Preferences"))
                RuleButton(
                    title: L("Language"),
                    value: language.isEmpty
                        ? L("System language")
                        : (Locale(identifier: language).localizedString(forIdentifier: language) ?? language)
                ) { desk.panel = .language }
                RuleButton(title: L("Playback speed"), value: String(format: "%g×", rate)) {
                    desk.note(
                        L("Playback speed"), "",
                        [0.5, 1.0, 1.25, 1.5, 2].map { n in
                            Choice(String(format: "%g×", n), primary: n == rate) {
                                rate = n
                                desk.panel = nil
                            }
                        } + [desk.cancel])
                }
                RuleButton(title: L("Loop video"), value: L(loop ? "On" : "Off")) { loop.toggle() }
                RuleButton(title: L("Clear preview cache")) {
                    let bytes = PreviewCache.size(scope: drive.disk.scope)
                    desk.note(
                        L("Clear preview cache?"), formatBytes(bytes),
                        [
                            Choice(L("Clear"), primary: true) {
                                desk.panel = nil
                                desk.activity { try PreviewCache.clear(scope: drive.disk.scope) }
                            }, desk.cancel,
                        ])
                }
                if ads.optionsRequired {
                    RuleButton(title: L("Ad privacy choices")) { desk.activity { try await ads.privacy() } }
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                SectionLine(title: L("Help and account"))
                RuleButton(title: L("Terms of use")) {
                    desk.policy("terms", title: L("Terms of use")) { desk.panel = nil }
                }
                RuleButton(title: L("Privacy policy")) {
                    desk.policy("privacy", title: L("Privacy policy")) { desk.panel = nil }
                }
                RuleButton(title: L("Website")) { desk.policy("website", title: L("Website")) { desk.panel = nil } }
                RuleButton(title: L("Sign out")) {
                    desk.note(
                        L("Sign out of Billow?"), "",
                        [Choice(L("Sign out"), primary: true) { identity.signOut() }, desk.cancel])
                }
                RuleButton(title: L("Delete account"), destructive: true) {
                    desk.note(
                        L("Delete this account?"), L("This permanently removes your account and its cloud files."),
                        [
                            Choice(L("Delete account"), primary: true, destructive: true) {
                                desk.panel = nil
                                desk.activity {
                                    let result = try await drive.api.call(
                                        Settings.route("deleteAccount"), "POST", body: ["userId": drive.api.owner])
                                    guard Wire.strictBool(result) == true else { throw Issue.invalid }
                                    identity.signOut()
                                }
                            }, desk.cancel,
                        ])
                }
            }
        }
    }
    @ViewBuilder private func available(_ bytes: Int64) -> some View {
        Text(verbatim: formatBytes(bytes)).font(.largeTitle.weight(.semibold)).monospacedDigit().tracking(-1.2)
        Text(verbatim: L("Available")).font(.subheadline).foregroundStyle(Color.secondaryInk)
    }
    private var usageDetail: String {
        var parts = [
            L("Used") + " " + (drive.inventory?.used.map(formatBytes) ?? "—"),
            L("Total") + " " + (drive.capacity.map(formatBytes) ?? "—"),
        ]
        if let used = drive.inventory?.used, let cap = drive.capacity, cap > 0 {
            parts.append(
                (Double(used) / Double(cap)).formatted(.percent.precision(.fractionLength(0)).locale(appLocale)))
        }
        return parts.joined(separator: " · ")
    }
}

struct PlansScreen: View {
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var shop: Subscriptions
    @EnvironmentObject var drive: Drive
    @Environment(\.dynamicTypeSize) private var type
    @State private var selected: Term = .year
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: L("Billow Plus")).font(.title.weight(.bold)).tracking(-0.8).accessibilityAddTraits(
                    .isHeader)
                Spacer(minLength: 0)
                TextAction(L("Close"), color: .secondaryInk) { desk.closePlans() }.disabled(shop.busy)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: formatBytes(10_000_000_000_000)).font(.largeTitle.weight(.bold)).monospacedDigit()
                    .tracking(-1.25)
                    .foregroundStyle(Color.brand)
                Text(verbatim: L("Cloud storage, ad-free browsing, and eligible video exports to Photos."))
                    .font(.subheadline).foregroundStyle(Color.secondaryInk)
            }
            VStack(spacing: 0) {
                ForEach(Term.allCases) { term in
                    planRow(term)
                    if term == .month { Hairline() }
                }
            }.clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Color.hairline) }
            Text(
                verbatim: L("Subscriptions renew automatically unless cancelled in your Apple account before renewal.")
            )
            .font(.caption).foregroundStyle(Color.secondaryInk)
            if let status = shop.status { Text(verbatim: status).font(.subheadline) }
            if shop.busy { ProgressMessage(line: L("Checking your purchase…")) }
            VStack(spacing: 0) {
                Button(L(drive.member == true ? "Plus is active." : "Subscribe")) {
                    Task { await shop.purchase(selected) }
                }
                .buttonStyle(LoftButton(primary: true)).disabled(shop.busy || drive.member == true)
                TextAction(L("Restore purchases")) { Task { await shop.restore() } }.disabled(shop.busy)
            }
            HStack(spacing: 14) {
                TextAction(L("Terms of use"), color: .secondaryInk) {
                    desk.policy("terms", title: L("Terms of use")) { desk.panel = .plans }
                }
                Spacer(minLength: 0)
                TextAction(L("Privacy policy"), color: .secondaryInk) {
                    desk.policy("privacy", title: L("Privacy policy")) { desk.panel = .plans }
                }
            }.disabled(shop.busy)
        }
    }
    private func planRow(_ term: Term) -> some View {
        let amount = shop.quotes[term] ?? term.reference
        let layout =
            type.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(spacing: 12))
        return Button {
            selected = term
            shop.status = nil
        } label: {
            HStack(alignment: .center, spacing: 12) {
                CheckField(selected: selected == term)
                layout {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: term.title).font(.headline)
                        if shop.quotes[term] == nil && amount != nil {
                            Text(verbatim: L("Reference price")).font(.caption).foregroundStyle(Color.secondaryInk)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: type.isAccessibilitySize ? .leading : .trailing, spacing: 3) {
                        Text(verbatim: amount ?? L("Price pending")).font(.headline).monospacedDigit()
                        Text(verbatim: term.period).font(.caption).foregroundStyle(Color.secondaryInk)
                    }
                }
            }.multilineTextAlignment(.leading).padding(14).frame(maxWidth: .infinity, minHeight: 68)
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
