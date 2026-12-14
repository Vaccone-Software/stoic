extension Dictionary where Key: Comparable {
    package var valuesInKeyOrder: [Value] {
        sorted { $0.key < $1.key }.map { $0.value }
    }
}
