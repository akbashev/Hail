/// A collection that's never empty: made from its first element and the rest, or from a
/// collection checked once, as it's made. What reads it never checks again.
public struct NonEmpty<Base: Collection> {
    public let base: Base

    private init(unchecked base: Base) {
        self.base = base
    }

    /// `base`, which isn't empty: refused when it is.
    public init(_ base: Base) throws(EmptyCollection) {
        guard !base.isEmpty else { throw EmptyCollection() }
        self.init(unchecked: base)
    }

    /// Its first element.
    public var first: Base.Element { base[base.startIndex] }

    /// Each element made into another, in order: as many as it has, so never none.
    public func map<T>(_ transform: (Base.Element) throws -> T) rethrows -> NonEmpty<[T]> {
        NonEmpty<[T]>(unchecked: try base.map(transform))
    }
}

extension NonEmpty where Base: RangeReplaceableCollection {
    /// `first`, then `rest`, in order.
    public init(_ first: Base.Element, _ rest: Base.Element...) {
        var base = Base()
        base.append(first)
        base.append(contentsOf: rest)
        self.init(unchecked: base)
    }

    /// It with `elements` after its own.
    public func appending(contentsOf elements: some Sequence<Base.Element>) -> NonEmpty {
        var base = self.base
        base.append(contentsOf: elements)
        return NonEmpty(unchecked: base)
    }
}

/// A collection that was empty where one that isn't was needed.
public struct EmptyCollection: Error, Codable, Equatable, Sendable, CustomStringConvertible {
    public var description: String { "nothing where at least one was needed" }
}

extension NonEmpty: Collection {
    public typealias Index = Base.Index
    public typealias Element = Base.Element

    public var startIndex: Index { base.startIndex }
    public var endIndex: Index { base.endIndex }
    public subscript(position: Index) -> Element { base[position] }
    public func index(after index: Index) -> Index { base.index(after: index) }
}

extension NonEmpty: BidirectionalCollection where Base: BidirectionalCollection {
    public func index(before index: Index) -> Index { base.index(before: index) }

    /// Its last element.
    public var last: Element { base[base.index(before: base.endIndex)] }
}

extension NonEmpty: RandomAccessCollection where Base: RandomAccessCollection {}
extension NonEmpty: Equatable where Base: Equatable {}
extension NonEmpty: Hashable where Base: Hashable {}
extension NonEmpty: Sendable where Base: Sendable {}

extension NonEmpty: Encodable where Base: Encodable {
    /// Written as the collection it is.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(base)
    }
}

extension NonEmpty: Decodable where Base: Decodable {
    /// Read as the collection it is: an empty one doesn't read.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let base = try container.decode(Base.self)
        guard !base.isEmpty else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: EmptyCollection().description)
        }
        self.init(unchecked: base)
    }
}
