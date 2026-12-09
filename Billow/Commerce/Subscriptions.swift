import Combine
import Foundation
import OSLog
import StoreKit
import SwiftUI

enum Term: String, CaseIterable, Identifiable {
    case month, year
    var id: String { rawValue }
    var productID: String? { Settings.value(rawValue + "ID") }
    func accepts(_ product: Product) -> Bool {
        guard product.id == productID, product.type == .autoRenewable, product.price > 0,
            let subscription = product.subscription else { return false }
        return !subscription.subscriptionGroupID.isEmpty && subscription.subscriptionPeriod.value > 0
    }

    static func loadProducts() async throws -> [Term: Product] {
        let ids = allCases.compactMap(\.productID)
        guard Set(ids).count == allCases.count else { throw Issue.setup }
        let result = try await Product.products(for: ids)
        var products: [Term: Product] = [:]
        let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Billow", category: "Purchases")
        for term in allCases {
            guard let product = result.first(where: { $0.id == term.productID }) else {
                log.notice("Apple did not return product \(term.productID ?? "-", privacy: .public)")
                continue
            }
            let period = product.subscription.map { "\($0.subscriptionPeriod.value) \($0.subscriptionPeriod.unit)" } ?? "none"
            log.notice("Apple catalog: \(product.id, privacy: .public), type \(product.type.rawValue, privacy: .public), period \(period, privacy: .public)")
            if term.accepts(product) { products[term] = product }
        }
        return products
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

// Only the order binding travels via iCloud Keychain. Receipts, verification keys and entitlement state stay out.
private struct OrderBinding: Codable {
    let id: UUID
    let product: String
    let number: String
    let sandbox: Bool

    init(_ order: Order) {
        id = order.id
        product = order.product
        number = order.number
        sandbox = order.sandbox
    }
}

@MainActor
final class Subscriptions: ObservableObject {
    let drive: Drive
    @Published private(set) var busy = false
    @Published var status: String?
    private var observer: Task<Void, Never>?
    private var verifying: [UInt64: Task<Bool, Error>] = [:]
    private var journalKey: String { drive.disk.scope + ".orders" }
    init(drive: Drive) { self.drive = drive }
    func start() {
        guard observer == nil else { return }
        observer = Task { [weak self] in
            if let self, let existing = try? self.orders() {
                for order in existing where order.failure == nil { self.backUpBinding(order) }
            }
            for await result in StoreKit.Transaction.unfinished {
                if Task.isCancelled { return }
                await self?.receive(result)
            }
            for await result in StoreKit.Transaction.updates {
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
    private func backUpBinding(_ order: Order) {
        let binding = OrderBinding(order)
        do {
            try Vault.addRecoveryRecord(binding, name: journalKey + ".token." + order.id.uuidString)
            if let original = order.original {
                try Vault.addRecoveryRecord(binding, name: journalKey + ".original." + String(original) + "." + order.product)
            }
        } catch {
            // The local journal remains authoritative on this device. Retry the backup at the next start.
            Logger(subsystem: Bundle.main.bundleIdentifier ?? "Billow", category: "Purchases")
                .notice("Order recovery record could not be saved for sync.")
        }
    }

    private func order(for tx: StoreKit.Transaction) async throws -> Order? {
        guard Term.allCases.contains(where: { $0.productID == tx.productID }) else { return nil }
        if let local = try orders().first(where: {
            $0.user == drive.api.owner && $0.product == tx.productID
                && (tx.appAccountToken != nil ? $0.id == tx.appAccountToken : $0.original == tx.originalID)
        }) { return local }

        // The key is scoped to the signed-in Billow account and environment, even on a shared Apple Account.
        let key = tx.appAccountToken.map { journalKey + ".token." + $0.uuidString }
            ?? (journalKey + ".original." + String(tx.originalID) + "." + tx.productID)
        guard let binding = try Vault.read(OrderBinding.self, name: key, synchronizable: true),
              binding.product == tx.productID, tx.appAccountToken == nil || binding.id == tx.appAccountToken
        else { return nil }
        let release = try await drive.release()
        try drive.api.check()
        let billing = release["ios"] as? Object
        return Order(id: binding.id, user: drive.api.owner, product: binding.product, number: binding.number,
                     sandbox: binding.sandbox, original: tx.originalID,
                     verificationKey: Wire.string(billing?["iosVerifyShareKey"]))
    }
    func purchase(_ term: Term, product: Product, storefront: String?, using purchaseAction: PurchaseAction) async {
        guard !busy else { return }
        busy = true
        status = nil
        defer { busy = false }
        let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Billow", category: "Purchases")
        var stage = "configuration"
        do {
            guard let id = term.productID, let usd = Settings.value(term.rawValue + "USD"),
                let package = Settings.value("package"),
                Decimal(string: usd, locale: Locale(identifier: "en_US_POSIX")) != nil
            else { throw Issue.setup }
            guard AppStore.canMakePayments else { throw Issue("Purchases are unavailable on this device.") }
            guard term.accepts(product) else { throw Issue("This subscription is unavailable in your store. Try again.") }
            stage = "membership"
            guard try await !drive.rights() else { throw Issue("Plus is already active.") }
            stage = "release configuration"
            let release = try await drive.release()
            if let flag = release["NB01"], !(flag is NSNull) {
                guard let stopped = Wire.strictBool(flag) else { throw Issue.invalid }
                if stopped { throw Issue("New subscriptions are paused. You can still restore purchases.") }
            }
            _ = try orders()
            if let store = storefront, let current = await Storefront.current?.id, current != store {
                throw Issue("Your store changed. Try again.")
            }
            stage = "create order"
            let raw = try await drive.api.call(
                "/app-api/flow/rights-order/buy", "POST",
                body: [
                    "rightsName": id, "price": NSDecimalNumber(decimal: product.price).stringValue, "usdPrice": usd,
                    "packageName": package,
                    "versionCode": Settings.appVersion, "payType": "1", "source": "ios",
                ])
            guard let number = Wire.string(raw) else { throw Issue.invalid }
            let billing = release["ios"] as? Object
            let order = Order(
                id: UUID(), user: drive.api.owner, product: id, number: number,
                sandbox: sandboxReceipt(Wire.bool(billing?["sandBoxTest"])),
                verificationKey: Wire.string(billing?["iosVerifyShareKey"]))
            stage = "save order"
            try update(order)
            backUpBinding(order)
            try drive.api.check()
            if let store = storefront, let current = await Storefront.current?.id, current != store {
                await reportFailure(order, "error")
                throw Issue("Your store changed. Try again.")
            }
            stage = "Apple purchase confirmation"
            log.info("Presenting StoreKit for \(id, privacy: .public)")
            let result: Product.PurchaseResult
            do { result = try await purchaseAction(product, options: [.appAccountToken(order.id)]) } catch {
                await reportFailure(order, "error")
                throw error
            }
            switch result {
            case .success(let verification):
                stage = "verify purchase"
                try await settle(verification)
            case .userCancelled:
                await reportFailure(order, "canceled")
                status = L("Purchase cancelled.")
            case .pending: status = L("Waiting for Apple approval.")
            @unknown default: throw Issue("The purchase is awaiting confirmation.")
            }
        } catch {
            let cause = error as NSError
            log.error("Purchase failed at \(stage, privacy: .public) for \(term.productID ?? "-", privacy: .public): \(cause.domain, privacy: .public) (\(cause.code))")
            status = error.localizedDescription
        }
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
    private func receive(_ result: VerificationResult<StoreKit.Transaction>) async {
        do { try await settle(result, ignoreUnrelated: true) } catch { status = error.localizedDescription }
    }
    private func settle(_ result: VerificationResult<StoreKit.Transaction>, ignoreUnrelated: Bool = false) async throws {
        guard case .verified(let tx) = result else { throw Issue("Apple could not verify this purchase.") }
        let matched: Bool
        if let pending = verifying[tx.id] {
            matched = try await pending.value
        } else {
            let task = Task { try await self.confirm(tx) }
            verifying[tx.id] = task
            defer { verifying[tx.id] = nil }
            matched = try await task.value
        }
        if !matched && !ignoreUnrelated {
            throw Issue("Sign in to the Billow account used for this purchase. If you switched devices, open Billow on your old device and allow iCloud Keychain to sync, then try again.")
        }
    }
    private func confirm(_ tx: StoreKit.Transaction) async throws -> Bool {
        try drive.api.check()
        guard let order = try await order(for: tx) else { return false }
        try drive.api.check()
        if tx.revocationDate != nil || tx.isUpgraded || order.settled?.contains(tx.id) == true {
            _ = try await drive.rights()
            await tx.finish()
            return true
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
        backUpBinding(copy)
        await tx.finish()
        let entitled = try await drive.rights()
        status = L(entitled ? "Plus is active." : "Your purchase is awaiting verification. Restore purchases to retry.")
        return true
    }
    func restore() async {
        guard !busy else { return }
        busy = true
        status = nil
        defer { busy = false }
        do {
            try drive.api.check()
            // The Billow entitlement is portable even when iCloud Keychain is off or Apple is unavailable.
            if (try? await drive.rights()) == true {
                status = L("Plus is active.")
                return
            }
            try drive.api.check()
            try await AppStore.sync()
            for order in try orders() { if let failure = order.failure { await reportFailure(order, failure) } }
            var restoreError: Error?
            var foundSubscription = false
            for await result in StoreKit.Transaction.currentEntitlements {
                guard Term.allCases.contains(where: { $0.productID == result.unsafePayloadValue.productID }) else { continue }
                foundSubscription = true
                do { try await settle(result) } catch { restoreError = error }
            }
            for await result in StoreKit.Transaction.unfinished {
                do { try await settle(result, ignoreUnrelated: true) } catch { restoreError = error }
            }
            let active = try await drive.rights()
            if active {
                status = L("Plus is active.")
            } else if let restoreError {
                status = restoreError.localizedDescription
            } else {
                status = L(foundSubscription ? "Your purchase is awaiting verification. Restore purchases to retry."
                                            : "No active subscription was found.")
            }
        } catch { status = error.localizedDescription }
    }
}
