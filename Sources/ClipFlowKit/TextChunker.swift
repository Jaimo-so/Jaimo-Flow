import Foundation

public enum TextChunker {
    public struct Chunk: Equatable, Sendable {
        public let text: String
        public let trailingSeparator: String

        public init(text: String, trailingSeparator: String) {
            self.text = text
            self.trailingSeparator = trailingSeparator
        }
    }

    public static let defaultTargetLength = 2_400
    public static let defaultMaximumLength = 3_200

    public static func chunks(
        from text: String,
        targetLength: Int = defaultTargetLength,
        maximumLength: Int = defaultMaximumLength
    ) -> [Chunk] {
        Array(Chunks(text, targetLength: targetLength, maximumLength: maximumLength))
    }

    /// Advances only as far as the next visible block. A terminal line break
    /// still produces an empty trailing block, just like the eager API.
    public struct Chunks: Sequence, IteratorProtocol, Sendable {
        private let text: String
        private let target: Int
        private let maximum: Int
        private var start: String.Index?

        public init(_ text: String, targetLength: Int = defaultTargetLength,
                    maximumLength: Int = defaultMaximumLength) {
            self.text = text
            target = Swift.max(1, targetLength)
            maximum = Swift.max(target, maximumLength)
            start = text.startIndex
        }

        public mutating func next() -> Chunk? {
            guard let first = start else { return nil }
            var index = first
            var count = 0
            while index < text.endIndex {
                let next = text.index(after: index)
                count += 1
                if count >= target, text[index].isNewline {
                    start = next
                    return Chunk(text: String(text[first..<index]), trailingSeparator: String(text[index..<next]))
                }
                index = next
                if count >= maximum { break }
            }
            start = index < text.endIndex ? index : nil
            return Chunk(text: String(text[first..<index]), trailingSeparator: "")
        }
    }
}
