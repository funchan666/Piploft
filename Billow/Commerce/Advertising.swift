import Combine
import GoogleMobileAds
import OSLog
import PAGAdSDK
import PangleAdapter
import UIKit
import UnityAds
import UserMessagingPlatform
import VungleAdsSDK

struct AdImpression {
    enum Format: String {
        case appOpen = "App open ad"
        case interstitial = "Interstitial ad"
        case rewarded = "Rewarded ad"
    }
    let format: Format
    let shownAt = Date()
    let responseID: String?
}

@MainActor
final class Advertising: NSObject, ObservableObject, FullScreenContentDelegate {
    enum Placement: String {
        case appOpen, sharePreview, storage, save, videoExit, imageExit, otherPreviewExit, uploadCreated, downloadCreated
    }

    let drive: Drive
    private let shop: Subscriptions
    @Published var refreshingRights = true
    @Published private(set) var optionsRequired = false
    @Published private(set) var busy = false
    @Published private var consentReady = false
    private var consentInfoUpdated = false
    private var consentFailed = false
    @Published private var consentFinished = false
    private static var sdkStart: Task<Void, Error>?
    private var rewardResult: Result<Bool, Error>?
    private var rewardCompletion: CheckedContinuation<Bool, Error>?
    private var dismissalTimeout: Task<Void, Never>?
    private var activeAd: AnyObject?
    private var activeType: Int?
    private var activePlacement: Placement?
    private var finish: (() -> Void)?
    private struct Slot {
        let unit: String
        let interval: TimeInterval?
        let hourly: Int64
    }
    // A Desk owns a single account. Never share loaded ads with another Desk.
    @MainActor
    private final class Inventory<Ad: AnyObject> {
        let type: Int
        let lifetime: Duration
        let load: @MainActor (String, Request) async throws -> Ad
        var pending: (unit: String, task: Task<Void, Error>)?
        var cached: (unit: String, ad: Ad, expiry: ContinuousClock.Instant)?

        init(_ type: Int, lifetime: Duration, load: @escaping @MainActor (String, Request) async throws -> Ad) {
            self.type = type
            self.lifetime = lifetime
            self.load = load
        }
        func available(_ unit: String) -> Ad? {
            guard let cached, cached.unit == unit, cached.expiry > .now else { return nil }
            return cached.ad
        }
        func discard() {
            pending?.task.cancel()
            pending = nil
            cached = nil
        }
    }

    private let appOpen = Inventory<AppOpenAd>(1, lifetime: .seconds(4 * 3600)) {
        try await AppOpenAd.load(with: $0, request: $1)
    }
    private let interstitial = Inventory<InterstitialAd>(3, lifetime: .seconds(3600)) {
        try await InterstitialAd.load(with: $0, request: $1)
    }
    private let rewarded = Inventory<RewardedAd>(5, lifetime: .seconds(3600)) {
        try await RewardedAd.load(with: $0, request: $1)
    }
    private(set) var lastImpression: AdImpression?
    var hostingScene: (() -> UIWindowScene?)?
    var presenter: (() -> UIViewController?)?
    init(drive: Drive, shop: Subscriptions) {
        self.drive = drive
        self.shop = shop
        super.init()
        trace("configuration")
    }

    // Debug-only local diagnostics. Never log names, links, user identifiers or SDK error text.
    func trace(_ event: String, at placement: Placement? = nil, type: Int? = nil,
               reason: String = "-", error: Error? = nil) {
        #if DEBUG
        let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Billow", category: "BillowAds")
        let mode = appID == nil ? "invalid" : (appID == Self.demoApp ? "test" : "production")
        let format: String
        switch type {
        case 1: format = "appOpen"
        case 3: format = "interstitial"
        case 5: format = "rewarded"
        default: format = "-"
        }
        let code = error.map { String(($0 as NSError).code) } ?? "-"
        let point = placement?.rawValue ?? "-"
        log.notice("[BillowAds] mode=\(mode, privacy: .public) placement=\(point, privacy: .public) format=\(format, privacy: .public) event=\(event, privacy: .public) reason=\(reason, privacy: .public) code=\(code, privacy: .public)")
        #endif
    }

    func traceBlocked(at placement: Placement, type: Int, fallback: String) {
        #if DEBUG
        let reason: String
        if let audienceBlock { reason = audienceBlock }
        else if appID == nil { reason = "configuration" }
        else if UIApplication.shared.applicationState != .active { reason = "inactive" }
        else if consentFailed && !consentReady { reason = "consent_failed" }
        else if !canRequest { reason = "consent_pending" }
        else if busy { reason = "ad_busy" }
        else if eligibleSlot(type) == nil { reason = "unit_unavailable" }
        else if presenter?() == nil { reason = "no_presenter" }
        else { reason = fallback }
        trace("skipped", at: placement, type: type, reason: reason)
        #endif
    }

    // Some releases encode the list, individual rows or the nested config as JSON text.
    static func rows(from value: Any?) -> [Object] {
        let rows = Wire.releaseField(value) as? [Any] ?? []
        return rows.compactMap { value in
            guard var row = Wire.releaseField(value) as? Object else { return nil }
            row["config"] = Wire.releaseField(row["config"]) as? Object
            return row
        }
    }
    private func interval(_ value: Any?) -> TimeInterval? {
        guard let raw = Wire.string(value), let seconds = Double(raw), seconds.isFinite, seconds >= 0 else { return nil }
        return seconds
    }
    private static let demoApp = "ca-app-pub-3940256099942544~1458002511"
    private var appID: String? {
        guard let id = Settings.value("adApp"),
              id == (Bundle.main.object(forInfoDictionaryKey: "GADApplicationIdentifier") as? String),
              id.range(of: "^ca-app-pub-[0-9]{16}~[0-9]{10}$", options: .regularExpression) != nil,
              Settings.value("adsTestMode") == (id == Self.demoApp ? "YES" : "NO") else { return nil }
        return id
    }
    private func slot(_ type: Int) -> Slot? {
        guard let app = appID, let publisher = app.split(separator: "~").first else { return nil }
        let matches = drive.adList.filter {
            Wire.quotaCount($0["adType"]) == Int64(type) && Wire.string($0["advertiser"])?.lowercased() == "google"
        }
        if app == Self.demoApp {
            let demos = [1: "5575463023", 3: "4411468910", 5: "1712485313"]
            guard let unit = demos[type] else { return nil }
            let row = type == 3 && matches.count != 1 ? nil : matches.first
            return Slot(unit: String(publisher) + "/" + unit, interval: interval(row?["displayInterval"]) ?? (type == 3 ? 2 : 0),
                        hourly: Wire.quotaCount(row?["maxHourlyImps"]) ?? 0)
        }
        // Partner placements are mapped in AdMob. Ambiguous Google units must not be served.
        guard matches.count == 1, let row = matches.first, let config = row["config"] as? Object,
              Wire.string(config["appId"]) == app, let unit = Wire.string(config["adUnitId"]),
              unit.hasPrefix(String(publisher) + "/"),
              unit.range(of: "^ca-app-pub-[0-9]{16}/[0-9]{10}$", options: .regularExpression) != nil
        else { return nil }
        return Slot(unit: unit, interval: interval(row["displayInterval"]), hourly: Wire.quotaCount(row["maxHourlyImps"]) ?? 0)
    }
    // Frequency limits apply across accounts and unit rotations. The second-ad guide is per account.
    private func historyKey(_ type: Int) -> String {
        let mode = appID == Self.demoApp ? "demo" : "production"
        return Settings.namespace + ".ad." + mode + "." + String(type)
    }
    private var dailyKey: String { historyKey(3) + ".daily." + drive.disk.scope }

    static func clearGuideHistory(scope: String) {
        // Delete only user-scoped counters. The device-wide delivery cap must survive account changes.
        for mode in ["demo", "production"] {
            let base = Settings.namespace + ".ad." + mode + ".3.daily." + scope
            for suffix in ["", ".count", ".guide", ".watched", ".watched.count", ".postGuide", ".postGuide.total"] {
                UserDefaults.standard.removeObject(forKey: base + suffix)
            }
        }
    }
    private func history(_ type: Int, unit: String, now: Date) -> [Double] {
        let defaults = UserDefaults.standard
        let key = historyKey(type)
        let legacy = drive.disk.scope + ".ad." + String(type)
        let prior = legacy + "." + unit
        var timestamps = defaults.array(forKey: key) as? [Double]
        if timestamps == nil {
            timestamps = defaults.array(forKey: prior) as? [Double]
            if timestamps?.isEmpty != false,
               let last = (defaults.object(forKey: prior + ".last") ?? defaults.object(forKey: legacy)) as? Date {
                timestamps = [last.timeIntervalSince1970]
            }
        }
        return (timestamps ?? []).filter { now.timeIntervalSince1970 - $0 < 3600 }
    }
    private func dailyCount(_ key: String, now: Date) -> Int {
        let defaults = UserDefaults.standard
        guard let date = defaults.object(forKey: key) as? Date, Calendar.current.isDate(date, inSameDayAs: now)
        else { return 0 }
        return defaults.integer(forKey: key + ".count")
    }

    private func increment(_ key: String, now: Date) {
        let count = dailyCount(key, now: now)
        UserDefaults.standard.set(Calendar.current.startOfDay(for: now), forKey: key)
        UserDefaults.standard.set(count + 1, forKey: key + ".count")
    }

    // The delivery cap spans all placements and accounts. The two guides belong to the signed-in user.
    private var deliveryKey: String { historyKey(3) + ".delivered" }
    private var watchedKey: String { dailyKey + ".watched" }
    private var postGuideKey: String { dailyKey + ".postGuide" }

    private func showedSecondGuide(on day: Date) -> Bool {
        guard let date = UserDefaults.standard.object(forKey: dailyKey + ".guide") as? Date else { return false }
        return Calendar.current.isDate(date, inSameDayAs: day)
    }

    func postGuideDue(at now: Date = Date()) -> Bool {
        let defaults = UserDefaults.standard
        let last = defaults.object(forKey: postGuideKey) as? Date ?? .distantPast
        return dailyCount(watchedKey, now: now) >= 3 && defaults.integer(forKey: postGuideKey + ".total") < 3
            && now.timeIntervalSince(last) >= 72 * 3600 && !showedSecondGuide(on: now)
    }

    func claimPostGuide() -> Bool {
        let now = Date()
        guard verifiedFreeUser, !busy, postGuideDue(at: now) else { return false }
        let defaults = UserDefaults.standard
        defaults.set(now, forKey: postGuideKey)
        defaults.set(defaults.integer(forKey: postGuideKey + ".total") + 1, forKey: postGuideKey + ".total")
        return true
    }

    private func due(_ type: Int, _ slot: Slot) -> Bool {
        guard let interval = slot.interval else { return false }
        let seconds = type == 3 ? max(180, interval) : interval
        let now = Date()
        let defaults = UserDefaults.standard
        let legacy = drive.disk.scope + ".ad." + String(type)
        let last = defaults.object(forKey: historyKey(type) + ".last") as? Date
            ?? defaults.object(forKey: legacy + "." + slot.unit + ".last") as? Date
            ?? defaults.object(forKey: legacy) as? Date
        if type == 3, dailyCount(deliveryKey, now: now) >= 6 { return false }
        if seconds > 0, let last, now.timeIntervalSince(last) < seconds { return false }
        return slot.hourly == 0 || Int64(history(type, unit: slot.unit, now: now).count) < slot.hourly
    }
    func claimSecondGuide() -> Bool {
        let defaults = UserDefaults.standard
        let now = Date()
        let lastPost = defaults.object(forKey: postGuideKey) as? Date ?? .distantPast
        guard verifiedFreeUser, !busy, !Calendar.current.isDate(lastPost, inSameDayAs: now),
              dailyCount(dailyKey, now: now) == 1, !showedSecondGuide(on: now) else { return false }
        defaults.set(now, forKey: dailyKey + ".guide")
        return true
    }
    private var impressionUnit: String?
    private(set) var openImpressions = 0
    private var audienceBlock: String? {
        guard drive.api.active else { return "inactive_session" }
        guard !refreshingRights, let member = drive.member else { return "rights_pending" }
        if member { return "member" }
        if shop.busy || shop.checkingAdEligibility { return "store_busy" }
        if shop.suppressesAds || shop.pendingMessage != nil { return "subscription_hold" }
        return nil
    }
    var verifiedFreeUser: Bool { audienceBlock == nil }
    private var canRequest: Bool {
        consentReady && ConsentInformation.shared.canRequestAds && verifiedFreeUser
    }
    private func eligibleSlot(_ type: Int) -> Slot? {
        guard canRequest, let slot = slot(type), (type == 5 || slot.interval != nil) else { return nil }
        return slot
    }
    var mayReward: Bool { drive.canReward && eligibleSlot(5) != nil }
    // An interrupted privacy update is recoverable. Never start an ad request
    // until UMP permits it, or re-prompt after a completed privacy choice.
    var awaitingPreviewConsent: Bool {
        !consentFinished && !consentReady && verifiedFreeUser && slot(5) != nil
    }

    func consent(retry: Bool = false, mayPresent: () -> Bool) async {
        guard !consentFinished, !busy, !consentFailed || retry, drive.api.active, appID != nil,
              mayPresent(), UIApplication.shared.applicationState == .active, presenter?() != nil else { return }
        beginPrivacyUpdate()
        defer { finishPrivacyUpdate() }
        trace("consent_request")
        do {
            if !consentInfoUpdated {
                try await withCheckedThrowingContinuation { (result: CheckedContinuation<Void, Error>) in
                    ConsentInformation.shared.requestConsentInfoUpdate(with: RequestParameters()) { error in
                        if let error { result.resume(throwing: error) }
                        else { result.resume() }
                    }
                }
                consentInfoUpdated = true
            }
            consentFailed = false
            guard drive.api.active, mayPresent(), UIApplication.shared.applicationState == .active,
                  let vc = presenter?() else { return }
            try await ConsentForm.loadAndPresentIfRequired(from: vc)
            consentFinished = true
        } catch {
            // UMP may still allow the previous choice. Retry the unfinished step on the next foreground.
            consentFailed = true
            trace("consent_error", error: error)
        }
    }
    func privacy() async throws {
        guard !busy, !shop.busy, optionsRequired, drive.api.active, UIApplication.shared.applicationState == .active,
              let vc = presenter?() else { throw Issue.setup }
        beginPrivacyUpdate()
        defer { finishPrivacyUpdate() }
        try await ConsentForm.presentPrivacyOptionsForm(from: vc)
    }
    private func beginPrivacyUpdate() {
        busy = true
        consentReady = false
        discardPreloads()
    }
    private func finishPrivacyUpdate() {
        optionsRequired = ConsentInformation.shared.privacyOptionsRequirementStatus == .required
        consentReady = drive.api.active && ConsentInformation.shared.canRequestAds
        busy = false
        trace(consentReady ? "consent_ready" : "consent_blocked")
    }

    private func prepareSDK() async throws {
        if Self.sdkStart == nil {
            Self.sdkStart = Task { @MainActor [weak self] in
                guard self?.canRequest == true else {
                    Self.sdkStart = nil
                    throw CancellationError()
                }
                let ads = MobileAds.shared
                ads.disableSDKCrashReporting()
                ads.requestConfiguration.setPublisherFirstPartyIDEnabled(false)
                ads.requestConfiguration.publisherPrivacyPersonalizationState = .disabled
                GADMediationAdapterPangle.setPAConsent(PAGPAConsentType.noConsent.rawValue)
                VunglePrivacySettings.setCCPAStatus(false)
                UnityAds.setUserOptOut(true)
                UnityAds.setNonBehavioral(true)
                self?.trace("sdk_start")
                _ = await ads.start()
                self?.trace("sdk_ready")
            }
        }
        try await Self.sdkStart?.value
    }

    @discardableResult
    private func preload<Ad: AnyObject>(_ inventory: Inventory<Ad>) -> Task<Void, Error>? {
        guard let unit = eligibleSlot(inventory.type)?.unit,
              UIApplication.shared.applicationState == .active else { return nil }
        if inventory.available(unit) != nil { return nil }
        if let pending = inventory.pending, pending.unit == unit { return pending.task }
        inventory.discard()
        let task = Task<Void, Error> { @MainActor [weak self] in
            defer { if !Task.isCancelled { inventory.pending = nil } }
            guard !Task.isCancelled, let self, self.eligibleSlot(inventory.type)?.unit == unit else { return }
            try await self.prepareSDK()
            guard !Task.isCancelled, UIApplication.shared.applicationState == .active,
                  self.eligibleSlot(inventory.type)?.unit == unit else { return }
            // Preloading can happen while a sheet or player covers the root.
            // Use the workspace window, independently of presentation readiness.
            guard let scene = self.hostingScene?(), scene.activationState == .foregroundActive else {
                self.trace("skipped", type: inventory.type, reason: "no_active_scene")
                return
            }
            let request = Request()
            request.scene = scene
            let ad: Ad
            self.trace("load", type: inventory.type)
            do {
                ad = try await inventory.load(unit, request)
            } catch {
                let noFill = (error as? GoogleMobileAds.RequestError)?.code == .noFill
                self.trace(noFill ? "no_fill" : "load_failed", type: inventory.type, error: error)
                throw error
            }
            guard !Task.isCancelled, self.hostingScene?() === scene,
                  self.eligibleSlot(inventory.type)?.unit == unit else { return }
            inventory.cached = (unit, ad, ContinuousClock.now.advanced(by: inventory.lifetime))
            self.trace("loaded", type: inventory.type)
        }
        inventory.pending = (unit, task)
        return task
    }
    func discardPreloads() {
        appOpen.discard()
        interstitial.discard()
        rewarded.discard()
    }
    func stop() {
        hostingScene = nil
        presenter = nil
        lastImpression = nil
        consentReady = false
        discardPreloads()
        end()
    }
    func preloadAutomatic() {
        guard !busy else { return }
        preload(appOpen)
        preload(interstitial)
    }
    func preloadUnit(_ type: Int) -> String? { busy ? nil : eligibleSlot(type)?.unit }

    func maintainOpen() async { await maintain(appOpen) }
    func maintainInterstitial() async { await maintain(interstitial) }
    func maintainReward() async { await maintain(rewarded) }

    // The view owns the retry and expiry timers. A tap only waits for the current request.
    private func maintain<Ad: AnyObject>(_ inventory: Inventory<Ad>) async {
        guard let unit = preloadUnit(inventory.type) else { return }
        var retried = false
        while !Task.isCancelled, UIApplication.shared.applicationState == .active, preloadUnit(inventory.type) == unit {
            do {
                try await preload(inventory)?.value
            } catch {
                guard !retried, retryable(error) else { return }
                retried = true
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                continue
            }
            guard let cached = inventory.cached, cached.unit == unit else { return }
            retried = false
            do { try await Task.sleep(until: cached.expiry, clock: .continuous) } catch { return }
        }
    }
    private func retryable(_ error: Error) -> Bool {
        if let request = error as? GoogleMobileAds.RequestError {
            switch request.code {
            case .networkError, .serverError, .timeout, .noFill: return true
            default: return false
            }
        }
        guard let network = error as? URLError else { return false }
        return [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost].contains(network.code)
    }

    enum PreviewAvailability {
        case loading, ready(until: ContinuousClock.Instant), unavailable, retry
    }

    // Share-screen warmup and the dialog join the same load. A temporary lack of a
    // presenter (e.g. dismissing AVKit) is independent of whether the ad was filled.
    func preparePreviewReward(for unit: String) async -> PreviewAvailability {
        for attempt in 0...1 {
            guard !Task.isCancelled, preloadUnit(5) == unit else { return .unavailable }
            do {
                try await preload(rewarded)?.value
            } catch {
                guard !Task.isCancelled, preloadUnit(5) == unit else { return .unavailable }
                let noFill = (error as? GoogleMobileAds.RequestError)?.code == .noFill
                guard !noFill, retryable(error) else {
                    trace("watch_unavailable", at: .sharePreview, type: 5,
                          reason: noFill ? "no_fill" : "load_failed", error: error)
                    return noFill ? .unavailable : .retry
                }
                if attempt == 1 { return .retry }
                trace("load_retry", at: .sharePreview, type: 5, error: error)
                do { try await Task.sleep(for: .seconds(2)) } catch { return .unavailable }
                continue
            }
            for _ in 0..<20 {
                guard !Task.isCancelled, preloadUnit(5) == unit else { return .unavailable }
                if UIApplication.shared.applicationState == .active, let vc = presenter?() {
                    guard let ad = rewarded.available(unit), let expiry = rewarded.cached?.expiry else { break }
                    do {
                        try ad.canPresent(from: vc)
                        return .ready(until: expiry)
                    } catch {
                        trace("cannot_present", at: .sharePreview, type: 5, error: error)
                        rewarded.discard()
                        break
                    }
                }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return .unavailable }
            }
        }
        traceBlocked(at: .sharePreview, type: 5, fallback: "not_ready")
        return .retry
    }

    enum Reward {
        case storage(Int64)
        case preview
    }

    func reward(bytes: Int64) async throws -> Bool { try await reward(.storage(bytes)) }

    func reward(_ purpose: Reward) async throws -> Bool {
        func available() -> Bool {
            switch purpose {
            case .storage(let bytes): return drive.canReward && drive.quota.reward == bytes
            case .preview: return true
            }
        }
        let unavailable: Issue
        let placement: Placement
        switch purpose {
        case .storage:
            placement = .storage
            unavailable = Issue("Extra storage is unavailable right now.")
        case .preview:
            placement = .sharePreview
            unavailable = Issue("The ad couldn’t be shown. Try again.")
        }
        trace("watch_tap", at: placement, type: 5)
        guard !busy, let unit = eligibleSlot(5)?.unit, available() else {
            traceBlocked(at: placement, type: 5, fallback: "reward_unavailable")
            throw unavailable
        }
        busy = true
        defer { if activeAd == nil { busy = false } }
        guard try await !drive.rights() else {
            trace("skipped", at: placement, type: 5, reason: "member")
            throw Issue("Plus is already active.")
        }
        try drive.api.check()
        guard eligibleSlot(5)?.unit == unit, available() else {
            traceBlocked(at: placement, type: 5, fallback: "state_changed")
            throw unavailable
        }
        do { try await preload(rewarded)?.value }
        catch { throw Issue("The ad couldn’t be shown. Try again.") }
        try drive.api.check()
        guard UIApplication.shared.applicationState == .active, eligibleSlot(5)?.unit == unit,
              available(), let ad = rewarded.available(unit), let vc = presenter?()
        else {
            trace("skipped", at: placement, type: 5, reason: "state_changed")
            throw unavailable
        }
        rewarded.discard()
        do { try ad.canPresent(from: vc) }
        catch {
            trace("cannot_present", at: placement, type: 5, error: error)
            throw Issue("The ad couldn’t be shown. Try again.")
        }
        let id = UUID()
        let day = Quota.day
        activeAd = ad
        activeType = 5
        activePlacement = placement
        ad.fullScreenContentDelegate = self
        let earned = try await withCheckedThrowingContinuation { (result: CheckedContinuation<Bool, Error>) in
            rewardCompletion = result
            trace("present", at: placement, type: 5)
            ad.present(from: vc) { [weak self, weak ad] in
                guard let self, let ad, self.activeAd === ad, self.rewardResult == nil else { return }
                do {
                    try self.drive.api.check()
                    if case .storage(let bytes) = purpose {
                        guard try self.drive.grantReward(id: id, day: day, bytes: bytes) else { throw Issue.invalid }
                    }
                    self.increment(self.watchedKey, now: Date())
                    self.trace("reward_granted", at: placement, type: 5)
                    self.rewardResult = .success(true)
                } catch {
                    self.trace("reward_failed", at: placement, type: 5, error: error)
                    self.rewardResult = .failure(Issue("The reward couldn’t be saved. Check your available space."))
                }
                if self.dismissalTimeout != nil { self.end() }
            }
        }
        try drive.api.check()
        return earned
    }
    func interstitialReady(at point: Placement) -> Bool {
        guard !busy, UIApplication.shared.applicationState == .active,
              let placement = eligibleSlot(3), due(3, placement) else {
            traceBlocked(at: point, type: 3, fallback: "frequency_cap")
            return false
        }
        guard let ad = interstitial.available(placement.unit), let vc = presenter?() else {
            traceBlocked(at: point, type: 3, fallback: "not_loaded")
            preload(interstitial)
            return false
        }
        do {
            try ad.canPresent(from: vc)
            return true
        } catch {
            trace("cannot_present", at: point, type: 3, error: error)
            interstitial.discard()
            preload(interstitial)
            return false
        }
    }
    func presentInterstitial(at point: Placement, then proceed: @escaping () -> Void) {
        guard interstitialReady(at: point), let slot = eligibleSlot(3), let ad = interstitial.available(slot.unit),
              let vc = presenter?() else { proceed(); return }
        interstitial.discard()
        busy = true
        activeAd = ad
        impressionUnit = slot.unit
        activeType = 3
        activePlacement = point
        finish = proceed
        ad.fullScreenContentDelegate = self
        trace("present", at: point, type: 3)
        ad.present(from: vc)
    }
    func presentOpen(before deadline: ContinuousClock.Instant, suitable: () -> Bool) async {
        guard !busy, suitable(), let slot = eligibleSlot(1), due(1, slot), ContinuousClock.now < deadline else {
            traceBlocked(at: .appOpen, type: 1, fallback: ContinuousClock.now >= deadline ? "deadline" : "frequency_cap")
            return
        }
        preload(appOpen)
        while appOpen.pending?.unit == slot.unit && ContinuousClock.now < deadline && suitable() {
            do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
        }
        guard !Task.isCancelled, ContinuousClock.now < deadline, suitable(), !busy,
              let latest = eligibleSlot(1), latest.unit == slot.unit, due(1, latest),
              let ad = appOpen.available(slot.unit), let vc = presenter?() else {
            traceBlocked(at: .appOpen, type: 1, fallback: ContinuousClock.now >= deadline ? "deadline" : "not_ready")
            return
        }
        appOpen.discard()
        do { try ad.canPresent(from: vc) }
        catch {
            trace("cannot_present", at: .appOpen, type: 1, error: error)
            preloadAutomatic()
            return
        }
        busy = true
        activeAd = ad
        impressionUnit = slot.unit
        activeType = 1
        activePlacement = .appOpen
        ad.fullScreenContentDelegate = self
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            finish = { done.resume() }
            trace("present", at: .appOpen, type: 1)
            ad.present(from: vc)
        }
    }
    func adDidRecordClick(_ ad: FullScreenPresentingAd) {
        guard activeAd === ad, drive.api.active else { return }
        trace("ad_click", at: activePlacement, type: activeType)
    }
    func adDidRecordImpression(_ ad: FullScreenPresentingAd) {
        guard activeAd === ad, drive.api.active, let type = activeType else { return }
        trace("impression", at: activePlacement, type: type)
        // Rewarded impressions have no automatic frequency cap, but can still be reported.
        if let reward = ad as? RewardedAd {
            lastImpression = AdImpression(format: .rewarded, responseID: Wire.string(reward.responseInfo.responseIdentifier))
            return
        }
        guard let unit = impressionUnit else { return }
        if let current = ad as? AppOpenAd {
            openImpressions += 1
            lastImpression = AdImpression(format: .appOpen, responseID: Wire.string(current.responseInfo.responseIdentifier))
        } else if let current = ad as? InterstitialAd {
            lastImpression = AdImpression(format: .interstitial, responseID: Wire.string(current.responseInfo.responseIdentifier))
        } else { return }
        impressionUnit = nil
        let now = Date()
        let defaults = UserDefaults.standard
        let key = historyKey(type)
        defaults.set(history(type, unit: unit, now: now) + [now.timeIntervalSince1970], forKey: key)
        defaults.set(now, forKey: key + ".last")
        if type == 3 {
            increment(deliveryKey, now: now)
            increment(dailyKey, now: now)
        }
    }
    func adDidDismissFullScreenContent(_ ad: FullScreenPresentingAd) {
        guard activeAd === ad else { return }
        trace("dismiss", at: activePlacement, type: activeType)
        // Only a dismissed interstitial with an actual impression counts. Failed shows and app opens do not.
        if activeType == 3, impressionUnit == nil, drive.api.active { increment(watchedKey, now: Date()) }
        // Mediated networks may report a reward shortly after dismissal.
        if let reward = ad as? RewardedAd, rewardResult == nil,
           reward.responseInfo.loadedAdNetworkResponseInfo?.adNetworkClassName != GADGoogleAdNetworkClassName {
            guard dismissalTimeout == nil else { return }
            dismissalTimeout = Task { [weak self, weak reward] in
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let self, let reward, self.activeAd === reward else { return }
                self.end()
            }
            return
        }
        end()
    }
    func ad(_ ad: FullScreenPresentingAd, didFailToPresentFullScreenContentWithError error: Error) {
        guard activeAd === ad else { return }
        trace("present_failed", at: activePlacement, type: activeType, error: error)
        if activeType == 5, rewardResult == nil {
            rewardResult = .failure(Issue("The ad couldn’t be shown. Try again."))
        }
        end()
    }
    private func end() {
        dismissalTimeout?.cancel()
        dismissalTimeout = nil
        let callback = finish
        if rewardCompletion != nil, rewardResult == nil, drive.api.active, presenter != nil {
            trace("reward_not_earned", at: activePlacement, type: 5)
        }
        let result = rewardResult ?? .success(false)
        let reward = rewardCompletion
        rewardCompletion = nil
        rewardResult = nil
        finish = nil
        activeAd = nil
        activeType = nil
        activePlacement = nil
        impressionUnit = nil
        busy = false
        reward?.resume(with: result)
        callback?()
        preloadAutomatic()
    }
}
