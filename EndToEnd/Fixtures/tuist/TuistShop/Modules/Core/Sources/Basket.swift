import Formatting

/// A value type, so Swift 6's checking has nothing to say about it.
public struct Basket: Sendable {
    public let count: Int

    public init(count: Int) {
        self.count = count
    }

    public var summary: String {
        Plural.items(count)
    }
}
