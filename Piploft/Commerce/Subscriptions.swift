import Combine
import Foundation
import StoreKit

enum Term: String, CaseIterable, Identifiable {
    case month, year
    var id: String { rawValue }
    var title: String { L(self == .month ? "Monthly" : "Yearly") }
    var period: String { L(self == .month ? "per month" : "per year") }
    var productID: String? { Settings.value(rawValue + "ID") }
    func validate(_ product: Product) throws {
        guard product.id == productID, product.type == .autoRenewable, product.price > 0,
              let subscription = product.subscription, !subscription.subscriptionGroupID.isEmpty else {
            throw Issue("This subscription is unavailable in your store. Try again.")
        }
        let period = subscription.subscriptionPeriod
        let matches = self == .month
            ? period.unit == .month && period.value == 1
            : (period.unit == .year && period.value == 1) || (period.unit == .month && period.value == 12)
        guard matches else { throw Issue("The store returned a different billing period. Try again.") }
    }
    static func localPrices() async throws -> [Term: String] {
        let products = try await Product.products(for: allCases.compactMap(\.productID))
        var prices: [Term: String] = [:]
        for term in allCases {
            if let product = products.first(where: { $0.id == term.productID }),
               (try? term.validate(product)) != nil {
                prices[term] = product.displayPrice
            }
        }
        return prices
    }
    var reference: String? {
        guard let raw = Settings.value(rawValue + "Price"),
            let price = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")),
            let currency = Settings.value("currency"), currency.count == 3
        else { return nil }
        return price.formatted(.currency(code: currency).locale(appLocale))
    }
}
private struct Order: Codable {
    let id: UUID
    let user: String
    let product: String
    let number: String
    let sandbox: Bool
    var original: UInt64?
    var failure: String?
    var settled: Set<UInt64>?
    var verificationKey: String?
}

@MainActor
final class Subscriptions: ObservableObject {
    let drive: Drive
    @Published private(set) var busy = false
    @Published var status: String?
    private var observer: Task<Void, Never>?
    private var verifying = Set<UInt64>()
    private var journalKey: String { drive.disk.scope + ".orders" }
    init(drive: Drive) { self.drive = drive }
    func start() {
        guard observer == nil else { return }
        observer = Task { [weak self] in
            for await result in Transaction.unfinished {
                if Task.isCancelled { return }
                await self?.receive(result)
            }
            for await result in Transaction.updates {
                if Task.isCancelled { return }
                await self?.receive(result)
            }
        }
    }
    func stop() {
        observer?.cancel()
        observer = nil
    }
    private func orders() throws -> [Order] { try Vault.read([Order].self, name: journalKey) ?? [] }
    private func sandboxReceipt(_ orderSetting: Bool?) -> Bool {
        Settings.value("forceSandboxReceipts") == "YES" || orderSetting == true
    }
    private func update(_ order: Order) throws {
        var values = try orders()
        values.removeAll { $0.id == order.id }
        values.append(order)
        try Vault.put(values, name: journalKey)
    }
    func purchase(_ term: Term) async {
        guard !busy else { return }
        busy = true
        status = nil
        defer { busy = false }
        do {
            guard let id = term.productID, let usd = Settings.value(term.rawValue + "USD"),
                let package = Settings.value("package"),
                Decimal(string: usd, locale: Locale(identifier: "en_US_POSIX")) != nil
            else { throw Issue.setup }
            guard AppStore.canMakePayments else { throw Issue("Purchases are unavailable on this device.") }
            let storefront = await Storefront.current?.id
            guard let product = try await Product.products(for: [id]).first(where: { $0.id == id }) else {
                throw Issue("This subscription is unavailable in your store. Try again.")
            }
            try term.validate(product)
            guard try await !drive.rights() else { throw Issue("Plus is already active.") }
            let release = try await drive.release()
            if let flag = release["NB01"], !(flag is NSNull) {
                guard let stopped = Wire.strictBool(flag) else { throw Issue.invalid }
                if stopped { throw Issue("New subscriptions are paused. You can still restore purchases.") }
            }
            _ = try orders()
            guard let store = storefront, await Storefront.current?.id == store else {
                throw Issue("Your store changed. Try again.")
            }
            let raw = try await drive.api.call(
                "/app-api/flow/rights-order/buy", "POST",
                body: [
                    "rightsName": id, "price": NSDecimalNumber(decimal: product.price).stringValue, "usdPrice": usd,
                    "packageName": package,
                    "versionCode": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
                        ?? "1.2.0", "payType": "1", "source": "ios",
                ])
            guard let number = Wire.string(raw) else { throw Issue.invalid }
            let billing = release["ios"] as? Object
            let order = Order(
                id: UUID(), user: drive.api.owner, product: id, number: number,
                sandbox: sandboxReceipt(Wire.bool(billing?["sandBoxTest"])),
                verificationKey: Wire.string(billing?["iosVerifyShareKey"]))
            try update(order)
            try drive.api.check()
            guard await Storefront.current?.id == store else { throw Issue("Your store changed. Try again.") }
            let result: Product.PurchaseResult
            do { result = try await product.purchase(options: [.appAccountToken(order.id)]) } catch {
                await reportFailure(order, "error")
                throw error
            }
            switch result {
            case .success(let verification): try await settle(verification)
            case .userCancelled:
                await reportFailure(order, "canceled")
                status = L("Purchase cancelled.")
            case .pending: status = L("Waiting for Apple approval.")
            @unknown default: throw Issue("The purchase is awaiting confirmation.")
            }
        } catch { status = error.localizedDescription }
    }
    private func reportFailure(_ order: Order, _ state: String) async {
        var copy = order
        copy.failure = state
        do {
            try update(copy)
            try await send(copy, transaction: "", receipt: "", status: state)
            try Vault.put(orders().filter { $0.id != order.id }, name: journalKey)
        } catch { /* Keep the original failure for the next authenticated restore. */  }
    }
    private func send(_ order: Order, transaction: String, receipt: String, status: String) async throws {
        guard order.user == drive.api.owner else { throw Issue.changed }
        var body: Object = [
            "purchaseID": order.number, "transactionId": transaction, "verificationData": receipt, "status": status,
            "sandBoxTest": sandboxReceipt(order.sandbox),
        ]
        if let key = order.verificationKey { body["iosVerifyShareKey"] = key }
        let result = try await drive.api.call("/app-api/flow/rights-order/buySuccess", "POST", body: body)
        guard Wire.strictBool(result) == true else {
            throw Issue("Your purchase is awaiting verification. Restore purchases to retry.")
        }
    }
    private func receive(_ result: VerificationResult<Transaction>) async {
        do { try await settle(result, ignoreUnrelated: true) } catch { status = error.localizedDescription }
    }
    private func settle(_ result: VerificationResult<Transaction>, ignoreUnrelated: Bool = false) async throws {
        guard case .verified(let tx) = result else { throw Issue("Apple could not verify this purchase.") }
        guard
            let order = try orders().first(where: {
                $0.user == drive.api.owner && $0.product == tx.productID
                    && ($0.id == tx.appAccountToken || $0.original == tx.originalID)
            })
        else {
            if ignoreUnrelated { return }
            throw Issue("The original order is needed to restore this purchase.")
        }
        guard verifying.insert(tx.id).inserted else { return }
        defer { verifying.remove(tx.id) }
        try drive.api.check()
        if order.settled?.contains(tx.id) == true {
            await tx.finish()
            _ = try await drive.rights()
            return
        }
        guard let url = Bundle.main.appStoreReceiptURL, let receipt = try? Data(contentsOf: url), !receipt.isEmpty
        else {
            throw Issue("Your Apple receipt is unavailable. Restore purchases to retry.")
        }
        try await send(order, transaction: String(tx.id), receipt: receipt.base64EncodedString(), status: "purchased")
        var copy = try orders().first(where: { $0.id == order.id }) ?? order
        copy.original = tx.originalID
        copy.failure = nil
        copy.settled = (copy.settled ?? []).union([tx.id])
        try update(copy)
        await tx.finish()
        let entitled = try await drive.rights()
        status = L(entitled ? "Plus is active." : "Your purchase is awaiting verification. Restore purchases to retry.")
    }
    func restore() async {
        guard !busy else { return }
        busy = true
        status = nil
        defer { busy = false }
        do {
            try drive.api.check()
            try await AppStore.sync()
            for order in try orders() { if let failure = order.failure { await reportFailure(order, failure) } }
            var unmatched = false
            for await result in Transaction.currentEntitlements {
                guard case .verified(let tx) = result, Term.allCases.contains(where: { $0.productID == tx.productID })
                else { continue }
                do { try await settle(result) } catch {
                    unmatched = true
                    status = error.localizedDescription
                }
            }
            for await result in Transaction.unfinished { try await settle(result, ignoreUnrelated: true) }
            let active = try await drive.rights()
            if active || !unmatched { status = L(active ? "Plus is active." : "No active subscription was found.") }
        } catch { status = error.localizedDescription }
    }
}
