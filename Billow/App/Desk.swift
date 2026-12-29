import SwiftUI
import UIKit

enum ShelfTab: String, CaseIterable {
    case home, files, organize, transfers, profile
    var label: String {
        switch self {
        case .home: L("Home")
        case .files: L("Files")
        case .organize: L("Organize")
        case .transfers: L("Transfers")
        case .profile: L("Profile")
        }
    }
    var art: String { "Dock" + rawValue.capitalized }
}
enum OrganizeSection: CaseIterable, Hashable { case storage, inbox }
enum StorageList: Hashable { case largest, groups, copies(CopySource), fileType(FileKind) }
enum ProfileGroup: Hashable {
    case playback, settings
    var title: String { self == .playback ? L("Playback") : L("Settings") }
}
enum TransferScope: CaseIterable, Hashable { case queue, completed }

enum Page: Hashable {
    case search, help
    case plans
    case share(String, Entry?)
    case launch(UUID, String)
    case cloud(Int64, String)
    case local
    case upload(Int64)
    case myShares
    case shareFile(Entry)
    case history(Bool)
    case storage(StorageList)
    case addInboxLink
    case profileSettings(ProfileGroup)
}
struct Choice: Identifiable {
    let id = UUID()
    let title: String
    let primary: Bool
    let destructive: Bool
    let glyph: String?
    let isCancel: Bool
    let selected: Bool?
    let rewardBytes: Int64?
    let run: () -> Void
    init(_ title: String, primary: Bool = false, destructive: Bool = false, rewardBytes: Int64? = nil, glyph: String? = nil, selected: Bool? = nil, isCancel: Bool = false, _ run: @escaping () -> Void) {
        self.isCancel = isCancel
        self.glyph = glyph
        self.selected = selected
        self.rewardBytes = rewardBytes
        self.title = title
        self.primary = primary
        self.destructive = destructive
        self.run = run
    }
}
struct Note {
    enum Kind { case standard, storage, saved }
    var title: String
    var detail: String
    var actions: [Choice]
    var kind: Kind = .standard
    var rewardBytes: Int64? { actions.compactMap(\.rewardBytes).first }
}
struct FolderPickerRequest {
    let title: String
    let initial: Int64
    let choose: (Int64) -> Void
}
struct PreviewOffer {
    let name: String
    let canReward: Bool
    let upgrade: () -> Void
    let watch: () -> Void
    let save: () -> Void
}

enum Panel {
    case welcome
    case deleteAccount(sessionID: UUID)
    case note(Note)
    case adGuide(beforeAd: Bool, placement: Advertising.Placement)
    case preview(PreviewOffer)
    case destination(FolderPickerRequest)
    case name(String, String, prompt: String? = nil, allowsEmpty: Bool = false, lockExtension: Bool = false, returnTo: FolderPickerRequest? = nil, (String) -> Void)
    case language
    case reportAd(recipient: String, impression: AdImpression?, topic: SupportTopic = .ad)
    case web(String, URL?, privacyPolicy: Bool, () -> Void)
}
struct MediaRoute: Identifiable {
    let id = UUID()
    let item: Entry
    let url: URL
    let queue: [Entry]
    let originID: String
    var parent: Int64 = 0
    var rewarded = false
    var vertical: Bool { queue.allSatisfy { $0.kind == .video } }
}

@MainActor
final class Desk: ObservableObject {
    let drive: Drive
    let device: DeviceLibrary
    let uploads: UploadQueue
    let shop: Subscriptions
    let ads: Advertising
    @Published var tab: ShelfTab = .home {
        didSet { if tab != oldValue { interacted() } }
    }
    @Published var home: [Page] = []
    @Published var files: [Page] = []
    @Published var organizePath: [Page] = []
    @Published var organizeSection: OrganizeSection = .storage
    @Published var transfers: [Page] = []
    @Published var transferScope: TransferScope = .queue
    @Published var profile: [Page] = []
    // Keep the review requirement when the user closes and reopens a file's share screen.
    @Published var unconfirmedShareNodes = Set<Int64>()
    @Published var panel: Panel?
    @Published var media: MediaRoute?
    @Published var busy = false
    private(set) var activityMessage: String?
    private var noticeTimer: Task<Void, Never>?
    @Published var notice: String? {
        willSet {
            noticeTimer?.cancel()
            noticeTimer = nil
        }
    }
    private var returnFromPlans: (() -> Void)?
    private var afterInterstitial: (() -> Void)?
    private var waitingForForeground = false
    private var openID = UUID()
    private var starting = false
    private var started = false
    private var launchID = UUID()
    private var backgrounded = false
    private var eligibleForOpen = false
    // WorkspaceRoot is recreated on account changes. Only the first workspace
    // in this process owns a cold opening, independent of the calendar day.
    private static var firstWorkspace = true
    private var coldGuidePending = false
    private var awaitingWelcome = true
    @Published var transferBusy = false
    private var activation = UUID()
    private weak var identity: Identity?
    @Published var exportRequest: MediaExportRequest?
    @Published var shareCopy: ExportFile?
    private var sequentialIDs: [String] = []
    private enum PreviewAction { case options(MediaRoute), useFile(MediaRoute) }
    private var previewAction: PreviewAction?
    private var nextMedia: MediaRoute?
    private var previewExit: (placement: Advertising.Placement, rewarded: Bool, interstitial: Bool)?
    private var previewedImage = false
    private var previewPlayback: Duration = .zero
    private var task: Task<Void, Never>?
    var scope: String { drive.disk.scope }
    init(_ api: API) {
        let d = Drive(api: api)
        drive = d
        device = DeviceLibrary.attach(to: d)
        uploads = UploadQueue.attach(to: d)
        let subscriptions = Subscriptions(drive: d)
        shop = subscriptions
        ads = Advertising(drive: d, shop: subscriptions)
        api.ended = { [weak self] in self?.stop() }
    }
    var currentPage: Page? {
        switch tab {
        case .home: home.last
        case .files: files.last
        case .organize: organizePath.last
        case .transfers: transfers.last
        case .profile: profile.last
        }
    }
    func push(_ page: Page) {
        switch tab {
        case .home: home.append(page)
        case .files: files.append(page)
        case .organize: organizePath.append(page)
        case .transfers: transfers.append(page)
        case .profile: profile.append(page)
        }
    }
    func pop() {
        switch tab {
        case .home: if !home.isEmpty { home.removeLast() }
        case .files: if !files.isEmpty { files.removeLast() }
        case .organize: if !organizePath.isEmpty { organizePath.removeLast() }
        case .transfers: if !transfers.isEmpty { transfers.removeLast() }
        case .profile: if !profile.isEmpty { profile.removeLast() }
        }
    }
    func showLocked() {
        var actions = [Choice(L("Clean up"), primary: drive.member == true) {
            self.panel = nil
            self.push(.storage(.largest))
        }, cancel]
        if drive.member == false {
            actions.insert(Choice(L("Upgrade to Plus"), primary: true) { self.openPlans() }, at: 0)
        }
        note(L("This file is locked."), L("Free up cloud space to unlock your files."), actions)
    }
    func showLinkInbox() {
        organizeSection = .inbox
        organizePath.removeAll()
        tab = .organize
    }
    func activity(message: String? = nil, _ work: @escaping () async throws -> Void) {
        guard !busy else { return }
        interacted()
        activityMessage = message
        busy = true
        notice = nil
        task = Task {
            defer {
                activityMessage = nil
                busy = false
                task = nil
            }
            do { try await work() } catch is CancellationError {} catch {
                guard drive.api.active else { return }
                if UserFacingErrorMapper.needsStorage(error), media == nil, panel == nil {
                    note(L("On this device"), error.userMessage, [
                        Choice(L("Clean up"), primary: true) {
                            self.panel = nil
                            if self.currentPage != .local { self.push(.local) }
                        }, cancel
                    ])
                } else { notice = error.userMessage }
            }
        }
    }
    func note(_ title: String, _ detail: String, _ choices: [Choice], kind: Note.Kind = .standard) {
        panel = .note(Note(title: title, detail: detail, actions: choices, kind: kind))
    }
    var cancel: Choice { Choice(L("Cancel"), isCancel: true) { [weak self] in self?.panel = nil } }
    func openPlans(back: (() -> Void)? = nil) {
        guard currentPage != .plans else { return }
        returnFromPlans = back
        shop.resetPresentation()
        panel = nil
        push(.plans)
    }
    func contact(_ topic: SupportTopic) {
        guard let address = Settings.value("adReportEmail") else { notice = Issue.setup.localizedDescription; return }
        panel = .reportAd(recipient: address, impression: nil, topic: topic)
    }
    @Published var toast: String?
    private var toastTimer: Task<Void, Never>?
    func notify(_ message: String) {
        toastTimer?.cancel()
        toast = message
        UIAccessibility.post(notification: .announcement, argument: message)
        toastTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            self?.toast = nil
        }
    }
    func showPurchaseNotice(_ message: String) {
        notice = message
        noticeTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            if self?.notice == message { self?.notice = nil }
        }
        UIAccessibility.post(notification: .announcement, argument: message)
    }
    func closePlans() {
        guard currentPage == .plans, !shop.blocksNavigation else { return }
        pop()
        didLeavePlans()
    }
    func didLeavePlans() {
        shop.resetPresentation()
        let go = returnFromPlans
        returnFromPlans = nil
        go?()
        checkGuide()
    }
    func policy(_ key: String, title: String, back: @escaping () -> Void) {
        if let document = AccountPolicy(rawValue: key) {
            panel = .web(document.title, document.url, privacyPolicy: document == .privacy, back)
            return
        }
        guard let url = Wire.url(Settings.value(key)) else {
            notice = Issue.setup.localizedDescription
            return
        }
        panel = .web(title, url, privacyPolicy: false, back)
    }
    func start(_ identity: Identity) async {
        guard !starting && !started else { return }
        self.identity = identity
        starting = true
        ads.hostingScene = { [weak identity] in identity?.window?.windowScene }
        ads.presenter = { [weak identity] in
            guard let identity, !identity.working, identity.accountRemovalPhase == nil,
                  let root = identity.window?.rootViewController, root.presentedViewController == nil,
                  root.viewIfLoaded?.window != nil else { return nil }
            return root
        }
        shop.start()
        uploads.foreground()
        started = true
        coldGuidePending = Self.firstWorkspace
        Self.firstWorkspace = false
        if let incoming = identity.incoming { receive(incoming, identity: identity) }
        // Slow file lists and background download recovery must not consume the ad window.
        async let inventory: Void = loadInitialInventory()
        async let deviceSync: Void = device.reconnect()
        await refreshOpeningRights()
        starting = false
        if backgrounded, UIApplication.shared.applicationState == .active {
            await foreground()
        } else if drive.api.active && !backgrounded {
            // The local creative needs verified account and StoreKit status,
            // not an AdMob fill or a free slot in the warm-open frequency cap.
            checkGuide()
            await prepareConsent()
            checkGuide()
        }
        _ = await (inventory, deviceSync)
    }
    func prepareConsent(retry: Bool = false) async {
        guard started else { return }
        await ads.consent(retry: retry) {
            !self.shop.busy && !self.busy && self.media == nil && self.panel == nil && self.currentPage != .plans
                && self.identity?.incoming == nil && self.afterInterstitial == nil
        }
    }
    private func loadInitialInventory() async {
        do { _ = try await drive.refreshInventory() }
        catch is CancellationError {} catch { if drive.api.active { drive.error = error.userMessage } }
    }
    private func refreshOpeningRights(returning: Bool = false) async {
        let attempt = activation
        ads.refreshingRights = true
        async let config = try? drive.release()
        do { _ = try await drive.rights(afterChange: returning) }
        catch is CancellationError {} catch { if drive.api.active { drive.error = error.userMessage } }
        _ = await config
        if attempt == activation, drive.api.active { ads.refreshingRights = false }
    }
    func background() {
        device.releaseBandwidthHolds()
        uploads.background()
        backgrounded = started
        eligibleForOpen = !coldGuidePending && !starting && !ads.busy && !shop.busy && !busy && !transferBusy && !drive.writing
            && currentPage == nil && panel == nil && media == nil && afterInterstitial == nil
        activation = UUID()
        ads.refreshingRights = true
        interacted()
    }
    func foreground() async {
        uploads.foreground()
        guard started, drive.api.active, !starting else { return }
        drive.refreshQuotaDay()
        let returning = backgrounded
        backgrounded = false
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(2500))
        let generation = launchID
        let attempt = activation
        let resuming = waitingForForeground
        if resuming { resumeContent() }
        shop.resumeDeliveries(refreshPlans: returning && currentPage == .plans)
        if returning {
            async let downloads: Void = device.reconnectAfterUnlock()
            await refreshOpeningRights(returning: true)
            _ = await downloads
        }
        guard !resuming, attempt == activation, drive.api.active else { return }
        await prepareConsent(retry: true)
        guard attempt == activation else { return }
        if returning && eligibleForOpen { await warmOpen(deadline: deadline, generation: generation) }
        else { checkGuide() }
    }
    func interacted() {
        coldGuidePending = false
        launchID = UUID()
    }

    private func warmOpen(deadline: ContinuousClock.Instant, generation: UUID) async {
        while (shop.checkingAdEligibility || shop.busy || identity?.working == true || identity?.window == nil
               || UIApplication.shared.applicationState != .active),
              ContinuousClock.now < deadline, generation == launchID, drive.api.active {
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
        }
        await prepareConsent()
        checkGuide()
        guard generation == launchID, suitableForAd(), !ads.busy else {
            ads.traceBlocked(at: .appOpen, type: 1, fallback: "launch_interrupted")
            return
        }
        ads.preloadAutomatic()
        let before = ads.openImpressions
        await ads.presentOpen(before: deadline) { self.launchID == generation && self.suitableForAd() }
        guard !Task.isCancelled, launchID == generation, before == ads.openImpressions,
              ContinuousClock.now <= deadline.advanced(by: .milliseconds(250)), suitableForAd(), !ads.busy else { return }
        let key = scope + ".offerDay"
        guard UserDefaults.standard.string(forKey: key) != today else { return }
        UserDefaults.standard.set(today, forKey: key)
        openPlans()
    }
    func stop() {
        coldGuidePending = false
        noticeTimer?.cancel()
        toastTimer?.cancel()
        exportRequest = nil
        shareCopy = nil
        nextMedia = nil
        previewAction = nil
        sequentialIDs = []
        previewExit = nil
        started = false
        launchID = UUID()
        task?.cancel()
        drive.cancelStorageScan()
        afterInterstitial = nil
        waitingForForeground = false
        shop.stop()
        ads.stop()
        uploads.stop()
        device.detach()
        media = nil
        panel = nil
        returnFromPlans = nil
    }
    var showingAdGuide: Bool {
        if case .adGuide = panel { return true }
        return false
    }
    var reportingAd: Bool {
        if case .reportAd = panel { return true }
        return false
    }
    func receive(_ incoming: Identity.ShareIntent, identity: Identity) {
        guard !reportingAd, exportRequest == nil, shareCopy == nil, identity.incoming?.id == incoming.id else { return }
        afterInterstitial = nil
        waitingForForeground = false
        interacted()
        guard drive.api.active, !shop.busy, !drive.writing, !transferBusy, !busy, !ads.busy else { return }
        let events = identity.takeShares(startingWith: incoming).map { Page.launch($0.id, $0.code) }
        guard !events.isEmpty else { return }
        openID = UUID()
        panel = nil
        notice = nil
        returnFromPlans = nil
        if currentPage == .plans {
            shop.resetPresentation()
            pop()
        }
        previewExit = nil
        media = nil
        nextMedia = nil
        previewAction = nil
        sequentialIDs = []
        // A pending upload can own temporary copies and registration receipts.
        // Opening a link must leave that screen available when the user goes back.
        let preservesUpload = home.contains { page in
            if case .upload = page { return true }
            return false
        }
        if preservesUpload { home.append(contentsOf: events) }
        else if tab == .home, case .launch? = home.last { home.append(contentsOf: events) }
        else { home = events }
        tab = .home
    }
    private func suitableForAd() -> Bool {
        UIApplication.shared.applicationState == .active && ads.verifiedFreeUser && ads.presenter?() != nil
            && panel == nil && media == nil && exportRequest == nil && shareCopy == nil && !busy && currentPage == nil && identity?.incoming == nil
            && afterInterstitial == nil && !transferBusy && !drive.writing
    }

    // Wait for the presenting controller to finish dismissing. Never defer a break into another task.
    func taskEnded(_ placement: Advertising.Placement, allowInterstitial: Bool = true) {
        let page = currentPage
        let origin = tab
        ads.trace("task_ended", at: placement, type: 3, reason: allowInterstitial ? "candidate" : "exempt")
        interacted()
        let generation = launchID
        Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            guard let self else { return }
            // AVKit may still be detaching after its close callback. Never wait
            // for a new presentation or carry this ad into another interaction.
            for _ in 0..<8 {
                guard self.launchID == generation,
                      self.identity?.window?.rootViewController?.presentedViewController?.isBeingDismissed == true
                else { break }
                do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
            }
            guard self.tab == origin, self.currentPage == page, self.launchID == generation,
                  self.canShowGuide, self.afterInterstitial == nil else {
                self.ads.traceBlocked(at: placement, type: 3, fallback: "context_changed")
                return
            }
            self.contentBreak(at: placement, allowInterstitial: allowInterstitial)
        }
    }

    private var canShowGuide: Bool {
        drive.api.active && ads.verifiedFreeUser && !ads.busy && !busy && !transferBusy && !drive.writing &&
            shop.pendingMessage == nil && identity?.incoming == nil && identity?.working == false &&
            media == nil && nextMedia == nil && previewAction == nil && exportRequest == nil && shareCopy == nil &&
            panel == nil && currentPage != .plans && UIApplication.shared.applicationState == .active &&
            ads.presenter?() != nil
    }

    private func contentBreak(at placement: Advertising.Placement, allowInterstitial: Bool = true,
                              then proceed: @escaping () -> Void = {}) {
        interacted()
        guard drive.api.active, identity?.incoming == nil, afterInterstitial == nil else { return }
        guard media == nil, exportRequest == nil, shareCopy == nil, panel == nil, currentPage != .plans else { return }
        let page = currentPage
        let origin = tab
        afterInterstitial = { [weak self] in
            guard let self, self.tab == origin, self.currentPage == page, self.media == nil, self.panel == nil,
                  self.drive.api.active, self.identity?.incoming == nil else { return }
            proceed()
        }
        if canShowGuide && ads.claimPostGuide() {
            ads.trace("post_guide", at: placement)
            panel = .adGuide(beforeAd: false, placement: placement)
            return
        }
        guard allowInterstitial, !transferBusy, !drive.writing, shop.pendingMessage == nil,
              ads.interstitialReady(at: placement) else { resumeContent(); return }
        if ads.claimSecondGuide() {
            ads.trace("pre_guide", at: placement)
            panel = .adGuide(beforeAd: true, placement: placement)
        } else {
            showInterstitial(at: placement, checkPostGuide: true)
        }
    }

    func finishAdGuide(upgrade: Bool) {
        guard case .adGuide(let beforeAd, let placement) = panel else { return }
        ads.trace(upgrade ? "guide_upgrade" : "guide_close", at: placement)
        panel = nil
        if upgrade && drive.api.active && drive.member != true && !shop.busy {
            openPlans { [weak self] in self?.resumeContent() }
        } else if beforeAd && !upgrade {
            showInterstitial(at: placement)
        } else {
            resumeContent()
        }
    }

    private func showInterstitial(at placement: Advertising.Placement, checkPostGuide: Bool = false) {
        guard afterInterstitial != nil else { return }
        guard drive.api.active, identity?.incoming == nil, panel == nil, media == nil, currentPage != .plans else {
            afterInterstitial = nil
            return
        }
        let page = currentPage
        let origin = tab
        let generation = launchID
        ads.presentInterstitial(at: placement) { [weak self] in
            guard let self, self.afterInterstitial != nil else { return }
            guard checkPostGuide, self.ads.postGuideDue() else { self.resumeContent(); return }
            // Some adapters dismiss before UIKit detaches their controller. Do not
            // consume a guide impression while it is covered or in a subsequent task.
            Task { @MainActor [weak self] in
                guard let self else { return }
                for _ in 0..<10 {
                    guard self.afterInterstitial != nil, self.launchID == generation, self.tab == origin,
                          self.currentPage == page, self.panel == nil, self.media == nil else { break }
                    if self.canShowGuide, self.ads.claimPostGuide() {
                        self.ads.trace("post_guide", at: placement)
                        self.panel = .adGuide(beforeAd: false, placement: placement)
                        return
                    }
                    do { try await Task.sleep(for: .milliseconds(60)) } catch { break }
                }
                self.resumeContent()
            }
        }
    }
    private func resumeContent() {
        guard afterInterstitial != nil else { return }
        guard UIApplication.shared.applicationState == .active else { waitingForForeground = true; return }
        let proceed = afterInterstitial
        afterInterstitial = nil
        waitingForForeground = false
        proceed?()
    }
    func membershipChanged() {
        if drive.member == true {
            device.releaseBandwidthHolds()
            shop.membershipActivated()
        } else if shop.status == L("Plus is active.") { shop.status = nil }
        uploads.membershipChanged()
        let protected = drive.member == true || (shop.suppressesAds && !shop.checkingAdEligibility)
        if drive.member == nil || protected { ads.discardPreloads() }
        if protected {
            if case .adGuide = panel { panel = nil; resumeContent() }
            if case .welcome = panel { finishWelcome(viewPlans: false) }
            if case .preview(let offer) = panel, drive.member == true { offer.upgrade() }
            if case .note(let note) = panel, note.rewardBytes != nil {
                panel = nil
                notice = drive.member == true ? L("Plus is active.") : shop.pendingMessage
            }
        }
        checkGuide()
    }
    private var today: String {
        let d = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        return "\(d.year ?? 0)-\(d.month ?? 0)-\(d.day ?? 0)"
    }
    func checkGuide() {
        guard started, !starting, awaitingWelcome || coldGuidePending, drive.api.active, !ads.refreshingRights, !shop.checkingAdEligibility,
              afterInterstitial == nil, identity?.working == false,
              UIApplication.shared.applicationState == .active, drive.member != nil, identity?.incoming == nil,
              panel == nil, currentPage == nil, media == nil, !busy, !transferBusy, !ads.busy, !shop.busy else { return }
        let classification = UserDefaults.standard.string(forKey: scope + ".guide")
        guard classification != "classify" else { return }
        if awaitingWelcome, classification == "welcome" {
            coldGuidePending = false
            if drive.member == true { finishWelcome(viewPlans: false) }
            else if ads.verifiedFreeUser { panel = .welcome }
            return
        }
        awaitingWelcome = false
        guard coldGuidePending else { return }
        coldGuidePending = false
        guard ads.verifiedFreeUser else {
            ads.traceBlocked(at: .appOpen, type: 1, fallback: "cold_guide_ineligible")
            return
        }
        // Do not follow the guide with an automatic fallback paywall.
        UserDefaults.standard.set(today, forKey: scope + ".offerDay")
        ads.trace("cold_guide", at: .appOpen)
        panel = .adGuide(beforeAd: false, placement: .appOpen)
    }
    func finishWelcome(viewPlans: Bool) {
        awaitingWelcome = false
        interacted()
        UserDefaults.standard.set("seen", forKey: scope + ".guide")
        UserDefaults.standard.set(today, forKey: scope + ".offerDay")
        panel = nil
        if viewPlans && drive.api.active && drive.member != true && !shop.busy { openPlans() }
    }

    func step(_ route: MediaRoute, by offset: Int) {
        guard media?.id == route.id, !busy, let current = route.queue.firstIndex(where: { $0.id == route.originID }),
              route.queue.indices.contains(current + offset) else { return }
        open(route.queue[current + offset], queue: route.queue, parent: route.parent)
    }
    func retryPreview(_ route: MediaRoute) {
        guard media?.id == route.id, drive.api.active, !busy else { return }
        if route.originID.hasPrefix("url:"), route.item.id == route.originID,
           let original = route.item.original, original == route.url, Wire.url(original.absoluteString) != nil {
            // A direct link has no drive ID. Replace only the item already presented.
            media = MediaRoute(item: route.item, url: original, queue: route.queue,
                               originID: route.originID, parent: route.parent)
        } else {
            // Recheck access and obtain a fresh URL even for standalone history entries.
            let source = route.queue.first(where: { $0.id == route.originID }) ?? route.item
            if route.rewarded, source.id == route.originID {
                let token = openID
                activity(message: L("Opening file…")) {
                    guard self.media?.id == route.id else { return }
                    try await self.resolve(source, queue: [source], token: token, parent: route.parent,
                                           excluding: [route.url], rewardedID: route.originID)
                }
            } else {
                open(source, queue: route.queue, parent: route.parent, excluding: [route.url])
            }
        }
    }
    func open(_ entry: Entry, queue: [Entry] = [], parent: Int64 = 0, excluding: Set<URL> = []) {
        guard !busy else { return }
        if media == nil && drive.isLocked(entry) { showLocked(); return }
        let token = UUID()
        openID = token
        activity(message: L("Opening file…")) { try await self.resolve(entry, queue: queue, token: token, parent: parent, excluding: excluding) }
    }
    private func previewOffer(_ entry: Entry, queue: [Entry], parent: Int64, token: UUID) {
        let page = currentPage
        let origin = tab
        let here = { [weak self] in
            guard let self else { return false }
            return self.openID == token && self.currentPage == page && self.tab == origin &&
                self.drive.api.active && self.identity?.incoming == nil && self.media == nil
        }
        let openAfterUpgrade = { [weak self] in
            guard let self, here(), self.drive.member == true else { return }
            self.open(entry, queue: queue, parent: parent)
        }
        let canReward = entry.canUnlockPreview
        ads.trace("preview_offer", at: .sharePreview, type: 5, reason: canReward ? "eligible_file" : "ineligible_file")
        panel = .preview(PreviewOffer(name: entry.name, canReward: canReward, upgrade: { [weak self] in
            guard let self, here(), case .preview = self.panel else { return }
            if self.drive.member == true {
                self.panel = nil
                openAfterUpgrade()
            } else {
                self.ads.trace("preview_upgrade", at: .sharePreview)
                self.openPlans(back: openAfterUpgrade)
            }
        }, watch: { [weak self] in
            guard let self, here(), canReward, case .preview = self.panel, !self.busy else { return }
            self.panel = nil
            self.activity(message: L("Opening file…")) {
                do {
                    if self.ads.awaitingPreviewConsent {
                        // A deep link can interrupt startup consent. Retry only
                        // after removing the preview dialog, on this user's tap.
                        await self.ads.consent(retry: true) {
                            here() && self.panel == nil && !self.shop.busy && self.ads.verifiedFreeUser
                        }
                        guard here(), self.panel == nil else { return }
                        if self.ads.awaitingPreviewConsent {
                            self.previewOffer(entry, queue: queue, parent: parent, token: token)
                            self.notice = L("The ad couldn’t be shown. Try again.")
                            return
                        }
                    }
                    let earned = try await self.ads.reward(.preview)
                    guard here(), self.panel == nil else { return }
                    guard earned else { throw Issue("Finish the ad to preview this file.") }
                    await self.openRewardedPreview(entry, token: token, parent: parent, current: here)
                } catch is CancellationError {
                    return
                } catch {
                    guard here(), self.panel == nil else { return }
                    if self.drive.member == true {
                        try await self.resolve(entry, queue: queue, token: token, parent: parent)
                    } else {
                        self.notice = error.userMessage
                    }
                }
            }
        }, save: { [weak self] in
            guard let self, here(), case .preview = self.panel, !self.busy else { return }
            self.ads.trace("preview_save", at: .sharePreview)
            self.panel = nil
            self.beginSave([entry], parent: parent) { confirmed in
                guard let saved = confirmed[entry.id], here() else { return false }
                var resolved = entry
                resolved.virtual = saved.source
                Task { @MainActor in
                    guard here() else { return }
                    self.open(resolved, queue: queue, parent: parent)
                }
                return true
            }
        }))
    }

    // If resolution fails after the reward, retry the same file without charging a second ad.
    // The grant lives only in this continuation and the single-item presentation.
    private func openRewardedPreview(_ entry: Entry, token: UUID, parent: Int64, current: @escaping () -> Bool) async {
        guard current(), panel == nil else { return }
        do {
            try await resolve(entry, queue: [entry], token: token, parent: parent, rewardedID: entry.id)
        } catch is CancellationError {
            return
        } catch {
            guard current(), panel == nil else { return }
            if drive.blockedShare(entry) { notice = L("Share blocked"); return }
            note(entry.name, error.userMessage, [
                Choice(L("Retry"), primary: true) { [weak self] in
                    guard let self, current(), !self.busy else { return }
                    self.panel = nil
                    self.activity(message: L("Opening file…")) {
                        await self.openRewardedPreview(entry, token: token, parent: parent, current: current)
                    }
                }, cancel
            ])
        }
    }

    private func resolve(_ entry: Entry, queue: [Entry], token: UUID, parent: Int64 = 0,
                         excluding: Set<URL> = [], rewardedID: String? = nil) async throws {
        let route: MediaRoute
        let previous = media?.id
        let origin = tab
        let page = currentPage
        if let file = device.book.files.first(where: { $0.id == entry.id }) {
            try device.requireAvailable(file)
            let url = device.url(file)
            route = MediaRoute(item: entry, url: url, queue: queue, originID: entry.id, parent: parent,
                               rewarded: rewardedID == entry.id)
        } else {
            let result: Access
            do {
                result = try await drive.access(entry, excluding: excluding, rewardedID: rewardedID)
            } catch {
                if entry.node == nil {
                    ads.trace("preview_access_failed", at: .sharePreview, error: error)
                }
                throw error
            }
            guard token == openID, media?.id == previous, origin == tab, page == currentPage else { return }
            switch result {
            case .saveFirst:
                if media != nil {
                    previewExit = nil
                    media = nil
                }
                previewOffer(entry, queue: queue, parent: parent, token: token)
                return
            case .media(let saved, let url):
                if entry.node == nil {
                    let reason = rewardedID == entry.id ? "reward" : (saved.node == nil ? "member" : "saved_file")
                    ads.trace("preview_access", at: .sharePreview, reason: reason)
                }
                route = MediaRoute(item: saved, url: url, queue: queue, originID: entry.id, parent: parent,
                                   rewarded: rewardedID == entry.id)
            }
        }
        try drive.api.check()
        guard openID == token, origin == tab, page == currentPage, previous == media?.id else { return }
        if let media, (media.item.kind == .video) != (route.item.kind == .video) {
            nextMedia = route
            self.media = nil
        } else if previous == nil {
            beginPreview(route)
        } else {
            media = route
        }
    }

    private func beginPreview(_ route: MediaRoute) {
        guard media == nil, nextMedia == nil, panel == nil, afterInterstitial == nil,
              identity?.incoming == nil, drive.api.active else { return }
        interacted()
        previewExit = nil
        previewedImage = false
        previewPlayback = .zero
        media = route
    }

    func imageDisplayed(_ route: MediaRoute) {
        if media?.id == route.id, route.item.kind == .image { previewedImage = true }
    }

    // A mixed playlist may recreate the video presenter several times. Carry real
    // playing time across those transitions, but never schedule an ad between items.
    func videoClosed(_ route: MediaRoute, played: Duration) {
        if nextMedia != nil {
            previewPlayback += played
        } else if media?.id == route.id {
            previewPlayback += played
            closePreview(route)
        }
    }

    func closePreview(_ route: MediaRoute) {
        guard media?.id == route.id else { return }
        let eligible = route.item.kind == .video ? previewPlayback >= .seconds(15)
            : route.item.kind == .image && previewedImage
        let placement: Advertising.Placement = route.item.kind == .video ? .videoExit
            : route.item.kind == .image ? .imageExit : .otherPreviewExit
        previewExit = (placement, route.rewarded, eligible)
        openID = UUID()
        media = nil
    }

    func playAll(_ entries: [Entry]) {
        let playlist = entries.filter(\.canExportMedia)
        guard let first = playlist.first, !busy else { return }
        sequentialIDs = playlist.map(\.id)
        open(first, queue: playlist)
    }
    func advanceIfRequested(_ route: MediaRoute) {
        guard !sequentialIDs.isEmpty, route.queue.map(\.id) == sequentialIDs else { return }
        step(route, by: 1)
    }
    func previewOptions(_ route: MediaRoute, useFile: Bool = false) {
        guard media?.id == route.id, !busy else { return }
        previewAction = useFile ? .useFile(route) : .options(route)
        previewExit = nil
        media = nil
    }
    private func savePreview(_ route: MediaRoute) {
        panel = nil
        beginSave([route.item], parent: route.parent) { _ in false }
    }
    func mediaClosed() {
        if nextMedia == nil { sequentialIDs = [] }
        if let action = previewAction {
            previewAction = nil
            guard drive.api.active, !busy else { return }
            switch action {
            case .useFile(let route):
                if route.url.isFileURL { shareLocal(route.item) }
                else if route.item.node != nil { downloadFile(route.item) }
                else { savePreview(route) }
            case .options(let route):
                if route.url.isFileURL {
                    if let file = device.book.files.first(where: { $0.id == route.item.id }) {
                        deviceOptions(file)
                    } else { notice = L("This saved file is no longer available.") }
                } else if route.item.node != nil {
                    folderOptions(route.item)
                } else {
                    var actions = [Choice(L("Save to my drive"), glyph: "BillowDrive") { self.savePreview(route) }]
                    if let code = route.item.source {
                        actions.append(Choice(L("Report share"), glyph: "ShareLink") { self.contact(.share(code)) })
                    }
                    note(route.item.name, route.item.displaySize, actions + [cancel])
                }
            }
        } else if let next = nextMedia {
            nextMedia = nil
            media = next
        } else if let exit = previewExit {
            previewExit = nil
            taskEnded(exit.placement, allowInterstitial: exit.interstitial && !exit.rewarded)
        }
    }
    func history(_ stamp: WatchStamp, rows: [WatchStamp] = []) {
        let local = Dictionary(device.book.files.map { ($0.id, $0.entry) }, uniquingKeysWith: { a, _ in a })
        let queue = rows.compactMap { row -> Entry? in
            if let file = local[row.id] { return file }
            let candidate = row.thumbnail
            guard candidate.node != nil || candidate.source != nil,
                  !drive.blockedShare(candidate), !drive.isLocked(candidate) else { return nil }
            return candidate
        }
        if let url = stamp.directURL, Wire.url(url.absoluteString) != nil {
            direct(url)
            return
        }
        let item = local[stamp.id] ?? stamp.thumbnail
        guard local[stamp.id] != nil || item.source != nil || item.node != nil else {
            notice = L("This saved file is no longer available.")
            return
        }
        open(item, queue: queue)
    }
    func direct(_ url: URL) {
        guard Wire.url(url.absoluteString) != nil, FileKind.resolve(url.lastPathComponent) == .video else { return }
        let row = Entry(
            id: "url:" + Settings.digest(url.absoluteString), name: url.lastPathComponent, kind: .video, original: url)
        beginPreview(MediaRoute(item: row, url: url, queue: [], originID: row.id))
    }
    func saved(_ stamp: SaveStamp) {
        activity(message: L("Opening file…")) {
            let snapshot = try await self.drive.refreshInventory()
            guard let row = snapshot.nodes[stamp.node] else { throw Issue("This saved file is no longer available.") }
            if row.kind == .folder {
                guard !self.drive.isLocked(row) else { throw Issue("This file is locked.") }
                self.push(.cloud(stamp.node, row.name))
            } else {
                let token = UUID()
                self.openID = token
                let recent = self.currentPage == .history(false) ? self.drive.recentSaved : Array(self.drive.recentSaved.prefix(5))
                let queue = recent.compactMap { snapshot.nodes[$0.node] }.filter {
                    $0.kind != .folder && !self.drive.isLocked($0)
                }
                try await self.resolve(row, queue: queue, token: token)
            }
        }
    }
    func beginSave(_ entries: [Entry], parent: Int64, completeFolder: Entry? = nil, completion: @escaping ([String: Entry]) -> Bool) {
        let context = currentPage
        let tab = tab
        activity(message: L("Checking space")) {
            let plan = try await self.drive.plan(entries, parent: parent, completeFolder: completeFolder)
            guard self.currentPage == context && self.tab == tab else { return }
            let stillHere = { self.currentPage == context && self.tab == tab && self.drive.api.active }
            if self.drive.member == true && plan.fits {
                try await self.write(plan, free: false, current: stillHere, completion: completion)
            } else {
                self.showSaveOffer(plan, entries: entries, current: stillHere, completion: completion)
            }
        }
    }
    private func showSaveOffer(
        _ plan: SavePlan, entries: [Entry], current: @escaping () -> Bool,
        completion: @escaping ([String: Entry]) -> Bool
    ) {
        guard current() else { return }
        var choices: [Choice] = []
        // Keep the user's requested action first whenever storage permits it.
        let canSave = plan.fits || plan.canCheckPrevious
        if canSave {
            let action = L(plan.canCheckPrevious ? "Check previous save" : "Continue and save")
            choices.append(
                Choice(action, primary: true) {
                    self.panel = nil
                    self.activity(message: L("Saving files")) { try await self.write(plan, free: true, current: current, completion: completion) }
                })
        }
        if drive.member == false {
            choices.append(
                Choice(L("See Plus plans"), primary: !canSave) {
                    self.openPlans {
                        guard current(), self.identity?.incoming == nil else { return }
                        if self.drive.member == true {
                            self.beginSave(entries, parent: plan.parent, completeFolder: plan.completeFolder, completion: completion)
                        } else if let pending = self.shop.pendingMessage, !plan.fits, !plan.canCheckPrevious {
                            self.notice = pending
                        } else {
                            self.showSaveOffer(plan, entries: entries, current: current, completion: completion)
                        }
                    }
                })
        }
        let offersReward = !plan.fits && ads.mayReward
        if offersReward {
            let bytes = drive.quota.reward
            choices.append(
                Choice(L("Watch an ad for space") + " · " + formatBytes(bytes), rewardBytes: bytes) {
                    self.panel = nil
                    self.activity {
                        let updated: SavePlan
                        do {
                            guard try await self.ads.reward(bytes: bytes) else { throw Issue("Finish the ad to get extra storage.") }
                            guard current() else { return }
                            updated = try await self.drive.plan(entries, parent: plan.parent, completeFolder: plan.completeFolder)
                        } catch is CancellationError {
                            return
                        } catch {
                            guard current() else { return }
                            self.note(L("More storage needed"), error.userMessage, [
                                Choice(L("Retry"), primary: true) {
                                    self.panel = nil
                                    self.beginSave(entries, parent: plan.parent, completeFolder: plan.completeFolder, completion: completion)
                                }, self.cancel,
                            ])
                            return
                        }
                        guard current() else { return }
                        if updated.fits {
                            try await self.write(updated, free: true, current: current, completion: completion)
                        } else {
                            self.showSaveOffer(updated, entries: entries, current: current, completion: completion)
                        }
                    }
                })
        }
        if !plan.fits {
            choices.append(Choice(L("Clean up"), primary: drive.member == true && !plan.canCheckPrevious) {
                self.panel = nil
                self.push(.storage(.largest))
            })
        }
        choices.append(cancel)
        let title = L(plan.fits ? "Save to your drive" : "More storage needed")
        var detail =
            L("Selected") + " " + formatBytes(plan.total) + " · " + L("Available") + " " + formatBytes(plan.free)
        if drive.member == false { detail += "\n" + (shop.pendingMessage ?? L("Upgrade to Plus for 10 TB of cloud storage.")) }
        note(title, detail, choices, kind: .storage)
    }
    private func write(
        _ plan: SavePlan, free: Bool, current: @escaping () -> Bool,
        completion: @escaping ([String: Entry]) -> Bool
    ) async throws {
        guard current() else { return }
        let outcome = try await drive.commit(plan, allowFree: free)
        guard current() else { return }
        let openingPreview = completion(plan.linksByEntryID.compactMapValues { outcome.saved[$0] })
        if !outcome.problems.isEmpty {
            notice = ([L("Saved") + " · \(outcome.saved.count)"] + outcome.problems.map { $0.0 + " — " + $0.1 }).joined(
                separator: "\n")
        } else if !outcome.saved.isEmpty, !openingPreview {
            let added = !outcome.newlySaved.isEmpty
            let folder = outcome.folderName ?? L("My drive")
            let finish: (Bool) -> Void = { [weak self] open in
                guard let self else { return }
                self.panel = nil
                guard current() else { return }
                let proceed = { [weak self] in
                    guard let self, open, current() else { return }
                    self.push(.cloud(plan.parent, folder))
                }
                if added { self.contentBreak(at: .save, then: proceed) } else { proceed() }
            }
            note(L(added ? "Saved to your drive" : "Already saved to your drive"), folder + " · \(outcome.saved.count) · " + formatBytes(plan.total), [
                Choice(L("Show in folder"), primary: true) { finish(true) },
                Choice(L("Done")) { finish(false) },
            ], kind: added ? .saved : .standard)
        }
    }
    func folderOptions(_ row: Entry, directory: String? = nil, requireCopy: Bool = false) {
        var choices: [Choice] = []
        if directory != nil {
            choices.append(Choice(L("Show in folder"), glyph: "Folder") {
                self.panel = nil
                self.activity {
                    let snapshot = try await self.drive.refreshInventory()
                    guard let id = row.node, let parent = snapshot.nodes[id]?.parent else {
                        throw Issue("This saved file is no longer available.")
                    }
                    if parent != 0 {
                        guard let limit = self.drive.capacity else { throw Issue("Your storage usage could not be confirmed.") }
                        try snapshot.destination(parent, limit: limit)
                    }
                    self.push(.cloud(parent, snapshot.nodes[parent]?.name ?? L("My drive")))
                }
            })
        }
        let locked = drive.isLocked(row)
        if locked {
            choices.append(Choice(L("Locked"), glyph: "FileStack") { self.showLocked() })
        } else {
            if row.canExportMedia {
                choices.append(Choice(L("Export media"), glyph: "Play") {
                    self.panel = nil
                    self.exportRequest = MediaExportRequest(item: row)
                })
            }
            if row.kind != .folder {
                choices.append(
                    Choice(L("Download for offline use"), primary: true, glyph: "Transfer") {
                        self.panel = nil
                        self.downloadFile(row)
                    })
            }
            choices += [
                Choice(L("Create share link"), glyph: "ShareLink") {
                    self.panel = nil
                    self.push(.shareFile(row))
                },
                Choice(L("Rename"), glyph: "Document") {
                    self.panel = .name(L("Rename"), row.name, lockExtension: row.kind != .folder) { value in
                        self.panel = nil
                        self.activity { try await self.drive.change(.rename(row, value)) }
                    }
                },
                Choice(L("Move"), glyph: "FileStack") {
                    self.panel = .destination(
                        FolderPickerRequest(title: L("Move to"), initial: row.parent ?? 0) { target in
                            self.panel = nil
                            self.activity { try await self.drive.change(.move(row, target)) }
                        })
                },
            ]
        }
        choices += [
            Choice(L("Delete"), destructive: true, glyph: "CleanShelf") {
                self.confirmDriveDeletion(row, directory: directory, requireCopy: requireCopy)
            }, cancel,
        ]
        note(row.name, [locked ? L("Free up cloud space to unlock your files.") : nil, directory, row.displaySize].compactMap { $0 }.joined(separator: "\n"), choices)
    }

    func confirmDriveDeletion(_ row: Entry, directory: String?, requireCopy: Bool) {
        guard !requireCopy || directory != nil else {
            notice = L("These copies changed. Review the list again.")
            return
        }
        let folderNote = row.kind == .folder ? L("This also removes the items in this folder from your drive.") : nil
        let detail = [row.name, directory, folderNote, L("This can’t be undone.")].compactMap { $0 }.joined(separator: "\n")
        note(L("Delete from your drive?"), detail, [
            Choice(L("Delete"), primary: true, destructive: true) {
                self.panel = nil
                self.activity {
                    try await self.drive.change(.delete(row, expectedCopyDirectory: requireCopy ? directory : nil))
                }
            }, cancel,
        ])
    }
}
