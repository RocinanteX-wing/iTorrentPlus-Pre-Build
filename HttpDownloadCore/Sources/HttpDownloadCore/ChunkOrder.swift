/// The two "Priorities" switches, as on torrents.
public struct DownloadPriorities: Codable, Equatable, Sendable {
    /// Keep the file filling from the start: never run far ahead of the earliest piece still missing.
    public var sequential: Bool
    /// Ask for the first and the last piece before the others (video players read both ends).
    public var firstAndLast: Bool

    public init(sequential: Bool = false, firstAndLast: Bool = false) {
        self.sequential = sequential
        self.firstAndLast = firstAndLast
    }
}

/// Which waiting chunks may be requested now, and in which order. Without priorities: in file order.
public enum ChunkOrder {
    /// - Returns: positions in `chunks` of the pending chunks that may start, most wanted first.
    public static func pending(_ chunks: [ChunkState], priorities: DownloadPriorities, connections: Int) -> [Int] {
        var result = chunks.indices.filter { chunks[$0].phase == .pending }
        let last = chunks.count - 1

        if priorities.sequential, let earliest = chunks.indices.first(where: { chunks[$0].phase != .done }) {
            // Twice the connections: all of them stay busy, yet a slow piece cannot be left far behind.
            let limit = earliest + max(2, 2 * connections)
            result = result.filter { $0 < limit || (priorities.firstAndLast && $0 == last) }
        }
        if priorities.firstAndLast {
            let ends = result.filter { $0 == 0 || $0 == last }
            result = ends + result.filter { $0 != 0 && $0 != last }
        }
        return result
    }
}
