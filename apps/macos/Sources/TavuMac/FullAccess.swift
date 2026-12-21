#if TAVU_STORE
import Foundation
import Observation
import StoreKit

@MainActor @Observable
final class FullAccess {
    static let productID = "com.kharion.tavu.full"
    private(set) var unlocked = false
    private(set) var busy = false
    private(set) var message: String?
    private var product: Product?
    @ObservationIgnored private var listener: Task<Void, Never>?
    private var revision = 0

    var price: String? { product?.displayPrice }

    func start() async {
        guard listener == nil else { return }
        listener = Task { [weak self] in
            for await result in Transaction.updates {
                guard let self else { return }
                await self.apply(result)
            }
        }
        await refresh()
    }

    deinit { listener?.cancel() }

    // Only Apple's verified non-consumable can unlock the full archive.
    private func refresh() async {
        revision += 1
        let request = revision
        var active = false
        for await result in Transaction.currentEntitlements {
            if case .verified(let transaction) = result,
               transaction.productID == Self.productID, transaction.productType == .nonConsumable,
               transaction.revocationDate == nil { active = true }
        }
        if request == revision { unlocked = active }
    }

    private func apply(_ result: VerificationResult<Transaction>) async {
        guard result.unsafePayloadValue.productID == Self.productID else { return }
        guard case .verified(let transaction) = result, transaction.productType == .nonConsumable else {
            message = "Apple couldn’t verify the purchase. Try Restore Purchases."
            return
        }
        revision += 1
        unlocked = transaction.revocationDate == nil
        message = nil
        await transaction.finish()
    }

    func loadPrice() async {
        guard !busy, product == nil, !unlocked else { return }
        busy = true
        defer { busy = false }
        do {
            product = try await Product.products(for: [Self.productID]).first {
                $0.id == Self.productID && $0.type == .nonConsumable
            }
        } catch { product = nil }
        if product == nil { message = "The App Store is unavailable. Please try again later." }
        else { message = nil }
    }

    func purchase() async {
        guard let product, !busy, !unlocked else { return }
        busy = true
        message = nil
        defer { busy = false }
        do {
            switch try await product.purchase() {
            case .success(let result): await apply(result)
            case .pending: message = "Waiting for approval. Tavu will unlock automatically when approved."
            case .userCancelled: break
            @unknown default: message = "Unable to complete the purchase. Please try again."
            }
        } catch StoreKitError.userCancelled {
            return
        } catch { message = error.localizedDescription }
    }

    func restore() async {
        guard !busy else { return }
        busy = true
        message = nil
        defer { busy = false }
        do {
            try await AppStore.sync()
            await refresh()
            if !unlocked { message = "No Tavu Full purchase was found for this Apple Account." }
        } catch StoreKitError.userCancelled {
            return
        } catch { message = error.localizedDescription }
    }
}

#endif
