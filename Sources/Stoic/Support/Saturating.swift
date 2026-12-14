extension Duration {
    static let maximum = Duration(attoseconds: .max)

    static let minimum = Duration(attoseconds: .min)

    func saturatingAdding(_ other: Duration) -> Duration {
        let (sum, overflow) = attoseconds.addingReportingOverflow(other.attoseconds)
        guard overflow else { return Duration(attoseconds: sum) }
        return other > .zero ? .maximum : .minimum
    }

    func saturatingSubtracting(_ other: Duration) -> Duration {
        let (difference, overflow) = attoseconds.subtractingReportingOverflow(other.attoseconds)
        guard overflow else { return Duration(attoseconds: difference) }
        return other < .zero ? .maximum : .minimum
    }

    func saturatingMultiplied(by factor: Double) -> Duration {
        guard !factor.isNaN else { return .zero }
        if factor.rounded() == factor, abs(factor) < 1e18 {
            let (product, overflow) = attoseconds.multipliedReportingOverflow(by: Int128(factor))
            if !overflow { return Duration(attoseconds: product) }
            return (attoseconds < 0) == (factor < 0) ? .maximum : .minimum
        }
        let product = Double(attoseconds) * factor
        guard !product.isNaN else { return .zero }
        if product >= Double(Int128.max) { return .maximum }
        if product <= Double(Int128.min) { return .minimum }
        return Duration(attoseconds: Int128(product))
    }

    static let horizon = Duration.seconds(100 * 365 * 24 * 3600)

    var seconds: Double {
        Double(attoseconds) / 1e18
    }

    func clamped(to range: ClosedRange<Duration>) -> Duration {
        Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}
