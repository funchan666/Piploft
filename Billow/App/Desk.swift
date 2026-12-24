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
    let run: () -> Void
    init(_ title: String, primary: Bool = false, destructive: Bool = false, _ run: @escaping () -> Void) {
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
}
struct FolderPickerRequest {
    let title: String
    let initial: Int64
    let choose: (Int64) -> Void
}
enum Panel {
    case welcome
    case note(Note)
    case destination(FolderPickerRequest)
    case name(String, String, prompt: String? = nil, allowsEmpty: Bool = false, (String) -> Void)
    case language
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
    let shop: Subscriptions
    let ads: Advertising
    @Published var tab: ShelfTab = .home
    @Published var home: [Page] = []
    @Published var files: [Page] = []
    @Published var organizePath: [Page] = []
    @Published var organizeSection: OrganizeSection = .storage
    @Published var transfers: [Page] = []
    @Published var profile: [Page] = []
    @Published var panel: Panel?
    @Published var media: MediaRoute?
    @Published var busy = false
    private var noticeTimer: Task<Void, Never>?
    private(set) var showingSaveSuccess = false
    @Published var notice: String? {
        willSet {
            noticeTimer?.cancel()
            noticeTimer = nil
            showingSaveSuccess = false
        }
    }
    private var returnFromPlans: (() -> Void)?
    private var afterAd = false
    private var openID = UUID()
    private var starting = false
    private var started = false
    private var launchID = UUID()
    private var backgrounded = false
    private var eligibleForOpen = false
    private var awaitingWelcome = true
    @Published var transferBusy = false
    private var refreshingOpeningRights = false
    private var nextMedia: MediaRoute?
    private var wasPlaying = false
    private var task: Task<Void, Never>?
    var scope: String { drive.disk.scope }
    init(_ api: API) {
        let d = Drive(api: api)
        drive = d
        device = DeviceLibrary.attach(to: d)
        shop = Subscriptions(drive: d)
        ads = Advertising(drive: d)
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
    func activity(_ work: @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true
        notice = nil
        task = Task {
            defer {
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
        shop.status = nil
        shop.completion = nil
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
        guard currentPage == .plans, !shop.busy else { return }
        pop()
        didLeavePlans()
    }
    func didLeavePlans() {
        shop.completion = nil
        let go = returnFromPlans
        returnFromPlans = nil
        go?()
        if drive.member == true { ads.clearPending() } else if ads.pending { Task { await presentPendingAd() } }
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
        starting = true
        ads.presenter = { [weak identity] in identity?.presenter }
        shop.start()
        started = true
        let deadline = Date().addingTimeInterval(5)
        let generation = launchID
        if let incoming = identity.incoming { receive(incoming, identity: identity) }
        async let sync: Void = drive.refresh()
        async let deviceSync: Void = device.reconnect()
        _ = await (sync, deviceSync)
        guard drive.api.active else { return }
        await ads.consent()
        starting = false
        checkGuide()
        await launch(cold: true, deadline: deadline, generation: generation)
    }
    func background() {
        device.releaseBandwidthHolds()
        backgrounded = started && !starting
        eligibleForOpen = !ads.busy && !shop.busy && !transferBusy && currentPage == nil && panel == nil && media == nil
        launchID = UUID()
    }
    func foreground() async {
        guard started, drive.api.active else { return }
        shop.resumeDeliveries()
        guard backgrounded, !starting, !refreshingOpeningRights else { return }
        backgrounded = false
        let deadline = Date().addingTimeInterval(2.5)
        let generation = launchID
        refreshingOpeningRights = true
        _ = try? await drive.rights()
        if drive.api.active { _ = try? await drive.release() }
        refreshingOpeningRights = false
        if eligibleForOpen { await launch(cold: false, deadline: deadline, generation: generation) }
    }
    func interacted() { launchID = UUID() }

    private func launch(cold: Bool, deadline: Date, generation: UUID) async {
        guard generation == launchID, drive.api.active else { return }
        ads.preloadOpen()
        checkGuide()
        guard suitableForAd(), !ads.busy, !transferBusy else { return }
        let before = ads.openImpressions
        await ads.automatic(1, deadline: deadline) {
            self.launchID == generation && self.suitableForAd() && !self.transferBusy
        }
        guard !Task.isCancelled, launchID == generation, before == ads.openImpressions, suitableForAd(), !ads.busy,
              !transferBusy, Date().timeIntervalSince(deadline) < 0.25 else { return }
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
        shop.stop()
        device.detach()
        media = nil
        panel = nil
        returnFromPlans = nil
    }
    func receive(_ incoming: Identity.ShareIntent, identity: Identity) {
        guard identity.incoming?.id == incoming.id else { return }
        launchID = UUID()
        guard drive.api.active, !shop.busy, !drive.writing, !transferBusy, !busy, !ads.busy else { return }
        let events = identity.takeShares(startingWith: incoming).map { Page.launch($0.id, $0.code) }
        guard !events.isEmpty else { return }
        openID = UUID()
        panel = nil
        notice = nil
        returnFromPlans = nil
        if currentPage == .plans { pop() }
        wasPlaying = false
        media = nil
        nextMedia = nil
        if tab == .home, case .launch? = home.last { home.append(contentsOf: events) }
        else { home = events }
        tab = .home
    }
    private func suitableForAd() -> Bool {
        UIApplication.shared.applicationState == .active && drive.api.active && panel == nil && media == nil && !busy && !shop.busy && currentPage == nil
            && drive.member == false
    }
    private func presentPendingAd() async { await ads.automatic(3, suitable: suitableForAd) }
    func afterMilestone() {
        guard drive.member == false, media == nil, panel == nil, currentPage != .plans, ads.interstitialDue else { return }
        ads.markPending()
        afterAd = true
        note(
            L("Continue with Billow"), L("Choose Plus for more storage and ad-free browsing."),
            [
                Choice(L("See Plus plans"), primary: true) { self.openPlans { self.showInterstitial() } },
                Choice(L("Continue with an ad")) { self.showInterstitial() },
            ])
    }
    private func showInterstitial() {
        panel = nil
        guard afterAd else { return }
        afterAd = false
        Task {
            await ads.automatic(3) {
                self.drive.api.active && self.panel == nil && self.media == nil && self.currentPage != .plans && !self.shop.busy
            }
        }
    }
    private var today: String {
        let d = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        return "\(d.year ?? 0)-\(d.month ?? 0)-\(d.day ?? 0)"
    }
    func checkGuide() {
        guard started, !starting, awaitingWelcome, drive.api.active, !refreshingOpeningRights,
              panel == nil, currentPage == nil, media == nil, !busy, !transferBusy, !ads.busy, !shop.busy else { return }
        let key = scope + ".guide"
        guard let classification = UserDefaults.standard.string(forKey: key), classification != "classify" else { return }
        awaitingWelcome = false
        if classification == "welcome" {
            if drive.member == true { finishWelcome(viewPlans: false) }
            else { panel = .welcome }
        }
    }
    func finishWelcome(viewPlans: Bool) {
        interacted()
        UserDefaults.standard.set("seen", forKey: scope + ".guide")
        UserDefaults.standard.set(today, forKey: scope + ".offerDay")
        panel = nil
        if viewPlans { openPlans() }
    }

    func step(_ route: MediaRoute, by offset: Int) {
        guard media?.id == route.id, !busy, let current = route.queue.firstIndex(where: { $0.id == route.originID }),
              route.queue.indices.contains(current + offset) else { return }
        open(route.queue[current + offset], queue: route.queue, parent: route.parent)
    }
    func open(_ entry: Entry, queue: [Entry] = [], parent: Int64 = 0) {
        guard !busy else { return }
        let token = UUID()
        openID = token
        activity { try await self.resolve(entry, queue: queue, token: token, parent: parent) }
    }
    private func resolve(_ entry: Entry, queue: [Entry], token: UUID, parent: Int64 = 0) async throws {
        let route: MediaRoute
        let previous = media?.id
        if let file = device.book.files.first(where: { $0.id == entry.id }) {
            let url = device.url(file)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw Issue("Offline file is unavailable. Download it again.")
            }
            route = MediaRoute(item: entry, url: url, queue: queue, originID: entry.id, parent: parent)
        } else {
            let result = try await drive.access(entry)
            guard token == openID, media?.id == previous else { return }
            switch result {
            case .saveFirst:
                if media != nil {
                    wasPlaying = false
                    media = nil
                }
                note(
                    L("Save to your drive first"), entry.name,
                    [
                        Choice(L("Save to my drive"), primary: true) {
                            self.panel = nil
                            self.beginSave([entry], parent: parent) { confirmed in
                                if let saved = confirmed[entry.id], self.openID == token {
                                    var resolved = entry
                                    resolved.virtual = saved.source
                                    Task {
                                        do { try await self.resolve(resolved, queue: queue, token: token, parent: parent) } catch {
                                            self.notice = error.localizedDescription
                                        }
                                    }
                                }
                            }
                        },
                        Choice(L("Preview shared files before saving") + " · " + L("Billow Plus")) {
                            self.openPlans()
                        }, cancel,
                    ])
                return
            case .media(let saved, let url): route = MediaRoute(item: saved, url: url, queue: queue, originID: entry.id, parent: parent)
            }
        }
        try drive.api.check()
        guard openID == token else { return }
        if let media, (media.item.kind == .video) != (route.item.kind == .video) {
            nextMedia = route
            self.media = nil
        } else {
            wasPlaying = route.item.kind == .video
            media = route
        }
    }
    func mediaClosed() {
        if let next = nextMedia {
            nextMedia = nil
            wasPlaying = next.item.kind == .video
            media = next
        } else if wasPlaying {
            wasPlaying = false
            afterMilestone()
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
        wasPlaying = true
        media = MediaRoute(item: row, url: url, queue: [], originID: row.id)
    }
    func saved(_ stamp: SaveStamp) {
        activity {
            let snapshot = try await self.drive.refreshInventory()
            guard let row = snapshot.nodes[stamp.node] else { throw Issue("This saved file is no longer available.") }
            if row.kind == .folder {
                self.push(.cloud(stamp.node, row.name))
            } else {
                let token = UUID()
                self.openID = token
                let recent = self.currentPage == .history(false) ? self.drive.recentSaved : Array(self.drive.recentSaved.prefix(5))
                let queue = recent.compactMap { snapshot.nodes[$0.node] }.filter { $0.kind != .folder }
                try await self.resolve(row, queue: queue, token: token)
            }
        }
    }
    func beginSave(_ entries: [Entry], parent: Int64, completeFolder: Entry? = nil, completion: @escaping ([String: Entry]) -> Void) {
        let context = currentPage
        let tab = tab
        activity {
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
        completion: @escaping ([String: Entry]) -> Void
    ) {
        guard current() else { return }
        var choices: [Choice] = []
        if drive.member == false {
            choices.append(
                Choice(L("See Plus plans"), primary: true) {
                    self.openPlans {
                        if self.drive.member == true {
                            self.beginSave(entries, parent: plan.parent, completeFolder: plan.completeFolder, completion: completion)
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
                    self.activity { try await self.write(plan, free: true, current: current, completion: completion) }
                })
        }
        if !plan.fits && ads.mayReward {
            choices.append(
                Choice(L("Watch an ad for space") + " · " + formatBytes(drive.quota.reward)) {
                    self.panel = nil
                    self.activity {
                        let earned = try await self.ads.reward()
                        guard current() else { return }
                        let updated = try await self.drive.plan(entries, parent: plan.parent, completeFolder: plan.completeFolder)
                        guard current() else { return }
                        if earned && updated.fits {
                            try await self.write(updated, free: true, current: current, completion: completion)
                        } else {
                            self.showSaveOffer(updated, entries: entries, current: current, completion: completion)
                        }
                    }
                })
        }
        if !plan.fits { choices.append(cancel) }
        let title = L(plan.fits ? "Save to your drive" : "More storage needed")
        var detail =
            L("Selected") + " " + formatBytes(plan.total) + " · " + L("Available") + " " + formatBytes(plan.free)
        if drive.member == false { detail += "\n" + L("Upgrade to Plus for 10 TB of cloud storage.") }
        note(title, detail, choices)
    }
    private func write(
        _ plan: SavePlan, free: Bool, current: @escaping () -> Bool,
        completion: @escaping ([String: Entry]) -> Void
    ) async throws {
        guard current() else { return }
        let outcome = try await drive.commit(plan, allowFree: free)
        guard current() else { return }
        completion(plan.linksByEntryID.compactMapValues { outcome.saved[$0] })
        if !outcome.problems.isEmpty {
            notice = ([L("Saved") + " · \(outcome.saved.count)"] + outcome.problems.map { $0.0 + " — " + $0.1 }).joined(
                separator: "\n")
        } else if !outcome.saved.isEmpty {
            notice = L("Saved to your drive.")
            showingSaveSuccess = true
            noticeTimer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard let self, self.drive.api.active, self.showingSaveSuccess else { return }
                self.notice = nil
                self.afterMilestone()
            }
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
                    self.activity {
                        try await self.device.download(row)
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
