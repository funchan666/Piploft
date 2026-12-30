import StoreKit
import SwiftUI
import WebKit

struct ProfileScreen: View {
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    @EnvironmentObject var device: DeviceLibrary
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
            VStack(alignment: .leading, spacing: 10) {
                RuleButton(title: L("On this device"), glyph: "DeviceMark", value: L("Clean up"), showsDivider: false) {
                    desk.push(.local)
                }
                if let space = DeviceLibrary.space {
                    StorageMeter(used: space.total - space.free, capacity: space.total)
                    Text(verbatim: L("Available") + " · " + formatBytes(space.free))
                        .font(.caption).foregroundStyle(Color.secondaryInk)
                }
                let bytes = device.book.files.compactMap(\.entry.size).reduce(Int64(0)) { (try? Wire.add($0, $1)) ?? Int64.max }
                Text(verbatim: L("Billow files") + " · " + formatBytes(bytes)).font(.subheadline)
            }.padding(16).billowFrost(radius: 20)
            VStack(alignment: .leading, spacing: 0) {
                RuleButton(title: L("Transfers"), glyph: "Transfer") { desk.transfers = []; desk.tab = .transfers }
                RuleButton(title: L("Export media"), glyph: "Play") { desk.exportRequest = MediaExportRequest() }
                CacheRow()
                RuleButton(title: L("My shares"), glyph: "ShareLink") { desk.push(.myShares) }
                RuleButton(title: L("Link inbox"), glyph: "FileStack", showsDivider: false) { desk.showLinkInbox() }
            }
            .padding(.horizontal, 16).billowFrost(radius: 18)
            ProfileSection(title: L("Preferences")) {
                RuleButton(title: L("Language"), glyph: "List", value: language.isEmpty ? L("System language") :
                            (appLocale.localizedString(forIdentifier: language) ?? language)) { desk.panel = .language }
                RuleButton(title: ProfileGroup.playback.title, glyph: "Play") { desk.push(.profileSettings(.playback)) }
                RuleButton(title: ProfileGroup.settings.title, glyph: "Organizer", showsDivider: false) { desk.push(.profileSettings(.settings)) }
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
                    Text(verbatim: L("Plus is active")).font(.subheadline.weight(.semibold)).foregroundStyle(Color.brand)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !drive.api.owner.isEmpty {
                IconAction(glyph: "FileStack", label: L("Copy account ID"), color: .brand) {
                    UIPasteboard.general.string = drive.api.owner
                    desk.notify(L("Account ID copied"))
                }
            }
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
                StorageMeter(used: used, capacity: capacity, base: drive.member == false ? drive.quota.base : nil)
            } else if let base = drive.quota.base, drive.member == false {
                Text(verbatim: L("Base storage") + " · " + formatBytes(base))
                    .font(.footnote).foregroundStyle(Color.secondaryInk)
            }
            if let error = drive.error { Problem(message: error, retry: refreshStorage).disabled(refreshing) }
            if drive.member == false && !shop.busy && !shop.suppressesAds {
                Text(verbatim: L(ads.mayReward ? "Watch an ad for space" : "Extra storage ads are unavailable.")).font(.footnote)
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
                    desk.taskEnded(.storage, allowInterstitial: false)
                }
            }, Choice(L("Clean up")) { desk.panel = nil; desk.push(.storage(.largest)) }, desk.cancel,
        ], kind: .storage)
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
    @AppStorage("billow.resume") private var resume = true
    @State private var managing = false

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
                    RuleButton(title: L("Manage subscriptions"), glyph: "Profile") { managing = true }
                    RuleButton(title: L("Sign out"), showsDisclosure: false) {
                        desk.note(L("Sign out of Billow?"), L("Your cloud files stay in Billow. Sign back in to sync them."),
                                  [Choice(L("Sign out"), primary: true) {
                                      identity.signOut()
                                      if identity.api != nil, let message = identity.message {
                                          desk.panel = nil
                                          desk.notice = message
                                      }
                                  }, desk.cancel])
                    }
                    RuleButton(title: L("Delete account"), destructive: true, showsDisclosure: false, showsDivider: false) {
                        guard let sessionID = drive.api.session?.id else { return }
                        desk.notice = nil
                        desk.panel = .deleteAccount(sessionID: sessionID)
                    }
                    .accessibilityIdentifier("account.delete")
                }
            }
        }.manageSubscriptionsSheet(isPresented: $managing)
    }

    @ViewBuilder private var playbackRows: some View {
        RuleButton(title: L("Playback speed"), value: String(format: "%g×", rate)) {
            desk.note(L("Playback speed"), "", [0.5, 0.75, 1.0, 1.25, 1.5, 2].map { n in
                Choice(String(format: "%g×", n), selected: n == rate) {
                    rate = n
                    desk.panel = nil
                }
            } + [desk.cancel])
        }
        Toggle(L("Loop playback"), isOn: $loop).tint(Color.brand).padding(.vertical, 12)
        Hairline()
        Toggle(L("Resume playback"), isOn: $resume).tint(Color.brand).padding(.vertical, 12)
        Hairline()
        CacheRow()
    }
    @ViewBuilder private var supportRows: some View {
        RuleButton(title: L("Help & feedback"), glyph: "List") { desk.push(.help) }
        RuleButton(title: L("Report an ad"), glyph: "TransferHistory") {
            guard let email = Settings.value("adReportEmail") else {
                desk.notice = Issue.setup.localizedDescription
                return
            }
            desk.interacted()
            desk.panel = .reportAd(recipient: email, impression: desk.ads.lastImpression)
        }
        .accessibilityIdentifier("account.reportAd")
        RuleButton(title: L("Terms of use"), glyph: "Document") {
            desk.policy("terms", title: L("Terms of use")) { desk.panel = nil }
        }
        RuleButton(title: L("Privacy policy"), glyph: "Profile") {
            desk.policy("privacy", title: L("Privacy policy")) { desk.panel = nil }
        }
        RuleButton(title: L("Website"), glyph: "ShareLink", showsDivider: false) {
            desk.policy("website", title: L("Website")) { desk.panel = nil }
        }
    }

}

private struct CacheRow: View {
    @EnvironmentObject private var desk: Desk
    @Environment(\.billowTabActive) private var active
    @State private var bytes: Int64 = 0
    var body: some View {
        RuleButton(title: L("Clear preview cache"), glyph: "CleanShelf", value: formatBytes(bytes), showsDisclosure: false) {
            desk.note(L("Clear preview cache?"), formatBytes(bytes) + "\n" + L("Cloud files and files saved on this device will stay available."), [
                Choice(L("Clear"), destructive: true) {
                    desk.panel = nil
                    desk.activity {
                        try PreviewCache.clear(scope: desk.scope)
                        bytes = PreviewCache.size(scope: desk.scope)
                        desk.notify(L("Cache cleared"))
                    }
                }, desk.cancel
            ])
        }
        .onChange(of: desk.currentPage, initial: true) { _, _ in if active { bytes = PreviewCache.size(scope: desk.scope) } }
        .onChange(of: active) { _, visible in if visible { bytes = PreviewCache.size(scope: desk.scope) } }
    }
}

struct HelpScreen: View {
    @EnvironmentObject private var desk: Desk
    @EnvironmentObject private var drive: Drive
    private let answers = [
        ("How do I open a share?", "Paste a link or short code in Search. Save a file to preview it, or use Plus to preview it directly."),
        ("How do I use files offline?", "Open the file menu and choose Download for offline use. Find the copy under On this device."),
        ("Can I leave a transfer?", "Check Transfers for progress. Reopen Billow to resume interrupted work. Check the destination before retrying an unconfirmed upload."),
        ("Why is a file locked?", "If usage exceeds your storage allowance, free up space or choose Plus. Expiring bonus storage does not delete your files."),
        ("How do I stop sharing?", "Go to My shares and choose Stop sharing. Existing saved copies are unchanged."),
        ("How do I restore Plus?", "Use the same Apple account and Billow account, then select Restore purchases on the Plus screen.")
    ]
    var body: some View {
        Column(header: PageHead(title: L("Help & feedback"))) {
            ForEach(answers.indices, id: \.self) { i in
                VStack(alignment: .leading, spacing: 7) {
                    Text(verbatim: L(answers[i].0)).font(.headline)
                    Text(verbatim: L(answers[i].1)).foregroundStyle(Color.secondaryInk)
                }
            }
            SectionLine(title: L("Blocked shares"))
            if drive.index.blocked.isEmpty { Text(verbatim: L("No blocked shares")).foregroundStyle(Color.secondaryInk) }
            ForEach(drive.index.blocked.sorted(), id: \.self) { code in
                RuleButton(title: code, glyph: "ShareLink", value: L("Unblock"), showsDisclosure: false) {
                    do {
                        try drive.editIndex { $0.unblock(code) }
                        desk.notify(L("Share unblocked"))
                    } catch { desk.notice = error.userMessage }
                }
            }
            Button(L("Send feedback")) { desk.contact(.feedback) }.buttonStyle(BillowButton(primary: true))
        }
    }
}

struct DeleteAccountDialog: View {
    let sessionID: UUID
    @EnvironmentObject private var identity: Identity
    @EnvironmentObject private var desk: Desk
    @State private var managing = false
    @State private var pending = Set<Subscriptions.PendingOrder>()
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: L("Delete this account?"))
                .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text(verbatim: L("Account") + " · " + desk.drive.api.owner)
                .font(.footnote.monospacedDigit()).foregroundStyle(Color.secondaryInk)
                .privacySensitive()
            Text(verbatim: L("You’ll lose access to this account. Delete cloud files or stop sharing first if needed."))
            Text(verbatim: L("Save important files first. Unfinished transfers will be removed."))
                .font(.subheadline).foregroundStyle(Color.secondaryInk)
            if !pending.isEmpty {
                Text(verbatim: L("A purchase is pending. If you delete this account, use Restore purchases with the same Apple Account once the purchase is complete."))
                    .font(.subheadline.weight(.medium))
                    .padding(12).background(Color.tintPaper, in: RoundedRectangle(cornerRadius: 14))
                    .accessibilityIdentifier("account.delete.pending")
            }
            Text(verbatim: L("Apple subscriptions continue until you cancel them."))
                .font(.subheadline).foregroundStyle(Color.secondaryInk)
            Button(L("Manage subscriptions")) { managing = true }.buttonStyle(BillowButton())
            if let problem {
                Text(verbatim: problem).font(.subheadline.weight(.medium)).foregroundStyle(Color.ember)
            }
            Button(L(desk.busy ? "Working…" : "Delete account"), action: submit)
                .buttonStyle(BillowButton(primary: true, destructive: true, isLoading: desk.busy))
                .accessibilityIdentifier("account.delete.confirm")
            Button(L("Cancel")) { desk.panel = nil }.buttonStyle(BillowButton())
        }
        .fixedSize(horizontal: false, vertical: true)
        .disabled(desk.busy)
        .accessibilityAction(.escape) { if !desk.busy { desk.panel = nil } }
        .manageSubscriptionsSheet(isPresented: $managing)
    }

    private func submit() {
        guard !desk.busy, !managing, identity.api === desk.drive.api, identity.api?.session?.id == sessionID else { return }
        guard !desk.drive.writing, !desk.transferBusy, !desk.ads.busy else {
            problem = L("Another operation is in progress. Please try again shortly.")
            return
        }
        problem = nil
        desk.activity {
            do {
                let outstanding = try await desk.shop.deleteAccount(identity: identity, sessionID: sessionID, acknowledged: pending)
                if !outstanding.isEmpty {
                    pending = outstanding
                    UIAccessibility.post(notification: .announcement, argument: L("A purchase is pending. If you delete this account, use Restore purchases with the same Apple Account once the purchase is complete."))
                }
            } catch Subscriptions.DeletionError.processing {
                problem = L("A purchase or restore is in progress. Wait for it to finish.")
            } catch Subscriptions.DeletionError.storage {
                problem = L("Purchase records are unavailable. Unlock your device and try again.")
            } catch {
                guard identity.api?.session?.id == sessionID else { return }
                pending.removeAll()
                problem = L("Account deletion could not be confirmed. Please try again.")
            }
            if let problem { UIAccessibility.post(notification: .announcement, argument: problem) }
        }
    }
}

struct AccountDeletedScreen: View {
    let cleanupPending: Bool
    @EnvironmentObject private var identity: Identity

    var body: some View {
        ZStack {
            BillowBackdrop(intensity: 0.1)
            GeometryReader { geometry in
                ScrollView {
                    VStack(spacing: 20) {
                        Image(decorative: "Mark").resizable().scaledToFit().frame(width: 74, height: 74)
                        Text(verbatim: L("Account deleted")).font(.title.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                        if cleanupPending {
                            Text(verbatim: L("Unlock this device and retry local cleanup before signing in."))
                                .foregroundStyle(Color.secondaryInk)
                            Button(L("Retry")) { identity.finishDeletedAccountCleanup() }
                                .buttonStyle(BillowButton(primary: true))
                        } else {
                            Button(L("Sign in")) { identity.returnToLogin() }.buttonStyle(BillowButton(primary: true))
                        }
                    }
                    .multilineTextAlignment(.center).foregroundStyle(Color.ink)
                    .padding(24).billowFrost(radius: 26).frame(maxWidth: 410)
                    .padding(.horizontal, 24).padding(.vertical, 16)
                    .frame(maxWidth: .infinity, minHeight: geometry.size.height)
                }.scrollBounceBehavior(.basedOnSize)
            }
        }.accessibilityIdentifier("account.deleted")
    }
}

private extension Product {
    var planTitle: String {
        guard let cycle = billingCycle, cycle.count == 1 else { return displayName }
        switch cycle.unit {
        case .weekOfYear: return L("Weekly")
        case .month: return L("Monthly")
        case .year: return L("Yearly")
        default: return displayName
        }
    }

    var renewalLabel: String {
        guard let period = subscription?.subscriptionPeriod, let cycle = billingCycle else { return "" }
        switch (cycle.unit, cycle.count) {
        case (.weekOfYear, 1): return L("per week")
        case (.month, 1): return L("per month")
        case (.year, 1): return L("per year")
        default: return "/ " + period.formatted(subscriptionPeriodFormatStyle.locale(appLocale))
        }
    }
}

struct PlansScreen: View {
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var shop: Subscriptions
    @EnvironmentObject var drive: Drive
    @Environment(\.dynamicTypeSize) private var type
    @State private var selected: Term = .year
    @State private var trialPrice: String?
    @State private var manualSelection: Term?
    private func offersTrial(_ term: Term) -> Bool {
        planVerified && shop.canPromoteTrial && Term.monthly(in: products) == term &&
            trialPrice != nil && trialPrice == products[term]?.displayPrice
    }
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
            .buttonStyle(BillowButton(compact: true))
            .disabled(shop.busy)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                BackAction { desk.closePlans() }.disabled(shop.blocksNavigation)
                    .opacity(shop.blocksNavigation ? 0.55 : 1)
                Spacer(minLength: 0)
                if type < .xxLarge && shop.pendingMessage == nil && !shop.restoring { restoreAction }
            }
            .frame(maxWidth: 560).padding(.horizontal, 20).padding(.vertical, 6).protectedBar(atTop: true)
            Hairline().accessibilityHidden(true)

            ScrollViewReader { scroll in
                Column(width: 560, spacing: 22) {
                    if shop.restoring {
                        ProgressMessage(line: L("Restoring purchases…"), centered: true)
                            .padding(12).billowFrost(radius: 18)
                            .id("purchase-feedback")
                    } else if let feedback {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(verbatim: feedback).font(.subheadline.weight(.medium))
                                .fixedSize(horizontal: false, vertical: true)
                            if shop.pendingMessage != nil {
                                Button(L("Restore purchases")) { Task { await shop.restore() } }
                                    .buttonStyle(BillowButton(primary: true)).disabled(shop.busy)
                            }
                        }
                        .fileActionCard()
                        .id("purchase-feedback")
                    }
                    if type >= .xxLarge && shop.pendingMessage == nil && !shop.restoring { restoreAction }
                    benefits
                    VStack(alignment: .leading, spacing: 14) {
                        planChoices
                        billingActions
                    }
                }
                .onChange(of: shop.restoring) { _, active in
                    if active { scroll.scrollTo("purchase-feedback", anchor: .top) }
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
        .task(id: catalogRequest) { [request = catalogRequest] in
            loadingProducts = true
            trialPrice = nil
            catalogError = nil
            do {
                let store = await Storefront.current?.id
                let loaded = try await Term.loadProducts()
                guard !Task.isCancelled, request == catalogRequest else { return }
                guard !loaded.isEmpty else { throw Issue("This subscription is unavailable in your store. Try again.") }
                catalogStore = store
                products = loaded
                if drive.member == nil { _ = try await drive.rights() }
                try Task.checkCancellation()
                try await shop.refreshPlan(in: loaded)
                try Task.checkCancellation()
                let monthly = Term.monthly(in: loaded)
                let price = await Term.trialPrice(for: monthly.flatMap { loaded[$0] })
                let currentStore = await Storefront.current?.id
                guard !Task.isCancelled, request == catalogRequest else { return }
                guard currentStore == store else { catalogRequest += 1; return }
                trialPrice = price
                planVerified = true
                if let manualSelection {
                    // Never substitute a different SKU if the selected one disappears.
                    selected = manualSelection
                } else if let monthly, offersTrial(monthly) {
                    selected = monthly
                } else {
                    selected = loaded[.year] == nil ? .month : .year
                }
                selectCurrentPlan()
                if loaded.count < Term.allCases.count { catalogError = L("This subscription is unavailable in your store. Try again.") }
            } catch {
                guard !Task.isCancelled, request == catalogRequest else { return }
                planVerified = false
                catalogError = error.userMessage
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
            let art = BillowIllustration("PlusCrown")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    title.fixedSize()
                    Spacer(minLength: 0)
                    art.frame(width: 104, height: 78)
                }
                VStack(alignment: .leading, spacing: 8) {
                    art.frame(width: 104, height: 72)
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
            benefit("UploadMark", L("Larger uploads and more active links"))
            if drive.member == false {
                VStack(alignment: .leading, spacing: 4) {
                    if TransferLimits(plus: false, quota: drive.quota).requiresPlusForUploads {
                        Text(verbatim: L("Uploads require Plus."))
                    } else {
                        Text(verbatim: L("Free upload limit per file") + " · " + formatBytes(drive.quota.uploadMaximum))
                        Text(verbatim: L("Upload speed") + " · " + formatBytes(drive.quota.uploadRate) + "/s")
                    }
                }
                .font(.footnote).foregroundStyle(Color.secondaryInk)
                .fixedSize(horizontal: false, vertical: true).padding(.leading, 34)
                Text(verbatim: L("Active link limit") + " · " + String(drive.quota.activeLinks))
                    .font(.footnote).foregroundStyle(Color.secondaryInk).padding(.leading, 34)
            }
            benefit("ShareLink", L("Preview shared files before saving"))
            Text(verbatim: L("Browse your files without ads."))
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
            if loadingProducts && products.isEmpty {
                ProgressMessage(line: L("Loading…"))
            } else {
                if planVerified, let plan = shop.plan, plan.owned,
                   let current = Term.allCases.first(where: { $0.productID == plan.product }), products[current] == nil {
                    Text(verbatim: L("Current plan"))
                        .font(.headline)
                }
                if !products.isEmpty {
                    VStack(spacing: 10) {
                        ForEach([Term.year, .month]) { term in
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
            Text(verbatim: L("Subscriptions renew automatically unless canceled in your Apple account before renewal."))
                .font(.footnote).foregroundStyle(Color.secondaryInk).fixedSize(horizontal: false, vertical: true)
            if shop.pendingMessage == nil && !shop.restoring {
                if loadingProducts && !products.isEmpty {
                    ProgressMessage(line: L("Loading…"), centered: true).frame(minHeight: 52)
                } else {
                    purchaseButton
                }
            }
            if planVerified, let plan = shop.plan, plan.owned, let date = plan.renewal {
                Text(verbatim: L(plan.autoRenews ? "Renews" : "Access until") + " · " + date.formatted(date: .abbreviated, time: .omitted))
                    .font(.subheadline.weight(.medium))
            }
            if shop.busy && !shop.restoring {
                ProgressMessage(line: L("Checking your purchase…"), centered: true)
            } else if !shop.busy, drive.member == true, feedback == nil {
                Text(verbatim: L("Plus is active")).font(.subheadline.weight(.semibold)).foregroundStyle(Color.brand)
            }
            TextAction(L("Manage subscriptions")) { managingSubscriptions = true }.disabled(shop.busy)
            Hairline()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 20) { legalLinks }.fixedSize(horizontal: true, vertical: true)
                VStack(spacing: 0) { legalLinks }
            }.frame(maxWidth: .infinity).disabled(shop.busy)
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

    private func canSwitch(to product: Product) -> Bool {
        guard planVerified, let plan = shop.plan, plan.owned, drive.member == true else { return false }
        return plan.group == product.subscription?.subscriptionGroupID && plan.product != product.id && plan.next != product.id
    }

    private func selectCurrentPlan() {
        guard manualSelection == nil, planVerified, let plan = shop.plan, plan.owned,
              let term = Term.allCases.first(where: { products[$0]?.id == plan.product }) else { return }
        selected = term
    }

    private var canChoose: Bool {
        guard planVerified, shop.pendingMessage == nil else { return false }
        if let plan = shop.plan { return plan.owned && drive.member == true }
        return drive.member == false
    }

    @ViewBuilder private var purchaseButton: some View {
        if let product = products[selected], !loadingProducts, canChoose, shop.plan == nil || canSwitch(to: product) {
            let term = selected
            let trial = offersTrial(term)
            let store = catalogStore
            let original = shop.plan?.original
            let request = catalogRequest
            let action = shop.plan != nil ? String(format: L("Switch to %@"), product.planTitle)
                : L(trial ? "Start 3-day free trial" : "Continue")
            let price = product.displayPrice + " " + product.renewalLabel
            Button {
                guard !shop.busy, !shop.checkingAdEligibility, !loadingProducts, canChoose,
                      selected == term, catalogRequest == request, trial == offersTrial(term),
                      original == shop.plan?.original else { return }
                Task {
                    guard desk.currentPage == .plans, selected == term, catalogRequest == request else { return }
                    await shop.purchase(term, product: product, storefront: store,
                                        switchingFrom: original, expectingTrial: trial)
                }
            } label: {
                if trial {
                    Text(verbatim: action).fixedSize(horizontal: false, vertical: true)
                } else {
                    ViewThatFits(in: .horizontal) {
                        Text(verbatim: action + " · " + price).fixedSize()
                        VStack(spacing: 4) {
                            Text(verbatim: action)
                            Text(verbatim: price).monospacedDigit()
                        }.fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .buttonStyle(BillowButton(primary: true, isLoading: shop.busy && !shop.restoring))
            .disabled(shop.busy || shop.checkingAdEligibility)
            .accessibilityValue(Text(verbatim: shop.busy && !shop.restoring ? L("Checking your purchase…") : ""))
            if trial {
                Text(verbatim: String(format: L("3 days free, then %@/month. Cancel at least 24 hours before the trial ends to avoid being charged."),
                                      locale: appLocale, product.displayPrice))
                    .font(.footnote).foregroundStyle(Color.ink).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity)
            }
        }
    }

    private func annualComparison(_ product: Product) -> String? {
        guard product.billingCycle == .yearly, let slot = Term.monthly(in: products),
              let monthly = products[slot], monthly.price > 0,
              monthly.subscription?.subscriptionGroupID == product.subscription?.subscriptionGroupID,
              monthly.priceFormatStyle.currencyCode == product.priceFormatStyle.currencyCode else { return nil }
        let monthlyCost = product.price / 12
        let percentage = (1 - monthlyCost / monthly.price) * 100
        let savings = Int(NSDecimalNumber(decimal: percentage).doubleValue.rounded())
        guard savings > 0, savings < 100 else { return nil }
        return L("Save") + " \(savings)% · " + monthlyCost.formatted(product.priceFormatStyle) + " " + L("per month")
    }

    private func planRow(_ term: Term, product: Product) -> some View {
        let current = planVerified && shop.plan?.owned == true && shop.plan?.product == product.id
        let scheduled = planVerified && shop.plan?.owned == true && !current && shop.plan?.next == product.id
        // Browsing live prices is independent of whether the account can buy or switch.
        let checked = selected == term
        let outline = RoundedRectangle(cornerRadius: 18, style: .continuous)
        let name = VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: product.planTitle).font(.headline)
            if term == selected && offersTrial(term) {
                Text(verbatim: L("3-day free trial")).font(.footnote.weight(.semibold)).foregroundStyle(Color.brand)
                    .padding(.horizontal, 9).padding(.vertical, 4).background(Color.brand.opacity(0.10), in: Capsule())
            }
            if let comparison = annualComparison(product) {
                Text(verbatim: comparison).font(.footnote.weight(.semibold)).foregroundStyle(Color.brand)
            }
            if current || scheduled || (checked && canChoose && canSwitch(to: product)) {
                Text(verbatim: L(current ? "Current plan" : scheduled ? "At next renewal" : "Switch to this plan"))
                    .font(.footnote).foregroundStyle(Color.secondaryInk)
            }
        }
        let trial = term == selected && offersTrial(term)
        let price = Text(verbatim: trial ? String(format: L("Then %@/month"), locale: appLocale, product.displayPrice)
                                         : product.displayPrice)
            .font(trial ? .headline : .title3.weight(.semibold)).monospacedDigit()
        let period = Text(verbatim: product.renewalLabel)
            .font(.subheadline).foregroundStyle(Color.secondaryInk)
        return Button {
            guard !shop.busy else { return }
            if selected != term { choiceTick.toggle() }
            manualSelection = term
            selected = term
            loadingProducts = true
            catalogRequest += 1
            if canChoose { shop.status = nil }
        } label: {
            HStack(spacing: 12) {
                if checked && loadingProducts {
                    LoadingGlyph(size: 18, color: .brand).frame(width: 24, height: 24)
                } else {
                    CheckField(selected: checked)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        name.fixedSize()
                        Spacer(minLength: 0)
                        VStack(alignment: .trailing, spacing: 2) { price; if !trial { period } }.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 4) { name; price; if !trial { period } }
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
        .accessibilityIdentifier("plan." + term.rawValue)
        .accessibilityAddTraits(checked ? .isSelected : [])
        .disabled(shop.busy)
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
        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            if response.isForMainFrame, let http = response.response as? HTTPURLResponse,
               http.statusCode >= 400 || !response.canShowMIMEType {
                parent.loading = false
                parent.problem = L("This page is unavailable. Please try again later.")
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            parent.loading = false
            parent.problem = L("This page is unavailable. Please try again later.")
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
            parent.problem = error.userMessage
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
