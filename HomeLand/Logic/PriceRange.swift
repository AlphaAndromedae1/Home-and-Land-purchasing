import Foundation

/// A price range from the search builder. An empty bound means no limit.
struct PriceRange: Hashable {
    var minimum: Double?
    var maximum: Double?

    /// Whether either bound is set.
    var isActive: Bool {
        minimum != nil || maximum != nil
    }

    /// True when the price falls inside the range. With no range set, everything matches.
    /// A missing price matches only when no range is set, because it can't be placed inside one.
    func contains(_ price: Double?) -> Bool {
        guard isActive else { return true }
        guard let price = price else { return false }
        if let minimum = minimum, price < minimum { return false }
        if let maximum = maximum, price > maximum { return false }
        return true
    }

    /// A short description, e.g. "$200,000 to $350,000".
    var summary: String {
        switch (minimum, maximum) {
        case let (low?, high?): return "\(Fmt.money(low)) to \(Fmt.money(high))"
        case let (low?, nil): return "from \(Fmt.money(low))"
        case let (nil, high?): return "up to \(Fmt.money(high))"
        default: return "any price"
        }
    }
}
