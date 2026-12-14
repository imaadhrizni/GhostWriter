import Foundation

/// Whole-unit currency text for an amount in cents — "$120,000", the one formatter behind the
/// Catalog dashboard, reports, project pages and the Ask knowledge-base snapshot.
func catalogMoney(_ cents: Int, _ currency: String) -> String {
    let f = NumberFormatter()
    f.numberStyle = .currency
    f.currencyCode = currency
    f.maximumFractionDigits = 0
    return f.string(from: NSNumber(value: Double(cents) / 100)) ?? "\(cents / 100) \(currency)"
}
