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
    var art: String {
        switch self {
        case .home: "BillowDrive"
        case .files: "FileStack"
        case .organize: "Organizer"
        case .transfers: "Transfer"
        case .profile: "Profile"
        }
    }
}
enum OrganizeSection: CaseIterable, Hashable { case storage, inbox }
enum StorageList: Hashable { case largest, groups, copies(CopySource), fileType(FileKind) }
enum ProfileGroup: Hashable {
    case playback, settings
    var title: String { self == .playback ? L("Playback") : L("Settings") }
}
enum TransferScope: CaseIterable, Hashable { case queue, completed }

enum Page: Hashable {
    case search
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
    let rewardBytes: Int64?
    let run: () -> Void
    init(_ title: String, primary: Bool = false, destructive: Bool = false, rewardBytes: Int64? = nil, _ run: @escaping () -> Void) {
        self.rewardBytes = rewardBytes
        self.title = title
        self.primary = primary
        self.destructive = destructive
        self.run = run
    }
}
struct Note {
    var title: String
    var detail: String
    var actions: [Choice]
    var rewardBytes: Int64? { actions.compactMap(\.rewardBytes).first }
}
struct FolderPickerRequest {
    let title: String
    let initial: Int64
    let choose: (Int64) -> Void
}
enum Panel {
    case welcome
    case note(Note)
    case adGuide(Note)
    case destination(FolderPickerRequest)
    case name(String, String, prompt: String? = nil, allowsEmpty: Bool = false, (String) -> Void)
    case language
    case reportAd(recipient: String, impression: AdImpression?)
    case web(String, URL?, privacyPolicy: Bool, () -> Void)
}
struct MediaRoute: Identifiable {
    let id = UUID()
    let item: Entry
    let url: URL
    let queue: [Entry]
    let originID: String
    var parent: Int64 = 0
    var vertical: Bool { queue.allSatisfy { $0.kind == .video } }
}

@MainActor
final class Desk: ObservableObject {
    let drive: Drive
    let device: DeviceLibrary
    let uploads: UploadQueue
    let shop: Subscriptions
    let ads: Advertising
    @Published var tab: ShelfTab = .home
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
    private var awaitingWelcome = true
    @Published var transferBusy = false
    private var activation = UUID()
    private weak var identity: Identity?
    private var nextMedia: MediaRoute?
    private var playedInFolder = false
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
                if drive.api.active { notice = error.localizedDescription }
            }
        }
    }
    func note(_ title: String, _ detail: String, _ choices: [Choice]) {
        panel = .note(Note(title: title, detail: detail, actions: choices))
    }
    var cancel: Choice { Choice(L("Cancel")) { [weak self] in self?.panel = nil } }
    func openPlans(back: (() -> Void)? = nil) {
        guard currentPage != .plans else { return }
        returnFromPlans = back
        shop.resetPresentation()
        panel = nil
        push(.plans)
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
        ads.presenter = { [weak identity] in
            guard let identity, !identity.working, identity.accountRemovalPhase == nil,
                  let root = identity.window?.rootViewController, root.presentedViewController == nil,
                  root.viewIfLoaded?.window != nil else { return nil }
            return root
        }
        shop.start()
        uploads.foreground()
        started = true
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        let generation = launchID
        if let incoming = identity.incoming { receive(incoming, identity: identity) }
        // Slow file lists and background download recovery must not consume the ad window.
        async let inventory: Void = loadInitialInventory()
        async let deviceSync: Void = device.reconnect()
        async let consent: Void = prepareConsent()
        await refreshOpeningRights()
        await consent
        starting = false
        if backgrounded, UIApplication.shared.applicationState == .active {
            await foreground()
        } else if drive.api.active && !backgrounded {
            await launch(cold: true, deadline: deadline, generation: generation)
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
        catch is CancellationError {} catch { if drive.api.active { drive.error = error.localizedDescription } }
    }
    private func refreshOpeningRights(returning: Bool = false) async {
        let attempt = activation
        ads.refreshingRights = true
        async let config = try? drive.release()
        do { _ = try await drive.rights(afterChange: returning) }
        catch is CancellationError {} catch { if drive.api.active { drive.error = error.localizedDescription } }
        _ = await config
        if attempt == activation, drive.api.active { ads.refreshingRights = false }
    }
    func background() {
        device.releaseBandwidthHolds()
        uploads.background()
        backgrounded = started
        eligibleForOpen = !starting && !ads.busy && !shop.busy && !busy && !transferBusy && !drive.writing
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
        if returning && eligibleForOpen { await launch(cold: false, deadline: deadline, generation: generation) }
        else { checkGuide() }
    }
    func interacted() { launchID = UUID() }

    private func launch(cold: Bool, deadline: ContinuousClock.Instant, generation: UUID) async {
        while (shop.checkingAdEligibility || shop.busy || identity?.working == true || identity?.window == nil
               || UIApplication.shared.applicationState != .active),
              ContinuousClock.now < deadline, generation == launchID, drive.api.active {
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
        }
        // A cold launch can begin before the scene is active or its window is attached.
        await prepareConsent()
        checkGuide()
        guard generation == launchID, suitableForAd(), !ads.busy else { return }
        ads.preloadAutomatic()
        let before = ads.openImpressions
        await ads.presentOpen(before: deadline) { self.launchID == generation && self.suitableForAd() }
        guard !Task.isCancelled, launchID == generation, before == ads.openImpressions,
              ContinuousClock.now <= deadline.advanced(by: .milliseconds(250)), suitableForAd(), !ads.busy else { return }
        let key = scope + ".offerDay"
        guard cold || UserDefaults.standard.string(forKey: key) != today else { return }
        UserDefaults.standard.set(today, forKey: key)
        openPlans()
    }
    func stop() {
        noticeTimer?.cancel()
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
    var reportingAd: Bool {
        if case .reportAd = panel { return true }
        return false
    }
    func receive(_ incoming: Identity.ShareIntent, identity: Identity) {
        guard !reportingAd, identity.incoming?.id == incoming.id else { return }
        afterInterstitial = nil
        waitingForForeground = false
        launchID = UUID()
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
        playedInFolder = false
        media = nil
        nextMedia = nil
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
            && panel == nil && media == nil && !busy && currentPage == nil && identity?.incoming == nil
            && afterInterstitial == nil && !transferBusy && !drive.writing
    }

    // Keep the continuation only for this user action. Never replay an interstitial on a later paywall.
    private func contentBreak(then proceed: @escaping () -> Void = {}) {
        interacted()
        guard drive.api.active, identity?.incoming == nil, afterInterstitial == nil else { return }
        guard media == nil, panel == nil, currentPage != .plans else { return }
        let page = currentPage
        let origin = tab
        afterInterstitial = { [weak self] in
            guard let self, self.tab == origin, self.currentPage == page, self.media == nil, self.panel == nil,
                  self.drive.api.active, self.identity?.incoming == nil else { return }
            proceed()
        }
        guard !transferBusy, !drive.writing, ads.interstitialReady() else { resumeContent(); return }
        if ads.claimSecondGuide() {
            panel = .adGuide(Note(title: L("Continue with Billow"), detail: L("Choose Plus for more storage and ad-free browsing."),
                actions: [
                    Choice(L("See Plus plans"), primary: true) { [weak self] in
                        self?.openPlans { [weak self] in self?.showInterstitial() }
                    },
                    Choice(L("Continue with an ad")) { [weak self] in
                        self?.panel = nil
                        self?.showInterstitial()
                    },
                ]))
        } else {
            showInterstitial()
        }
    }
    private func showInterstitial() {
        guard afterInterstitial != nil else { return }
        guard drive.api.active, identity?.incoming == nil, panel == nil, media == nil, currentPage != .plans else {
            afterInterstitial = nil
            return
        }
        ads.presentInterstitial { [weak self] in self?.resumeContent() }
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
        if drive.member == true { shop.membershipActivated() }
        else if shop.status == L("Plus is active.") { shop.status = nil }
        uploads.membershipChanged()
        let protected = drive.member == true || (shop.suppressesAds && !shop.checkingAdEligibility)
        if drive.member == nil || protected { ads.discardPreloads() }
        if protected {
            if case .adGuide = panel { panel = nil; resumeContent() }
            if case .welcome = panel { finishWelcome(viewPlans: false) }
            if case .note(let note) = panel, note.rewardBytes != nil {
                panel = nil
                notice = L(drive.member == true ? "Plus is active." : "Purchase confirmed. Your membership is updating.")
            }
        }
        checkGuide()
    }
    private var today: String {
        let d = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        return "\(d.year ?? 0)-\(d.month ?? 0)-\(d.day ?? 0)"
    }
    func checkGuide() {
        guard started, !starting, awaitingWelcome, drive.api.active, !ads.refreshingRights, !shop.checkingAdEligibility,
              afterInterstitial == nil, identity?.working == false,
              UIApplication.shared.applicationState == .active, drive.member != nil, identity?.incoming == nil,
              panel == nil, currentPage == nil, media == nil, !busy, !transferBusy, !ads.busy, !shop.busy else { return }
        let key = scope + ".guide"
        guard let classification = UserDefaults.standard.string(forKey: key), classification != "classify" else { return }
        guard classification == "welcome" else { awaitingWelcome = false; return }
        if drive.member == true || shop.suppressesAds { finishWelcome(viewPlans: false) }
        else { panel = .welcome }
    }
    func finishWelcome(viewPlans: Bool) {
        awaitingWelcome = false
        interacted()
        UserDefaults.standard.set("seen", forKey: scope + ".guide")
        UserDefaults.standard.set(today, forKey: scope + ".offerDay")
        panel = nil
        if viewPlans && ads.verifiedFreeUser { openPlans() }
    }

    func step(_ route: MediaRoute, by offset: Int) {
        guard media?.id == route.id, !busy, let current = route.queue.firstIndex(where: { $0.id == route.originID }),
              route.queue.indices.contains(current + offset) else { return }
        open(route.queue[current + offset], queue: route.queue, parent: route.parent)
    }
    func retryVideo(_ route: MediaRoute) {
        guard media?.id == route.id, route.item.kind == .video, drive.api.active, !busy else { return }
        if route.originID.hasPrefix("url:"), route.item.id == route.originID,
           let original = route.item.original, original == route.url, Wire.url(original.absoluteString) != nil {
            // A direct link has no drive ID. Replace only the item already presented.
            media = MediaRoute(item: route.item, url: original, queue: route.queue,
                               originID: route.originID, parent: route.parent)
        } else {
            // Recheck access and obtain a fresh URL even for standalone history entries.
            let source = route.queue.first(where: { $0.id == route.originID }) ?? route.item
            open(source, queue: route.queue, parent: route.parent)
        }
    }
    func open(_ entry: Entry, queue: [Entry] = [], parent: Int64 = 0) {
        guard !busy else { return }
        let token = UUID()
        openID = token
        activity(message: L("Opening file…")) { try await self.resolve(entry, queue: queue, token: token, parent: parent) }
    }
    private func resolve(_ entry: Entry, queue: [Entry], token: UUID, parent: Int64 = 0) async throws {
        let route: MediaRoute
        let previous = media?.id
        let origin = tab
        let page = currentPage
        if let file = device.book.files.first(where: { $0.id == entry.id }) {
            try device.requireAvailable(file)
            let url = device.url(file)
            route = MediaRoute(item: entry, url: url, queue: queue, originID: entry.id, parent: parent)
        } else {
            let result = try await drive.access(entry)
            guard token == openID, media?.id == previous, origin == tab, page == currentPage else { return }
            switch result {
            case .saveFirst:
                if media != nil {
                    playedInFolder = false
                    media = nil
                }
                note(
                    L("Save to your drive first"), entry.name,
                    [
                        Choice(L("Save to my drive"), primary: true) {
                            self.panel = nil
                            self.beginSave([entry], parent: parent) { confirmed in
                                guard let saved = confirmed[entry.id], self.openID == token else { return false }
                                var resolved = entry
                                resolved.virtual = saved.source
                                Task { @MainActor in
                                    guard self.drive.api.active, self.openID == token, self.currentPage == page,
                                          self.tab == origin, self.identity?.incoming == nil else { return }
                                    self.open(resolved, queue: queue, parent: parent)
                                }
                                return true
                            }
                        },
                        Choice(L("Preview shared files before saving") + " · " + L("Billow Plus")) {
                            self.openPlans {
                                guard self.drive.member == true, self.openID == token, self.currentPage == page,
                                      self.tab == origin, self.identity?.incoming == nil else { return }
                                self.open(entry, queue: queue, parent: parent)
                            }
                        }, cancel,
                    ])
                return
            case .media(let saved, let url): route = MediaRoute(item: saved, url: url, queue: queue, originID: entry.id, parent: parent)
            }
        }
        try drive.api.check()
        guard openID == token, origin == tab, page == currentPage, previous == media?.id else { return }
        if let media, (media.item.kind == .video) != (route.item.kind == .video) {
            nextMedia = route
            self.media = nil
        } else if previous == nil && route.item.kind == .video {
            play(route)
        } else {
            media = route
        }
    }
    private func play(_ route: MediaRoute) {
        playedInFolder = false
        contentBreak { [weak self] in self?.media = route }
    }
    func videoStarted(_ id: UUID) {
        if media?.id == id, case .cloud(let parent, _) = currentPage, parent != 0 {
            playedInFolder = true
        }
    }
    func mediaClosed() {
        if let next = nextMedia {
            nextMedia = nil
            media = next
        } else if playedInFolder {
            playedInFolder = false
            guard case .cloud(let parent, _) = currentPage, parent != 0,
                  UIApplication.shared.applicationState == .active else { return }
            contentBreak()
        }
    }
    func history(_ stamp: WatchStamp, rows: [WatchStamp] = []) {
        let local = Set(device.book.files.map(\.id))
        let queue = rows.map(\.thumbnail).filter { $0.node != nil || $0.source != nil || local.contains($0.id) }
        if let url = stamp.directURL, Wire.url(url.absoluteString) != nil {
            direct(url)
            return
        }
        if let file = device.book.files.first(where: { $0.id == stamp.id }) {
            open(file.entry, queue: queue)
            return
        }
        if stamp.shareSource != nil {
            open(stamp.thumbnail, queue: queue)
            return
        }
        guard stamp.id.hasPrefix("c"), let id = Int64(stamp.id.dropFirst()) else {
            notice = L("This saved file is no longer available.")
            return
        }
        open(Entry(id: stamp.id, name: stamp.name, kind: .video, node: id), queue: queue)
    }
    func direct(_ url: URL) {
        guard Wire.url(url.absoluteString) != nil, FileKind.resolve(url.lastPathComponent) == .video else { return }
        let row = Entry(
            id: "url:" + Settings.digest(url.absoluteString), name: url.lastPathComponent, kind: .video, original: url)
        play(MediaRoute(item: row, url: url, queue: [], originID: row.id))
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
        if drive.member == false {
            choices.append(
                Choice(L("See Plus plans"), primary: true) {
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
        if plan.fits || plan.canCheckPrevious {
            let action = L(plan.canCheckPrevious ? "Check previous save" : "Continue and save")
            choices.append(
                Choice(action, primary: drive.member == true) {
                    self.panel = nil
                    self.activity(message: L("Saving files")) { try await self.write(plan, free: true, current: current, completion: completion) }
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
                            self.note(L("More storage needed"), error.localizedDescription, [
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
        choices.append(cancel)
        let title = L(plan.fits ? "Save to your drive" : "More storage needed")
        var detail =
            L("Selected") + " " + formatBytes(plan.total) + " · " + L("Available") + " " + formatBytes(plan.free)
        if drive.member == false { detail += "\n" + (shop.pendingMessage ?? L("Upgrade to Plus for 10 TB of cloud storage.")) }
        note(title, detail, choices)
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
                if added { self.contentBreak(then: proceed) } else { proceed() }
            }
            note(L(added ? "Saved to your drive." : "Already saved to your drive."), folder, [
                Choice(L("Show in folder"), primary: true) { finish(true) },
                Choice(L("Done")) { finish(false) },
            ])
        }
    }
    func folderOptions(_ row: Entry, directory: String? = nil, requireCopy: Bool = false) {
        var choices: [Choice] = []
        if directory != nil {
            choices.append(Choice(L("Show in folder")) {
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
        if row.kind != .folder {
            choices.append(
                Choice(L("Download for offline use"), primary: true) {
                    self.panel = nil
                    self.activity(message: L("Preparing download…")) {
                        let state = try await self.device.download(row)
                        self.transferScope = state == .complete ? .completed : .queue
                        self.transfers.removeAll()
                        self.tab = .transfers
                    }
                })
        }
        choices += [
            Choice(L("Create share link")) {
                self.panel = nil
                self.push(.shareFile(row))
            },
            Choice(L("Rename")) {
                self.panel = .name(L("Rename"), row.name) { value in
                    self.panel = nil
                    self.activity { try await self.drive.change(.rename(row, value)) }
                }
            },
            Choice(L("Move")) {
                self.panel = .destination(
                    FolderPickerRequest(title: L("Move to"), initial: row.parent ?? 0) { target in
                        self.panel = nil
                        self.activity { try await self.drive.change(.move(row, target)) }
                    })
            },
            Choice(L("Delete")) {
                let folderNote = row.kind == .folder ? L("This also removes the items in this folder from your drive.") : nil
                self.note(
                    L("Delete from your drive?"), [row.name, directory, folderNote].compactMap { $0 }.joined(separator: "\n"),
                    [
                        Choice(L("Delete"), primary: true, destructive: true) {
                            self.panel = nil
                            self.activity {
                                try await self.drive.change(.delete(row, expectedCopyDirectory: requireCopy ? directory : nil))
                            }
                        }, self.cancel,
                    ])
            }, cancel,
        ]
        note(row.name, [directory, row.displaySize].compactMap { $0 }.joined(separator: "\n"), choices)
    }
}
