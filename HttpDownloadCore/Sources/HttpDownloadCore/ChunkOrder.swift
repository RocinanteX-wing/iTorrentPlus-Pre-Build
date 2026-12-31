/// The two "Priorities" switches, as on torrents.
public struct DownloadPriorities: Codable, Equatable, Sendable {
    /// Fill the file from the start: never run far ahead of the earliest piece still missing.
    public var sequential: Bool
    /// Ask for both ends of the file before the rest (video players read both).
    public var firstAndLast: Bool

    public init(sequential: Bool = false, firstAndLast: Bool = false) {
        self.sequential = sequential
        self.firstAndLast = firstAndLast
    }
}

/// Which waiting chunks may be requested now, and in which order. Without priorities the file fills in several places at
/// once, like a torrent; "Sequential download" fills it from the start.
public enum ChunkOrder {
    /// Share of the file that counts as its first and as its last part (at least one chunk each). Large enough to be
    /// seen on the progress bar and to hold what a video player reads first.
    static let edgeShare = 0.02

    /// - Returns: positions in `chunks` of the pending chunks that may start, most wanted first.
    public static func pending(_ chunks: [ChunkState], priorities: DownloadPriorities, connections: Int) -> [Int] {
        let count = chunks.count
        var ends: [Int] = []
        if priorities.firstAndLast, count > 0 {
            let edge = max(1, Int((Double(count) * edgeShare).rounded(.up)))
            for step in 0..<min(edge, count) {
                for i in [step, count - 1 - step] where !ends.contains(i) { ends.append(i) }
            }
        }
        let endSet = Set(ends)
        let wantedEnds = ends.filter { chunks[$0].phase == .pending }
        let others = chunks.indices.filter { chunks[$0].phase == .pending && !endSet.contains($0) }

        if priorities.sequential {
            let earliest = chunks.indices.first { chunks[$0].phase != .done } ?? 0
            // Twice the connections: all of them stay busy, yet a slow piece cannot be left far behind.
            let limit = earliest + max(2, 2 * connections)
            return wantedEnds + others.filter { $0 < limit }
        }
        return wantedEnds + spread(others, chunks: chunks, connections: connections)
    }

    /// Cuts the file into one stretch per connection; the next request goes to the stretch with the fewest running.
    private static func spread(_ pending: [Int], chunks: [ChunkState], connections: Int) -> [Int] {
        guard !pending.isEmpty else { return [] }
        let count = chunks.count
        let stretches = max(1, min(connections, count))
        func stretch(_ i: Int) -> Int { i * stretches / count }

        var busy = [Int](repeating: 0, count: stretches)
        for i in chunks.indices where chunks[i].phase == .inFlight { busy[stretch(i)] += 1 }
        var waiting = [[Int]](repeating: [], count: stretches)
        for i in pending { waiting[stretch(i)].append(i) }
        var taken = [Int](repeating: 0, count: stretches)

        var result: [Int] = []
        result.reserveCapacity(pending.count)
        while result.count < pending.count {
            var best = -1
            for s in 0..<stretches where taken[s] < waiting[s].count && (best < 0 || busy[s] < busy[best]) { best = s }
            result.append(waiting[best][taken[best]])
            taken[best] += 1
            busy[best] += 1
        }
        return result
    }
}
