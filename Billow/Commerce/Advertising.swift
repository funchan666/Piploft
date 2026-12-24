import Combine
import GoogleMobileAds
import UIKit
import UserMessagingPlatform

@MainActor
final class Advertising: NSObject, ObservableObject, FullScreenContentDelegate {
    let drive: Drive
    @Published var optionsRequired = false
    @Published var busy = false
    private var consentStarted = false
    @Published private var ready = false
    private var activeAd: AnyObject?
    private var activeType: Int?
    private var finish: (() -> Void)?
    private struct Slot {
        let unit: String
        let interval: TimeInterval?
        let hourly: Int64
    }
    private var openAd: (unit: String, date: Date, ad: AppOpenAd)?
    private var loadingUnit: String?
    private(set) var openImpressions = 0
    func preloadOpen() {
        guard ready, drive.member == false, drive.api.active, ConsentInformation.shared.canRequestAds,
              let config = slot(1), loadingUnit == nil else { return }
        if let openAd, openAd.unit == config.unit, Date().timeIntervalSince(openAd.date) < 14400 { return }
        openAd = nil
        loadingUnit = config.unit
        Task { [weak self] in
            let ad = try? await AppOpenAd.load(with: config.unit, request: Request())
            guard let self else { return }
            loadingUnit = nil
            if let ad, drive.api.active, drive.member == false { openAd = (config.unit, Date(), ad) }
        }
    }
    var presenter: (() -> UIViewController?)?
    init(drive: Drive) { self.drive = drive }
    private var prefix: String { drive.disk.scope + ".ad." }
    private func interval(_ value: Any?) -> TimeInterval? {
        guard let raw = Wire.string(value), let seconds = Double(raw), seconds.isFinite, seconds >= 0 else { return nil }
        return seconds
    }
    private func slot(_ type: Int) -> Slot? {
        guard let app = Settings.value("adApp"), let publisher = app.split(separator: "~").first else { return nil }
        if app == "ca-app-pub-3940256099942544~1458002511" {
            let demos = [1: "5575463023", 3: "4411468910", 5: "1712485313"]
            guard let unit = demos[type] else { return nil }
            let row = drive.adList.first { Wire.count($0["adType"]) == Int64(type) }
            return Slot(unit: String(publisher) + "/" + unit, interval: interval(row?["displayInterval"]) ?? 0,
                        hourly: Wire.count(row?["maxHourlyImps"]) ?? 0)
        }
        for row in drive.adList {
            guard Wire.count(row["adType"]) == Int64(type), Wire.string(row["advertiser"])?.lowercased() == "google",
                let config = row["config"] as? Object, Wire.string(config["appId"]) == app,
                let unit = Wire.string(config["adUnitId"]),
                unit.hasPrefix(String(publisher) + "/"),
                unit.range(of: "^ca-app-pub-[0-9]+/[0-9]+$", options: .regularExpression) != nil
            else { continue }
            return Slot(unit: unit, interval: interval(row["displayInterval"]),
                        hourly: Wire.count(row["maxHourlyImps"]) ?? 0)
        }
        return nil
    }
    private func historyKey(_ type: Int, _ unit: String) -> String { prefix + String(type) + "." + unit }
    private func history(_ key: String) -> [Double] {
        let cutoff = Date().timeIntervalSince1970 - 3600
        return (UserDefaults.standard.array(forKey: key) as? [Double] ?? []).filter { $0 > cutoff }
    }
    private func due(_ type: Int, _ slot: Slot) -> Bool {
        let key = historyKey(type, slot.unit)
        guard let seconds = slot.interval else { return false }
        let last = UserDefaults.standard.object(forKey: key + ".last") as? Date
            ?? UserDefaults.standard.object(forKey: prefix + String(type)) as? Date ?? .distantPast
        let elapsed = Date().timeIntervalSince(last)
        let recent = max(history(key).count, elapsed < 3600 ? 1 : 0)
        return (seconds == 0 || elapsed >= seconds) && (slot.hourly == 0 || Int64(recent) < slot.hourly)
    }
    private var impressionUnit: String?
    var mayReward: Bool { ready && ConsentInformation.shared.canRequestAds && drive.canReward && slot(5) != nil }
    func consent() async {
        guard !consentStarted, Settings.value("adApp") != nil, let vc = presenter?() else { return }
        consentStarted = true
        do {
            try await ConsentInformation.shared.requestConsentInfoUpdate(with: RequestParameters())
            if drive.api.active { try await ConsentForm.loadAndPresentIfRequired(from: vc) }
        } catch { consentStarted = false }
        optionsRequired = ConsentInformation.shared.privacyOptionsRequirementStatus == .required
        if ConsentInformation.shared.canRequestAds, drive.api.active {
            _ = await MobileAds.shared.start()
            ready = true
        }
    }
    func privacy() async throws {
        guard optionsRequired, let vc = presenter?() else { throw Issue.setup }
        try await ConsentForm.presentPrivacyOptionsForm(from: vc)
        optionsRequired = ConsentInformation.shared.privacyOptionsRequirementStatus == .required
        ready = ConsentInformation.shared.canRequestAds
    }
    func reward() async throws -> Bool {
        guard !busy, mayReward, let slot = slot(5) else { throw Issue("Extra storage is unavailable right now.") }
        busy = true
        do {
            guard try await !drive.rights() else { throw Issue("Plus is already active.") }
            let ad = try await RewardedAd.load(with: slot.unit, request: Request())
            try drive.api.check()
            guard mayReward, let vc = presenter?() else { throw Issue("Extra storage is unavailable right now.") }
            try ad.canPresent(from: vc)
            let id = UUID()
            let day = Quota.day
            let bytes = drive.quota.reward
            activeAd = ad
            activeType = 5
            ad.fullScreenContentDelegate = self
            await withCheckedContinuation { (dismissed: CheckedContinuation<Void, Never>) in
                finish = { dismissed.resume() }
                ad.present(from: vc) { [weak self] in
                    guard let self else { return }
                    do { try self.drive.grantReward(id: id, day: day, bytes: bytes) } catch {
                        self.drive.error = error.localizedDescription
                    }
                }
            }
            try drive.api.check()
            return drive.index.rewards.contains { $0.id == id }
        } catch {
            busy = false
            throw error
        }
    }
    var interstitialDue: Bool {
        guard drive.member == false, ready, !busy, let placement = slot(3), ConsentInformation.shared.canRequestAds
        else { return false }
        return due(3, placement)
    }
    var pending: Bool { UserDefaults.standard.bool(forKey: prefix + "pending") }
    func markPending() { UserDefaults.standard.set(true, forKey: prefix + "pending") }
    func clearPending() { UserDefaults.standard.removeObject(forKey: prefix + "pending") }
    func automatic(_ type: Int, deadline: Date = Date(), suitable: @escaping () -> Bool) async {
        guard !busy, ready, suitable(), drive.member == false, ConsentInformation.shared.canRequestAds,
            let slot = slot(type)
        else { return }
        if type == 1 {
            guard due(1, slot), Date() < deadline else { return }
            preloadOpen()
            while loadingUnit == slot.unit && Date() < deadline && suitable() {
                do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
            }
            guard !Task.isCancelled, openAd?.unit == slot.unit, Date() < deadline, suitable(), !busy,
                  let latest = self.slot(1), latest.unit == slot.unit, due(1, latest) else { return }
        } else if !pending || !interstitialDue {
            return
        }
        busy = true
        do {
            if type == 1 {
                guard let ad = openAd?.ad else { busy = false; return }
                openAd = nil
                guard suitable(), drive.api.active, drive.member == false, Date() < deadline,
                    ConsentInformation.shared.canRequestAds, let vc = presenter?()
                else {
                    busy = false
                    return
                }
                try ad.canPresent(from: vc)
                activeAd = ad
                impressionUnit = slot.unit
                activeType = type
                ad.fullScreenContentDelegate = self
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    finish = { continuation.resume() }
                    ad.present(from: vc)
                }
            } else {
                let ad = try await InterstitialAd.load(with: slot.unit, request: Request())
                guard suitable(), drive.api.active, drive.member == false, ConsentInformation.shared.canRequestAds,
                    let latest = self.slot(3), latest.unit == slot.unit, due(3, latest), pending, let vc = presenter?()
                else {
                    busy = false
                    return
                }
                try ad.canPresent(from: vc)
                activeAd = ad
                impressionUnit = slot.unit
                activeType = type
                ad.fullScreenContentDelegate = self
                ad.present(from: vc)
            }
        } catch { busy = false }
    }
    func adDidRecordImpression(_ ad: FullScreenPresentingAd) {
        guard let type = activeType else { return }
        if type == 1 { openImpressions += 1 }
        if let unit = impressionUnit {
            let key = historyKey(type, unit)
            UserDefaults.standard.set(history(key) + [Date().timeIntervalSince1970], forKey: key)
            UserDefaults.standard.set(Date(), forKey: key + ".last")
            impressionUnit = nil
        }
        if type == 3 { clearPending() }
    }
    func adDidDismissFullScreenContent(_ ad: FullScreenPresentingAd) { end() }
    func ad(_ ad: FullScreenPresentingAd, didFailToPresentFullScreenContentWithError error: Error) { end() }
    private func end() {
        let callback = finish
        finish = nil
        activeAd = nil
        activeType = nil
        impressionUnit = nil
        busy = false
        callback?()
    }
}
