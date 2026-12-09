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
    private let boot = Date()
    var presenter: (() -> UIViewController?)?
    init(drive: Drive) { self.drive = drive }
    private var prefix: String { drive.disk.scope + ".ad." }
    private func slot(_ type: Int) -> (unit: String, interval: TimeInterval)? {
        guard let app = Settings.value("adApp"), let publisher = app.split(separator: "~").first else { return nil }
        if app == "ca-app-pub-3940256099942544~1458002511" {
            let demos = [1: "5575463023", 3: "4411468910", 5: "1712485313"]
            guard let unit = demos[type] else { return nil }
            return (String(publisher) + "/" + unit, type == 5 ? 0 : 300)
        }
        for row in drive.adList {
            guard Wire.count(row["adType"]) == Int64(type), Wire.string(row["advertiser"])?.lowercased() == "google",
                let config = row["config"] as? Object, Wire.string(config["appId"]) == app,
                let unit = Wire.string(config["adUnitId"]),
                unit.hasPrefix(String(publisher) + "/"),
                unit.range(of: "^ca-app-pub-[0-9]+/[0-9]+$", options: .regularExpression) != nil
            else { continue }
            let minutes = Double(Wire.count(row["displayInterval"]) ?? 0)
            return (unit, minutes * 60)
        }
        return nil
    }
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
        let last = UserDefaults.standard.object(forKey: prefix + "3") as? Date ?? .distantPast
        return Date().timeIntervalSince(last) >= placement.interval
    }
    var pending: Bool { UserDefaults.standard.bool(forKey: prefix + "pending") }
    func markPending() { UserDefaults.standard.set(true, forKey: prefix + "pending") }
    func clearPending() { UserDefaults.standard.removeObject(forKey: prefix + "pending") }
    func automatic(_ type: Int, suitable: @escaping () -> Bool) async {
        guard !busy, ready, suitable(), drive.member == false, ConsentInformation.shared.canRequestAds,
            let slot = slot(type)
        else { return }
        if type == 1 {
            guard Date().timeIntervalSince(boot) < 4 else { return }
            let last = UserDefaults.standard.object(forKey: prefix + "1") as? Date ?? .distantPast
            guard Date().timeIntervalSince(last) >= slot.interval else { return }
        } else if !pending || !interstitialDue {
            return
        }
        busy = true
        do {
            if type == 1 {
                let ad = try await AppOpenAd.load(with: slot.unit, request: Request())
                guard suitable(), drive.api.active, drive.member == false, Date().timeIntervalSince(boot) < 4,
                    ConsentInformation.shared.canRequestAds, let vc = presenter?()
                else {
                    busy = false
                    return
                }
                try ad.canPresent(from: vc)
                activeAd = ad
                activeType = type
                ad.fullScreenContentDelegate = self
                ad.present(from: vc)
            } else {
                let ad = try await InterstitialAd.load(with: slot.unit, request: Request())
                guard suitable(), drive.api.active, drive.member == false, ConsentInformation.shared.canRequestAds,
                    let vc = presenter?()
                else {
                    busy = false
                    return
                }
                try ad.canPresent(from: vc)
                activeAd = ad
                activeType = type
                ad.fullScreenContentDelegate = self
                ad.present(from: vc)
            }
        } catch { busy = false }
    }
    func adDidRecordImpression(_ ad: FullScreenPresentingAd) {
        guard let type = activeType else { return }
        UserDefaults.standard.set(Date(), forKey: prefix + String(type))
        if type == 3 { clearPending() }
    }
    func adDidDismissFullScreenContent(_ ad: FullScreenPresentingAd) { end() }
    func ad(_ ad: FullScreenPresentingAd, didFailToPresentFullScreenContentWithError error: Error) { end() }
    private func end() {
        let callback = finish
        finish = nil
        activeAd = nil
        activeType = nil
        busy = false
        callback?()
    }
}
