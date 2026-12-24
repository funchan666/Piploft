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
        let period = subscription.subscriptionPeriod
        return !subscription.subscriptionGroupID.isEmpty && period.value == 1
            && period.unit == (self == .month ? .month : .year)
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
        guard Set(products.values.compactMap { $0.subscription?.subscriptionGroupID }).count <= 1 else { throw Issue.setup }
        return products
    }
}
private struct Order: Codable {
    let id: UUID
    let user: String
    let product: String
    let number: String
    let sandbox: Bool
    var purchaseTransaction: UInt64?
    var original: UInt64?
    var failure: String?
    var failureTransaction: String?
    var settled: Set<UInt64>?
    var verificationKey: String?
    var queueTransaction: String?
    var queueOriginal: String?
    var confirmed: Set<String>?
    var switchOriginal: String?
    var switchRequestedAt: Date?

    var transactionID: String? { queueTransaction ?? purchaseTransaction.map { String($0) } }
    var originalID: String? { queueOriginal ?? original.map { String($0) } }
    func acknowledged(_ id: String) -> Bool {
        confirmed?.contains(id) == true || UInt64(id).map { settled?.contains($0) == true } == true
    }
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
private final class StoreProductRequest: NSObject, SKProductsRequestDelegate {
    private let request: SKProductsRequest
    private let productID: String
    private var continuation: CheckedContinuation<SKProduct, Error>?
    private var timeout: Task<Void, Never>?

    init(_ productID: String) {
        self.productID = productID
        request = SKProductsRequest(productIdentifiers: [productID])
    }

    func load() async throws -> SKProduct {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { result in
                continuation = result
                request.delegate = self
                timeout = Task {
                    do { try await Task.sleep(for: .seconds(45)) } catch { return }
                    finish(.failure(Issue("This subscription is unavailable in your store. Try again.")))
                }
                request.start()
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(.failure(CancellationError())) }
        }
    }

    private func finish(_ result: Result<SKProduct, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timeout?.cancel()
        timeout = nil
        request.delegate = nil
        request.cancel()
        continuation.resume(with: result)
    }

    nonisolated func productsRequest(_ request: SKProductsRequest, didReceive response: SKProductsResponse) {
        Task { @MainActor in
            if let product = response.products.first(where: { $0.productIdentifier == self.productID }) {
                finish(.success(product))
            } else {
                finish(.failure(Issue("This subscription is unavailable in your store. Try again.")))
            }
        }
    }

    nonisolated func request(_ request: SKRequest, didFailWithError error: Error) {
        Task { @MainActor in finish(.failure(error)) }
    }
}

@MainActor
final class Subscriptions: NSObject, ObservableObject, SKPaymentTransactionObserver, SKRequestDelegate {
    struct Plan {
        let group: String
        let product: String
        let next: String?
        let original: String
        let renewal: Date?
        let owned: Bool
    }

    struct Completion: Identifiable {
        let id = UUID()
        let message: String
    }

    @Published private(set) var plan: Plan?
    @Published var completion: Completion?
    private var switchTarget: Product?
    private var switchMonitor: Task<Void, Never>?
    private var entitlementRefresh: Task<Void, Never>?
    let drive: Drive
    @Published var status: String?
    @Published private var working = false
    @Published private var checkout: UUID?
    @Published private(set) var restoring = false
    @Published private var processing = false
    var busy: Bool { working || checkout != nil || restoring || processing }

    private let queue = SKPaymentQueue.default()
    private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Billow", category: "Purchases")
    private var journalKey: String { drive.disk.scope + ".orders" }
    private var observing = false
    private var awaitingConfirmation = Set<SKPaymentTransaction>()
    private var finishes: [SKPaymentTransaction: ContinuousClock.Instant] = [:]
    private var startupRecovery: Task<Void, Never>?
    private var deliveries: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var unmatched = Set<SKPaymentTransaction>()
    private var matchRetry: Task<Void, Never>?
    private var restoreProblem: String?
    private var receiptRequest: SKReceiptRefreshRequest?
    private var receiptWaiter: CheckedContinuation<Void, Error>?
    private var receiptTimeout: Task<Void, Never>?
    private var requestedReceiptDuringRestore = false
    let unlinked = "Sign in to the Billow account used for this purchase. If you switched devices, open Billow on your old device and allow iCloud Keychain to sync, then try again."

    init(drive: Drive) {
        self.drive = drive
        super.init()
    }

    func start() {
        guard !observing else { return }
        observing = true
        queue.add(self)
        enqueue {
            let transactions = self.queue.transactions
            self.log.notice("Checking unfinished StoreKit transactions at startup: \(transactions.count)")
            for tx in transactions { await self.handle(tx, source: .startup) }
        }
        startupRecovery = deliveries
        enqueue { await self.recoverOrderJournal() }
    }

    func stop() {
        observing = false
        if let receiptRequest { completeRefresh(receiptRequest, result: .failure(CancellationError())) }
        entitlementRefresh?.cancel()
        entitlementRefresh = nil
        matchRetry?.cancel()
        matchRetry = nil
        unmatched.removeAll()
        awaitingConfirmation.removeAll()
        finishes.removeAll()
        queue.remove(self)
        startupRecovery?.cancel()
        startupRecovery = nil
        deliveries?.cancel()
        endCheckout()
        completion = nil
        plan = nil
        restoring = false
    }

    // Serialize queue deliveries, retries and the restore-completed marker.
    private func enqueue(_ operation: @escaping @MainActor () async -> Void) {
        let previous = deliveries
        deliveries = Task {
            await previous?.value
            guard observing, drive.api.active, !Task.isCancelled else { return }
            await operation()
        }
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
            if let transaction = order.transactionID {
                try Vault.addRecoveryRecord(binding, name: journalKey + ".transaction." + String(transaction))
            }
            if let original = order.originalID {
                try Vault.addRecoveryRecord(binding, name: journalKey + ".original." + String(original) + "." + order.product)
            }
        } catch {
            // The local journal remains authoritative on this device. Retry the backup at the next start.
            Logger(subsystem: Bundle.main.bundleIdentifier ?? "Billow", category: "Purchases")
                .notice("Order recovery record could not be saved for sync.")
        }
    }

    private func verifiedPlan(for product: Product) async throws -> Plan? {
        guard let info = product.subscription else { throw Issue.invalid }
        for item in try await info.status where item.state == .subscribed || item.state == .inGracePeriod {
            guard case .verified(let tx) = item.transaction, case .verified(let renewal) = item.renewalInfo else {
                throw Issue("Your current Apple subscription could not be confirmed.")
            }
            guard tx.revocationDate == nil, !tx.isUpgraded, tx.ownershipType == .purchased else { continue }
            guard tx.appBundleID == Bundle.main.bundleIdentifier,
                  tx.subscriptionGroupID == info.subscriptionGroupID else { throw Issue.invalid }
            if item.state == .inGracePeriod {
                guard let until = renewal.gracePeriodExpirationDate, until > Date() else {
                    throw Issue("Your current Apple subscription could not be confirmed.")
                }
            } else if let expiry = tx.expirationDate, expiry <= Date() {
                throw Issue("Your current Apple subscription could not be confirmed.")
            }
            let original = String(tx.originalID)
            let records = try orders()
            let local = records.contains {
                $0.user == drive.api.owner && ($0.originalID == original || $0.transactionID == original ||
                    $0.acknowledged(String(tx.id)) || $0.id == tx.appAccountToken)
            }
            var owned = local
            if !owned, let token = tx.appAccountToken {
                owned = try Vault.read(OrderBinding.self, name: journalKey + ".token." + token.uuidString,
                                       synchronizable: true)?.id == token
            }
            if !owned {
                owned = try Vault.read(OrderBinding.self, name: journalKey + ".original." + original + "." + tx.productID,
                                       synchronizable: true)?.product == tx.productID
            }
            return Plan(group: info.subscriptionGroupID, product: tx.productID,
                        next: renewal.willAutoRenew ? renewal.autoRenewPreference : nil, original: original,
                        renewal: renewal.renewalDate ?? tx.expirationDate, owned: owned)
        }
        return nil
    }

    func refreshPlan(in products: [Term: Product]) async throws {
        var groups = Set<String>()
        var current: Plan?
        for term in Term.allCases {
            guard let product = products[term], let group = product.subscription?.subscriptionGroupID,
                  groups.insert(group).inserted else { continue }
            if let active = try await verifiedPlan(for: product) {
                current = active
                break
            }
        }
        try Task.checkCancellation()
        try drive.api.check()
        plan = current
    }

    private func scheduledMessage(_ state: Plan) -> String {
        guard let date = state.renewal else { return L("Plan change confirmed. Your new plan starts at the next renewal.") }
        let formatted = date.formatted(Date.FormatStyle(date: .long, time: .omitted).locale(appLocale))
        return String(format: L("Plan change confirmed. Your new plan starts on %@."), formatted)
    }

    private func watchSwitch(to product: Product, order: Order) {
        switchMonitor?.cancel()
        switchTarget = product
        switchMonitor = Task {
            var interval = 2
            while !Task.isCancelled, checkout == order.id {
                if let state = try? await verifiedPlan(for: product), checkout == order.id, !Task.isCancelled,
                   state.owned, state.original == order.switchOriginal, state.product != product.id, state.next == product.id {
                    plan = state
                    completion = Completion(message: scheduledMessage(state))
                    endCheckout()
                    return
                }
                do { try await Task.sleep(for: .seconds(interval)) } catch { return }
                interval = min(interval * 2, 15)
            }
        }
    }

    func purchase(_ term: Term, product: Product, storefront: String?, switchingFrom original: String?) async {
        guard !busy else { return }
        working = true
        status = nil
        defer { working = false }
        var stage = "configuration"
        do {
            await startupRecovery?.value
            try drive.api.check()
            guard observing else { return }
            guard let id = term.productID, let usd = Settings.value(term.rawValue + "USD"),
                let package = Settings.value("package"),
                Decimal(string: usd, locale: Locale(identifier: "en_US_POSIX")) != nil
            else { throw Issue.setup }
            guard SKPaymentQueue.canMakePayments() else { throw Issue("Purchases are unavailable on this device.") }
            guard term.accepts(product) else { throw Issue("This subscription is unavailable in your store. Try again.") }
            if await processExistingPayment(for: id) { return }
            stage = "Apple product"
            let paymentProduct = try await StoreProductRequest(id).load()
            guard let period = paymentProduct.subscriptionPeriod, period.numberOfUnits == 1,
                  period.unit == (term == .month ? .month : .year),
                  paymentProduct.subscriptionGroupIdentifier == product.subscription?.subscriptionGroupID,
                  paymentProduct.price.decimalValue == product.price,
                  paymentProduct.priceLocale.currency?.identifier == product.priceFormatStyle.currencyCode else {
                throw Issue("Your store changed. Try again.")
            }
            stage = "membership"
            let entitled = try await drive.rights()
            let currentPlan = try await verifiedPlan(for: product)
            try drive.api.check()
            plan = currentPlan
            guard currentPlan?.original == original else {
                throw Issue("Your current Apple subscription could not be confirmed.")
            }
            if currentPlan == nil && entitled { throw Issue("Plus is active.") }
            if let currentPlan {
                guard currentPlan.owned else { throw Issue(unlinked) }
                guard currentPlan.product != id && currentPlan.next != id else { throw Issue("This plan is already selected.") }
            }
            stage = "release configuration"
            let release = try await drive.release()
            if let flag = release["NB01"], !(flag is NSNull) {
                guard let stopped = Wire.strictBool(flag) else { throw Issue.invalid }
                if stopped { throw Issue("New subscriptions are paused. You can still restore purchases.") }
            }
            _ = try orders()
            if let store = storefront, await Storefront.current?.id != store {
                throw Issue("Your store changed. Try again.")
            }
            try drive.api.check()
            if await processExistingPayment(for: id) { return }
            stage = "create order"
            let raw = try await drive.api.call(
                "/app-api/flow/rights-order/buy", "POST",
                body: [
                    "rightsName": id, "price": paymentProduct.price.stringValue, "usdPrice": usd,
                    "packageName": package,
                    "versionCode": Settings.appVersion, "payType": "1", "source": "ios",
                ])
            guard let number = Wire.string(raw) else { throw Issue.invalid }
            let billing = release["ios"] as? Object
            let order = Order(
                id: UUID(), user: drive.api.owner, product: id, number: number,
                sandbox: sandboxReceipt(Wire.bool(billing?["sandBoxTest"])),
                verificationKey: Wire.string(billing?["iosVerifyShareKey"]), switchOriginal: currentPlan?.original,
                switchRequestedAt: currentPlan == nil ? nil : Date())
            stage = "save order"
            try update(order)
            backUpBinding(order)
            try drive.api.check()
            if let store = storefront, await Storefront.current?.id != store {
                try await reportUnsubmitted(order)
                throw Issue("Your store changed. Try again.")
            }
            if await processExistingPayment(for: id) {
                try await reportUnsubmitted(order)
                return
            }
            try drive.api.check()
            let payment = SKMutablePayment(product: paymentProduct)
            payment.applicationUsername = order.id.uuidString
            checkout = order.id
            startTimeout()
            log.notice("Order saved. Submitting StoreKit queue payment for \(id, privacy: .public)")
            queue.add(payment)
            if currentPlan != nil { watchSwitch(to: product, order: order) }
        } catch {
            let cause = error as NSError
            log.error("Purchase failed at \(stage, privacy: .public): \(cause.domain, privacy: .public) (\(cause.code))")
            status = error.localizedDescription
        }
    }

    private func send(_ order: Order, transaction: String, receipt: String, status: String) async throws {
        guard order.user == drive.api.owner else { throw Issue.changed }
        var body: Object = [
            "purchaseID": order.number, "transactionId": transaction, "verificationData": receipt, "status": status,
            "sandBoxTest": order.sandbox,
        ]
        if let key = order.verificationKey { body["iosVerifyShareKey"] = key }
        try drive.api.check()
        log.notice("Submitting buySuccess status=\(status, privacy: .public)")
        do {
            let result = try await drive.api.call("/app-api/flow/rights-order/buySuccess", "POST", body: body)
            guard Wire.bool(result) == true else { throw Issue.invalid }
        } catch {
            if let rejection = error as? Rejection {
                log.error("buySuccess rejected: HTTP \(rejection.httpStatus), service code \(rejection.code)")
            } else {
                let cause = error as NSError
                log.error("buySuccess failed: \(cause.domain, privacy: .public) (\(cause.code))")
            }
            throw error
        }
        log.notice("buySuccess acknowledged status=\(status, privacy: .public)")
    }

    private func token(for tx: SKPaymentTransaction) -> UUID? {
        if tx.transactionState == .restored,
           let token = tx.original?.payment.applicationUsername.flatMap(UUID.init(uuidString:)) { return token }
        return tx.payment.applicationUsername.flatMap(UUID.init(uuidString:))
    }

    private func order(for tx: SKPaymentTransaction, signed: StoreKit.Transaction? = nil) async throws -> Order? {
        let product = tx.payment.productIdentifier
        let id = tx.transactionIdentifier
        let original = signed.map { String($0.originalID) } ?? (tx.transactionState == .restored ? tx.original?.transactionIdentifier : nil)
        let token = token(for: tx) ?? signed?.appAccountToken
        let local = try orders().filter { $0.product == product && $0.user == drive.api.owner }

        // A cancellation must never delete a settled purchase from this subscription chain.
        if tx.transactionState == .failed {
            if let token { return local.first { $0.id == token && $0.transactionID == nil } }
            // A cancellation can omit applicationUsername. Only a sole in-flight failure
            // can close this checkout. Never infer ownership of a paid transaction by SKU.
            guard let checkout, queue.transactions.filter({ $0.payment.productIdentifier == product }).count == 1 else { return nil }
            return local.first { $0.id == checkout && $0.transactionID == nil && $0.failure == nil }
        }
        // Prefer an exact delivery or order token over a subscription-chain match. The same
        // product and original ID may occur in several orders after switching away and back.
        let deliveryID = signed.map { String($0.id) } ?? (tx.transactionState == .restored ? tx.original?.transactionIdentifier : id)
        let exact = local.filter { order in
            if let token, order.id != token, signed == nil { return false }
            if let id, order.acknowledged(id) || order.transactionID == id { return true }
            if let deliveryID, order.acknowledged(deliveryID) || order.transactionID == deliveryID { return true }
            return false
        }
        if !exact.isEmpty { return exact.count == 1 ? exact[0] : nil }
        if let token, let pending = local.first(where: { $0.id == token && $0.transactionID == nil && $0.failure == nil }) {
            return pending
        }

        // A scheduled switch can retain the previous product's token. Match its actual
        // purchase date and signed original ID, including when later renewals already exist.
        if let signed, let original, signed.revocationDate == nil, signed.ownershipType == .purchased {
            let switches = local.filter {
                $0.switchOriginal == original && $0.transactionID == nil && $0.failure == nil
                    && $0.switchRequestedAt.map { $0 <= signed.purchaseDate } == true
            }
            if !switches.isEmpty { return switches.count == 1 ? switches[0] : nil }
        }
        if let original {
            let chain = local.filter {
                ($0.originalID == original || $0.transactionID == original)
                    && (token == nil || $0.id == token || (signed != nil && $0.switchOriginal == original))
            }
            if !chain.isEmpty { return chain.count == 1 ? chain[0] : nil }
        }

        var keys: [String] = []
        if let id { keys.append(".transaction." + id) }
        if let deliveryID, deliveryID != id { keys.append(".transaction." + deliveryID) }
        if let original {
            keys.append(".transaction." + original)
            keys.append(".original." + original + "." + product)
        }
        if let token { keys.append(".token." + token.uuidString) }
        for key in keys {
            guard let binding = try Vault.read(OrderBinding.self, name: journalKey + key, synchronizable: true),
                  binding.product == product, token == nil || token == binding.id,
                  !local.contains(where: { $0.id == binding.id }) else { continue }
            let release = try await drive.release()
            try drive.api.check()
            let billing = release["ios"] as? Object
            return Order(id: binding.id, user: drive.api.owner, product: product, number: binding.number,
                         sandbox: binding.sandbox, verificationKey: Wire.string(billing?["iosVerifyShareKey"]))
        }
        return nil
    }

    private func verificationData() -> String? {
        guard let url = Bundle.main.appStoreReceiptURL, let data = try? Data(contentsOf: url),
              !data.isEmpty else { return nil }
        return data.base64EncodedString()
    }

    private func purchaseReceipt(interactive: Bool) async throws -> String {
        if let receipt = verificationData() { return receipt }
        // Refresh can present an Apple Account prompt. Never initiate it during background recovery.
        let unavailable = Issue("Your Apple receipt is unavailable. Restore purchases to retry.")
        guard interactive, observing, receiptRequest == nil,
              !restoring || !requestedReceiptDuringRestore else { throw unavailable }
        if restoring { requestedReceiptDuringRestore = true }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let request = SKReceiptRefreshRequest(receiptProperties: nil)
            receiptRequest = request
            receiptWaiter = continuation
            request.delegate = self
            receiptTimeout = Task {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                completeRefresh(request, result: .failure(unavailable))
            }
            request.start()
        }
        try drive.api.check()
        guard let receipt = verificationData() else { throw unavailable }
        return receipt
    }

    private func completeRefresh(_ request: SKRequest, result: Result<Void, Error>) {
        guard request === receiptRequest, let waiter = receiptWaiter else { return }
        receiptWaiter = nil
        receiptRequest = nil
        receiptTimeout?.cancel()
        receiptTimeout = nil
        request.delegate = nil
        request.cancel()
        waiter.resume(with: result)
    }

    nonisolated func requestDidFinish(_ request: SKRequest) {
        Task { @MainActor in completeRefresh(request, result: .success(())) }
    }
    nonisolated func request(_ request: SKRequest, didFailWithError error: Error) {
        Task { @MainActor in completeRefresh(request, result: .failure(error)) }
    }

    private func reportUnsubmitted(_ order: Order) async throws {
        var copy = order
        copy.failure = "error"
        try update(copy)
        try await send(copy, transaction: "", receipt: "", status: "error")
        try Vault.put(orders().filter { $0.id != order.id }, name: journalKey)
    }

    private func recoverOrderJournal() async {
        do {
            for order in try orders() where order.user == drive.api.owner {
                guard let failure = order.failure else {
                    backUpBinding(order)
                    continue
                }
                if queue.transactions.contains(where: { token(for: $0) == order.id }) { continue }
                do {
                    try await send(order, transaction: order.failureTransaction ?? "", receipt: verificationData() ?? "", status: failure)
                    try Vault.put(orders().filter { $0.id != order.id }, name: journalKey)
                } catch {
                    guard observing, drive.api.active else { return }
                    log.notice("Order status is waiting for retry.")
                }
            }
        } catch { log.error("Previous order status is waiting for retry.") }
    }

    private func processExistingPayment(for product: String) async -> Bool {
        let existing = queue.transactions.filter { $0.payment.productIdentifier == product }
        guard !existing.isEmpty else { return false }
        var holdCheckout = false
        enqueue {
            for tx in existing {
                if await self.handle(tx, source: .purchase) { holdCheckout = true }
            }
        }
        await deliveries?.value
        if holdCheckout { return true }
        // StoreKit can replay an unfinished transaction instead of presenting a new sheet for the same SKU.
        var remaining = queue.transactions.filter { $0.payment.productIdentifier == product }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !remaining.isEmpty, remaining.allSatisfy({ finishes[$0] != nil }), ContinuousClock.now < deadline {
            do {
                try await Task.sleep(for: .milliseconds(200))
                try drive.api.check()
            } catch { return true }
            guard observing else { return true }
            remaining = queue.transactions.filter { $0.payment.productIdentifier == product }
        }
        guard !remaining.isEmpty else { return false }
        if remaining.allSatisfy({ finishes[$0] != nil }) {
            status = L("The purchase is awaiting confirmation.")
        } else if remaining.contains(where: { $0.transactionState == .purchasing || $0.transactionState == .deferred }) {
            status = L("The purchase is awaiting confirmation.")
        } else {
            status = L("An earlier Apple transaction is blocking this plan. Try Restore purchases with the original account.")
        }
        log.notice("StoreKit already has a transaction for this product. New payment was not submitted.")
        return true
    }

    private func finish(_ tx: SKPaymentTransaction) {
        let now = ContinuousClock.now
        if let requested = finishes[tx], requested.duration(to: now) < .seconds(10) { return }
        finishes[tx] = now
        queue.finishTransaction(tx)
    }

    // Retry only the same transaction against the original order. Never create an order here.
    func resumeDeliveries() {
        guard observing else { return }
        retryUnmatchedOrders()
        guard !awaitingConfirmation.isEmpty else { return }
        enqueue {
            for tx in Array(self.awaitingConfirmation) { await self.handle(tx, source: .retry) }
        }
    }

    // iCloud Keychain may deliver the account binding after StoreKit delivers the payment.
    private func retryUnmatchedOrders() {
        guard observing, !unmatched.isEmpty, matchRetry == nil else { return }
        matchRetry = Task {
            defer { if !Task.isCancelled { matchRetry = nil } }
            for delay in [2, 6, 15] {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard observing, drive.api.active, !unmatched.isEmpty else { return }
                enqueue {
                    for tx in Array(self.unmatched) {
                        if self.queue.transactions.contains(tx) {
                            await self.handle(tx, source: .retry)
                        } else {
                            self.unmatched.remove(tx)
                        }
                    }
                }
                await deliveries?.value
                if unmatched.isEmpty { return }
            }
        }
    }

    private enum DeliverySource { case startup, purchase, restore, observer, retry }

    private func signedTransaction(for tx: SKPaymentTransaction) async throws -> StoreKit.Transaction? {
        let id = tx.transactionState == .restored ? tx.original?.transactionIdentifier ?? tx.transactionIdentifier : tx.transactionIdentifier
        guard let id, !id.isEmpty else { return nil }
        for await result in StoreKit.Transaction.all {
            try drive.api.check()
            guard String(result.unsafePayloadValue.id) == id else { continue }
            let signed = try result.payloadValue
            guard signed.productID == tx.payment.productIdentifier, signed.appBundleID == Bundle.main.bundleIdentifier else { throw Issue.invalid }
            if let token = token(for: tx), let signedToken = signed.appAccountToken, token != signedToken { throw Issue(unlinked) }
            return signed
        }
        return nil
    }

    // True when this account's existing payment still needs attention or was just delivered.
    @discardableResult
    private func handle(_ tx: SKPaymentTransaction, source: DeliverySource) async -> Bool {
        guard observing, drive.api.active, queue.transactions.contains(tx) else { return false }
        if finishes[tx] != nil {
            finish(tx)
            return false
        }
        let state = tx.transactionState
        var current = checkout != nil && token(for: tx) == checkout
            && (switchTarget == nil || switchTarget?.id == tx.payment.productIdentifier)
        if source == .startup && (state == .purchasing || state == .deferred) { return false }
        if state == .purchasing && source != .purchase { return false }
        defer {
            processing = false
            if current && state != .purchasing { endCheckout() }
        }
        let paid = state == .purchased || state == .restored
        var needsMatch = paid
        defer {
            if needsMatch, observing, drive.api.active, queue.transactions.contains(tx) {
                unmatched.insert(tx)
                if source != .retry { retryUnmatchedOrders() }
            }
        }
        do {
            var linked = try await order(for: tx)
            var signed: StoreKit.Transaction?
            if linked == nil, paid {
                signed = try await signedTransaction(for: tx)
                if let signed { linked = try await order(for: tx, signed: signed) }
            }
            guard var order = linked else {
                try drive.api.check()
                if state == .failed, !current, queue.transactions.contains(tx) {
                    finish(tx)
                    log.notice("Finished failed StoreKit transaction without a matching order.")
                    return false
                }
                log.notice("StoreKit queue transaction has no matching order in this account.")
                if current || source == .restore || restoring { throw Issue(unlinked) }
                return false
            }
            try drive.api.check()
            needsMatch = false
            let recoveredMatch = unmatched.remove(tx) != nil
            if recoveredMatch, unmatched.isEmpty, restoreProblem == L(unlinked) { restoreProblem = nil }
            current = current || checkout == order.id
            switch state {
            case .purchasing, .deferred:
                if current || source != .observer {
                    status = L(state == .deferred ? "Waiting for Apple approval." : "The purchase is awaiting confirmation.")
                }
                return true
            case .failed, .purchased, .restored: break
            @unknown default: return true
            }
            processing = true
            if state == .failed {
                let canceled = (tx.error as? SKError)?.code == .paymentCancelled
                let failure = canceled ? "canceled" : "error"
                order.failure = failure
                order.failureTransaction = tx.transactionIdentifier
                try update(order)
                finish(tx)
                if current {
                    status = canceled ? L("Purchase cancelled.") : (tx.error?.localizedDescription ?? Issue.invalid.localizedDescription)
                }
                do {
                    try await send(order, transaction: order.failureTransaction ?? "", receipt: verificationData() ?? "", status: failure)
                    try Vault.put(orders().filter { $0.id != order.id }, name: journalKey)
                } catch { log.notice("Saved the failed order for later reporting.") }
                return false
            }
            let original = state == .restored ? tx.original?.transactionIdentifier : nil
            guard let id = tx.transactionIdentifier ?? original, !id.isEmpty else { throw Issue.invalid }
            let deliveryID = original ?? id
            let alreadyConfirmed = order.acknowledged(id) || (state == .restored && original.map(order.acknowledged) == true)
            if !alreadyConfirmed {
                order.queueTransaction = order.transactionID ?? original ?? id
                order.queueOriginal = signed.map { String($0.originalID) } ?? order.originalID ?? order.switchOriginal ?? deliveryID
                try update(order)
                backUpBinding(order)
                let receipt = try await purchaseReceipt(interactive: current || restoring || source == .purchase)
                try await send(order, transaction: deliveryID, receipt: receipt, status: "purchased")
                order.confirmed = (order.confirmed ?? []).union([id])
                if state == .restored, let original { order.confirmed?.insert(original) }
                order.failure = nil
                try update(order)
            }
            awaitingConfirmation.remove(tx)
            finish(tx)
            if alreadyConfirmed {
                if recoveredMatch, status == L(unlinked) {
                    let active = try await drive.rights()
                    try drive.api.check()
                    if unmatched.isEmpty { status = active ? L("Plus is active.") : nil }
                }
                return false
            }
            let active = (try? await drive.rights(afterChange: true)) == true
            try drive.api.check()
            status = L(active ? "Plus is active." : "Purchase confirmed. Your membership is updating.")
            if !active && state == .purchased { refreshEntitlementAfterPurchase() }
            if state == .purchased && (checkout == order.id || source == .purchase) {
                var message = L(active ? "Purchase successful. Billow Plus is active." : "Purchase confirmed. Your membership is updating.")
                if let target = switchTarget, let original = order.switchOriginal {
                    message = L("Apple confirmed your plan change.")
                    if let state = try? await verifiedPlan(for: target), state.owned, state.original == original {
                        plan = state
                        if state.product != target.id && state.next == target.id { message = scheduledMessage(state) }
                    }
                }
                if completion == nil && drive.api.active { completion = Completion(message: message) }
            }
            return true
        } catch {
            let pending = paid && !needsMatch && finishes[tx] == nil
            if pending && observing && drive.api.active { awaitingConfirmation.insert(tx) }
            if current || restoring || (source == .purchase && state != .failed) {
                if pending && verificationData() == nil {
                    status = L("Your Apple receipt is unavailable. Restore purchases to retry.")
                } else {
                    status = pending ? L("Your purchase is awaiting verification. Restore purchases to retry.") : error.localizedDescription
                }
            }
            if restoring { restoreProblem = status }
            log.error("StoreKit queue transaction still needs confirmation.")
            return state != .failed
        }
    }

    // Some successful receipts are visible to user/get only after the next server update.
    private func refreshEntitlementAfterPurchase() {
        entitlementRefresh?.cancel()
        entitlementRefresh = Task {
            for delay in [2, 6, 15] {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard observing, drive.api.active, drive.member != true else { return }
                if (try? await drive.rights(afterChange: true)) == true {
                    guard !Task.isCancelled, observing, drive.api.active else { return }
                    if status == L("Purchase confirmed. Your membership is updating.") { status = L("Plus is active.") }
                    return
                }
            }
        }
    }

    private func endCheckout() {
        switchMonitor?.cancel()
        switchMonitor = nil
        switchTarget = nil
        timeout?.cancel()
        checkout = nil
    }

    private func startTimeout() {
        timeout?.cancel()
        timeout = Task {
            do { try await Task.sleep(for: .seconds(300)) } catch { return }
            endCheckout()
            restoring = false
            status = L("Your purchase is awaiting verification. Restore purchases to retry.")
        }
    }

    func restore() async {
        guard !busy else { return }
        restoring = true
        requestedReceiptDuringRestore = false
        restoreProblem = nil
        status = nil
        enqueue {
            for tx in self.queue.transactions { await self.handle(tx, source: .restore) }
        }
        await deliveries?.value
        guard observing, drive.api.active, restoring else { return }
        startTimeout()
        queue.restoreCompletedTransactions()
    }

    nonisolated func paymentQueue(_ queue: SKPaymentQueue, removedTransactions transactions: [SKPaymentTransaction]) {
        Task { @MainActor in
            for tx in transactions {
                finishes.removeValue(forKey: tx)
                awaitingConfirmation.remove(tx)
                unmatched.remove(tx)
            }
            log.notice("StoreKit removed \(transactions.count) finished transactions from the queue.")
        }
    }

    nonisolated func paymentQueue(_ queue: SKPaymentQueue, updatedTransactions transactions: [SKPaymentTransaction]) {
        Task { @MainActor in
            enqueue {
                for tx in transactions { await self.handle(tx, source: .observer) }
            }
        }
    }

    nonisolated func paymentQueueRestoreCompletedTransactionsFinished(_ queue: SKPaymentQueue) {
        Task { @MainActor in
            enqueue {
                guard self.restoring else { return }
                defer { self.restoring = false; self.timeout?.cancel() }
                do {
                    let active = try await self.drive.rights(afterChange: true)
                    self.status = active ? L("Plus is active.") : self.restoreProblem ?? L("No active subscription was found.")
                } catch { self.status = error.localizedDescription }
            }
        }
    }

    nonisolated func paymentQueue(_ queue: SKPaymentQueue, restoreCompletedTransactionsFailedWithError error: Error) {
        Task { @MainActor in
            enqueue {
                guard self.restoring else { return }
                self.timeout?.cancel()
                self.restoring = false
                self.status = error.localizedDescription
            }
        }
    }
}
