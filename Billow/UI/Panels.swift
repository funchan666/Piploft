import SwiftUI
import StoreKit

struct PanelHost: View {
    let panel: Panel
    @EnvironmentObject private var ads: Advertising
    @EnvironmentObject private var drive: Drive
    @EnvironmentObject private var shop: Subscriptions
    @EnvironmentObject private var desk: Desk
    @Environment(\.dynamicTypeSize) private var type
    @FocusState private var editingName: Bool
    @State private var sheetHeight: CGFloat = 0
    private var sheetDetents: Set<PresentationDetent> {
        guard sheetHeight > 0 else { return [.medium, .large] }
        if sheetHeight < 330 { return [.height(sheetHeight)] }
        return [.height(sheetHeight), .large]
    }
    private var dismissKeyboard: (() -> Void)? {
        guard case .name = panel else { return nil }
        return { editingName = false }
    }
    var body: some View {
        ZStack {
            switch panel {
            case .welcome: WelcomeScreen()
            case .adGuide(let before, _): AdFreeGuide(beforeAd: before)
            case .web(let title, let url, let privacyPolicy, let back):
                WebPage(title: title, url: url, back: back)
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        if privacyPolicy && ads.optionsRequired {
                            TextAction(L("Ad privacy choices")) { desk.activity { try await ads.privacy() } }
                                .frame(maxWidth: .infinity).background(Color.surface)
                        }
                    }
            case .language, .reportAd:
                Color.clear.sheet(isPresented: Binding(get: { true }, set: { if !$0 { desk.panel = nil } })) {
                    ScrollView {
                        contents.padding(22).frame(maxWidth: 580)
                            .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { sheetHeight = $0 }
                    }
                        .presentationDetents(sheetDetents).presentationDragIndicator(.visible)
                        .presentationBackground(.regularMaterial)
                }
            default:
                Color.black.opacity(0.42).ignoresSafeArea().accessibilityHidden(true)
                if let dismissKeyboard { KeyboardBackdrop(dismiss: dismissKeyboard).ignoresSafeArea() }
                GeometryReader { proxy in
                    DialogPlacement(blocks: Self.blocks(proxy)) {
                        FittingPanel(dismissKeyboard: dismissKeyboard) { contents }
                    }
                }
            }
        }.foregroundStyle(Color.ink)
    }
    static func blocks(_ g: GeometryProxy) -> [CGRect] {
        guard #available(iOS 27.1, *) else { return [] }
        return (g.reservedRegions(kind: .occlusion) + g.reservedRegions(kind: .division)).filter(\.isActive).map(
            \.frame)
    }
    private func actionButtons(_ choices: [Choice]) -> some View {
        ForEach(choices) { choice in
            Button(role: choice.destructive ? .destructive : nil, action: choice.run) {
                Text(verbatim: choice.title)
            }.buttonStyle(BillowButton(primary: choice.primary || choice.destructive, destructive: choice.destructive))
        }
    }
    @ViewBuilder private var contents: some View {
        switch panel {
        case .preview(let offer): PreviewOfferView(offer: offer)
        case .note(let note):
            let showReward = note.rewardBytes == drive.quota.reward && !shop.busy && !shop.suppressesAds && ads.mayReward
            let menu = note.actions.contains { $0.glyph != nil || $0.selected != nil }
            let close = note.kind == .storage || menu
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(verbatim: note.title).font(.title2.weight(.semibold)).tracking(-0.5)
                            .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                        Spacer(minLength: 6)
                        if close {
                            CloseControl { desk.panel = nil }
                        }
                    }
                    if !note.detail.isEmpty {
                        Text(verbatim: note.detail).font(.subheadline).foregroundStyle(Color.secondaryInk)
                    }
                    if note.kind == .storage,
                       let used = drive.inventory?.used, let capacity = drive.capacity {
                        StorageMeter(used: used, capacity: capacity, base: drive.member == false ? drive.quota.base : nil)
                    }
                    if note.kind == .saved { Glyph(name: "Selected", size: 24).foregroundStyle(Color.green) }
                    if showReward, let bytes = note.rewardBytes {
                        Text(verbatim: Quota.rewardText(bytes: bytes)).font(.subheadline.weight(.semibold))
                    }
                }
                let choices = note.actions.filter { (!close || !$0.isCancel) && ($0.rewardBytes == nil || showReward) }
                if showReward || (note.kind == .storage && drive.index.rewards.contains { $0.day == Quota.day && $0.bytes > 0 }) {
                    Text(verbatim: L("When the extra space expires, your files stay in your drive. Over-limit files may be locked."))
                        .font(.footnote).foregroundStyle(Color.secondaryInk)
                }
                if menu {
                    VStack(spacing: 2) {
                        ForEach(choices) { option in
                            if option.destructive { Hairline().padding(.vertical, 5) }
                            Button(action: option.run) {
                                HStack(spacing: 13) {
                                    if let glyph = option.glyph {
                                        Glyph(name: glyph, size: 20).foregroundStyle(option.destructive ? Color.ember : .brand)
                                    }
                                    Text(verbatim: option.title).multilineTextAlignment(.leading)
                                    Spacer(minLength: 0)
                                    if option.selected == true { Glyph(name: "Selected", size: 17).foregroundStyle(Color.brand) }
                                }
                                .foregroundStyle(option.destructive ? Color.ember : .ink)
                                .padding(.horizontal, 10).padding(.vertical, 8)
                                .frame(minHeight: 48).contentShape(Rectangle())
                                .background(option.selected == true ? Color.tintPaper : .clear, in: RoundedRectangle(cornerRadius: 13))
                            }.buttonStyle(BillowPress()).accessibilityAddTraits(option.selected == true ? .isSelected : [])
                        }
                    }
                } else {
                    if choices.count == 2, choices.contains(where: { $0.destructive }), !type.isAccessibilitySize {
                        // Only place destructive confirmations side by side if both labels fit.
                        ViewThatFits(in: .horizontal) {
                            ConfirmationRow { actionButtons(Array(choices.reversed())) }
                            VStack(spacing: 10) { actionButtons(choices) }
                        }
                    } else {
                        VStack(spacing: 10) { actionButtons(choices) }
                    }
                }
            }
        case .name(let title, let value, let prompt, let allowsEmpty, let lockExtension, let returnTo, let action):
            NamePanel(title: title, original: value, prompt: prompt ?? L(value.isEmpty ? "Folder name" : "File name"), allowsEmpty: allowsEmpty, lockExtension: lockExtension,
                focus: $editingName, returnTo: returnTo, action: action)
        case .destination(let req): DestinationPanel(request: req)
        case .deleteAccount(let id): DeleteAccountDialog(sessionID: id).id(id)
        case .language: LanguagePanel()
        case .reportAd(let recipient, let impression, let topic):
            AdReportPanel(recipient: recipient, impression: impression, topic: topic)
        case .web, .welcome, .adGuide: EmptyView()
        }
    }
}

// ViewThatFits must measure two equal columns. A normal HStack can report
// success after wrapping only the longer of the two confirmation buttons.
private struct ConfirmationRow: Layout {
    private let gap: CGFloat = 10

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let required = (sizes.map(\.width).max() ?? 0) * 2 + gap
        let proposed = proposal.width ?? required
        return CGSize(width: proposed.isFinite ? max(required, proposed) : required, height: sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let width = max(0, (bounds.width - gap) / 2)
        for (index, child) in subviews.enumerated() {
            let origin = CGPoint(x: bounds.minX + CGFloat(index) * (width + gap), y: bounds.midY)
            child.place(at: origin, anchor: .leading, proposal: ProposedViewSize(width: width, height: bounds.height))
        }
    }
}

private struct ContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
private struct FittingPanel<Content: View>: View {
    let content: Content
    let dismissKeyboard: (() -> Void)?
    @State private var contentHeight: CGFloat?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    init(dismissKeyboard: (() -> Void)?, @ViewBuilder content: () -> Content) {
        self.dismissKeyboard = dismissKeyboard
        self.content = content()
    }
    var body: some View {
        ScrollView {
            content.padding(.horizontal, 22).padding(.vertical, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background { if let dismissKeyboard { KeyboardBackdrop(dismiss: dismissKeyboard) } }
                .background {
                    GeometryReader { geometry in
                        Color.clear.preference(key: ContentHeightKey.self, value: geometry.size.height)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
        }.scrollBounceBehavior(.basedOnSize).scrollDismissesKeyboard(.interactively)
            .frame(maxHeight: contentHeight)
            .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
            .billowFrost(radius: 26)
            .shadow(color: .black.opacity(0.09), radius: 22, y: 10)
            .opacity(contentHeight == nil ? 0 : 1)
            .scaleEffect(contentHeight == nil && !reduceMotion ? 0.97 : 1)
            .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: contentHeight != nil)
            .onPreferenceChange(ContentHeightKey.self) { height in
                if height > 0, contentHeight != height.rounded(.up) { contentHeight = height.rounded(.up) }
            }
    }
}

// These buttons only open PlansScreen. Never advertise a trial using a cached eligibility bit.
private struct TrialAction<Content: View>: View {
    @EnvironmentObject private var drive: Drive
    @EnvironmentObject private var shop: Subscriptions
    @Environment(\.scenePhase) private var phase
    @State private var price: String?
    @State private var revision = 0
    let content: (String?) -> Content

    private var available: Bool {
        phase == .active && drive.member == false && !shop.suppressesAds && !shop.busy && shop.canPromoteTrial
    }

    var body: some View {
        content(available ? price : nil)
            .onChange(of: shop.catalogRevision) { _, _ in revision += 1 }
            .task(id: available ? revision : nil) {
                price = nil
                guard available else { return }
                let store = await Storefront.current?.id
                guard let catalog = try? await Term.loadProducts(),
                      let offer = await Term.trialPrice(for: catalog[.month]),
                      await Storefront.current?.id == store, !Task.isCancelled, available else { return }
                price = offer
            }
            .task {
                for await _ in Storefront.updates {
                    guard !Task.isCancelled else { return }
                    revision += 1
                }
            }
    }
}

private struct PreviewOfferView: View {
    let offer: PreviewOffer
    @EnvironmentObject private var desk: Desk
    @EnvironmentObject private var ads: Advertising
    @EnvironmentObject private var drive: Drive
    @EnvironmentObject private var shop: Subscriptions
    @Environment(\.scenePhase) private var phase
    @State private var availability: Advertising.PreviewAvailability = .loading
    @State private var displayedUnit: String?
    @State private var retry = 0

    private struct RequestKey: Equatable {
        let unit: String?
        let awaitingConsent: Bool
        let retry: Int
    }

    private var awaitingConsent: Bool {
        offer.canReward && phase == .active && ads.awaitingPreviewConsent
    }

    private var unit: String? {
        guard offer.canReward, phase == .active, drive.member == false, !shop.suppressesAds,
              shop.pendingMessage == nil else { return nil }
        return ads.preloadUnit(5)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Text(verbatim: L("Preview with Plus")).font(.title2.bold())
                    .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                CloseControl { desk.panel = nil }
            }
            Text(verbatim: offer.name).font(.headline).lineLimit(2).truncationMode(.middle)
            Text(verbatim: L("Save for free or use Plus to preview without saving."))
                .font(.subheadline).foregroundStyle(Color.secondaryInk).fixedSize(horizontal: false, vertical: true)
            Button(action: offer.upgrade) { Text(verbatim: L("Get Plus")) }
                .buttonStyle(BillowButton(primary: true))
            if awaitingConsent {
                watchButton(loading: ads.busy)
            } else if let unit {
                switch displayedUnit == unit ? availability : .loading {
                case .loading:
                    watchButton(loading: true)
                case .ready:
                    watchButton(loading: false)
                case .retry:
                    VStack(spacing: 4) {
                        watchButton(loading: false, retryLoad: true)
                        Text(verbatim: L("The ad couldn’t be shown. Try again."))
                            .font(.footnote).foregroundStyle(Color.secondaryInk)
                    }.frame(maxWidth: .infinity)
                case .unavailable:
                    EmptyView()
                }
            }
            TextAction(L("Save to my drive"), offer.save).frame(maxWidth: .infinity)
        }
        .task(id: RequestKey(unit: unit, awaitingConsent: awaitingConsent, retry: retry)) {
            // The card can still receive updates while it animates out to present the ad.
            guard case .preview = desk.panel, !Task.isCancelled else { return }
            displayedUnit = nil
            guard phase == .active, offer.canReward else { return }
            if awaitingConsent {
                ads.trace("watch_pending", at: .sharePreview, type: 5, reason: "consent_pending")
                return
            }
            guard let unit else {
                ads.traceBlocked(at: .sharePreview, type: 5, fallback: "reward_unavailable")
                return
            }
            while !Task.isCancelled, self.unit == unit {
                availability = .loading
                let result = await ads.preparePreviewReward(for: unit)
                guard !Task.isCancelled, self.unit == unit else { return }
                displayedUnit = unit
                availability = result
                guard case .ready(let expiry) = result else { return }
                ads.trace("watch_available", at: .sharePreview, type: 5)
                do { try await Task.sleep(until: expiry, clock: .continuous) } catch { return }
            }
        }
        .accessibilityAction(.escape) { desk.panel = nil }
    }

    private func watchButton(loading: Bool, retryLoad: Bool = false) -> some View {
        Button {
            if retryLoad { retry += 1 } else { offer.watch() }
        } label: { Text(verbatim: L("Watch ad to preview once")) }
            .buttonStyle(BillowButton(isLoading: loading))
            .disabled(loading || desk.busy)
            .accessibilityIdentifier("share.watchAdToPreview")
            .accessibilityValue(Text(verbatim: loading ? L("Loading…") : ""))
    }
}

private struct AdFreeGuide: View {
    let beforeAd: Bool
    @EnvironmentObject private var desk: Desk
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @ScaledMetric(relativeTo: .title) private var titleSize: CGFloat = 26
    @ScaledMetric(relativeTo: .body) private var textSize: CGFloat = 15
    @ScaledMetric(relativeTo: .headline) private var buttonSize: CGFloat = 16
    @State private var remaining = 3

    var body: some View {
        GeometryReader { proxy in
            let margin = proxy.billowContentMargins
            let small = proxy.size.height < 610 || type.isAccessibilitySize
            let width = min(small ? 170 : 296, max(96, proxy.size.width - 64))
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    if beforeAd && remaining == 0 {
                        Text(verbatim: L("Continue with an ad"))
                            .font(.footnote.weight(.medium)).foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                            .accessibilityHidden(true)
                    }
                    close
                }
                .padding(.top, 5).padding(.leading, max(20, margin.leading))
                .padding(.trailing, max(20, margin.trailing)).protectedBar(atTop: true)
                ScrollView {
                    VStack(spacing: 0) {
                        Spacer(minLength: 12)
                        Image(decorative: "AdFreeHeroGlass").resizable().scaledToFit()
                            .frame(maxWidth: width).accessibilityHidden(true)
                        Text(verbatim: L("Ad-free")).font(.system(size: titleSize, weight: .bold))
                            .tracking(-0.4).foregroundStyle(Color(billowRGB: 0x161922))
                            .accessibilityAddTraits(.isHeader).padding(.top, small ? 12 : 24)
                        Text(verbatim: L("Enjoy Billow Plus with 10 TB cloud storage, unlimited file previews, high-speed transfers, and large file uploads — completely ad-free."))
                            .font(.system(size: textSize)).lineSpacing(4)
                            .foregroundStyle(Color(billowRGB: 0x5B6473))
                            .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4).padding(.top, 12)
                        Spacer(minLength: 32)
                        upgradeButton
                            .protectedBar().padding(.bottom, small ? 16 : 42)
                    }
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 470, minHeight: max(0, proxy.size.height - 49))
                    .padding(.leading, max(28, margin.leading)).padding(.trailing, max(28, margin.trailing))
                    .frame(maxWidth: .infinity)
                }.scrollBounceBehavior(.basedOnSize)
            }
        }
        .background {
            LinearGradient(stops: [
                .init(color: Color(billowRGB: 0x4768EE), location: 0),
                .init(color: Color(billowRGB: 0x88A5FA), location: 0.17),
                .init(color: Color(billowRGB: 0xD3E1FF), location: 0.34),
                .init(color: Color(billowRGB: 0xF3F7FF), location: 0.49),
                .init(color: .white, location: 0.60), .init(color: .white, location: 1)
            ], startPoint: .top, endPoint: .bottom).ignoresSafeArea()
        }
        .task(id: phase) {
            guard phase == .active else { return }
            while remaining > 0 {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard !Task.isCancelled else { return }
                remaining -= 1
            }
        }
        .accessibilityAction(.escape) { dismiss() }
    }

    private var upgradeButton: some View {
        TrialAction { price in
            VStack(spacing: 10) {
                Button { desk.finishAdGuide(upgrade: true) } label: {
                    Text(verbatim: L(price == nil ? "Get Billow Plus" : "Try 3 Days Free"))
                        .font(.system(size: buttonSize, weight: .semibold)).foregroundStyle(.white)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 14).padding(.vertical, 12)
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .background(LinearGradient(colors: [Color(billowRGB: 0x4361E5), Color(billowRGB: 0x2942B8)],
                                                   startPoint: .top, endPoint: .bottom),
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .shadow(color: Color(billowRGB: 0x2942B8).opacity(0.28), radius: 14, y: 8)
                }.buttonStyle(BillowPress())
                Text(verbatim: (price == nil ? "" : L("Get Billow Plus") + " · ") + L("Cancel anytime"))
                    .font(.caption).foregroundStyle(Color(billowRGB: 0x5B6473))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func dismiss() {
        if remaining == 0 { desk.finishAdGuide(upgrade: false) }
    }

    private var close: some View {
        Button(action: dismiss) {
            Text(verbatim: remaining == 0 ? "×" : String(format: "%02d", remaining))
                .font(.system(size: remaining == 0 ? 21 : 13.5, weight: .medium)).monospacedDigit()
                .foregroundStyle(.white).frame(minWidth: 52, minHeight: 30)
                .background(Color(billowRGB: 0x162252).opacity(opaque ? 1 : 0.42), in: Capsule())
                .frame(minHeight: 44).contentShape(Rectangle())
                .contentTransition(reduceMotion ? .identity : .numericText(countsDown: true))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: remaining)
        }
        .buttonStyle(BillowPress()).disabled(remaining > 0)
        .accessibilityLabel(Text(verbatim: L(beforeAd ? "Continue with an ad" : "Close")))
        .accessibilityValue(Text(verbatim: remaining == 0 ? "" : String(remaining)))
    }
}

private struct WelcomeScreen: View {
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var type
    @State private var benefits = false

    var body: some View {
        GeometryReader { geometry in
            let margins = geometry.billowContentMargins
            let compact = type.isAccessibilitySize || geometry.size.height < 578
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        HStack(spacing: 12) {
                            if benefits {
                                BackAction { benefits = false }
                            } else {
                                Text(verbatim: "Billow").font(.system(.title2, design: .serif, weight: .semibold))
                            }
                            Spacer()
                            Text(verbatim: benefits ? "2 / 2" : "1 / 2")
                                .font(.subheadline.monospacedDigit()).foregroundStyle(Color.secondaryInk)
                        }
                        .frame(minHeight: 44).protectedBar(atTop: true).id("welcome-top")

                        BillowIllustration(benefits ? "PlusCrown" : "DriveHarbor")
                            .frame(maxWidth: 230).frame(height: compact ? 94 : 186)
                            .frame(maxWidth: .infinity)
                            .id(benefits)
                            .transition(.opacity)
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: benefits)
                        Text(verbatim: L(benefits ? "Billow Plus" : "Welcome to Billow"))
                            .font(.system(.largeTitle, design: .serif, weight: .semibold))
                            .tracking(-0.8).fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)
                        if benefits {
                            VStack(alignment: .leading, spacing: 12) {
                                benefit("BillowDrive", String(format: L("%@ of cloud storage"), locale: appLocale,
                                                              formatBytes(10_000_000_000_000)))
                                benefit("Transfer", L("Faster transfers with Plus") + " · " + L("Free downloads: 300 KB/s"))
                                benefit("UploadMark", L("Larger uploads and more active links"))
                                benefit("ShareLink", L("Preview shared files before saving"))
                            }
                        } else {
                            VStack(alignment: .leading, spacing: 12) {
                                benefit("Folder", L("Organize files in folders"))
                                benefit("ShareLink", L("Save files from shared links"))
                                benefit("Transfer", L("Download for offline use"))
                                benefit("Play", L("Resume playback"))
                            }
                        }
                        Text(verbatim: L(benefits ? "Browse your files without ads."
                                                 : "Keep your files together, online and offline."))
                            .font(.body).foregroundStyle(Color.secondaryInk).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 6)
                        VStack(spacing: 10) {
                            if benefits {
                                TrialAction { price in
                                    choice(L(price == nil ? "View paid plans" : "Try 3 Days Free"),
                                           detail: price.map { String(format: L("Then %@/month"), locale: appLocale, $0) } ?? L("Billow Plus"),
                                           primary: true) {
                                        desk.finishWelcome(viewPlans: true)
                                    }
                                }
                            } else {
                                Button(L("Next")) { benefits = true }.buttonStyle(BillowButton(primary: true))
                            }
                            TextAction(L("Use for free")) { desk.finishWelcome(viewPlans: false) }
                        }.protectedBar()
                    }
                    .frame(maxWidth: 500, minHeight: max(0, geometry.size.height - 36), alignment: .topLeading)
                    .padding(.top, 10).padding(.bottom, 26)
                    .padding(.leading, max(22, margins.leading)).padding(.trailing, max(22, margins.trailing))
                    .frame(maxWidth: .infinity)
                }.scrollBounceBehavior(.basedOnSize)
                .onChange(of: benefits) { _, next in
                    scroll.scrollTo("welcome-top", anchor: .top)
                    UIAccessibility.post(notification: .screenChanged, argument: L(next ? "Billow Plus" : "Welcome to Billow"))
                }
            }
        }
        .foregroundStyle(Color.ink)
        .background { BillowBackdrop(intensity: 0.065) }
    }

    private func benefit(_ art: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Glyph(name: art, size: 20).foregroundStyle(Color.brand)
            Text(verbatim: text).font(.headline).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func choice(_ title: String, detail: String, primary: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: title).font(.headline)
                    Text(verbatim: detail).font(.subheadline)
                        .foregroundStyle(primary ? Color.actionLabel : .secondaryInk)
                }.frame(maxWidth: .infinity, alignment: .leading)
                Glyph(name: "Back", size: 12, forward: true)
            }
            .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
        }.buttonStyle(BillowButton(primary: primary))
    }
}
private struct DialogPlacement: Layout {
    let blocks: [CGRect]
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let frame = CGRect(origin: .zero, size: bounds.size).insetBy(dx: 16, dy: 12)
        func fit(_ area: CGRect) -> CGRect {
            let width = min(460, max(1, area.width))
            let available = max(1, area.height)
            let size = child.sizeThatFits(ProposedViewSize(width: width, height: available))
            let height = min(available, size.height)
            return CGRect(x: area.midX - width / 2, y: area.midY - height / 2, width: width, height: height)
        }
        var areas = [frame]
        for block in blocks {
            areas = areas.flatMap { area -> [CGRect] in
                let hit = area.intersection(block)
                guard !hit.isNull, fit(area).intersects(hit) else { return [area] }
                return [
                    CGRect(x: area.minX, y: area.minY, width: hit.minX - area.minX, height: area.height),
                    CGRect(x: hit.maxX, y: area.minY, width: area.maxX - hit.maxX, height: area.height),
                    CGRect(x: area.minX, y: area.minY, width: area.width, height: hit.minY - area.minY),
                    CGRect(x: area.minX, y: hit.maxY, width: area.width, height: area.maxY - hit.maxY),
                ].filter { $0.width > 0 && $0.height > 0 }
            }
        }
        let target = areas.map(fit).max { $0.width * $0.height < $1.width * $1.height } ?? fit(frame)
        child.place(
            at: CGPoint(x: bounds.minX + target.minX, y: bounds.minY + target.minY), anchor: .topLeading,
            proposal: ProposedViewSize(target.size))
    }
}
enum AccountPolicy: String, Identifiable, CaseIterable {
    case terms, privacy
    var id: Self { self }
    var title: String { self == .terms ? L("Terms of use") : L("Privacy policy") }
    var url: URL? {
        guard let base = Wire.url(Settings.value(rawValue)), var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        parts.queryItems = (parts.queryItems ?? []).filter { $0.name != "embed" } + [URLQueryItem(name: "embed", value: "1")]
        return parts.url
    }
}

struct WebPage: View {
    let title: String
    let url: URL?
    let back: () -> Void
    @State private var problem: String?
    @State private var loading = true
    @State private var displayedURL: URL?
    @State private var attempt = 0
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                BackAction(action: back)
                Text(verbatim: title)
                    .font(.title3.weight(.semibold)).tracking(-0.35)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity).accessibilityAddTraits(.isHeader)
                Color.clear.frame(width: 44, height: 44).overlay {
                    if url != nil && loading && problem == nil {
                        LoadingGlyph(size: 18).accessibilityElement(children: .ignore)
                            .accessibilityLabel(Text(verbatim: L("Loading…")))
                    }
                }
            }.padding(.horizontal, 20).padding(.vertical, 8).protectedBar(atTop: true)
            Hairline()
            if let problem {
                Problem(message: problem) {
                    self.problem = nil
                    attempt += 1
                }.padding(.horizontal, 20).frame(maxHeight: .infinity)
            } else if let url {
                PolicyReader(url: url, problem: $problem, loading: $loading, displayedURL: $displayedURL, attempt: attempt)
            } else {
                Column(width: 580, canvas: .surface) {
                    Text(verbatim: L("This page is unavailable. Please try again later."))
                        .font(.body).foregroundStyle(Color.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .foregroundStyle(Color.ink).background(Color.surface.ignoresSafeArea())
            .accessibilityAction(.escape, back)
    }
}
private struct PanelHeading: View {
    let title: String
    let action: String
    var cancel: (() -> Void)? = nil
    @EnvironmentObject private var desk: Desk

    var body: some View {
        let heading = Text(verbatim: title).font(.title2.weight(.semibold)).tracking(-0.45)
            .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
        let close = CloseControl(label: action) { if let cancel { cancel() } else { desk.panel = nil } }
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                heading.fixedSize()
                Spacer(minLength: 0)
                close.fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                close.frame(maxWidth: .infinity, alignment: .trailing)
                heading
            }
        }
    }
}

struct NamePanel: View {
    let title: String
    let prompt: String
    let allowsEmpty: Bool
    let original: String
    let suffix: String
    let returnTo: FolderPickerRequest?
    let action: (String) -> Void
    @EnvironmentObject var desk: Desk
    @State private var name: String
    @FocusState.Binding var focus: Bool
    init(title: String, original: String, prompt: String, allowsEmpty: Bool, lockExtension: Bool, focus: FocusState<Bool>.Binding,
         returnTo: FolderPickerRequest?, action: @escaping (String) -> Void) {
        self.title = title
        self.prompt = prompt
        self.allowsEmpty = allowsEmpty
        self._focus = focus
        self.action = action
        self.returnTo = returnTo
        self.original = original
        let ext = (original as NSString).pathExtension
        let suffix = lockExtension && !ext.isEmpty ? "." + ext : ""
        self.suffix = suffix
        _name = State(initialValue: String(original.dropLast(suffix.count)))
    }
    private var proposed: String {
        guard !suffix.isEmpty, trimmed.lowercased().hasSuffix(suffix.lowercased()) else { return trimmed + suffix }
        return String(trimmed.dropLast(suffix.count)) + suffix
    }
    var valid: Bool {
        (allowsEmpty || (!trimmed.isEmpty && proposed != suffix)) && proposed != original && !trimmed.contains("/")
    }
    var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PanelHeading(title: title, action: L("Cancel"), cancel: cancel)
            HStack(spacing: 6) {
                TextField("", text: $name, prompt: Text(verbatim: prompt))
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                .focused($focus)
                .accessibilityLabel(Text(verbatim: title))
                .submitLabel(.done).onSubmit { commit() }
                if !name.isEmpty { CloseControl(label: L("Clear")) { name = ""; focus = true } }
                if !suffix.isEmpty { Text(verbatim: suffix).foregroundStyle(Color.secondaryInk).lineLimit(1) }
            }.fieldSurface(focused: focus)
            Button(L("Save")) { commit() }.buttonStyle(BillowButton(primary: true)).disabled(!valid)
        }
        .onAppear { focus = true }
        .accessibilityAction(.escape, cancel)
    }
    private func cancel() {
        focus = false
        desk.panel = returnTo.map(Panel.destination)
    }
    func commit() {
        guard valid else { return }
        focus = false
        action(proposed)
    }
}
struct DestinationPanel: View {
    let request: FolderPickerRequest
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    @State private var parent: Int64
    @State private var nodes: [Entry] = []
    @State private var parentOf: [Int64: Int64] = [:]
    @State private var labels: [Int64: String] = [:]
    @State private var loading = true
    @State private var problem: String?
    @State private var retry = 0
    init(request: FolderPickerRequest) {
        self.request = request
        _parent = State(initialValue: request.initial)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PanelHeading(title: request.title, action: L("Cancel"))
            currentFolder
            TextAction(L("New folder")) {
                let target = parent
                let previous = FolderPickerRequest(title: request.title, initial: target, choose: request.choose)
                desk.panel = .name(L("New folder"), "", returnTo: previous) { name in
                    desk.panel = nil
                    desk.activity {
                        defer {
                            if drive.api.active, desk.panel == nil {
                                desk.panel = .destination(previous)
                            }
                        }
                        try await drive.change(.create(name, target))
                    }
                }
            }.disabled(loading || problem != nil)
            if loading { ProgressMessage(line: L("Loading folders…")) }
            if let problem { Problem(message: problem) { retry += 1 } }
            if !loading && problem == nil && nodes.isEmpty {
                EmptyShelf("FileStack", title: L("No available subfolders"), compact: false, artwork: "FilesEmpty")
            }
            Button(L("Choose this folder")) { request.choose(parent) }
                .buttonStyle(BillowButton(primary: true)).disabled(loading || problem != nil)
            VStack(spacing: 0) {
                ForEach(nodes) { node in
                    EntryRow(item: node, subtitle: node.size.map(formatBytes) ?? L("Folder"), open: {
                        guard let id = node.node else { return }
                        parentOf[id] = parent
                        labels[id] = node.name
                        enter(id)
                    }, showsDisclosure: true, showsDivider: node.id != nodes.last?.id)
                }
            }
        }.task(id: "\(parent):\(retry)") {
            loading = true
            nodes = []
            problem = nil
            do {
                let requested = parent
                let rows = try await drive.reader.tree(parent: requested)
                try Task.checkCancellation()
                guard requested == parent else { return }
                nodes = rows.filter { e in
                    guard e.kind == .folder, let id = e.node else { return false }
                    if let cap = drive.capacity, let inv = drive.inventory {
                        return (try? inv.locked(id, limit: cap)) == false
                    }
                    return true
                }
                loading = false
            } catch is CancellationError {} catch {
                guard !Task.isCancelled else { return }
                problem = error.userMessage
                loading = false
            }
        }
        .accessibilityAction(.escape) { desk.panel = nil }
    }

    private var currentFolder: some View {
        let title = parent == 0 ? L("My drive") : labels[parent] ?? drive.inventory?.nodes[parent]?.name ?? L("Folder")
        let name = HStack(spacing: 10) {
            Glyph(name: "Folder", size: 19).foregroundStyle(Color.brand)
            Text(verbatim: title).font(.subheadline.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
        }
        let up = TextAction(L("Up one level")) {
            enter(parentOf[parent] ?? drive.inventory?.nodes[parent]?.parent ?? 0)
        }
        return Group {
            if parent == 0 {
                name
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { name.fixedSize(); Spacer(minLength: 0); up.fixedSize() }
                    VStack(alignment: .leading, spacing: 4) { name; up }
                }
            }
        }
        .padding(.vertical, 6).padding(.horizontal, 14)
        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
        .background(Color.tintPaper, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
    }

    private func enter(_ folder: Int64) {
        guard folder != parent else { return }
        loading = true
        nodes = []
        problem = nil
        parent = folder
    }
}
struct LanguagePanel: View {
    @AppStorage(AppLanguage.preferenceKey) private var language = AppLanguage.defaultCode
    @EnvironmentObject var desk: Desk
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelHeading(title: L("Language"), action: L("Close")).padding(.bottom, 10)
            ForEach([""] + AppLanguage.supported, id: \.self) { code in
                Button {
                    language = code
                    desk.panel = nil
                } label: {
                    HStack(spacing: 8) {
                        let native = Locale(identifier: code).localizedString(forIdentifier: code) ?? code
                        let local = appLocale.localizedString(forIdentifier: code) ?? code
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: code.isEmpty ? L("System language") : native.prefix(1).uppercased() + native.dropFirst())
                                .font(.body.weight(language == code ? .semibold : .regular))
                            if !code.isEmpty && native != local {
                                Text(verbatim: local).font(.footnote).foregroundStyle(Color.secondaryInk)
                            }
                        }.padding(.vertical, 8).multilineTextAlignment(.leading)
                        Spacer()
                        if language == code { Glyph(name: "Selected", size: 16).foregroundStyle(Color.brand) }
                    }
                    .padding(.horizontal, 12).frame(minHeight: 54)
                    .background(language == code ? Color.tintPaper : .clear, in: RoundedRectangle(cornerRadius: 14))
                    .contentShape(Rectangle())
                }.buttonStyle(BillowPress()).accessibilityAddTraits(language == code ? .isSelected : [])
            }
        }
        .accessibilityAction(.escape) { desk.panel = nil }
    }
}
